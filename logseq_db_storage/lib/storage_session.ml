type error =
  | Closed
  | Fatal of string
  | Stage_failed of string
  | Persistence_failed of string
  | Already_consumed

module Machine_core = struct
  type t =
    | Open
    | Fatal_state of string
    | Closed_state

  type request =
    | Stage
    | Write
    | Read
    | Close

  type staging_failure =
    | Begin_rejected of string
    | Finish_rejected of string
    | Raised_during_stage of string

  type storage_result = (unit, string) result

  type input_event =
    | Requested of request
    | Staging_failed of staging_failure
    | Write_completed of storage_result
    | Close_completed of { checkpoint : storage_result; release : storage_result }

  type output_instruction =
    | Stage_transaction
    | Write_durably
    | Read_session
    | Checkpoint_and_close
    | Abort_staging
    | Return of (unit, error) result

  type transition =
    { next : t
    ; effects : output_instruction list
    }

  type config = unit
  type init_error = |

  let initial () : (t, init_error) result = Ok Open

  let admission_error state request =
    match state with
    | Closed_state -> Some Closed
    | Fatal_state message when request <> Close -> Some (Fatal message)
    | Open | Fatal_state _ -> None
  ;;

  let close_result checkpoint release =
    match checkpoint, release with
    | Ok (), Ok () -> Ok ()
    | Error message, Ok () | Ok (), Error message -> Error (Persistence_failed message)
    | Error checkpoint, Error release ->
      let module D = Logseq_db_types.Failure_diagnostic in
      let diagnostic =
        D.of_source ~operation:"closeDatabase" ~reason:"closeFailed"
      in
      Error
        (Persistence_failed
           (D.with_related (diagnostic checkpoint) (diagnostic release) |> D.encode))
  ;;

  let step state event =
    let respond ?(next = state) result = { next; effects = [ Return result ] } in
    let perform instruction = { next = state; effects = [ instruction ] } in
    match event with
    | Requested request ->
      (match admission_error state request with
       | Some error -> respond (Error error)
       | None ->
         perform
           (match request with
            | Stage -> Stage_transaction
            | Write -> Write_durably
            | Read -> Read_session
            | Close -> Checkpoint_and_close))
    | Staging_failed (Begin_rejected message) -> respond (Error (Stage_failed message))
    | Staging_failed (Finish_rejected message | Raised_during_stage message) ->
      { next = state; effects = [ Abort_staging; Return (Error (Stage_failed message)) ] }
    | Write_completed (Ok ()) -> respond (Ok ())
    | Write_completed (Error message) ->
      respond ~next:(Fatal_state message) (Error (Persistence_failed message))
    | Close_completed { checkpoint; release } ->
      respond ~next:Closed_state (close_result checkpoint release)
  ;;

  let show = function
    | Open -> "open"
    | Fatal_state _ -> "fatal"
    | Closed_state -> "closed"
  ;;

  let show_input_event = function
    | Requested Stage -> "request staging"
    | Requested Write -> "request durable write"
    | Requested Read -> "request read"
    | Requested Close -> "request close"
    | Staging_failed (Begin_rejected _) -> "begin staging rejected"
    | Staging_failed (Finish_rejected _) -> "finish staging rejected"
    | Staging_failed (Raised_during_stage _) -> "exception during staging"
    | Write_completed (Ok ()) -> "durable write succeeded"
    | Write_completed (Error _) -> "durable write failed"
    | Close_completed { checkpoint = Ok (); release = Ok () } -> "close succeeded"
    | Close_completed { checkpoint = Error _; release = Ok () } -> "checkpoint failed"
    | Close_completed { checkpoint = Ok (); release = Error _ } -> "release failed"
    | Close_completed { checkpoint = Error _; release = Error _ } ->
      "checkpoint and release failed"
  ;;
end

