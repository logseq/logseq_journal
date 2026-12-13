module Database = Logseq_overlay_db.Database
module Graph = Logseq_db_types.Graph_types
module T = Test_support
module Types = Logseq_overlay_db.Types
open Types

let snapshot_is_coherent _database snapshot =
  let first =
    Database.graph_info snapshot |> T.require_ok ~behavior:"coherent graph info"
  in
  let second =
    Database.graph_info snapshot |> T.require_ok ~behavior:"coherent graph info"
  in
  T.require
    (Types.Generation.equal first.version.generation second.version.generation
     && Types.Projection_revision.equal
          first.version.projection_revision
          second.version.projection_revision)
    "one snapshot did not retain one coherent version"
;;

let explicit_pages_preserve_order _database snapshot =
  match
    Database.get_pages snapshot [ T.page_uuid; T.missing_page_uuid; T.page_uuid ]
    |> T.require_ok ~behavior:"UUID page lookup order and missing values"
  with
  | [ Present_page { value = first; _ }
    ; Missing_page { uuid = missing; _ }
    ; Present_page { value = last; _ }
    ] ->
    T.require
      (Graph.Uuid.equal missing T.missing_page_uuid)
      "missing page UUID was reordered";
    T.require
      (Graph.Uuid.equal first.page.uuid T.page_uuid
       && Graph.Uuid.equal last.page.uuid T.page_uuid)
      "present page UUID was reordered"
  | _ -> Alcotest.fail "explicit page lookup did not preserve Missing/Present order"
;;

let page_lookup_preserves_kind_tags_and_recycle_metadata _database snapshot =
  let built_in_tag = T.uuid "00000002-5389-0208-3000-000000000000" in
  match
    Database.get_pages snapshot [ T.page_uuid; built_in_tag ]
    |> T.require_ok ~behavior:"complete page metadata"
  with
  | [ Present_page { value = ordinary; _ }; Present_page { value = built_in; _ } ] ->
    T.require (ordinary.page.tags <> []) "ordinary page tags were discarded";
    T.require
      (ordinary.page.kind = Graph.Ordinary_page && not ordinary.page.recycled)
      "ordinary page kind or recycle state was fabricated";
    T.require
      (built_in.page.kind = Graph.Built_in_page)
      "built-in page was flattened to Ordinary_page"
  | _ -> Alcotest.fail "complete page metadata fixture pages are missing"
;;

let point_reads_preserve_property_summaries database =
  let behavior = "point reads preserve property summaries" in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let lookup uuid =
    Transit.Array
      [ Transit.Keyword "block/uuid"; Transit.Uuid (Graph.Uuid.to_string uuid) ]
  in
  let wire =
    Codec.to_string
      ~mode:Codec.Verbose
      (Transit.Array
         [ Transit.Array
             [ Keyword "db/add"
             ; lookup T.page_uuid
             ; Keyword "logseq.property/public?"
             ; Bool true
             ]
         ; Transit.Array
             [ Keyword "db/add"
             ; lookup T.authoritative_block_uuid
             ; Keyword "logseq.property/public?"
             ; Bool true
             ]
         ])
    |> encoded_transaction_of_string ~maximum_bytes:4_096
    |> T.require_ok ~behavior
  in
  let cursor =
    Server_cursor.of_int64 1L
    |> Result.map_error (fun `Negative_cursor -> "negative cursor")
    |> T.require_ok ~behavior
  in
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
  T.require (Option.is_none crypto) "boolean property unexpectedly requested crypto";
  let application =
    match
      Database.apply_authoritative database preparation ~decrypted:None
      |> T.require_ok ~behavior
    with
    | Database.Authoritative_applied commit -> commit
    | Authoritative_deferred _ -> Alcotest.fail "property batch was deferred"
  in
  ignore application;
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  let has_public_property properties =
    List.exists
      (fun (property : Graph.property_summary) ->
         String.equal property.ident "logseq.property/public?"
         && property.values = [ Graph.Checkbox_value true ])
      properties
  in
  (match Database.get_pages snapshot [ T.page_uuid ] |> T.require_ok ~behavior with
   | [ Present_page { value; _ } ] ->
     T.require
       (has_public_property value.page.properties)
       "page property summary was discarded"
   | _ -> Alcotest.fail "property fixture page is missing");
  (match
     Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ] |> T.require_ok ~behavior
   with
   | [ Present_block { value; _ } ] ->
     T.require
       (has_public_property value.block.properties)
       "block property summary was discarded"
   | _ -> Alcotest.fail "property fixture block is missing");
  Database.release_snapshot snapshot
;;

let authoritative_block_is_projected_by_uuid_and_structure _database snapshot =
  (match
     Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ]
     |> T.require_ok ~behavior:"authoritative block UUID projection"
   with
   | [ Present_block { value; _ } ] ->
     T.require
       (String.equal value.block.title "Authoritative block")
       "authoritative block title changed"
   | _ -> Alcotest.fail "authoritative block is missing by UUID");
  match
    Database.get_structure
      snapshot
      (Children { parent = T.page_uuid; limit = 32; cursor = None })
    |> T.require_ok ~behavior:"authoritative children projection"
  with
  | Children_result { items; _ } ->
    T.require
      (List.exists
         (fun (item : child_member) ->
            Graph.Uuid.equal item.block.block.uuid T.authoritative_block_uuid)
         items)
      "authoritative child is absent from its page"
  | Page_tree_result _ -> Alcotest.fail "children request returned page tree"
;;

let empty_children_retain_scope _database snapshot =
  match
    Database.get_structure
      snapshot
      (Children { parent = T.missing_block_uuid; limit = 32; cursor = None })
    |> T.require_ok ~behavior:"empty parent structure scope"
  with
  | Children_result { parent; revision_scope = Children_revision scoped; items = []; _ }
    when Graph.Uuid.equal parent T.missing_block_uuid
         && Graph.Uuid.equal scoped T.missing_block_uuid -> ()
  | _ -> Alcotest.fail "empty children result did not retain its parent scope"
;;

let page_tree_result_includes_depth _database snapshot =
  match
    Database.get_structure
      snapshot
      (Page_tree { page = T.page_uuid; maximum_depth = 2; limit = 200; cursor = None })
    |> T.require_ok ~behavior:"page-tree depth"
  with
  | Page_tree_result { page; maximum_depth = 2; _ } when Graph.Uuid.equal page T.page_uuid
    -> ()
  | _ -> Alcotest.fail "page-tree result lost its maximum depth"
;;

let released_snapshot_rejects_new_reads database =
  let snapshot =
    Database.current_snapshot database
    |> T.require_ok ~behavior:"snapshot release lifecycle"
  in
  Database.release_snapshot snapshot;
  match Database.graph_info snapshot with
  | Error Snapshot_released -> ()
  | Error _ -> Alcotest.fail "released snapshot returned the wrong lifecycle error"
  | Ok _ -> Alcotest.fail "released snapshot accepted a new read"
;;

let cursor text =
  Graph.Cursor.of_string text |> T.require_ok ~behavior:("parse cursor " ^ text)
;;

let projection_number snapshot =
  Database.snapshot_version snapshot
  |> fun version ->
  Types.Projection_revision.to_string version.projection_revision
  |> String.split_on_char ':'
  |> List.rev
  |> List.hd
  |> int_of_string
;;

let version_two_cursor snapshot offset =
  cursor (Printf.sprintf "cursor:v2:%d:%d" (projection_number snapshot) offset)
;;

let require_invalid_read behavior = function
  | Error (Invalid_read_request _) -> ()
  | Error _ -> Alcotest.failf "%s returned the wrong read error" behavior
  | Ok _ -> Alcotest.failf "%s was accepted" behavior
;;

let fixed_snapshot_cursor_is_projection_bound _database snapshot =
  let first =
    Database.get_structure
      snapshot
      (Children { parent = T.page_uuid; limit = 1; cursor = None })
    |> T.require_ok ~behavior:"projection-bound fixed-snapshot structure cursor"
  in
  match first with
  | Children_result { next_cursor = Some cursor; _ } ->
    T.require
      (String.equal
         (Graph.Cursor.to_string cursor)
         (Printf.sprintf "cursor:v2:%d:1" (projection_number snapshot)))
      "structure cursor did not use the deterministic v2 payload";
    ignore
      (Database.get_structure
         snapshot
         (Children { parent = T.page_uuid; limit = 1; cursor = Some cursor })
       |> T.require_ok ~behavior:"projection-bound fixed-snapshot structure cursor")
  | Children_result _ -> Alcotest.fail "fixture did not produce a structure cursor"
  | Page_tree_result _ -> Alcotest.fail "children read returned a page-tree result"
;;

let journal_cursor_is_snapshot_bound_and_paginates database =
  let behavior = "journal cursor is projection-bound" in
  let create ordinal uuid journal_day =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    let revision =
      match Database.get_pages snapshot [ uuid ] |> T.require_ok ~behavior with
      | [ Missing_page { revision; _ } ] -> revision
      | _ -> Alcotest.fail "fresh journal UUID is already present"
    in
    Database.release_snapshot snapshot;
    let expected =
      Database.write_precondition ~blocks:[] ~pages:[ uuid, revision ] ~scopes:[]
      |> T.require_ok ~behavior
    in
    let mutation =
      Create_journal_page
        { mutation_id = T.mutation_uuid ordinal
        ; page = uuid
        ; title = Printf.sprintf "Journal %d" journal_day
        ; journal_day
        }
    in
    ignore (T.commit_mutation database ~expected mutation ~behavior)
  in
  let first_uuid = T.uuid "33333333-3333-4333-8333-333333333331" in
  let second_uuid = T.uuid "33333333-3333-4333-8333-333333333332" in
  let third_uuid = T.uuid "33333333-3333-4333-8333-333333333333" in
  create 500 first_uuid 20260901;
  create 501 second_uuid 20260902;
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  let first =
    Database.get_journals
      ~from_day:0
      ~through_day:99_999_999
      snapshot
      ~limit:1
      ~cursor:None
    |> T.require_ok ~behavior
  in
  let cursor =
    match first.items, first.next_cursor with
    | [ item ], Some cursor ->
      T.require (item.journal_day = 20260902) "journal order is not descending";
      cursor
    | _ -> Alcotest.fail "first journal page did not return one item and a cursor"
  in
  let second =
    Database.get_journals
      ~from_day:0
      ~through_day:99_999_999
      snapshot
      ~limit:1
      ~cursor:(Some cursor)
    |> T.require_ok ~behavior
  in
  (match second.items with
   | [ item ] -> T.require (item.journal_day = 20260901) "cursor skipped journal"
   | _ -> Alcotest.fail "second journal page has the wrong cardinality");
  Database.release_snapshot snapshot;
  create 502 third_uuid 20260903;
  let newer = Database.current_snapshot database |> T.require_ok ~behavior in
  (match
     Database.get_journals
       ~from_day:0
       ~through_day:99_999_999
       newer
       ~limit:1
       ~cursor:(Some cursor)
   with
   | Error Stale_read_cursor -> ()
   | Error _ -> Alcotest.fail "cross-snapshot cursor returned the wrong error"
   | Ok _ -> Alcotest.fail "cross-snapshot cursor was accepted");
  Database.release_snapshot newer
;;

let structure_cursors_accept_request_shape_reuse_and_reject_projection database =
  let behavior = "structure cursors are offsets bound only to projection" in
  let insert ordinal uuid =
    let expected = T.insert_precondition database ~parent:T.page_uuid ~behavior in
    let mutation =
      Insert_blocks
        { initial_task_status = None; asset = None
        ; mutation_id = T.mutation_uuid ordinal
        ; parent = T.page_uuid
        ; tree = { uuid; title = Printf.sprintf "Child %d" ordinal; children = [] }
        }
    in
    ignore (T.commit_mutation database ~expected mutation ~behavior)
  in
  insert 520 (T.uuid "44444444-4444-4444-8444-444444444441");
  insert 521 (T.uuid "44444444-4444-4444-8444-444444444442");
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  let first =
    Database.get_structure
      snapshot
      (Children { parent = T.page_uuid; limit = 1; cursor = None })
    |> T.require_ok ~behavior
  in
  let cursor =
    match first with
    | Children_result { items = [ _ ]; next_cursor = Some cursor; _ } -> cursor
    | _ -> Alcotest.fail "children limit did not return one item and a cursor"
  in
  (match
     Database.get_structure
       snapshot
       (Children { parent = T.page_uuid; limit = 1; cursor = Some cursor })
     |> T.require_ok ~behavior
   with
   | Children_result { items = [ _ ]; _ } -> ()
   | _ -> Alcotest.fail "children cursor did not return the next item");
  (match
     Database.get_structure
       snapshot
       (Children { parent = T.missing_block_uuid; limit = 1; cursor = Some cursor })
   with
   | Ok (Children_result { items = []; next_cursor = None; _ }) -> ()
   | Error _ -> Alcotest.fail "bounded offset was rejected for another parent"
   | Ok _ -> Alcotest.fail "cross-parent offset returned an unexpected result");
  let tree_first =
    Database.get_structure
      snapshot
      (Page_tree { page = T.page_uuid; maximum_depth = 2; limit = 1; cursor = None })
    |> T.require_ok ~behavior
  in
  let tree_cursor =
    match tree_first with
    | Page_tree_result { items = [ _ ]; next_cursor = Some cursor; _ } -> cursor
    | _ -> Alcotest.fail "page-tree limit did not return one item and a cursor"
  in
  (match
     Database.get_structure
       snapshot
       (Page_tree
          { page = T.page_uuid; maximum_depth = 1; limit = 1; cursor = Some tree_cursor })
   with
   | Ok (Page_tree_result _) -> ()
   | Error _ -> Alcotest.fail "bounded offset was rejected for another tree depth"
   | Ok _ -> Alcotest.fail "cross-depth offset returned the wrong result");
  Database.release_snapshot snapshot;
  insert 522 (T.uuid "44444444-4444-4444-8444-444444444443");
  let newer = Database.current_snapshot database |> T.require_ok ~behavior in
  (match
     Database.get_structure
       newer
       (Children { parent = T.page_uuid; limit = 1; cursor = Some cursor })
   with
   | Error Stale_read_cursor -> ()
   | Error _ -> Alcotest.fail "cross-snapshot structure cursor returned the wrong error"
   | Ok _ -> Alcotest.fail "structure cursor was accepted for another snapshot");
  Database.release_snapshot newer
;;

let malformed_and_out_of_range_cursors_are_rejected _database snapshot =
  let projection = projection_number snapshot in
  [ "cursor:v1:0:0:obsolete-mac"
  ; "cursor:v2"
  ; "cursor:v3:0:0"
  ; Printf.sprintf "cursor:v2:%d:not-an-offset" projection
  ; Printf.sprintf "cursor:v2:not-a-projection:0"
  ; Printf.sprintf "cursor:v2:%d:-1" projection
  ; Printf.sprintf "cursor:v2:%d:10001" projection
  ; Printf.sprintf "cursor:v2:%d:999999999999999999999999999999" projection
  ; Printf.sprintf "cursor:v2:%d:0:extra" projection
  ]
  |> List.iter (fun value ->
    Database.get_journals
      ~from_day:0
      ~through_day:99_999_999
      snapshot
      ~limit:1
      ~cursor:(Some (cursor value))
    |> require_invalid_read ("malformed cursor " ^ value));
  Database.get_journals
    snapshot
    ~from_day:0
    ~through_day:99_999_999
    ~limit:1
    ~cursor:(Some (version_two_cursor snapshot 10_000))
  |> require_invalid_read "obsolete journal offset boundary"
;;

let page_limits_are_enforced_before_pagination _database snapshot =
  let children limit =
    Database.get_structure
      snapshot
      (Children { parent = T.page_uuid; limit; cursor = None })
  in
  Database.get_journals ~from_day:0 ~through_day:99_999_999 snapshot ~limit:0 ~cursor:None
  |> require_invalid_read "zero journal page limit";
  Database.get_journals
    ~from_day:0
    ~through_day:99_999_999
    snapshot
    ~limit:201
    ~cursor:None
  |> require_invalid_read "oversized journal page limit";
  children 0 |> require_invalid_read "zero children page limit";
  children 201 |> require_invalid_read "oversized children page limit";
  children Int.max_int |> require_invalid_read "overflowing children page limit";
  ignore
    (Database.get_journals
       ~from_day:0
       ~through_day:99_999_999
       snapshot
       ~limit:200
       ~cursor:None
     |> T.require_ok ~behavior:"maximum journal page limit");
  ignore (children 200 |> T.require_ok ~behavior:"maximum children page limit")
;;

let verify_continuation_above_maximum_offset_fails_the_page database =
  let behavior = "continuation traversal is bounded at 10,000" in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let page =
    Transit.Array
      [ Transit.Keyword "block/uuid"; Transit.Uuid (Graph.Uuid.to_string T.page_uuid) ]
  in
  let operations =
    List.init 10_002 (fun ordinal ->
      let entity = Transit.String (Printf.sprintf "bounded-child-%d" ordinal) in
      let add attribute value =
        Transit.Array
          [ Transit.Keyword "db/add"; entity; Transit.Keyword attribute; value ]
      in
      [ add
          "block/uuid"
          (Transit.Uuid (Printf.sprintf "66666666-6666-4666-8666-%012d" ordinal))
      ; add "block/title" (Transit.String "x")
      ; add "block/parent" page
      ; add "block/page" page
      ; add "block/order" (Transit.String (Printf.sprintf "z%08d" ordinal))
      ; add "block/created-at" (Transit.Int 1_704_067_200_000)
      ; add "block/updated-at" (Transit.Int 1_704_067_200_000)
      ])
    |> List.concat
  in
  let transaction =
    Transit.Array operations
    |> Codec.to_string ~mode:Codec.Verbose
    |> encoded_transaction_of_string ~maximum_bytes:(64 * 1_024 * 1_024)
    |> T.require_ok ~behavior
  in
  let server_cursor =
    Server_cursor.of_int64 1L
    |> Result.map_error (fun `Negative_cursor -> "negative cursor")
    |> T.require_ok ~behavior
  in
  let batch =
    authoritative_batch
      ~maximum_count:1
      ~maximum_bytes:(64 * 1_024 * 1_024)
      ~transactions:[ authoritative_transaction ~cursor:server_cursor ~transaction ]
      ~through:server_cursor
      ~checksum:None
    |> T.require_ok ~behavior
  in
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let preparation, crypto =
    Database.begin_authoritative database ~expected:(sync_view_token sync) batch
    |> T.require_ok ~behavior
  in
  let decrypted_values =
    Option.map
      (fun request ->
         let plaintexts = Database.unprotection_ciphertexts request in
         request, plaintexts)
      crypto
  in
  let application =
    match
      Database.apply_authoritative database preparation ~decrypted:decrypted_values
      |> T.require_ok ~behavior
    with
    | Database.Authoritative_applied commit -> commit
    | Authoritative_deferred _ -> Alcotest.fail "authoritative fixture was deferred"
  in
  ignore application;
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect
    ~finally:(fun () -> Database.release_snapshot snapshot)
    (fun () ->
       let at_boundary =
         Database.get_structure
           snapshot
           (Children
              { parent = T.page_uuid
              ; limit = 1
              ; cursor = Some (version_two_cursor snapshot 9_999)
              })
         |> T.require_ok ~behavior
       in
       (match at_boundary with
        | Children_result { items = [ _ ]; next_cursor = Some next; _ } ->
          T.require
            (String.equal
               (Graph.Cursor.to_string next)
               (Printf.sprintf "cursor:v2:%d:10000" (projection_number snapshot)))
            "the exact 10,000 continuation was not emitted"
        | _ -> Alcotest.fail "the exact continuation boundary did not return one item");
       match
         Database.get_structure
           snapshot
           (Children
              { parent = T.page_uuid
              ; limit = 1
              ; cursor = Some (version_two_cursor snapshot 10_000)
              })
       with
       | Error Read_limit_exceeded -> ()
       | Error _ -> Alcotest.fail "overflow continuation returned the wrong read error"
       | Ok _ -> Alcotest.fail "overflow continuation returned a false page result")