module Machine = struct
  include Machine_core

  module Preparation = struct
    module Reducer = struct
      type session = Machine_core.t
      type t = Prepared | Consumed
      type input_event = Commit_requested of session
      type output_instruction = Write_staged | Reject of error

      type transition =
        { next : t
        ; effects : output_instruction list
        }

      type config = unit
      type init_error = |

      let initial () : (t, init_error) result = Ok Prepared

      let step state (Commit_requested session) =
        let reject error = { next = state; effects = [ Reject error ] } in
        match Machine_core.admission_error session Write with
        | Some error -> reject error
        | None ->
          (match state with
           | Prepared -> { next = Consumed; effects = [ Write_staged ] }
           | Consumed -> reject Already_consumed)
      ;;

      let show = function
        | Prepared -> "prepared"
        | Consumed -> "consumed"
      ;;

      let show_input_event (Commit_requested session) =
        "request staged commit while " ^ Machine_core.show session
      ;;
    end

    include Reducer

    module Test = struct
      include Reducer

      let precond _ _ = true

      let postcond state (Commit_requested session) { next; effects } =
        let rejects error = next = state && effects = [ Reject error ] in
        match session with
        | Closed_state -> rejects Closed
        | Fatal_state message -> rejects (Fatal message)
        | Open ->
          (match state with
           | Prepared -> next = Consumed && effects = [ Write_staged ]
           | Consumed -> rejects Already_consumed)
      ;;

      let arb_input_event state =
        let open QCheck.Gen in
        let open_weight = match state with Prepared -> 1 | Consumed -> 3 in
        QCheck.make
          ~print:show_input_event
          (oneof_weighted
             [ open_weight, return (Commit_requested Open)
             ; 1, return (Commit_requested (Fatal_state "durable write failed"))
             ; 1, return (Commit_requested Closed_state)
             ])
      ;;
    end
  end

  module Test = struct
    include Machine_core

    module Diagnostic = Logseq_db_types.Failure_diagnostic

    let precond state event =
      match state, event with
      | _, Requested _
      | Open, (Staging_failed _ | Write_completed _ | Close_completed _)
      | Fatal_state _, Close_completed _ -> true
      | _ -> false
    ;;

    let both_close_errors checkpoint release result =
      let matches input diagnostic =
        let expected =
          Diagnostic.of_source ~operation:"closeDatabase" ~reason:"closeFailed" input
        in
        Diagnostic.code expected = Diagnostic.code diagnostic
        && Diagnostic.source_class expected = Diagnostic.source_class diagnostic
      in
      match result with
      | Error (Persistence_failed report) ->
        (match Diagnostic.decode report with
         | Some primary ->
           matches checkpoint primary
           && Option.fold ~none:false ~some:(matches release) (Diagnostic.related primary)
         | None -> false)
      | _ -> false
    ;;

    let postcond state event { next; effects } =
      let retains expected = next = state && effects = expected in
      let returns result = retains [ Return result ] in
      let rejects error = returns (Error error) in
      precond state event
      &&
      match event with
      | Requested request ->
        (match state, request with
         | Closed_state, _ -> rejects Closed
         | (Open | Fatal_state _), Close -> retains [ Checkpoint_and_close ]
         | Fatal_state message, _ -> rejects (Fatal message)
         | Open, Stage -> retains [ Stage_transaction ]
         | Open, Write -> retains [ Write_durably ]
         | Open, Read -> retains [ Read_session ])
      | Staging_failed (Begin_rejected message) -> rejects (Stage_failed message)
      | Staging_failed (Finish_rejected message | Raised_during_stage message) ->
        retains [ Abort_staging; Return (Error (Stage_failed message)) ]
      | Write_completed (Ok ()) -> returns (Ok ())
      | Write_completed (Error message) ->
        next = Fatal_state message && effects = [ Return (Error (Persistence_failed message)) ]
      | Close_completed { checkpoint; release } ->
        (match next, effects with
         | Closed_state, [ Return result ] ->
           (match checkpoint, release with
            | Ok (), Ok () -> result = Ok ()
            | Error message, Ok () | Ok (), Error message ->
              result = Error (Persistence_failed message)
            | Error checkpoint, Error release -> both_close_errors checkpoint release result)
         | _ -> false)
    ;;

    let request_events =
      List.map
        (fun request -> Requested request)
        [ Stage; Read; Write; Close ]
    ;;

    let close_events =
      let outcomes reason =
        [ Ok ()
        ; Error (Diagnostic.create ~operation:"workerOperation" ~reason () |> Diagnostic.encode)
        ]
      in
      List.concat_map
        (fun checkpoint ->
           List.map
             (fun release -> Close_completed { checkpoint; release })
             (outcomes "storageCloseFailed"))
        (outcomes "storageCheckpointFailed")
    ;;

    let write_and_stage_events =
      [ Write_completed (Ok ())
      ; Write_completed (Error "durable write failed")
      ; Staging_failed (Begin_rejected "capture already active")
      ; Staging_failed (Finish_rejected "capture rejected")
      ; Staging_failed (Raised_during_stage "staging exception")
      ]
    ;;

    let arb_input_event state =
      let events =
        match state with
        | Open -> request_events @ write_and_stage_events @ close_events
        | Fatal_state _ -> request_events @ close_events
        | Closed_state -> request_events
      in
      QCheck.oneof_list ~print:show_input_event events
    ;;
  end
end

type physical_indexes =
  { eavt : Datascript.datom Persistent_sorted_set.t
  ; aevt : Datascript.datom Persistent_sorted_set.t
  ; avet : Datascript.datom Persistent_sorted_set.t
  ; duplicates : Datascript.datom list
  ; settings : Persistent_sorted_set.settings
  ; next_address : int ref
  ; metadata : Logseq_sqlite_codec.root_index_metadata
  }

type t =
  { callbacks : Logseq_sqlite_storage.callbacks
  ; mutable tail : Datascript.datom list list
  ; mutable unreachable_address_count : int option
  ; mutable garbage_collection_size_baseline : int64
  ; mutable lifecycle : Machine.t
  ; mutable before_commit_rolled_back : bool
  }

type staged =
  { db_after : Datascript.db
  ; tx_data : Datascript.datom list
  ; batch : Logseq_sqlite_storage.batch
  ; tail_after : Datascript.datom list list
  ; physical_after : physical_indexes option
  ; mutable preparation : Machine.Preparation.t
  }

let garbage_collection_unreachable_address_threshold = 256
let garbage_collection_file_growth_threshold_bytes = Int64.of_int (16 * 1_024 * 1_024)

let compare_attr left right =
  compare (Datascript.Util.split_keyword left) (Datascript.Util.split_keyword right)
;;

let storage_index_metadata (metadata : Logseq_sqlite_codec.index_metadata) =
  { Datascript.storage_index_count = metadata.count
  ; storage_index_shift = metadata.shift
  }
;;

let compare_datom index left right =
  let first_nonzero = Datascript.Util.first_nonzero in
  match index with
  | Datascript.Eavt ->
    first_nonzero
      [ compare left.Datascript.e right.Datascript.e
      ; compare_attr left.Datascript.a right.Datascript.a
      ; Datascript.Util.compare_value left.Datascript.v right.Datascript.v
      ; compare left.Datascript.tx right.Datascript.tx
      ]
  | Aevt ->
    first_nonzero
      [ compare_attr left.Datascript.a right.Datascript.a
      ; compare left.Datascript.e right.Datascript.e
      ; Datascript.Util.compare_value left.Datascript.v right.Datascript.v
      ; compare left.Datascript.tx right.Datascript.tx
      ]
  | Avet ->
    first_nonzero
      [ compare_attr left.Datascript.a right.Datascript.a
      ; Datascript.Util.compare_value left.Datascript.v right.Datascript.v
      ; compare left.Datascript.e right.Datascript.e
      ; compare left.Datascript.tx right.Datascript.tx
      ]
;;

let split_primary_and_duplicates datoms =
  let sorted = List.sort (compare_datom Datascript.Eavt) datoms in
  let rec loop previous primary duplicates = function
    | [] -> List.rev primary, List.rev duplicates
    | datom :: rest ->
      (match previous with
       | Some previous when compare_datom Datascript.Eavt previous datom = 0 ->
         loop (Some datom) primary (datom :: duplicates) rest
       | None | Some _ -> loop (Some datom) (datom :: primary) duplicates rest)
  in
  loop None [] [] sorted
;;