;;

let continuation_above_maximum_offset_fails_the_page () =
  let behavior = "continuation traversal is bounded at 10,000" in
  let limits =
    { Types.response_budget_bytes = 64 * 1_024 * 1_024
    ; outbox_max_records = 4_096
    ; outbox_max_bytes = 64 * 1_024 * 1_024
    ; change_max_items = 4_096
    ; change_max_bytes = 4 * 1_024 * 1_024
    ; dispatcher_capacity = 32
    ; wire_batch_max_bytes = 64 * 1_024 * 1_024
    }
  in
  T.with_database_using_limits
    ~behavior
    limits
    verify_continuation_above_maximum_offset_fails_the_page
;;

let pinned_snapshot_keeps_optimistic_outbox_root database =
  let behavior = "pinned snapshot keeps its optimistic outbox root" in
  let expected =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect
      ~finally:(fun () -> Database.release_snapshot snapshot)
      (fun () ->
         let revision =
           match
             Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ]
             |> T.require_ok ~behavior
           with
           | [ Present_block { revision; _ } ] -> revision
           | _ -> Alcotest.fail "save fixture block is missing"
         in
         Database.write_precondition
           ~blocks:[ T.authoritative_block_uuid, revision ]
           ~pages:[]
           ~scopes:[]
         |> T.require_ok ~behavior)
  in
  let commit =
    match
      T.commit_mutation
        database
        ~expected
        (Save_block
           { mutation_id = T.mutation_uuid 600
           ; block = T.authoritative_block_uuid
           ; title = "Pinned optimistic title"
           })
        ~behavior
    with
    | Local_committed commit -> commit
    | Local_existing _ -> Alcotest.fail "fresh save mutation already existed"
  in
  let pinned = Database.current_snapshot database |> T.require_ok ~behavior in
  let block_title snapshot =
    match
      Database.get_outline_blocks snapshot [ T.authoritative_block_uuid ]
      |> T.require_ok ~behavior
    with
    | [ Present_block { value; _ } ] -> value.block.title
    | _ -> Alcotest.fail "save fixture block is missing"
  in
  Fun.protect
    ~finally:(fun () -> Database.release_snapshot pinned)
    (fun () ->
       T.require
         (String.equal (block_title pinned) "Pinned optimistic title")
         "pinned snapshot omitted the optimistic title";
       let view = Database.inspect_sync database |> T.require_ok ~behavior in
       let preparation, request =
         Database.begin_outbox_transition
           database
           ~expected:(sync_view_token view)
           (Submit_group [ commit.mutation_id ])
         |> T.require_ok ~behavior
       in
       let request =
         match request with
         | Some request -> request
         | None -> Alcotest.fail "save submission omitted its protection request"
       in
       let encrypted =
         Database.protection_plaintexts request
         |> List.map (fun (item, plaintext) -> item, "encrypted:" ^ plaintext)
       in
       let submitted =
         Database.apply_outbox_transition
           database
           preparation
           ~encrypted:(Some (request, encrypted))
         |> T.require_ok ~behavior
       in
       let batch =
         match submitted.submission_batch with
         | Some batch -> batch
         | None -> Alcotest.fail "save submission omitted its wire batch"
       in
       let partition =
         { accepted_prefix = []
         ; failed_member = Some commit.mutation_id
         ; unexecuted_suffix = []
         ; acceptance_barrier = None
         ; missing_uuids = []
         ; diagnostics = [ "deterministic pinned-snapshot rejection" ]
         }
       in
       let view = Database.inspect_sync database |> T.require_ok ~behavior in
       let preparation, crypto =
         Database.begin_outbox_transition
           database
           ~expected:(sync_view_token view)
           (Reject_group
              { batch_id = submission_batch_id batch
              ; resolution = Definitive { reason = Invalid_request; partition }
              })
         |> T.require_ok ~behavior
       in
       T.require (Option.is_none crypto) "rejection unexpectedly requested crypto";
       ignore
         (Database.apply_outbox_transition database preparation ~encrypted:None
          |> T.require_ok ~behavior);
       T.require
         (String.equal (block_title pinned) "Pinned optimistic title")
         "a later rejection mutated the pinned snapshot outbox root";
       let current = Database.current_snapshot database |> T.require_ok ~behavior in
       Fun.protect
         ~finally:(fun () -> Database.release_snapshot current)
         (fun () ->
            T.require
              (not (String.equal (block_title current) "Pinned optimistic title"))
              "definitive rejection did not roll back the current projection"))
;;

let graph_info_uses_uuid_and_no_basis _database snapshot =
  let info =
    Database.graph_info snapshot |> T.require_ok ~behavior:"logical graph info"
  in
  T.require (Graph.Uuid.equal info.graph_uuid T.graph_uuid) "graph info UUID is wrong";
  T.require (info.graph_name = "oracle-graph") "graph info name is wrong"
;;

let admission_is_not_snapshot_versioned database _snapshot =
  let inspection =
    Database.inspect_admission database
    |> T.require_ok ~behavior:"administrative admission inspection"
  in
  T.require
    (inspection.active_records <= inspection.maximum_records
     && inspection.active_bytes <= inspection.maximum_bytes)
    "admission usage exceeds its declared bound"
;;

let journals_reject_legacy_offsets _database snapshot =
  Database.get_journals
    ~from_day:0
    ~through_day:99_999_999
    snapshot
    ~limit:1
    ~cursor:(Some (version_two_cursor snapshot 0))
  |> require_invalid_read "obsolete journal offset"
;;

let indexed_journals_preserve_selection database =
  let behavior = "indexed journal selection" in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let journal_uuid n = T.uuid (Printf.sprintf "71000000-0000-4000-8000-%012d" n) in
  List.iter
    (fun n ->
       let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
       let revision =
         match
           Database.get_pages snapshot [ journal_uuid n ] |> T.require_ok ~behavior
         with
         | [ Missing_page { revision; _ } ] -> revision
         | _ -> Alcotest.fail "local journal already exists"
       in
       Database.release_snapshot snapshot;
       let expected =
         Database.write_precondition
           ~blocks:[]
           ~pages:[ journal_uuid n, revision ]
           ~scopes:[]
         |> T.require_ok ~behavior
       in
       ignore
         (T.commit_mutation
            database
            ~expected
            (Create_journal_page
               { mutation_id = T.mutation_uuid (800 + n)
               ; page = journal_uuid n
               ; title = Printf.sprintf "Local journal %d" n
               ; journal_day = 20260903
               })
            ~behavior))
    [ 0; 4 ];
  let add e a v = Transit.Array [ Keyword "db/add"; Int e; Keyword a; v ] in
  let journal n day =
    let e = 10000 + (n * 30) in
    [ add e "block/uuid" (Uuid (Graph.Uuid.to_string (journal_uuid n)))
    ; add e "block/name" (String (Printf.sprintf "indexed-%d" n))
    ; add e "block/title" (String (Printf.sprintf "Indexed %d" n))
    ; add e "block/journal-day" (Int day)
    ; add e "logseq.property/public?" (Bool true)
    ]
  in
  let large_tie = List.init 128 (fun n -> n + 10) in
  let ops =
    List.concat_map (fun n -> journal n 20260903) large_tie
    @ journal 3 20260903
    @ journal 2 20260903
    @ journal 1 20260903
    @ journal 4 20260903
    @ journal 5 20260901
    @ journal 6 20260904
    @ [ add 10180 "logseq.property/built-in?" (Bool true) ]
    @ [ add 10210 "block/journal-day" (Int 20260905)
      ; add 10210 "block/name" (String "malformed")
      ]
  in
  let wire =
    Codec.to_string ~mode:Codec.Verbose (Transit.Array ops)
    |> encoded_transaction_of_string ~maximum_bytes:262144
    |> T.require_ok ~behavior
  in
  let cursor =
    Server_cursor.of_int64 1L
    |> Result.map_error (fun `Negative_cursor -> "negative cursor")
    |> T.require_ok ~behavior
  in
  let batch =
    authoritative_batch
      ~maximum_count:16
      ~maximum_bytes:262144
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
  let decrypted =
    Option.map (fun request -> request, Database.unprotection_ciphertexts request) crypto
  in
  (match
     Database.apply_authoritative database preparation ~decrypted
     |> T.require_ok ~behavior
   with
   | Database.Authoritative_applied _ -> ()
   | Authoritative_deferred _ -> Alcotest.fail "journal fixture deferred");
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect
    ~finally:(fun () -> Database.release_snapshot snapshot)
    (fun () ->
       let rec collect cursor acc =
         let result =
           Database.get_journals
             ~from_day:0
             ~through_day:99_999_999
             snapshot
             ~limit:1
             ~cursor
           |> T.require_ok ~behavior
         in
         T.require (List.length result.items <= 1) "journal limit exceeded";
         let acc = acc @ result.items in
         match result.next_cursor with
         | None -> acc
         | Some cursor ->
           T.require (List.length acc < 256) "journal cursor repeated a result";
           collect (Some cursor) acc
       in
       let range ?(cursor = None) from_day through_day limit =
         Database.get_journals snapshot ~from_day ~through_day ~limit ~cursor
       in
       let first = range 20260903 20260903 2 |> T.require_ok ~behavior in
       Alcotest.(check int) "same-day range limit" 2 (List.length first.items);
       let cursor =
         match first.next_cursor with
         | Some c -> c
         | None -> Alcotest.fail "tie cursor missing"
       in
       range ~cursor:(Some cursor) 20260901 20260903 2
       |> require_invalid_read "cursor cannot change query bounds";
       let rec collect_range cursor acc =
         let result = range ~cursor 20260903 20260903 2 |> T.require_ok ~behavior in
         let acc = acc @ result.items in
         match result.next_cursor with
         | None -> acc
         | Some c ->
           T.require (List.length acc < 256) "range cursor repeated";
           collect_range (Some c) acc
       in
       let tied = collect_range None [] in
       Alcotest.(check (list string))
         "same-date range includes local overlap once"
         (List.map
            (fun n -> Graph.Uuid.to_string (journal_uuid n))
            ([ 0; 1; 2; 3; 4 ] @ large_tie))
         (List.map (fun (i : journal_item) -> Graph.Uuid.to_string i.page.page.uuid) tied);
       let older = range 20260901 20260902 1 |> T.require_ok ~behavior in
       Alcotest.(check (list int))
         "bounds precede limit and override moved overlap"
         [ 20260901 ]
         (List.map (fun (i : journal_item) -> i.journal_day) older.items);
       T.require (Option.is_none older.next_cursor) "empty probe returned a continuation";
       List.iter
         (fun (lo, hi) ->
            let empty = range lo hi 1 |> T.require_ok ~behavior in
            T.require
              (empty.items = [] && empty.next_cursor = None)
              "empty range returned journals")
         [ 20260904, 20260905; 20260905, 20260901; 0, 0 ];
       let projection = projection_number snapshot in
       List.iter
         (fun source ->
            range
              ~cursor:(Some (Graph.Cursor.of_string source |> Result.get_ok))
              20260903
              20260903
              1
            |> require_invalid_read "malformed date cursor")
         [ "journal:v1"
         ; Printf.sprintf "journal:v1:%d:20260903:20260903:no-date:no-uuid" projection
         ];
       let items = collect None [] in
       Alcotest.(check (list string))
         "date descending and UUID ascending"
         (List.map
            (fun n -> Graph.Uuid.to_string (journal_uuid n))
            ([ 0; 1; 2; 3; 4 ] @ large_tie @ [ 5 ]))
         (List.map
            (fun (i : journal_item) -> Graph.Uuid.to_string i.page.page.uuid)
            items);
       List.iter
         (fun (item : journal_item) ->
            match
              Database.get_pages snapshot [ item.page.page.uuid ]
              |> T.require_ok ~behavior
            with
            | [ Present_page { value; revision } ] ->
              T.require
                (value = item.page && revision = item.revision)
                "journal hydration differs from exact page lookup"
            | _ -> Alcotest.fail "selected journal is missing")
         items)
;;

let page_tree_preserves_valid_windows_and_snapshots database =
  let behavior = "page-tree valid windows and snapshots" in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let id n = T.uuid (Printf.sprintf "73000000-0000-4000-8000-%012d" n) in
  let page = id 99 in
  let add e a v = Transit.Array [ Keyword "db/add"; Int e; Keyword a; v ] in
  let lookup uuid =
    Transit.Array [ Keyword "block/uuid"; Uuid (Graph.Uuid.to_string uuid) ]
  in
  let apply number ops =
    let wire =
      Codec.to_string ~mode:Codec.Verbose (Transit.Array ops)
      |> encoded_transaction_of_string ~maximum_bytes:262144
      |> T.require_ok ~behavior
    in
    let cursor =
      Server_cursor.of_int64 (Int64.of_int number)
      |> Result.map_error (fun `Negative_cursor -> "negative cursor")
      |> T.require_ok ~behavior
    in
    let batch =
      authoritative_batch
        ~maximum_count:16
        ~maximum_bytes:262144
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
    let decrypted =
      Option.map
        (fun request -> request, Database.unprotection_ciphertexts request)
        crypto
    in
    match
      Database.apply_authoritative database preparation ~decrypted
      |> T.require_ok ~behavior
    with
    | Database.Authoritative_applied _ -> ()
    | Authoritative_deferred _ -> Alcotest.fail "tree fixture was deferred"
  in
  let node n parent order =
    let e = 10000 + (n * 17) in
    [ add e "block/uuid" (Uuid (Graph.Uuid.to_string (id n)))
    ; add e "block/title" (String (Printf.sprintf "Node %d" n))
    ; add e "block/parent" (lookup parent)
    ; add e "block/page" (lookup page)
    ; add e "block/order" (String order)
    ; add e "logseq.property/public?" (Bool true)
    ]
  in
  let without attr ops =
    List.filter
      (function
        | Transit.Array [ _; _; Keyword a; _ ] -> a <> attr
        | _ -> true)
      ops
  in
  apply
    1
    ([ add 20000 "block/uuid" (Uuid (Graph.Uuid.to_string page))
     ; add 20000 "block/name" (String "tree-window")
     ; add 20000 "block/title" (String "Original page")
     ]
     @ node 1 page "a1"
     @ node 0 page "a1"
     @ node 2 (id 0) "a0"
     @ node 3 (id 2) "a0"
     @ node 4 page "a2"
     @ without "block/title" (node 5 page "a0")
     @ without "block/order" (node 6 page "a0")
     @ without "block/uuid" (node 7 page "a0")
     @ without "block/page" (node 8 page "a3")
     @ (without "block/page" (node 9 page "a0")
        @ [ add (10000 + (9 * 17)) "block/page" (Int 29000) ])
     @ node 10 (id 5) "a0");
  let read snapshot depth limit cursor =
    match
      Database.get_structure
        snapshot
        (Page_tree { page; maximum_depth = depth; limit; cursor })
      |> T.require_ok ~behavior
    with
    | Page_tree_result { items; next_cursor; _ } -> items, next_cursor
    | Children_result _ -> Alcotest.fail "tree returned children"
  in
  let verify snapshot depth expected =
    List.iter
      (fun limit ->
         let rec collect cursor acc =
           let items, next = read snapshot depth limit cursor in
           List.iter
             (fun (item : tree_member) ->
                match
                  Database.get_outline_blocks snapshot [ item.block.block.uuid ]
                  |> T.require_ok ~behavior
                with
                | [ Present_block { value; revision } ] ->
                  T.require
                    (value = item.block && revision = item.revision)
                    "tree content or revision differs from point read";
                  T.require
                    (Graph.Uuid.equal item.parent value.block.parent)
                    "tree parent differs"
                | _ -> Alcotest.fail "tree includes missing block")
             items;
           let acc = List.rev_append items acc in
           match next with
           | None -> List.rev acc
           | Some c ->
             T.require (List.length items = limit) "invalid candidates consumed slots";
             collect (Some c) acc
         in
         let all = collect None [] in
         Alcotest.(check (list (pair string int)))
           "DFS, ties, and depth"
           (List.map (fun (n, d) -> Graph.Uuid.to_string (id n), d) expected)
           (List.map
              (fun (i : tree_member) -> Graph.Uuid.to_string i.block.block.uuid, i.depth)
              all))
      [ 1; 2; 200 ]
  in
  let pinned = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect
    ~finally:(fun () -> Database.release_snapshot pinned)
    (fun () ->
       verify pinned 0 [ 0, 0; 1, 0; 4, 0 ];
       verify pinned 1 [ 0, 0; 2, 1; 1, 0; 4, 0 ];
       verify pinned 64 [ 0, 0; 2, 1; 3, 2; 1, 0; 4, 0 ];
       let first, cursor = read pinned 64 1 None in
       T.require (List.length first = 1 && Option.is_some cursor) "missing continuation";
       let expected =
         match Database.get_outline_blocks pinned [ id 1 ] |> T.require_ok ~behavior with
         | [ Present_block { revision; _ } ] ->
           Database.write_precondition ~blocks:[ id 1, revision ] ~pages:[] ~scopes:[]
           |> T.require_ok ~behavior
         | _ -> Alcotest.fail "delete fixture missing"
       in
       ignore
         (Database.commit_local
            database
            ~expected
            (Delete_blocks { mutation_id = T.mutation_uuid 951; root = id 1 })
          |> T.require_ok ~behavior);
       let deleted = Database.current_snapshot database |> T.require_ok ~behavior in
       Fun.protect
         ~finally:(fun () -> Database.release_snapshot deleted)
         (fun () -> verify deleted 64 [ 0, 0; 2, 1; 3, 2; 4, 0 ]);
       apply 2 [ add 20000 "block/title" (String "Updated page") ];
       let current = Database.current_snapshot database |> T.require_ok ~behavior in
       Fun.protect
         ~finally:(fun () -> Database.release_snapshot current)
         (fun () ->
            (* The remote page patch conflicts with the frozen delete footprint. *)
            verify current 64 [ 0, 0; 2, 1; 3, 2; 1, 0; 4, 0 ];
            (match
               Database.get_structure
                 current
                 (Page_tree { page; maximum_depth = 64; limit = 1; cursor })
             with
             | Error Stale_read_cursor -> ()
             | _ -> Alcotest.fail "old cursor accepted by new projection");
            let latest, _ = read current 64 1 None in
            T.require
              ((List.hd latest).block.rendered_page_title = "Updated page")
              "logical page title cache is stale");
       verify pinned 64 [ 0, 0; 2, 1; 3, 2; 1, 0; 4, 0 ];
       let old, _ = read pinned 64 1 cursor in
       T.require
         ((List.hd old).block.rendered_page_title = "Original page")
         "old snapshot lost page title")