let physical_indexes ~attached callbacks db =
  let existing_root =
    match
      callbacks.Logseq_sqlite_storage.storage.storage_restore
        Datascript.Storage.root_address
    with
    | Some (Datascript.Storage_root root) when attached -> Some root
    | Some _ | None -> None
  in
  let settings, next_address =
    match existing_root with
    | Some root ->
      ( { Persistent_sorted_set.branching_factor = root.storage_branching_factor
        ; ref_type = root.storage_ref_type
        }
      , ref root.storage_max_addr )
    | None -> Persistent_sorted_set.default_settings, ref 1_000_000
  in
  let node_storage : Datascript.datom Persistent_sorted_set.storage =
    { store_node =
        (fun ?address node ->
          let address =
            match address with
            | Some address -> address
            | None ->
              incr next_address;
              string_of_int !next_address
          in
          callbacks.storage.storage_store [ address, Datascript.Storage_node node ];
          address)
    ; restore_node =
        (fun address ->
          match callbacks.storage.storage_restore address with
          | Some (Datascript.Storage_node node) -> Some node
          | Some _ -> invalid_arg ("storage address is not an index node: " ^ address)
          | None -> None)
    ; accessed = (fun _ -> ())
    }
  in
  let restore index address =
    match
      Persistent_sorted_set.restore
        ~cmp:(compare_datom index)
        ~settings
        node_storage
        address
    with
    | Some set -> set
    | None -> invalid_arg ("unable to restore physical index " ^ address)
  in
  match existing_root with
  | Some root ->
    let metadata =
      match callbacks.initial_root_metadata with
      | Some metadata -> metadata
      | None ->
        let count address index = Persistent_sorted_set.count (restore index address) in
        { Logseq_sqlite_codec.eavt =
            { count = count root.storage_eavt Datascript.Eavt; shift = 0 }
        ; aevt = { count = count root.storage_aevt Aevt; shift = 0 }
        ; avet = { count = count root.storage_avet Avet; shift = 0 }
        }
    in
    { eavt = restore Datascript.Eavt root.storage_eavt
    ; aevt = restore Aevt root.storage_aevt
    ; avet = restore Avet root.storage_avet
    ; duplicates = root.storage_duplicate_datoms
    ; settings
    ; next_address
    ; metadata
    }
  | None ->
    let datoms = Datascript.datoms db Datascript.Eavt () |> List.of_seq in
    let schema = Datascript.schema db in
    let primary, duplicates = split_primary_and_duplicates datoms in
    let make index datoms =
      let values = Array.of_list (List.sort (compare_datom index) datoms) in
      Persistent_sorted_set.of_sorted_array_by
        ~settings
        ~storage:node_storage
        ~cmp:(compare_datom index)
        values
    in
    let avet =
      List.filter
        (fun datom ->
           Datascript.Schema.schema_attr_is_avet_accessible schema datom.Datascript.a)
        primary
    in
    { eavt = make Datascript.Eavt primary
    ; aevt = make Aevt primary
    ; avet = make Avet avet
    ; duplicates
    ; settings
    ; next_address
    ; metadata =
        { Logseq_sqlite_codec.eavt = { count = List.length primary; shift = 0 }
        ; aevt = { count = List.length primary; shift = 0 }
        ; avet = { count = List.length avet; shift = 0 }
        }
    }
;;

let create ~tail ~(callbacks : Logseq_sqlite_storage.callbacks) =
  let attached =
    Option.is_some (callbacks.storage.storage_restore Datascript.Storage.root_address)
  in
  let unreachable_address_count = if attached then None else Some 0 in
  let (Ok lifecycle) = Machine.initial () in
  { callbacks
  ; tail
  ; unreachable_address_count
  ; garbage_collection_size_baseline = callbacks.database_size_bytes ()
  ; lifecycle
  ; before_commit_rolled_back = false
  }
;;

let current_tail t = t.tail
let staged_db_after staged = staged.db_after
let staged_tx_data staged = staged.tx_data
let datom_with_tx datom tx = { datom with Datascript.tx }

let physical_fact_matches physical datom =
  Persistent_sorted_set.slice
    ~from_:(datom_with_tx datom min_int)
    ~to_:(datom_with_tx datom max_int)
    physical.eavt
;;

let update_physical schema physical datom =
  let remove datom (eavt, aevt, avet) =
    ( Persistent_sorted_set.remove datom eavt
    , Persistent_sorted_set.remove datom aevt
    , if Datascript.Schema.schema_attr_is_avet_accessible schema datom.Datascript.a
      then Persistent_sorted_set.remove datom avet
      else avet )
  in
  let add datom (eavt, aevt, avet) =
    ( Persistent_sorted_set.add datom eavt
    , Persistent_sorted_set.add datom aevt
    , if Datascript.Schema.schema_attr_is_avet_accessible schema datom.Datascript.a
      then Persistent_sorted_set.add datom avet
      else avet )
  in
  let sets = physical.eavt, physical.aevt, physical.avet in
  let eavt, aevt, avet, delta, avet_delta =
    if datom.Datascript.added
    then
      if Persistent_sorted_set.mem datom physical.eavt
      then (
        let eavt, aevt, avet = sets in
        eavt, aevt, avet, 0, 0)
      else (
        let eavt, aevt, avet = add datom sets in
        ( eavt
        , aevt
        , avet
        , 1
        , if Datascript.Schema.schema_attr_is_avet_accessible schema datom.Datascript.a
          then 1
          else 0 ))
    else (
      let matches = physical_fact_matches physical datom in
      let eavt, aevt, avet =
        List.fold_left (fun sets old -> remove old sets) sets matches
      in
      ( eavt
      , aevt
      , avet
      , -List.length matches
      , if Datascript.Schema.schema_attr_is_avet_accessible schema datom.Datascript.a
        then -List.length matches
        else 0 ))
  in
  let add_count (metadata : Logseq_sqlite_codec.index_metadata) delta =
    { metadata with Logseq_sqlite_codec.count = metadata.count + delta }
  in
  { physical with
    eavt
  ; aevt
  ; avet
  ; metadata =
      { Logseq_sqlite_codec.eavt = add_count physical.metadata.eavt delta
      ; aevt = add_count physical.metadata.aevt delta
      ; avet = add_count physical.metadata.avet avet_delta
      }
  }
;;

let compact_physical callbacks physical db tail =
  let schema = db.Datascript.schema in
  let max_eid = db.Datascript.max_eid in
  let max_tx = db.Datascript.max_tx in
  let physical =
    List.fold_left
      (fun physical group -> List.fold_left (update_physical schema) physical group)
      physical
      tail
  in
  let physical = { physical with duplicates = db.duplicate_datoms } in
  let eavt_address, eavt = Persistent_sorted_set.store physical.eavt in
  let aevt_address, aevt = Persistent_sorted_set.store physical.aevt in
  let avet_address, avet = Persistent_sorted_set.store physical.avet in
  let index_shift address =
    let rec descend shift address =
      match callbacks.Logseq_sqlite_storage.storage.storage_restore address with
      | Some (Datascript.Storage_node (Persistent_sorted_set.Leaf _)) -> shift
      | Some (Storage_node (Branch (_, children))) ->
        if Array.length children = 0
        then invalid_arg ("physical index has an empty branch at " ^ address)
        else descend (shift + 1) children.(0)
      | Some (Storage_root _ | Storage_tail _) ->
        invalid_arg ("physical index points at non-node address " ^ address)
      | None -> invalid_arg ("physical index points at missing address " ^ address)
    in
    descend 0 address
  in
  let metadata =
    { Logseq_sqlite_codec.eavt =
        { physical.metadata.eavt with shift = index_shift eavt_address }
    ; aevt = { physical.metadata.aevt with shift = index_shift aevt_address }
    ; avet = { physical.metadata.avet with shift = index_shift avet_address }
    }
  in
  let root =
    { Datascript.storage_schema = schema
    ; storage_schema_idents =
        Datascript.datoms db Datascript.Aevt ~a:"db/ident" ()
        |> Seq.filter_map (fun datom ->
          match datom.Datascript.v with
          | Keyword ident -> Some (datom.e, ident)
          | _ -> None)
        |> List.of_seq
    ; storage_max_eid = max_eid
    ; storage_max_tx = max_tx
    ; storage_eavt = eavt_address
    ; storage_aevt = aevt_address
    ; storage_avet = avet_address
    ; storage_duplicate_datoms = physical.duplicates
    ; storage_max_addr = !(physical.next_address)
    ; storage_branching_factor = physical.settings.branching_factor
    ; storage_ref_type = physical.settings.ref_type
    ; storage_eavt_metadata = Some (storage_index_metadata metadata.eavt)
    ; storage_aevt_metadata = Some (storage_index_metadata metadata.aevt)
    ; storage_avet_metadata = Some (storage_index_metadata metadata.avet)
    }
  in
  ( { physical with eavt; aevt; avet; metadata }
  , [ Datascript.Storage.root_address, Datascript.Storage_root root
    ; Datascript.Storage.tail_address, Datascript.Storage_tail []
    ] )