;;

let favorites_resolve_order_filter_and_snapshot database =
  let behavior = "favorites resolved snapshot read" in
  let module Transit = Transit_core.Json in
  let module Codec = Transit_native.Transit.Json in
  let id n = T.uuid (Printf.sprintf "74000000-0000-4000-8000-%012d" n) in
  let lookup uuid =
    Transit.Array [ Keyword "block/uuid"; Uuid (Graph.Uuid.to_string uuid) ]
  in
  let add n a v = Transit.Array [ Keyword "db/add"; Int (30000 + n); Keyword a; v ] in
  let apply number ops =
    let wire =
      Codec.to_string ~mode:Codec.Verbose (Transit.Array ops)
      |> encoded_transaction_of_string ~maximum_bytes:4_194_304
      |> T.require_ok ~behavior
    in
    let cursor =
      Server_cursor.of_int64 (Int64.of_int number)
      |> Result.map_error (fun `Negative_cursor -> "negative cursor")
      |> T.require_ok ~behavior
    in
    let batch =
      authoritative_batch
        ~maximum_count:16
        ~maximum_bytes:4_194_304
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
    let decrypted = Option.map (fun r -> r, Database.unprotection_ciphertexts r) crypto in
    match
      match Database.apply_authoritative database preparation ~decrypted with
      | Error
          (Authoritative_decode_failed message | Authoritative_integrity_failure message)
        -> Alcotest.fail message
      | result -> T.require_ok ~behavior result
    with
    | Database.Authoritative_applied commit ->
      if number = 7
      then (
        match commit.logical_change_summary with
        | Exact_logical_change { block_uuids; _ } ->
          T.require
            (List.exists (Graph.Uuid.equal (id 1)) block_uuids)
            "link-only change omitted membership invalidation"
        | _ -> Alcotest.fail "link-only change did not publish an exact change")
    | Authoritative_deferred _ -> Alcotest.fail "favorites fixture deferred"
  in
  let with_snapshot f =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect
      ~finally:(fun () -> Database.release_snapshot snapshot)
      (fun () -> f snapshot)
  in
  let read snapshot limit cursor =
    Database.get_favorites snapshot ~limit ~cursor |> T.require_ok ~behavior
  in
  let all snapshot =
    let rec collect count cursor acc =
      T.require (count < 20) "favorites cursor did not terminate";
      let page = read snapshot 1 cursor in
      T.require (List.length page.items <= 1) "favorite scan limit exceeded";
      let acc = acc @ page.items in
      match page.next_cursor with
      | None -> acc
      | Some c -> collect (count + 1) (Some c) acc
    in
    collect 0 None []
  in
  let memberships items =
    List.map (fun (i : favorite_item) -> Graph.Uuid.to_string i.membership_uuid) items
  in
  apply
    1
    [ Transit.Array
        [ Keyword "db/retractEntity"
        ; lookup (T.uuid "00000004-1018-5888-4100-000000000000")
        ]
    ];
  with_snapshot (fun snapshot ->
    let empty = read snapshot 2 None in
    T.require
      (empty.favorites_page = None && empty.items = [] && empty.next_cursor = None)
      "absent favorites is not empty";
    List.iter
      (fun limit ->
         Database.get_favorites snapshot ~limit ~cursor:None
         |> require_invalid_read "favorites invalid limit")
      [ 0; 201 ];
    Database.get_favorites
      snapshot
      ~limit:1
      ~cursor:(Some (cursor "bad-favorites-cursor"))
    |> require_invalid_read "malformed favorite cursor");
  let page n title name =
    [ add n "block/uuid" (Uuid (Graph.Uuid.to_string (id n)))
    ; add n "block/title" (String title)
    ; add n "block/name" (String name)
    ]
  in
  let member n order target =
    [ add n "block/uuid" (Uuid (Graph.Uuid.to_string (id n)))
    ; add n "block/title" (String "")
    ; add n "block/parent" (lookup (id 99))
    ; add n "block/page" (lookup (id 99))
    ; add n "block/order" (String order)
    ]
    @
    match target with
    | None -> []
    | Some target -> [ add n "block/link" (lookup target) ]
  in
  apply
    2
    (page 99 "$$$favorites" "$$$favorites"
     @ page 98 "Ordinary favorite" "ordinary favorite");
  apply
    3
    (member 1 "a1" (Some (id 98))
     @ member 0 "a0" None
     @ member 2 "a2" (Some T.authoritative_block_uuid)
     @ member 3 "a3" (Some (id 98)));
  with_snapshot (fun pinned ->
    let first = read pinned 1 None in
    T.require
      (first.items = [] && Option.is_some first.next_cursor)
      "filtered page lost continuation: page=%s items=%d cursor=%b"
      (Option.fold ~none:"none" ~some:Graph.Uuid.to_string first.favorites_page)
      (List.length first.items)
      (Option.is_some first.next_cursor);
    let items = all pinned in
    Alcotest.(check (list string))
      "membership order and duplicate targets"
      (List.map (fun n -> Graph.Uuid.to_string (id n)) [ 1; 2; 3 ])
      (memberships items);
    (match items with
     | [ { target = Favorite_page { title; _ }; _ }
       ; { target = Favorite_block { title = block_title; _ }; _ }
       ; _
       ] ->
       T.require
         (title = "Ordinary favorite" && block_title = "Authoritative block")
         "membership title leaked"
     | _ -> Alcotest.fail "favorite target kinds were lost");
    let expected =
      match
        Database.get_outline_blocks pinned [ T.authoritative_block_uuid ]
        |> T.require_ok ~behavior
      with
      | [ Present_block { revision; _ } ] ->
        Database.write_precondition
          ~blocks:[ T.authoritative_block_uuid, revision ]
          ~pages:[]
          ~scopes:[]
        |> T.require_ok ~behavior
      | _ -> Alcotest.fail "favorite block fixture missing"
    in
    ignore
      (T.commit_mutation
         database
         ~expected
         (Save_block
            { mutation_id = T.mutation_uuid 980
            ; block = T.authoritative_block_uuid
            ; title = "Local favorite title"
            })
         ~behavior);
    with_snapshot (fun latest ->
      (match Database.get_favorites latest ~limit:1 ~cursor:first.next_cursor with
       | Error Stale_read_cursor -> ()
       | _ -> Alcotest.fail "favorite cursor mixed projections");
      T.require
        (List.exists
           (fun (i : favorite_item) ->
              match i.target with
              | Favorite_block { title = "Local favorite title"; _ } -> true
              | _ -> false)
           (all latest))
        "favorites missed overlay title");
    T.require (all pinned = items) "pinned favorites changed with overlay";
    apply 4 [ add 98 "logseq.property/deleted-at" (Int 123) ];
    with_snapshot (fun latest ->
      Alcotest.(check (list string))
        "recycled page filtered"
        [ Graph.Uuid.to_string (id 2) ]
        (memberships (all latest)));
    apply
      5
      [ Transit.Array
          [ Keyword "db/retract"
          ; lookup (id 98)
          ; Keyword "logseq.property/deleted-at"
          ; Int 123
          ]
      ; add 1 "block/link" (lookup T.authoritative_block_uuid)
      ; add 2 "block/link" (lookup (id 98))
      ; add 3 "block/order" (String "Zz")
      ];
    with_snapshot (fun latest ->
      Alcotest.(check (list string))
        "link rewrites and reordered memberships"
        (List.map (fun n -> Graph.Uuid.to_string (id n)) [ 3; 1; 2 ])
        (memberships (all latest)));
    apply
      6
      [ Transit.Array
          [ Keyword "db/add"
          ; lookup T.page_uuid
          ; Keyword "logseq.property/deleted-at"
          ; Int 456
          ]
      ];
    with_snapshot (fun latest ->
      Alcotest.(check (list string))
        "ancestor recycling filters block target"
        (List.map (fun n -> Graph.Uuid.to_string (id n)) [ 3; 2 ])
        (memberships (all latest))));
  with_snapshot (fun before ->
    let cursor = (read before 1 None).next_cursor in
    apply 7 [ add 1 "block/link" (lookup (id 98)) ];
    with_snapshot (fun after ->
      T.require
        (Database.snapshot_version before <> Database.snapshot_version after)
        "link-only transaction did not advance the logical projection";
      match Database.get_favorites after ~limit:1 ~cursor with
      | Error Stale_read_cursor -> ()
      | _ -> Alcotest.fail "link-only rewrite accepted stale favorite cursor"));
  apply 8 (List.init 10_001 (fun n -> add (1000 + n) "block/parent" (lookup (id 99))));
  with_snapshot (fun snapshot ->
    match Database.get_favorites snapshot ~limit:1 ~cursor:None with
    | Error Read_limit_exceeded -> ()
    | _ -> Alcotest.fail "malformed memberships escaped the structural scan budget");
  let released = Database.current_snapshot database |> T.require_ok ~behavior in
  Database.release_snapshot released;
  match Database.get_favorites released ~limit:1 ~cursor:None with
  | Error Snapshot_released -> ()
  | _ -> Alcotest.fail "released favorites snapshot accepted"
;;

let task_catalog_uses_database_identity database =
  let behavior = "database-defined N task statuses" in
  T.seed_task_statuses database;
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect
    ~finally:(fun () -> Database.release_snapshot snapshot)
    (fun () ->
       let first =
         Database.get_task_statuses snapshot ~limit:2 ~cursor:None
         |> T.require_ok ~behavior
       in
       T.require
         (first.default_status = Some T.builtin_todo_uuid)
         "database default status lost";
       let rec collect cursor acc =
         let page =
           Database.get_task_statuses snapshot ~limit:2 ~cursor |> T.require_ok ~behavior
         in
         T.require (List.length page.items <= 2) "catalog exceeded page limit";
         match page.next_cursor with
         | None -> acc @ page.items
         | Some cursor -> collect (Some cursor) (acc @ page.items)
       in
       let all = collect None [] in
       List.iter
         (fun n ->
            T.require
              (List.exists
                 (fun (d : Graph.task_status_definition) ->
                    Graph.Uuid.equal d.uuid (T.status_uuid n))
                 all)
              "custom choice %d was lost"
              n)
         (List.init 12 Fun.id);
       T.require (List.length all > 9) "catalog retained a nine-status ceiling";
       let lookups =
         Database.get_task_status_definitions
           snapshot
           [ T.status_uuid 1; T.missing_block_uuid; T.status_uuid 0 ]
         |> T.require_ok ~behavior
       in
       (match lookups with
        | [ Some b; None; Some a ] ->
          T.require
            (Graph.Uuid.equal a.uuid (T.status_uuid 0)
             && Graph.Uuid.equal b.uuid (T.status_uuid 1))
            "lookup order or identity changed";
          T.require (a.title = b.title) "duplicate names were rewritten"
        | _ -> Alcotest.fail "missing status or duplicate identities were collapsed");
       List.iter
         (fun limit ->
            T.require
              (Result.is_error (Database.get_task_statuses snapshot ~limit ~cursor:None))
              "invalid catalog limit accepted")
         [ 0; 201 ];
       let module J = Transit_core.Json in
       T.apply_test_transaction
         database
         ~cursor:2
         [ T.status_add
             (T.status_lookup (T.status_uuid 0))
             "block/title"
             (J.String "Renamed **status**")
         ; T.status_add
             (T.status_lookup (T.status_uuid 1))
             "logseq.property/deleted-at"
             (J.Int 5)
         ];
       let fresh = Database.current_snapshot database |> T.require_ok ~behavior in
       Fun.protect
         ~finally:(fun () -> Database.release_snapshot fresh)
         (fun () ->
            (match
               Database.get_task_status_definitions
                 fresh
                 [ T.status_uuid 0; T.status_uuid 1 ]
               |> T.require_ok ~behavior
             with
             | [ Some renamed; None ] ->
               T.require (renamed.title = "Renamed **status**") "rename lost identity"
             | _ -> Alcotest.fail "deleted status remains selectable");
            match Database.get_task_statuses fresh ~limit:2 ~cursor:first.next_cursor with
            | Error Stale_read_cursor -> ()
            | _ -> Alcotest.fail "catalog cursor crossed projections");
       match
         Database.get_task_status_definitions
           snapshot
           [ T.status_uuid 0; T.status_uuid 1 ]
         |> T.require_ok ~behavior
       with
       | [ Some a; Some b ] ->
         T.require (a.title = b.title) "pinned catalog snapshot changed"
       | _ -> Alcotest.fail "pinned status catalog lost deleted entity")
;;

let timeline_scopes_follow_property_class_identity database =
  let behavior = "timeline scopes follow property class identity" in
  let module J = Transit_core.Json in
  let snapshot () = Database.current_snapshot database |> T.require_ok ~behavior in
  let scope snapshot = Database.timeline_scope_version snapshot (Database.Page_roots T.page_uuid)
    |> T.require_ok ~behavior in
  let properties snapshot =
    match Database.get_outline_blocks snapshot [T.property_holder_uuid] |> T.require_ok ~behavior with
    | [Present_block {value;_}] -> value.block.properties
    | _ -> Alcotest.fail "property holder is missing" in
  let before = snapshot () in
  let old_scope = scope before in
  let old_properties = properties before in
  T.require (List.exists (fun (property : Graph.property_summary) -> property.ident = "test.property/default")
    old_properties) "fixture has no default property summary";
  T.apply_test_transaction database ~cursor:1
    [T.status_add (J.Keyword "logseq.class/Property") "db/ident" (J.Keyword "test.class/FormerProperty")];
  let after = snapshot () in
  Fun.protect ~finally:(fun () -> Database.release_snapshot before; Database.release_snapshot after)
    (fun () ->
      T.require (old_properties <> properties after) "property class change did not alter the block DTO";
      T.require (not (Database.equal_timeline_scope_version old_scope (scope after)))
        "property class change retained the old timeline scope version")
;;

let timeline_scopes_follow_local_payload_and_snapshot database =
  let behavior = "timeline scopes follow local payload and snapshots" in
  let before = Database.current_snapshot database |> T.require_ok ~behavior in
  let scope scope = Database.timeline_scope_version before scope |> T.require_ok ~behavior in
  let roots = scope (Database.Page_roots T.page_uuid) in
  let children = scope (Database.Parent_children T.page_uuid) in
  let unrelated = scope (Database.Parent_children T.missing_block_uuid) in
  let dates = scope Database.Journal_index in
  let expected = T.delete_precondition database ~block:T.authoritative_block_uuid ~behavior in
  ignore (T.commit_mutation database ~expected
    (Save_block { mutation_id = T.mutation_uuid 981; block = T.authoritative_block_uuid; title = "Scope changed" }) ~behavior);
  let after = Database.current_snapshot database |> T.require_ok ~behavior in
  let latest scope = Database.timeline_scope_version after scope |> T.require_ok ~behavior in
  T.require (not (Database.equal_timeline_scope_version roots (latest (Database.Page_roots T.page_uuid))))
    "root payload edit retained its old scope version";
  T.require (not (Database.equal_timeline_scope_version children (latest (Database.Parent_children T.page_uuid))))
    "child payload edit retained its old scope version";
  T.require (Database.equal_timeline_scope_version unrelated (latest (Database.Parent_children T.missing_block_uuid)))
    "unrelated empty parent scope was invalidated";
  T.require (Database.equal_timeline_scope_version dates (latest Database.Journal_index))
    "block payload edit invalidated an unchanged journal index";
  T.require (Database.equal_timeline_scope_version roots (scope (Database.Page_roots T.page_uuid)))
    "old snapshot scope version changed after commit";
  Database.release_snapshot before;
  Database.release_snapshot after
;;

let timeline_pages_continue_across_unrelated_scopes database =
  let behavior = "timeline scope-bound direct pagination" in
  let before = Database.current_snapshot database |> T.require_ok ~behavior in
  let first, next = Database.get_timeline_roots before ~page:T.page_uuid ~limit:1 ~after:None
    |> T.require_ok ~behavior in
  T.require (List.length first = 1) "timeline root first packet is missing";
  let revision = match Database.get_pages before [T.missing_page_uuid] |> T.require_ok ~behavior with
    | [Missing_page {revision;_}] -> revision | _ -> Alcotest.fail "journal fixture UUID exists" in
  let expected = Database.write_precondition ~blocks:[] ~pages:[T.missing_page_uuid,revision] ~scopes:[] |> T.require_ok ~behavior in
  ignore (T.commit_mutation database ~expected
    (T.create_journal_page ~ordinal:982 ()) ~behavior);
  let after = Database.current_snapshot database |> T.require_ok ~behavior in
  (match next with
   | None -> ()
   | Some position ->
     ignore (Database.get_timeline_roots after ~page:T.page_uuid ~limit:1 ~after:(Some position)
       |> T.require_ok ~behavior));
  let journals, _ = Database.get_timeline_journals after ~from_day:20260902 ~through_day:20260902 ~limit:1 ~after:None
    |> T.require_ok ~behavior in
  T.require (List.length journals = 1) "timeline journal packet omitted the created day";
  (match Database.get_timeline_roots after ~page:T.page_uuid ~limit:0 ~after:None with
   | Error (Invalid_read_request _) -> () | _ -> Alcotest.fail "timeline accepted a zero packet limit");
  Database.release_snapshot before;
  Database.release_snapshot after
;;

let timeline_remote_scopes_cover_metadata_moves_and_aba database =
  let behavior = "timeline authoritative metadata, moves and ABA" in
  let module J = Transit_core.Json in
  let id n = T.uuid (Printf.sprintf "76000000-0000-4000-8000-%012d" n) in
  let lookup n = T.status_lookup (id n) in
  let add n a v = T.status_add (lookup n) a v in
  let entity n = J.Int (30000+n) in
  let create n a v = T.status_add (entity n) a v in
  let page n day =
    [create n "block/uuid" (J.Uuid (Graph.Uuid.to_string (id n)));
     create n "block/title" (J.String (Printf.sprintf "Day %d" day));
     create n "block/name" (J.String (Printf.sprintf "day-%d" day));
     create n "block/journal-day" (J.Int day)] in
  let block n parent order =
    [create n "block/uuid" (J.Uuid (Graph.Uuid.to_string (id n)));
     create n "block/title" (J.String (Printf.sprintf "Block %d" n));
     create n "block/parent" (lookup parent);create n "block/page" (lookup 1);
     create n "block/order" (J.String order)] in
  let apply cursor operations = T.apply_test_transaction database ~cursor operations in
  let version scope =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot)
      (fun () -> Database.timeline_scope_version snapshot scope |> T.require_ok ~behavior) in
  let changed label old scope = T.require (not (Database.equal_timeline_scope_version old (version scope))) label in
  let unchanged label old scope = T.require (Database.equal_timeline_scope_version old (version scope)) label in
  apply 1 (page 1 20261101 @ page 2 20261102 @ block 3 1 "same" @ block 4 1 "same"
    @ block 5 3 "a" @ [add 3 "block/tags" (lookup 2)]);
  let roots_scope = Database.Page_roots (id 1) and child_scope = Database.Parent_children (id 3) in
  let roots = version roots_scope and dates = version Database.Journal_index in
  apply 2 [add 2 "block/title" (J.String "Renamed tag")];
  changed "tag title rename did not invalidate enriched root DTO" roots roots_scope;
  changed "journal title rename did not invalidate index metadata" dates Database.Journal_index;
  let roots = version roots_scope and child = version child_scope in
  apply 3 [add 5 "block/title" (J.String "Edited descendant")];
  unchanged "descendant content edit invalidated direct roots" roots roots_scope;
  changed "direct child content edit retained preview scope" child child_scope;
  let dates = version Database.Journal_index and roots = version roots_scope in
  apply 4 [add 1 "block/updated-at" (J.Int 999)];
  changed "journal updated-at retained index receipt" dates Database.Journal_index;
  unchanged "page timestamp changed unchanged root DTOs" roots roots_scope;
  let source = version child_scope and destination = version (Database.Parent_children (id 4)) in
  apply 5 [add 5 "block/parent" (lookup 4)];
  changed "move retained source preview scope" source child_scope;
  changed "move retained destination preview scope" destination (Database.Parent_children (id 4));
  let full = version (Database.Parent_children (id 4)) in
  apply 6 [J.Array [J.Keyword "db/retractEntity"; lookup 5]];
  let absent = version (Database.Parent_children (id 4)) in
  apply 7 (block 5 4 "a");
  changed "delete/recreate reused full collection version" full (Database.Parent_children (id 4));
  changed "recreate retained empty collection version" absent (Database.Parent_children (id 4));
  let recreated = version (Database.Parent_children (id 4)) in
  apply 8 (J.Array [J.Keyword "db/retractEntity"; lookup 5] :: block 5 4 "a");
  changed "atomic delete/recreate reused the old collection version" recreated (Database.Parent_children (id 4));
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  let first,next = Database.get_timeline_roots snapshot ~page:(id 1) ~limit:1 ~after:None |> T.require_ok ~behavior in
  let position = match next with Some next -> next | None -> Alcotest.fail "tied roots omitted continuation" in
  let second,last = Database.get_timeline_roots snapshot ~page:(id 1) ~limit:1 ~after:(Some position) |> T.require_ok ~behavior in
  T.require (List.length first=1 && List.length second=1 && Option.is_none last) "tied roots pagination lost a member";
  T.require (not (Graph.Uuid.equal (List.hd first).block.block.uuid (List.hd second).block.block.uuid)) "tied roots pagination duplicated a member";
  Database.release_snapshot snapshot;
  apply 9 [add 3 "block/title" (J.String "Changed root")];
  let latest = Database.current_snapshot database |> T.require_ok ~behavior in
  (match Database.get_timeline_roots latest ~page:(id 1) ~limit:1 ~after:(Some position) with
   | Error Stale_read_cursor -> () | _ -> Alcotest.fail "changed root scope accepted old ordinal");
  Database.release_snapshot latest;
  let preview = version (Database.Parent_children (id 4)) in
  let coverage = version Database.Journal_root_and_descendant_membership in
  apply 10 [add 5 "block/tags" (lookup 2)];
  changed "previously skipped child tag retained filter coverage" coverage Database.Journal_root_and_descendant_membership;
  apply 11 [add 1 "logseq.property/deleted-at" (J.Int 1234)];
  changed "ancestor recycling retained preview receipt" preview (Database.Parent_children (id 4))
;;

let timeline_root_order_across_snapshots database =
  let behavior = "wide timeline roots follow their snapshot after reorder" in
  let module J = Transit_core.Json in
  let page = T.status_lookup T.page_uuid in
  let root index =
    let add = T.status_add (J.Int (90000 + index)) in
    [ add "block/uuid" (J.Uuid (Graph.Uuid.to_string (T.status_uuid index)))
    ; add "block/title" (J.String "Journal entry")
    ; add "block/order" (J.String (Printf.sprintf "b%04d" index))
    ; add "block/parent" page
    ; add "block/page" page
    ]
  in
  T.apply_test_transaction database ~cursor:1 (List.concat (List.init 201 root));
  let with_snapshot f =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () -> f snapshot)
  in
  let read snapshot after =
    match Database.get_timeline_roots snapshot ~page:T.page_uuid ~limit:1 ~after
          |> T.require_ok ~behavior with
    | [item], Some cursor -> item.block.block.uuid, Some cursor
    | _ -> Alcotest.fail "expected a root and continuation"
  in
  with_snapshot (fun before ->
    let original, _ = read before None in
    let moved = T.status_uuid 200 in
    T.apply_test_transaction database ~cursor:2
      [T.status_add (T.status_lookup moved) "block/order" (J.String "a00000000")];
    with_snapshot (fun after ->
      let first, next = read after None in
      T.require (Graph.Uuid.equal first moved) "reordered root missing from first page";
      T.require (Graph.Uuid.equal (fst (read after next)) original) "lost previous first root";
      T.require (Graph.Uuid.equal (fst (read before None)) original) "reorder changed pinned first page"))
;;

let timeline_filter_depth database =
  let behavior = "filter roots through grandchildren" in
  let module J = Transit_core.Json in
  let id n = T.uuid (Printf.sprintf "76100000-0000-4000-8000-%012d" n) in
  let lookup n = T.status_lookup (id n) in
  let add = T.status_add in
  let create n fields =
    List.map (fun (key,value) -> add (J.Int (31000+n)) key value)
      (("block/uuid", J.Uuid (Graph.Uuid.to_string (id n))) :: fields) in
  let block n parent = create n
    ["block/title",J.String (string_of_int n); "block/parent",lookup parent;
     "block/page",lookup 1; "block/order",J.String (Printf.sprintf "%04d" n)] in
  let tag n = add (lookup n) "block/tags" (lookup 2) in
  let apply cursor operations = T.apply_test_transaction database ~cursor operations in
  apply 1 (create 1 ["block/title",J.String "Day";"block/name",J.String "day";
                      "block/journal-day",J.Int 20261101]
    @ create 2 ["block/title",J.String "Selected";"block/name",J.String "selected"]
    @ List.concat_map (fun n -> block n 1) [3;4;5;6]
    @ block 7 4 @ block 8 6 @ block 9 8 @ block 10 9
    @ List.concat (List.init 38 (fun index -> block (20+index) 5)) @ block 58 57
    @ [tag 3;add (lookup 7) "logseq.property/status" (J.Keyword "logseq.property/status.todo");tag 58;tag 10]);
  let with_snapshot use =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () -> use snapshot) in
  let read snapshot after = Database.get_timeline_roots_through_grandchildren snapshot
    ~page:(id 1) ~limit:2 ~tags:[id 2] ~statuses:[T.builtin_todo_uuid] ~after in
  let rec collect snapshot fuel after gathered =
    T.require (fuel > 0) "filtered scan did not terminate";
    let items,next = read snapshot after |> T.require_ok ~behavior in
    List.iter (fun (item : Types.tree_member) ->
      T.require (item.depth = 0 && Graph.Uuid.equal item.parent (id 1)) "matched descendant was promoted") items;
    let gathered = gathered @ List.map (fun (item : Types.tree_member) -> item.block.block.uuid) items in
    match next with None -> gathered | Some _ -> collect snapshot (fuel-1) next gathered in
  with_snapshot (fun snapshot ->
    let first, next = read snapshot None |> T.require_ok ~behavior in
    T.require (List.length first = 2 && Option.is_some next) "expected first two root hits";
    let sparse, continuation = read snapshot next |> T.require_ok ~behavior in
    T.require (sparse = [] && Option.is_some continuation) "late grandchild did not require continuation";
    T.require (collect snapshot 20 None [] = List.map id [3;4;5]) "wrong root membership by depth";
    let previews,_ = Database.get_timeline_children snapshot ~parent:(id 5) ~limit:3 ~after:None
      |> T.require_ok ~behavior in
    T.require (List.map (fun (item : Types.child_member) -> item.block.block.uuid) previews = List.map id [20;21;22])
      "ordinary preview lost nonmatching siblings";
    apply 2 [add (lookup 58) "block/parent" (lookup 10); add (lookup 10) "block/parent" (lookup 8)];
    T.require (collect snapshot 20 None [] = List.map id [3;4;5]) "old snapshot observed a move";
    with_snapshot (fun latest ->
      (match read latest continuation with
       | Error Stale_read_cursor -> () | _ -> Alcotest.fail "cross-depth move accepted a stale scan");
      T.require (collect latest 20 None [] = List.map id [3;4;6]) "cross-depth move did not change matching roots"))
;;

let timeline_filter_parent_cap database =
  let behavior = "Timeline filter truncates each parent independently" in
  let module J = Transit_core.Json in
  let id = T.mutation_uuid in
  let lookup n = T.status_lookup (id n) in
  let create n fields =
    List.map (fun (key, value) -> T.status_add (J.Int (31000 + n)) key value)
      (("block/uuid", J.Uuid (Graph.Uuid.to_string (id n))) :: fields) in
  let page n = create n ["block/title", J.String (string_of_int n);
                        "block/name", J.String (string_of_int n)] in
  let block n parent = create n
    ["block/title", J.String (string_of_int n); "block/parent", lookup parent;
     "block/page", lookup 1; "block/order", J.String (Printf.sprintf "%06d" n)] in
  let tag n selected = T.status_add (lookup n) "block/tags" (lookup selected) in
  let cursor = ref 0 in
  let apply operations =
    incr cursor;
    T.apply_test_transaction database ~cursor:!cursor operations in
  apply (page 1 @ page 2 @ page 3 @ page 4 @ page 5
         @ [T.status_add (lookup 1) "block/journal-day" (J.Int 20261101)]
         @ block 6 1 @ block 7 1 @ block 8 1 @ block 9 7 @ block 10 8);
  let wide start parent =
    for batch = 0 to 20 do
      let offset = batch * 500 in
      apply (List.concat_map (fun i -> block (start + offset + i) parent)
               (List.init (min 500 (10_001 - offset)) Fun.id))
    done in
  wide 100 6;
  wide 20_100 9;
  apply (block 40_100 10_100
         @ [tag 101 2; tag 10_099 3; tag 30_099 3;
            tag 10_100 4; tag 30_100 4; tag 40_100 5; tag 10 4]);
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  let preview_position = Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () ->
    let read selected after = Database.get_timeline_roots_through_grandchildren snapshot
      ~page:(id 1) ~tags:(List.map id selected) ~statuses:[] ~limit:3 ~after
      |> T.require_ok ~behavior in
    let uuids = List.map (fun (item : Types.tree_member) -> item.block.block.uuid) in
    let first, _ = read [2] None in
    T.require (uuids first = [id 6]) "early hit did not return the ordinary root";
    let preview, next = Database.get_timeline_filtered_preview_children snapshot
      ~parent:(id 6) ~limit:3 ~after:None |> T.require_ok ~behavior in
    T.require (List.map (fun (item : Types.child_member) -> item.block.block.uuid) preview
               = List.map id [100; 101; 102] && Option.is_some next)
      "matched wide root lost its ordinary ordered preview, including nonmatches";
    T.require (Database.get_timeline_children snapshot ~parent:(id 6) ~limit:3 ~after:None
               = Error Types.Read_limit_exceeded) "ordinary preview overflow policy changed";
    let rec collect selected fuel after roots =
      T.require (fuel > 0) "bounded scan did not terminate";
      let items, next = read selected after in
      let roots = List.rev_append (uuids items) roots in
      match next with None -> List.rev roots | Some _ -> collect selected (fuel - 1) next roots in
    T.require (collect [3] 2000 None [] = [id 6; id 7])
      "raw source entry 10,000 was excluded at child or grandchild depth";
    T.require (collect [4; 5] 2000 None [] = [id 8])
      "raw source entry 10,001 or its descendants matched, or a sibling branch was lost";
    let roots, _ = Database.get_timeline_roots snapshot ~page:(id 1) ~limit:3 ~after:None
      |> T.require_ok ~behavior in
    T.require (uuids roots = List.map id [6; 7; 8]) "unfiltered roots changed";
    let dates, _ = Database.get_timeline_journals snapshot ~from_day:20261101 ~through_day:20261101
      ~limit:1 ~after:None |> T.require_ok ~behavior in
    T.require (List.length dates = 1) "date selection changed";
    let resumed, _ = Database.get_timeline_filtered_preview_children snapshot
      ~parent:(id 6) ~limit:3 ~after:next |> T.require_ok ~behavior in
    T.require (List.map (fun (item : Types.child_member) -> item.block.block.uuid) resumed
               = List.map id [103; 104; 105]) "wide preview did not resume in order";
    next) in
  apply [tag 40_100 2];
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () ->
    T.require (Database.get_timeline_filtered_preview_children snapshot
      ~parent:(id 6) ~limit:3 ~after:preview_position = Error Types.Stale_read_cursor)
      "wide preview position survived a change to the depth witness")
;;

let timeline_filter_wide_continuations database =
  let behavior = "wide root and child scans make bounded packet progress" in
  let module J = Transit_core.Json in
  let id = T.mutation_uuid in
  let lookup n = T.status_lookup (id n) in
  let create n fields =
    List.map (fun (key, value) -> T.status_add (J.Int (31000 + n)) key value)
      (("block/uuid", J.Uuid (Graph.Uuid.to_string (id n))) :: fields) in
  let page n = create n ["block/title", J.String (string_of_int n);
                         "block/name", J.String (string_of_int n)] in
  let block n parent = create n
    ["block/title", J.String (string_of_int n); "block/parent", lookup parent;
     "block/page", lookup 1; "block/order", J.String (Printf.sprintf "%06d" n)] in
  let tag n selected = T.status_add (lookup n) "block/tags" (lookup selected) in
  let cursor = ref 0 in
  let apply operations =
    incr cursor;
    T.apply_test_transaction database ~cursor:!cursor operations in
  apply (page 1 @ page 2 @ page 3 @ page 4
         @ [T.status_add (lookup 1) "block/journal-day" (J.Int 20261101)]);
  let wide start parent =
    for batch = 0 to 20 do
      let offset = batch * 500 in
      apply (List.concat_map (fun i -> block (start + offset + i) parent)
               (List.init (min 500 (10_001 - offset)) Fun.id))
    done in
  wide 100 1;
  wide 20_100 100;
  apply [tag 30_099 2; tag 101 2; tag 101 3; tag 30_100 4; tag 10_100 4];
  let with_snapshot f =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () -> f snapshot) in
  let read snapshot selected after = Database.get_timeline_roots_through_grandchildren snapshot
    ~page:(id 1) ~tags:(List.map id selected) ~statuses:[] ~limit:1 ~after in
  let ids = List.map (fun (item : Types.tree_member) ->
    T.require (item.depth = 0 && item.parent = id 1) "descendant was promoted";
    item.block.block.uuid) in
  let through_another_root snapshot selected expected =
    let rec collect packets after hits =
      T.require (packets < 48) "did not reach second root in the first %d packets" packets;
      let items, next = read snapshot selected after |> T.require_ok ~behavior in
      let hits = hits @ ids items in
      if List.mem (id 101) hits then (
        Printf.printf "second root, tag %d: %d packets\n%!" (List.hd selected) (packets + 1);
        T.require (hits = expected) "wrong ordered roots before second root")
      else (
        T.require (Option.is_some next && next <> after) "continuation ended or stalled";
        collect (packets + 1) next hits) in
    collect 0 None [] in
  with_snapshot (fun pinned ->
    let first, position = read pinned [2] None |> T.require_ok ~behavior in
    T.require (first = [] && Option.is_some position) "expected sparse first packet";
    through_another_root pinned [2] [id 100; id 101];
    through_another_root pinned [3] [id 101];
    let rec collect_cap packets after =
      T.require (packets < 90) "cap scan did not terminate";
      let items, next = read pinned [4] after |> T.require_ok ~behavior in
      T.require (items = []) "a raw candidate past the parent cap matched";
      match next with None -> () | Some _ -> collect_cap (packets + 1) next in
    collect_cap 0 None;
    apply [tag 20_100 2];
    with_snapshot (fun latest ->
      T.require (read latest [2] position = Error Types.Stale_read_cursor) "old continuation stayed valid";
      let items, _ = read latest [2] None |> T.require_ok ~behavior in
      T.require (ids items = [id 100]) "fresh snapshot missed new early match");
    let items, _ = read pinned [2] None |> T.require_ok ~behavior in
    T.require (items = []) "pinned snapshot observed later write")
;;

let timeline_overlay_roots_follow_remote_page_metadata database =
  let behavior = "timeline overlay roots follow remote page metadata" in
  let module J = Transit_core.Json in
  let page = T.mutation_uuid 983 in
  T.apply_test_transaction database ~cursor:1
    [T.status_add (J.String "empty-timeline-page") "block/uuid" (J.Uuid (Graph.Uuid.to_string page));
     T.status_add (J.String "empty-timeline-page") "block/title" (J.String "Empty page");
     T.status_add (J.String "empty-timeline-page") "block/name" (J.String "empty-timeline-page")];
  let expected = T.insert_precondition database ~parent:page ~behavior in
  let mutation = Insert_blocks {mutation_id=T.mutation_uuid 982;parent=page;initial_task_status = None ; asset=None;
    tree={uuid=T.block_uuid;title="Local-only root";children=[]}} in
  ignore (T.commit_mutation database ~expected mutation ~behavior);
  let sync = Database.inspect_sync database |> T.require_ok ~behavior in
  let prepared, request = Database.begin_outbox_transition database
    ~expected:(sync_view_token sync) (Submit_group [T.mutation_uuid 982])
    |> T.require_ok ~behavior in
  let request = Option.get request in
  let envelope = Transit_native.Transit.Json.to_string
    (J.Array [J.Binary "iv";J.Binary "ciphertext"]) in
  let encrypted = Database.protection_plaintexts request
    |> List.map (fun (item, _) -> item, envelope) in
  ignore (Database.apply_outbox_transition database prepared ~encrypted:(Some (request, encrypted))
    |> T.require_ok ~behavior);
  let before = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect ~finally:(fun () -> Database.release_snapshot before) (fun () ->
    let scope = Database.Page_roots page in
    let version = Database.timeline_scope_version before scope |> T.require_ok ~behavior in
    let read snapshot =
      Database.get_outline_blocks snapshot [T.block_uuid] |> T.require_ok ~behavior
      |> function
      | [Present_block {value;_}] -> value.rendered_page_title
      | _ -> Alcotest.fail "local-only root is missing" in
    let old_title = read before in
    T.apply_test_transaction database ~cursor:2
      [T.status_add (T.status_lookup page) "block/title" (J.String "Remote page title")];
    let after = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot after) (fun () ->
      T.require (old_title <> read after) "remote page rename did not reach local-only root DTO";
      let latest = Database.timeline_scope_version after scope |> T.require_ok ~behavior in
      T.require (not (Database.equal_timeline_scope_version version latest))
        "local-only root metadata changed without invalidating its receipt"))
;;

let timeline_large_dependency_fanout_keeps_authority database =
  let behavior = "timeline large dependency fanout keeps authority" in
  let module J = Transit_core.Json in
  let id ordinal = T.uuid (Printf.sprintf "77000000-0000-4000-8000-%012d" ordinal) in
  for batch = 0 to 40 do
    let operations = List.init 256 (fun index ->
      let ordinal = batch * 256 + index in
      let entity = J.Int (100000 + ordinal) in
      [T.status_add entity "block/uuid" (J.Uuid (Graph.Uuid.to_string (id ordinal)));
       T.status_add entity "block/title" (J.String "Fanout member");
       T.status_add entity "block/parent" (T.status_lookup T.authoritative_block_uuid);
       T.status_add entity "block/page" (T.status_lookup T.page_uuid);
       T.status_add entity "block/order" (J.String (string_of_int ordinal));
       T.status_add entity "block/tags" (T.status_lookup T.page_uuid)])
      |> List.concat in
    T.apply_test_transaction database ~cursor:(batch + 1) operations
  done;
  let before = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect ~finally:(fun () -> Database.release_snapshot before) (fun () ->
    let affected = Database.Parent_children T.authoritative_block_uuid in
    let unrelated = Database.Parent_children T.missing_block_uuid in
    let version snapshot scope = Database.timeline_scope_version snapshot scope |> T.require_ok ~behavior in
    let old_version = version before affected in
    let old_unrelated = version before unrelated in
    let old_journals = version before Database.Journal_index in
    let payload snapshot = Database.get_outline_blocks snapshot [id 0] |> T.require_ok ~behavior in
    let old_payload = payload before in
    let old_page_title = Database.get_pages before [T.page_uuid] |> T.require_ok ~behavior
      |> function
      | [Present_page {value;_}] -> value.page.title
      | _ -> Alcotest.fail "fanout fixture page is missing" in
    T.apply_test_transaction database ~cursor:42
      [T.status_add (T.status_lookup T.page_uuid) "block/title" (J.String "Large fanout rename")];
    let after = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot after) (fun () ->
      let new_version = version after affected in
      T.require (old_payload <> payload after) "large fanout did not change its public DTO";
      T.require (not (Database.equal_timeline_scope_version old_version new_version))
        "large fanout retained the affected collection version";
      T.require (Database.equal_timeline_scope_version old_unrelated (version after unrelated))
        "large fanout invalidated an unrelated missing scope";
      T.require (Database.equal_timeline_scope_version old_journals (version after Database.Journal_index))
        "large fanout invalidated an unrelated journal index";
      T.require (Database.equal_timeline_scope_version old_version (version before affected)
                 && old_payload = payload before)
        "large fanout mutated a pinned snapshot";
      T.apply_test_transaction database ~cursor:43
        [T.status_add (T.status_lookup T.page_uuid) "block/title" (J.String old_page_title)];
      let latest = Database.current_snapshot database |> T.require_ok ~behavior in
      Fun.protect ~finally:(fun () -> Database.release_snapshot latest) (fun () ->
        let latest_version = version latest affected in
        T.require (payload latest = old_payload) "fanout ABA did not restore the original public DTO";
        T.require (not (Database.equal_timeline_scope_version new_version latest_version)
                   && not (Database.equal_timeline_scope_version old_version latest_version))
          "a second large fanout reused a previous collection version";
        T.require (Database.equal_timeline_scope_version old_unrelated (version latest unrelated))
          "a second large fanout invalidated an unrelated missing scope")))
;;

let timeline_history_retirement_recovers database =
  let behavior = "timeline history retirement recovers" in
  let module J = Transit_core.Json in
  let id ordinal = T.uuid (Printf.sprintf "78000000-0000-4000-8000-%012d" ordinal) in
  let version snapshot ordinal =
    Database.timeline_scope_version snapshot (Database.Parent_children (id ordinal))
    |> T.require_ok ~behavior in
  let parent = id 900000 in
  let seed ordinal parent order =
    let entity = J.Int (1900000 + ordinal) in
    [ T.status_add entity "block/uuid" (J.Uuid (Graph.Uuid.to_string (id ordinal)));
      T.status_add entity "block/title" (J.String "Pinned history member");
      T.status_add entity "block/order" (J.String order);
      T.status_add entity "block/parent" (T.status_lookup parent);
      T.status_add entity "block/page" (T.status_lookup T.page_uuid) ] in
  T.apply_test_transaction database ~cursor:1
    (seed 900000 T.page_uuid "a1" @ seed 900001 parent "a1" @ seed 900002 parent "a2");
  let read snapshot after =
    Database.get_timeline_children snapshot ~parent ~limit:1 ~after |> T.require_ok ~behavior in
  let pinned = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect ~finally:(fun () -> Database.release_snapshot pinned) (fun () ->
    let first, continuation = read pinned None in
    let continuation = match continuation with Some value -> value
      | None -> Alcotest.fail "history fixture did not produce a continuation" in
    let second, _ = read pinned (Some continuation) in
    let written = version pinned 900000 in
    let written_retired = ref false in
    let original = Array.init 512 (fun ordinal -> version pinned ordinal) in
    let previous = ref original in
    for round = 0 to 2 do
      for batch = 0 to 35 do
        let operations = List.init 64 (fun index ->
          let ordinal = 10000 + round * 5000 + batch * 64 + index in
          let parent = J.Int (100000 + ordinal * 2) in
          let child = J.Int (100001 + ordinal * 2) in
          [ T.status_add parent "block/uuid" (J.Uuid (Graph.Uuid.to_string (id ordinal)));
            T.status_add parent "block/title" (J.String "History parent");
            T.status_add parent "block/order" (J.String (string_of_int ordinal));
            T.status_add parent "block/parent" (T.status_lookup T.page_uuid);
            T.status_add parent "block/page" (T.status_lookup T.page_uuid);
            T.status_add child "block/uuid" (J.Uuid (Graph.Uuid.to_string (id (ordinal + 100000))));
            T.status_add child "block/title" (J.String "History child");
            T.status_add child "block/order" (J.String "a1");
            T.status_add child "block/parent" (T.status_lookup (id ordinal));
            T.status_add child "block/page" (T.status_lookup T.page_uuid) ]) |> List.concat in
        T.apply_test_transaction database ~cursor:(2 + round * 36 + batch) operations
      done;
      let current = Database.current_snapshot database |> T.require_ok ~behavior in
      Fun.protect ~finally:(fun () -> Database.release_snapshot current) (fun () ->
        if not (Database.equal_timeline_scope_version written (version current 900000)) then (
          written_retired := true;
          (match Database.get_timeline_children current ~parent ~limit:1 ~after:(Some continuation) with
           | Error Stale_read_cursor -> ()
           | _ -> Alcotest.fail "an evicted written scope accepted its old continuation");
          let recovered, next = read current None in
          T.require (recovered = first) "history retirement changed recovered payload";
          let recovered_second, _ = read current next in
          T.require (recovered_second = second) "fresh pagination did not recover after retirement");
        T.require (fst (read pinned (Some continuation)) = second)
          "history retirement broke a pinned continuation";
        let fresh = Array.init 512 (fun ordinal -> version current ordinal) in
        T.require (Array.exists Fun.id (Array.mapi (fun ordinal value ->
          not (Database.equal_timeline_scope_version value (!previous).(ordinal))) fresh))
          "historical scope capacity did not retire any old missing-scope proof";
        Array.iteri (fun ordinal value ->
          T.require (Database.equal_timeline_scope_version value (version current ordinal))
            "a recovered read did not retain a stable proof";
          T.require (Database.equal_timeline_scope_version original.(ordinal) (version pinned ordinal))
            "history retirement changed a pinned snapshot";
          if not (Database.equal_timeline_scope_version (!previous).(ordinal) original.(ordinal)) then
            T.require (not (Database.equal_timeline_scope_version value original.(ordinal)))
              "a retired proof reused its original identity") fresh;
        previous := fresh)
    done;
    T.require !written_retired "history pressure did not evict the written scope")
;;

let cases =
  [ T.database_case "timeline property class identity invalidates scopes" timeline_scopes_follow_property_class_identity
  ; T.database_case "timeline history retirement recovers" timeline_history_retirement_recovers
  ; T.database_case "wide timeline first page after reorder" timeline_root_order_across_snapshots
  ; T.database_case "timeline large dependency fanout keeps authority" timeline_large_dependency_fanout_keeps_authority
  ; T.database_case "timeline overlay roots follow remote page metadata" timeline_overlay_roots_follow_remote_page_metadata
  ; T.database_case "timeline filter depth and moves" timeline_filter_depth
  ; T.database_case "timeline filter per-parent cap" timeline_filter_parent_cap
  ; T.database_case "timeline wide continuation progress" timeline_filter_wide_continuations
  ; T.database_case "timeline remote scopes cover metadata moves and ABA" timeline_remote_scopes_cover_metadata_moves_and_aba
  ; T.database_case "timeline local scope versions bind payload and snapshots" timeline_scopes_follow_local_payload_and_snapshot
  ; T.database_case "timeline direct paging survives unrelated scopes" timeline_pages_continue_across_unrelated_scopes
  ; T.database_case
      "task catalog reads N identities and lifecycle"
      task_catalog_uses_database_identity
  ; T.database_case
      "favorites resolve order, filtering, and snapshot consistency"
      favorites_resolve_order_filter_and_snapshot
  ; T.database_case
      "page-tree preserves valid windows and snapshots"
      page_tree_preserves_valid_windows_and_snapshots
  ; T.snapshot_case "journal offsets are obsolete" journals_reject_legacy_offsets
  ; T.database_case
      "indexed journals preserve selection and exact hydration"
      indexed_journals_preserve_selection
  ; T.snapshot_case
      "one lease pins one authoritative/outbox/version tuple"
      snapshot_is_coherent
  ; T.snapshot_case
      "UUID page lookups preserve order and typed missing values"
      explicit_pages_preserve_order
  ; T.snapshot_case
      "authoritative block projects through UUID and structure reads"
      authoritative_block_is_projected_by_uuid_and_structure
  ; T.snapshot_case
      "page lookup preserves kind, tags, and recycle metadata"
      page_lookup_preserves_kind_tags_and_recycle_metadata
  ; T.database_case
      "point reads preserve property summaries"
      point_reads_preserve_property_summaries
  ; T.snapshot_case
      "empty parent retains discoverable children scope"
      empty_children_retain_scope
  ; T.snapshot_case
      "page-tree result includes maximum depth"
      page_tree_result_includes_depth
  ; T.database_case
      "reads started after release fail with Snapshot_released"
      released_snapshot_rejects_new_reads
  ; T.snapshot_case
      "fixed-snapshot cursor is deterministic and projection-bound"
      fixed_snapshot_cursor_is_projection_bound
  ; T.database_case
      "journal cursor paginates and is snapshot-bound"
      journal_cursor_is_snapshot_bound_and_paginates
  ; T.database_case
      "structure cursors reuse offsets across request shapes and reject projections"
      structure_cursors_accept_request_shape_reuse_and_reject_projection
  ; T.snapshot_case
      "malformed and out-of-range cursors fail closed"
      malformed_and_out_of_range_cursors_are_rejected
  ; T.snapshot_case
      "page limits are enforced before pagination"
      page_limits_are_enforced_before_pagination
  ; Alcotest.test_case
      "continuation beyond 10,000 fails the whole page"
      `Quick
      continuation_above_maximum_offset_fails_the_page
  ; T.database_case
      "pinned snapshot retains an immutable optimistic outbox root"
      pinned_snapshot_keeps_optimistic_outbox_root
  ; T.snapshot_case
      "graph info exposes UUID logical version and no basis"
      graph_info_uses_uuid_and_no_basis
  ; T.snapshot_case
      "admission inspection is administrative"
      admission_is_not_snapshot_versioned
  ]