;;

let step t event =
  let transition = Machine.step t.lifecycle event in
  t.lifecycle <- transition.next;
  transition.effects
;;

let run_requested t request instruction perform =
  match step t (Machine.Requested request) with
  | [ Return (Error error) ] -> Error error
  | [ requested ] when requested = instruction -> perform ()
  | _ -> assert false
;;

let staging_failed t failure =
  match step t (Machine.Staging_failed failure) with
  | [ Return (Error error) ] -> Error error
  | [ Abort_staging; Return (Error error) ] ->
    t.callbacks.abort_staging ();
    Error error
  | _ -> assert false
;;

let stage_transact_batch ?tx_meta t ~authoritative_before transaction_batches =
  run_requested t Stage Stage_transaction (fun () ->
    (try
       let tx_meta =
         ("skip-store?", Datascript.Bool true) :: Option.value tx_meta ~default:[]
       in
       let db_after, added_tail, tx_data =
         List.fold_left
           (fun (db, tail, all_tx_data) tx_ops ->
              let report = Datascript.with_tx ~tx_meta db tx_ops in
              ( report.db_after
              , (if report.tx_data = [] then tail else tail @ [ report.tx_data ])
              , all_tx_data @ report.tx_data ))
           (authoritative_before, [], [])
           transaction_batches
       in
       let tail_after = t.tail @ added_tail in
       let compact =
         Datascript.Storage.tail_datom_count tail_after
         > Datascript.Storage.tail_compaction_threshold db_after
       in
       match t.callbacks.begin_staging () with
       | Error message -> staging_failed t (Begin_rejected message)
       | Ok () ->
         let physical_after, entries =
           if compact
           then (
             let attached =
               Option.is_some
                 (t.callbacks.storage.storage_restore Datascript.Storage.root_address)
             in
             let physical = physical_indexes ~attached t.callbacks authoritative_before in
             let physical, entries =
               compact_physical t.callbacks physical db_after tail_after
             in
             Some physical, entries)
           else
             None, [ Datascript.Storage.tail_address, Datascript.Storage_tail tail_after ]
         in
         let metadata = Option.map (fun physical -> physical.metadata) physical_after in
         (match t.callbacks.finish_staging metadata entries with
          | Error message -> staging_failed t (Finish_rejected message)
          | Ok batch ->
            let (Ok preparation) = Machine.Preparation.initial () in
            Ok
              { db_after
              ; tx_data
              ; batch
              ; tail_after = (if compact then [] else tail_after)
              ; physical_after
              ; preparation
              })
     with
     | exn -> staging_failed t (Raised_during_stage (Printexc.to_string exn))))
;;

let stage_transact ?tx_meta t ~authoritative_before tx_ops =
  stage_transact_batch ?tx_meta t ~authoritative_before [ tx_ops ]
;;

let storage_error_message error =
  Logseq_sqlite_storage.diagnostic_error ~operation:"workerOperation" error
;;

let complete t event =
  match step t event with
  | [ Return result ] -> result
  | _ -> assert false
;;

let complete_write t result =
  complete t (Write_completed (Result.map_error storage_error_message result))
;;

let commit_staged_internal
      ?outbox_delta
      t
      staged
      sync_metadata
      sync_outbox
      mutation_receipts
      terminal_batch_receipts
  =
  let transition =
    Machine.Preparation.step staged.preparation (Commit_requested t.lifecycle)
  in
  staged.preparation <- transition.next;
  match transition.effects with
  | [ Reject error ] -> Error error
  | [ Write_staged ] ->
    let batch =
      { staged.batch with
        Logseq_sqlite_storage.sync_metadata
      ; sync_outbox
      ; mutation_receipts
      ; terminal_batch_receipts
      }
    in
    let persisted =
      Logseq_sqlite_storage.commit_batch_with_outcome ?outbox_delta t.callbacks batch
      |> Result.map_error (fun (error, outcome) ->
        t.before_commit_rolled_back <-
          outcome = Logseq_sqlite_storage.Before_commit_rolled_back;
        error)
    in
    (match complete_write t persisted with
     | Error _ as result -> result
     | Ok () ->
       t.tail <- staged.tail_after;
       (match staged.physical_after with
        | None -> Ok ()
        | Some _ ->
          let new_index_nodes =
            List.fold_left
              (fun count (write : Logseq_sqlite_storage.write) ->
                 if
                   String.equal write.address Datascript.Storage.root_address
                   || String.equal write.address Datascript.Storage.tail_address
                 then count
                 else count + 1)
              0
              staged.batch.writes
          in
          t.unreachable_address_count
          <- Option.map
               (fun count -> count + new_index_nodes)
               t.unreachable_address_count;
          Ok ()))
  | _ -> assert false
;;

let commit_staged t staged = commit_staged_internal t staged None None None None

let commit_staged_with_sync_metadata t staged metadata =
  commit_staged_internal t staged (Some metadata) None None None
;;

let commit_staged_with_sync_metadata_and_outbox t staged metadata records =
  commit_staged_internal t staged (Some metadata) (Some records) None None
;;

let commit_staged_with_sync_metadata_outbox_and_receipts
      ?outbox_delta
      t
      staged
      metadata
      records
      receipts
      terminal_batch_receipts
  =
  commit_staged_internal
    ?outbox_delta
    t
    staged
    (Some metadata)
    (Some records)
    (Some receipts)
    (Some terminal_batch_receipts)
;;

let persist_sync_metadata t metadata =
  run_requested t Write Write_durably (fun () ->
    complete_write t (Logseq_sqlite_storage.commit_sync_metadata t.callbacks metadata))
;;

let load_sync_outbox t =
  run_requested t Read Read_session (fun () ->
    t.callbacks.load_sync_outbox ()
    |> Result.map_error (fun message -> Persistence_failed message))
;;

let commit_sync_outbox_insert t records =
  run_requested t Write Write_durably (fun () ->
    let batch =
      Logseq_sqlite_storage.
        { writes = []
        ; sync_metadata = None
        ; sync_outbox = Some records
        ; mutation_receipts = None
        ; terminal_batch_receipts = None
        }
    in
    complete_write t (Logseq_sqlite_storage.commit_batch t.callbacks batch))
;;

let garbage_collection_needed t =
  run_requested t Read Read_session (fun () ->
    let unreachable_address_count =
      match t.unreachable_address_count with
      | Some count -> count
      | None ->
        let count = t.callbacks.unreachable_address_count () in
        t.unreachable_address_count <- Some count;
        count
    in
    let growth =
      Int64.sub (t.callbacks.database_size_bytes ()) t.garbage_collection_size_baseline
    in
    Ok
      (unreachable_address_count >= garbage_collection_unreachable_address_threshold
       || Int64.compare growth garbage_collection_file_growth_threshold_bytes >= 0))
;;

let collect_garbage t =
  run_requested t Write Write_durably (fun () ->
    match complete_write t (Logseq_sqlite_storage.collect_garbage t.callbacks) with
    | Error _ as result -> result
    | Ok () ->
      t.unreachable_address_count <- Some 0;
      t.garbage_collection_size_baseline <- t.callbacks.database_size_bytes ();
      Ok ())
;;

let close t =
  run_requested t Close Checkpoint_and_close (fun () ->
    let checkpoint = Logseq_sqlite_storage.checkpoint t.callbacks in
    let release = Logseq_sqlite_storage.close t.callbacks in
    complete
      t
      (Close_completed
         { checkpoint = Result.map_error storage_error_message checkpoint
         ; release = Result.map_error storage_error_message release
         }))
;;

let is_fatal t =
  match t.lifecycle with
  | Machine.Fatal_state _ -> true
  | Open | Closed_state -> false
;;

let can_reopen_after_rollback t = is_fatal t && t.before_commit_rolled_back

let retire_after_rollback t =
  if not (can_reopen_after_rollback t)
  then invalid_arg "retiring a writer requires confirmed rollback";
  match Logseq_sqlite_storage.close t.callbacks with
  | Error error -> Error (Persistence_failed (storage_error_message error))
  | Ok () -> complete t (Close_completed { checkpoint = Ok (); release = Ok () })
;;