;;

module Tag_catalog = Logseq_db_types.Tag_catalog

let tag_catalog_paging () =
  let tag uuid title : Graph.tag_summary = { uuid; title; ident = None } in
  let first = tag T.page_uuid " Alpha" in
  let second = tag T.missing_page_uuid "alpha" in
  let other = tag T.block_uuid "Zulu" in
  let build () =
    Tag_catalog.create ~maximum_candidates:3 (List.to_seq [ other; second; first ])
    |> T.require_ok ~behavior:"build bounded tag catalogue"
  in
  let catalog = build () in
  let page catalog prefix after = Tag_catalog.search catalog ~prefix ~limit:1 ~after in
  let ordered = List.sort (fun (a : Graph.tag_summary) (b : Graph.tag_summary) ->
    Graph.Uuid.compare a.uuid b.uuid) [ first; second ] in
  let rows, after = page catalog " AL " None |> T.require_ok ~behavior:"first prefix page" in
  T.require (rows = [ List.hd ordered ]) "equal normalized labels were not UUID ordered";
  T.require (Option.is_some after) "first page lost its continuation";
  T.require
    (page catalog "al" after = Ok ([ List.nth ordered 1 ], None))
    "normalized prefix did not resume to the final match";
  T.require (page catalog "z" after = Error Tag_catalog.Invalid_cursor) "different prefix reused cursor";
  T.require (page (build ()) "al" after = Error Tag_catalog.Invalid_cursor) "different index reused cursor";
  T.require (page catalog "zz" None = Ok ([], None)) "nonmatching prefix returned a row";
  T.require
    (Tag_catalog.search catalog ~prefix:"" ~limit:201 ~after:None = Error Tag_catalog.Invalid_limit)
    "oversized page was accepted"
;;

let tag_catalog_candidate_budget () =
  let tag : Graph.tag_summary = { uuid = T.page_uuid; title = "Alpha"; ident = None } in
  let rec candidates count () =
    if count > 3 then Alcotest.fail "catalogue read beyond its overflow sentinel";
    Seq.Cons (tag, candidates (count + 1))
  in
  T.require
    (Tag_catalog.create ~maximum_candidates:2 (candidates 1) = Error Tag_catalog.Candidate_limit_exceeded)
    "catalogue silently truncated overflowing candidates"
;;

let graph_tag_search database =
  let module J = Transit_core.Json in
  let behavior = "graph-wide tag search" in
  let id n = T.uuid (Printf.sprintf "77000000-0000-4000-8000-%012d" n) in
  let add n = T.status_add (J.Int (31000 + n)) in
  let page n title =
    [ add n "block/uuid" (J.Uuid (Graph.Uuid.to_string (id n)))
    ; add n "block/name" (J.String (Printf.sprintf "fixture-%d" n))
    ; add n "block/title" (J.String title) ] in
  let class_tag n = add n "block/tags" (J.Array [J.Keyword "db/ident"; J.Keyword "logseq.class/Tag"]) in
  T.apply_test_transaction database ~cursor:1
    (page 1 "Alpha" @ page 2 "alpha" @ page 3 "Alphabet ordinary page"
     @ [class_tag 1; class_tag 2]);
  let with_snapshot f =
    let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
    Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () -> f snapshot) in
  let read snapshot prefix cursor = Database.get_timeline_filter_tags snapshot ~prefix ~limit:1 ~cursor in
  let next = with_snapshot (fun snapshot ->
    let first, next = read snapshot " AL " None |> T.require_ok ~behavior in
    let second, done_ = read snapshot "al" next |> T.require_ok ~behavior in
    let ids rows = List.map (fun (row : Graph.tag_summary) -> row.uuid) rows in
    T.require (ids first = [id 1] && ids second = [id 2] && done_ = None)
      "unused classes should page in UUID order and exclude ordinary pages";
    T.require (Option.is_some next && Result.is_error (read snapshot "other" next))
      "tag cursor escaped its prefix";
    next) in
  T.apply_test_transaction database ~cursor:2
    [T.status_add (T.status_lookup (id 2)) "block/title" (J.String "Zulu")];
  with_snapshot (fun snapshot ->
    match read snapshot "al" next with
    | Error Stale_read_cursor -> ()
    | _ -> Alcotest.fail "a renamed tag did not invalidate continuation")
;;

let bot_page_search database =
  let module J = Transit_core.Json in
  let behavior = "Bot page picker search" in
  let uuid n = T.uuid (Printf.sprintf "77000000-0000-4000-8000-%012d" n) in
  let add n = T.status_add (J.Int (31000 + n)) in
  let page n title class_ident =
    [ add n "block/uuid" (J.Uuid (Graph.Uuid.to_string (uuid n)))
    ; add n "block/name" (J.String (String.lowercase_ascii title))
    ; add n "block/title" (J.String title)
    ; add n "block/tags" (J.Keyword class_ident)
    ]
  in
  let tag n title = page n title "logseq.class/Tag" in
  let ordinary n title = page n title "logseq.class/Page" in
  let tagged_bot n = add n "block/tags" (T.status_lookup (uuid 1)) in
  T.apply_test_transaction database ~cursor:1
    (tag 1 "Bot" @ ordinary 2 "Review" @ ordinary 3 "Writer" @ tag 4 "#Bot/Literal"
     @ ordinary 5 "Untagged" @ ordinary 6 "Recycled"
     @ [ tagged_bot 2; tagged_bot 3; tagged_bot 6
       ; add 6 "logseq.property/deleted-at" (J.Int 1) ]);
  let snapshot = Database.current_snapshot database |> T.require_ok ~behavior in
  Fun.protect ~finally:(fun () -> Database.release_snapshot snapshot) (fun () ->
    let read_bots cursor =
      Database.get_bot_pages snapshot ~limit:1 ~cursor |> T.require_ok ~behavior
    in
    let first, next = read_bots None in
    let second, finished = read_bots next in
    let literal, _ =
      Database.get_timeline_filter_tags snapshot ~prefix:"#bot/" ~limit:1 ~cursor:None
      |> T.require_ok ~behavior
    in
    let ids = List.map (fun (page : Graph.bot_page) -> page.uuid) in
    T.require (ids first = [uuid 2] && ids second = [uuid 3] && finished = None)
      "The picker should page through active pages tagged with Bot";
    T.require (List.map (fun (tag : Graph.tag_summary) -> tag.uuid) literal = [uuid 4])
      "Timeline search should match the literal hashtag prefix")
;;

let () =
  Alcotest.run "logseq_overlay_db reads"
    [ "public reads", cases
    ; "graph tag search",
      [ Alcotest.test_case "graph-wide stable paging" `Quick
          (fun () -> T.with_database ~behavior:"graph-wide tag search" graph_tag_search)
      ; Alcotest.test_case "Bot pages and literal tag search" `Quick
          (fun () -> T.with_database ~behavior:"Bot page picker search" bot_page_search)
      ]
    ; "tag catalogue",
      [ Alcotest.test_case "prefix paging and cursor isolation" `Quick tag_catalog_paging
      ; Alcotest.test_case "bounded catalogue construction" `Quick tag_catalog_candidate_budget
      ]
    ]
;;
