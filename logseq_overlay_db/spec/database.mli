(** {1 TLDR}

    Own the lifecycle and transaction boundary of one logical Logseq graph:
    a coherent projection of the durable authoritative mirror and local outbox.
    Inspect an available mirror, {!open_} it, acquire a {!snapshot}, read it,
    {!release_snapshot}, then {!close} the database and check its result.
    Writes are serialized durable operations; cryptography remains with the caller.
    Snapshot activation owns cancelable staging resources. No raw database,
    filesystem handle or outbox record crosses this boundary. *)

module Graph = Logseq_db_types.Graph_types

type dependencies
type mirror_inspection

type t
type snapshot

(** [open_ ~sw dependencies inspection ~graph_name] validates the display name,
    acquires exclusive ownership, and restores an available inspected mirror.
    Resources are tied to [sw], but callers should still use [close] to observe
    shutdown errors. *)
val open_
  :  sw:Eio.Switch.t
  -> dependencies
  -> mirror_inspection
  -> graph_name:string
  -> (t, Types.open_error) result

(** Invalidates the database's registered snapshots and subscriptions before
    closing storage. Reads already admitted on registered snapshots and
    callbacks already running are drained, except that a callback may close its
    own database without waiting for itself. Repeated close calls return [Ok ()]
    once shutdown has started. *)
val close : t -> (unit, Types.close_error) result

(** Captures the current coherent logical projection as a read lease. *)
val current_snapshot : t -> (snapshot, Types.read_error) result

(** Returns the generation and projection revision captured by the snapshot. *)
val snapshot_version : snapshot -> Types.snapshot_version

(** The first release unregisters [snapshot] and prevents new reads from
    starting. It waits for already-started reads before returning and their
    captured roots remain available during that drain. Only the first release
    waits for the drain. *)
val release_snapshot : snapshot -> unit

(** Reads graph identity, schema, admission facts, limits, and version from the
    snapshot. *)
val graph_info : snapshot -> (Types.graph_info, Types.read_error) result

(** {1 Minimal usage example}

    The caller supplies an Eio [sw], validated [dependencies], the support
    directory, [graph_id] and [graph_name]. [require_ok] raises on a typed error
    for this example; production callers should retain and handle those errors.
    {[
      let require_ok = function
        | Ok value -> value
        | Error _ -> failwith "database operation failed"
      in
      let inspection =
        inspect_mirror ~application_support_directory ~graph_id |> require_ok
      in
      let database = open_ ~sw dependencies inspection ~graph_name |> require_ok in
      Fun.protect
        ~finally:(fun () -> close database |> require_ok)
        (fun () ->
          let snapshot = current_snapshot database |> require_ok in
          Fun.protect
            ~finally:(fun () -> release_snapshot snapshot)
            (fun () -> graph_info snapshot |> require_ok))
    ]}
    An absent mirror requires snapshot activation before opening. Detailed examples
    below use the same caller-defined [require_ok] convention. *)

(** {1 Construction and validation}

    Limits and dependencies are validated before any path is inspected or any
    resource is acquired. Keeping them immutable makes every later admission,
    batching, cursor, and clock decision part of the database's construction. *)

(** [dependencies] validates and fixes the clocks and public capability limits used
    by one database. Every bound must be positive, and a wire batch must fit within
    the outbox byte budget. *)
val dependencies
  :  epoch_ms:(unit -> int64)
  -> monotonic_ns:(unit -> int64)
  -> limits:Types.capability_limits
  -> (dependencies, Types.limits_error) result

(** Immutable limits fixed by [dependencies], before any graph is opened. *)
val dependency_limits : dependencies -> Types.capability_limits

(** {1 Capability details}

    {2 Discovering a durable mirror}

    Opening begins with observation rather than mutation. An inspection records
    what was found at the graph's canonical database path. The recorded mirror
    generation prevents a stale observation from opening, deleting, or collecting
    a different mirror. *)

(** [inspect_mirror ~application_support_directory ~graph_id] derives the canonical
    path and records whether the mirror is absent or available. An available
    inspection includes its graph identity, checkpoint, checksum, and generation. *)
val inspect_mirror
  :  application_support_directory:string
  -> graph_id:Graph.Uuid.t
  -> (mirror_inspection, Types.mirror_error) result

(** Returns the immutable observation carried by an inspection. *)
val mirror_presence : mirror_inspection -> Types.mirror_presence

(** {2 Activating a downloaded snapshot}

    Activation is deliberately separate from opening. It can populate only a
    location inspected as absent. Parsing and optional decryption happen in a
    staging area; [commit_snapshot_activation] is the sole step that publishes the
    staged mirror at the canonical location. *)

type prepared_snapshot_activation
(** Process-local staging lease owned by the preparation. Publication and
    cancellation consume it. *)

type unprotection_request

(** Pure lifecycle used by the snapshot staging owner. Each synchronous effect
    receives one matching completion before the next command. [step] ignores
    out-of-order completions and leaves all SQLite and filesystem work to the
    caller. *)
module Snapshot_activation : sig
  type t
  type crypto_generation
  type crypto_cursor = private { generation : crypto_generation; next_item : int }

  type persistence_receipt =
    { graph_id : Graph.Uuid.t
    ; checksum : Types.checksum option
    }

  type plaintext_failure =
    | Invalid_result of Types.crypto_result_error
    | Staging_failed of string

  type input_event =
    | Request_batch
    | Scan_finished of (int, Types.snapshot_activation_error) result
        (** Zero signals exhaustion. A positive count identifies one pending batch. *)
    | Supply_plaintexts of crypto_generation option
        (** The owner supplies [None] for another preparation's receipt. *)
    | Plaintexts_finished of (unit, plaintext_failure) result
    | Commit
    | Persistence_finished of (persistence_receipt, Types.snapshot_activation_error) result
    | Publication_finished of (unit, Types.snapshot_activation_error) result
    | Effect_interrupted
        (** An effect raised before completion. The owner can retry the operation. *)
    | Cancel

  type output_instruction =
    | Scan_batch of crypto_cursor
    | Stage_plaintexts
    | Persist_mirror
    | Publish_mirror of persistence_receipt
    | Discard_staging
    | Reject of Types.snapshot_activation_error

  type init_error = |

  (** Install [next] before running the ordered [effects]. A rejected plaintext
      response leaves its generation available for retry. Once staging
      persists, a failed publication retains that receipt and retries
      publication directly. Successful publication and cancellation are
      terminal. *)
  include Stm_spec.S
    with type t := t
     and type config = unit
     and type init_error := init_error
     and type input_event := input_event
     and type output_instruction := output_instruction

  (** Test contract for the production reducer. The generator selects commands
      between effects and matching completions during effects. *)
  module Test : Stm_spec.TEST
    with type t = t
     and type config = config
     and type init_error = init_error
     and type input_event = input_event
     and type output_instruction = output_instruction
     and type transition = transition
end

(** Validates the snapshot input and parses it into a generation-bound staging
    lease. [path] must name an absolute, single-linked regular file and
    [expected_rows] must be nonnegative. The operation fails before allocating
    staging resources when those inputs are invalid, or when the inspected
    location is no longer absent. *)
val prepare_snapshot_activation
  :  dependencies
  -> mirror_inspection
  -> path:string
  -> applied_server_cursor:Types.server_cursor
  -> expected_checksum:Types.checksum option
  -> expected_rows:int
  -> (prepared_snapshot_activation, Types.snapshot_activation_error) result

(** Returns the next bounded ciphertext batch that the caller must decrypt, or
    [None] once snapshot unprotection is complete. Each returned request must be
    supplied exactly once before asking for another batch. *)
val next_snapshot_unprotection_batch
  :  prepared_snapshot_activation
  -> (unprotection_request option, Types.snapshot_activation_error) result

(** Supplies plaintexts for the outstanding request from this preparation.
    Foreign and stale requests are rejected. Incomplete, reordered, or oversized
    plaintexts leave the current request available to retry. A staging write
    failure reported as a result cancels the preparation. *)
val supply_snapshot_unprotection_batch
  :  prepared_snapshot_activation
  -> request:unprotection_request
  -> plaintexts:(Types.crypto_item_id * string) list
  -> (unit, Types.snapshot_activation_error) result

(** Finishes validation and persistence in the staging area, then atomically
    publishes the snapshot. All requested plaintext batches must have been supplied
    first. A failed publication remains retryable through the same preparation. *)
val commit_snapshot_activation
  :  prepared_snapshot_activation
  -> (mirror_inspection, Types.snapshot_activation_error) result

(** Releases any uncommitted snapshot staging lease, including one already
    persisted in staging after a failed publication. *)
val cancel_snapshot_activation : prepared_snapshot_activation -> unit

(** {3 Example: activating a downloaded snapshot}

    The crypto callback stays outside the database.

    {[
      let install_snapshot
            ~decrypt
            dependencies
            inspection
            ~path
            ~applied_server_cursor
            ~expected_checksum
            ~expected_rows
        =
        let preparation =
          prepare_snapshot_activation
            dependencies
            inspection
            ~path
            ~applied_server_cursor
            ~expected_checksum
            ~expected_rows
          |> require_ok
        in
        Fun.protect
          ~finally:(fun () -> cancel_snapshot_activation preparation)
          (fun () ->
             let rec supply_all_plaintexts () =
               match
                 next_snapshot_unprotection_batch preparation |> require_ok
               with
               | None -> ()
               | Some request ->
                 let ciphertexts = unprotection_ciphertexts request in
                 let plaintexts = decrypt ciphertexts in
                 supply_snapshot_unprotection_batch
                   preparation
                   ~request
                   ~plaintexts
                 |> require_ok;
                 supply_all_plaintexts ()
             in
             supply_all_plaintexts ();
             commit_snapshot_activation preparation |> require_ok)
    ]} *)

(** {2 Maintaining a closed mirror}

    Destructive maintenance applies only while the mirror is closed. Deletion
    captures the canonical graph directory independently of database contents and
    fences replacement through its recorded filesystem generation. *)

(** A deletion transaction identity, distinct from a graph UUID. *)
type retirement_id = Graph.Retirement_id.t
val retirement_id_of_string : string -> (retirement_id, string) result
val retirement_id_to_string : retirement_id -> string

(** Holds exclusive ownership of the canonical graph directory until commit/cancel
    and returns its captured generation. Preparation does not read database
    contents, schema or checkpoint and does not delete data. Replaying the same
    identity recovers its durable commit receipt after a replacement was created. *)
type prepared_mirror_deletion
val prepare_mirror_deletion
  :  application_support_directory:string
  -> graph_id:Graph.Uuid.t
  -> retirement:retirement_id
  -> (prepared_mirror_deletion * Types.mirror_generation, Types.mirror_delete_error) result

(** Whether this exact retirement has durable commit evidence. An unrelated
    missing or replaced canonical mirror is never commit evidence. *)
val mirror_deletion_committed : prepared_mirror_deletion -> bool

(** Revalidates the generation and atomically retires this mirror namespace.
    Success denotes the namespace commit, not completion of physical collection.
    A durable receipt precedes collection; failed collection is retried by the
    producer against only the exclusive retired namespace. Replay is idempotent. *)
val commit_mirror_deletion
  :  prepared_mirror_deletion
  -> (Types.mirror_delete, Types.mirror_delete_error) result

(** Releases an uncommitted preparation. Idempotent; a committed retirement is
    never restored, and its durable receipt is retained for coordinated recovery. *)
val cancel_mirror_deletion : prepared_mirror_deletion -> unit

(** Checked release for a handoff owner. A failed physical ownership close keeps
    the exact preparation and its cleanup obligation; success is the release ACK.
    This neither restores a committed namespace nor removes its durable proof. *)
val cancel_mirror_deletion_checked : prepared_mirror_deletion -> (unit,string)result

(** Collects eligible durable garbage without removing mutation receipts needed
    to classify late synchronization responses. *)
val collect_garbage
  :  mirror_inspection
  -> (Types.garbage_collection, Types.garbage_collection_error) result

(** {2 Opening the logical database}

    An open database owns the mirror, the authoritative Datascript lineage, the
    queryable outbox, and the ordered change dispatcher. A snapshot is a leased,
    immutable pair of authoritative and outbox roots; every read through it sees
    that same pair even while later commits advance the open database. *)

(** Reports current outbox occupancy and the limits against which future local
    commits and submissions will be admitted. *)
val inspect_admission
  :  t
  -> (Types.admission_inspection, Types.admission_inspection_error) result

(** {2 Reading one captured projection}

    A well-formed continuation from another projection returns
    [Types.Stale_read_cursor]. Malformed cursors or out-of-range offsets return
    [Types.Invalid_read_request]. Restart the query after a stale projection. *)

(** Looks up outline content blocks by UUID in the captured projection. These
    records require parent, page and order; page records are read with [get_pages]. *)
val get_outline_blocks
  :  snapshot
  -> Graph.block_uuid list
  -> (Types.block_lookup list, Types.read_error) result

(** Search graph-wide active class pages by trimmed, ASCII-case-insensitive
    title prefix (at most 1024 bytes), ordered by normalized title then UUID.
    Empty input browses all classes. The limit is 1..200; encoded bytes may
    reduce a page. A bounded index examines at most 10,000 class memberships
    before failing explicitly rather than returning an incomplete catalog. The
    index also caps title plus ident at 64 KiB per candidate and 8 MiB total.
    Cursors bind to the graph, captured projection and normalized prefix.
    Restart without a cursor after [Types.Stale_read_cursor]. *)
val get_timeline_filter_tags
  :  snapshot
  -> prefix:string
  -> limit:int
  -> cursor:Graph.Cursor.t option
  -> (Graph.tag_summary list * Graph.Cursor.t option, Types.read_error) result

(** Reads active status choices owned by the status property in database order.
    Limit is 1..200. Cursors bind to one captured projection. Empty placeholders
    and recycled choices are excluded. No per-block reads or graph writes occur. *)
val get_task_statuses
  :  snapshot
  -> limit:int
  -> cursor:Graph.Cursor.t option
  -> (Types.task_status_catalog_result, Types.read_error) result

(** Resolves up to 200 status UUIDs in input order. Missing, recycled and
    wrong-property entities return [None], retaining the caller's input identity. *)
val get_task_status_definitions
  :  snapshot
  -> Graph.Uuid.t list
  -> (Types.task_status_lookup list, Types.read_error) result

(** Looks up pages by UUID in the captured projection. *)
val get_pages
  :  snapshot
  -> Graph.page_uuid list
  -> (Types.page_lookup list, Types.read_error) result

(** Reads one bounded page of journals. A continuation cursor is an opaque,
    projection- and range-bound date/UUID position. Dates are inclusive bounds;
    [from_day > through_day] is an empty range. [limit] is between one and 200.
    An unindexed journal-day attribute returns [Types.Invalid_read_request].
    Old journal offset cursors and changed query bounds are invalid. *)
val get_journals
  :  snapshot
  -> from_day:int
  -> through_day:int
  -> limit:int
  -> cursor:Graph.Cursor.t option
  -> (Types.journal_list_result, Types.read_error) result

(** Resolves ordered direct memberships of the exact [$$$favorites] graph page
    and their page or block targets in this immutable logical projection.
    Missing pages and unresolved or recycled targets produce no items. Ancestor
    recycling is included. Duplicate targets preserve separate membership slots.
    [limit] bounds scanned memberships, from one through 200, so an empty result
    can have a continuation. Cursors bind to generation and projection; stale
    cursors return [Stale_read_cursor]. Structural enumeration is bounded at
    10,000 memberships and ancestry at 256 entities; exceeding either bound
    returns [Read_limit_exceeded]. No graph writes or child expansion reads occur. *)
val get_favorites
  :  snapshot
  -> limit:int
  -> cursor:Graph.Cursor.t option
  -> (Types.favorites_result, Types.read_error) result

(** Reads one bounded children or page-tree structure request. A continuation
    cursor is an opaque, projection-bound offset from zero through 10,000 and may
    be reused as the same numeric offset with another request shape. Each request
    limit must be between one and 200 inclusive. Page-tree items use depth-first
    order, with direct page children at depth zero. Only selected items are fully
    hydrated; skipped candidates and the valid lookahead use structural fields.
    Page-tree results carry per-block revisions but no collection revision.
    Children results retain their membership revision. *)
val get_structure
  :  snapshot
  -> Types.structure_request
  -> (Types.structure_result, Types.read_error) result

(** {2 Timeline snapshot scopes and paging}

    Scope versions are maintained by successful local, sync and settlement writes,
    captured by snapshots and read by bounded map lookup. Equality covers the raw
    DTOs and enumeration, including empty/missing scopes. Versions never reuse an
    earlier value during this database owner lifetime. No collection scan or
    global projection revision is used as freshness evidence.

    Historical entries are bounded to 4096 (64 hash buckets of 64 entries),
    matching the worker's maximum retained receipt-check budget. Filling a bucket
    retires its history, not the database owner. Receipts for that bucket may
    therefore become stale without a DTO change; a fresh read recovers normally.
    Missing entries use a bucket retirement identity, never a reused zero version.
    Capacity retirement does not change versions in other buckets. Reads never
    register scopes or mutate either live history or a snapshot.

    Each snapshot pins at most 4096 entries and 64 bucket headers, with immutable
    map nodes shared across snapshots. Total retained history is bounded by
    4096 times the number of distinct live snapshot roots plus the live database;
    this is not an owner-wide bound independent of borrowed snapshot count.
    Release every borrowed snapshot to release its history roots. *)
type timeline_scope =
  | Journal_index
  | Journal_root_membership (** Date membership and direct-root candidacy. *)
  | Journal_root_and_descendant_membership (** Date membership and candidacy through grandchildren. *)
  | Page_roots of Graph.page_uuid
  | Parent_children of Graph.block_uuid

type timeline_scope_version
val timeline_scope_version : snapshot -> timeline_scope -> (timeline_scope_version, Types.read_error) result
val equal_timeline_scope_version : timeline_scope_version -> timeline_scope_version -> bool
val timeline_scope_version_to_string : timeline_scope_version -> string

type journal_position
type member_position
val journal_position_to_string : journal_position -> string
val journal_position_of_string : string -> (journal_position, Types.read_error) result
val member_position_to_string : member_position -> string
val member_position_of_string : string -> (member_position, Types.read_error) result

(** Positions are bounded values bound to their exact scope, date bounds and
    authoritative scope version. Dates use date/UUID keysets; direct members use
    guarded ordinals preserving existing outline tie behavior. The worker also
    binds them to its session. Release of a snapshot releases no position-owned
    resources. A changed scope rejects continuation with [Stale_read_cursor].
    All operations enforce item, structural and ancestry bounds; errors never
    silently turn truncated data into exhaustion. *)
val get_timeline_journals
  : snapshot -> from_day:int -> through_day:int -> limit:int
  -> after:journal_position option
  -> (Types.journal_item list * journal_position option, Types.read_error) result
val get_timeline_roots
  : snapshot -> page:Graph.page_uuid -> limit:int -> after:member_position option
  -> (Types.tree_member list * member_position option, Types.read_error) result

(** Scan only roots, their children and their grandchildren. Match any selected
    tag or task status and return the ordinary top-level member on the first hit.
    Each parent (including the journal page) contributes at most 10,000 raw
    entries: authoritative parent datoms in index order, then indexed overlay
    footprints and shadow entries in stored order. Duplicates, tombstones and
    entries that do not resolve to live direct members still consume slots.
    The surviving prefix is sorted in ordinary member order; excluded members
    and their descendants cannot match. Other parents continue independently.
    A bounded scan may return an empty packet with a continuation. *)
val get_timeline_roots_through_grandchildren
  : snapshot -> page:Graph.page_uuid -> tags:Graph.Uuid.t list -> statuses:Graph.Uuid.t list
  -> limit:int -> after:member_position option
  -> (Types.tree_member list * member_position option, Types.read_error) result

val get_timeline_children
  : snapshot -> parent:Graph.block_uuid -> limit:int -> after:member_position option
  -> (Types.child_member list * member_position option, Types.read_error) result

(** Use ordinary direct preview paging, falling back to the bounded candidate
    prefix if the ordinary read exceeds its structural limit. Preview members
    do not need to match the filter. *)
val get_timeline_filtered_preview_children
  : snapshot -> parent:Graph.block_uuid -> limit:int -> after:member_position option
  -> (Types.child_member list * member_position option, Types.read_error) result

(** {3 Example: reading one coherent projection}

    Every read in the callback observes the roots captured by the same snapshot.
    Releasing the lease in [finally] also covers read errors and exceptions.

    {[
      let read_blocks database uuids =
        match current_snapshot database with
        | Error error -> Error error
        | Ok snapshot ->
          Fun.protect
            ~finally:(fun () -> release_snapshot snapshot)
            (fun () -> get_outline_blocks snapshot uuids)
    ]} *)

(** {1 Lifecycle and recovery}

    {2 Crossing from a snapshot to live changes}

    Subscription registration and predecessor capture are one atomic operation.
    The returned subscription starts paused, so a consumer can hydrate from the
    predecessor snapshot before allowing later projection changes to reach its
    callback. *)

type subscription

(** Registers a paused subscriber and returns the immediate predecessor snapshot
    for its event cursor. *)
val listen : t -> (subscription * snapshot, Types.listen_error) result

(** Installs the callback and drains changes retained since [listen]. Retention
    overflow is represented as one resync notification. *)
val activate_subscription
  :  subscription
  -> notify:(Types.projection_change -> unit)
  -> (unit, Types.listen_error) result

(** Stops admission of new callbacks. An external caller waits for an admitted
    callback to finish, including when a previous call has already stopped
    delivery. A callback may unlisten its own subscription without waiting for
    itself. *)
val unlisten : subscription -> unit

(** {2 Example: hydrating without a read/listen gap}

    Hydration precedes activation, but changes committed during hydration remain
    queued behind the subscription cursor. The owner later calls [unlisten] on the
    returned subscription.

    {[
      let subscribe database ~hydrate ~notify =
        match listen database with
        | Error error -> Error error
        | Ok (subscription, predecessor) ->
          (try
             Fun.protect
               ~finally:(fun () -> release_snapshot predecessor)
               (fun () -> hydrate predecessor);
             match activate_subscription subscription ~notify with
             | Ok () -> Ok subscription
             | Error error ->
               unlisten subscription;
               Error error
           with
           | exn ->
             unlisten subscription;
             raise exn)
    ]} *)

(** {2 Committing optimistic local intent}

    A local mutation is checked against equality tokens obtained from earlier
    logical reads. One serialized operation validates identity and preconditions,
    freezes the semantic effect and delete artifacts, admits the durable record,
    persists it, and publishes any logical change. *)

type write_precondition

(** Builds a canonical, duplicate-free read set from block, page, and structure
    revision tokens. *)
val write_precondition
  :  blocks:(Graph.block_uuid * Types.block_state_revision) list
  -> pages:(Graph.page_uuid * Types.page_state_revision) list
  -> scopes:(Types.structure_revision_scope * Types.scope_revision) list
  -> (write_precondition, Types.precondition_error) result

(** Validates and durably publishes a local mutation. Reusing a mutation ID with
    the same fingerprint returns its durable outcome; reusing it for different
    intent is an error. A successful logical change advances the projection exactly
    once.

    [Delete_blocks] requires the target root block revision only. After checking
    it, admission freezes the latest logical subtree in the same serialized
    operation, including descendants added since the caller's read. Later
    authoritative changes follow the existing frozen-footprint conflict rules.
    Insertion still requires the parent identity and Children revision. *)
val commit_local
  :  t
  -> expected:write_precondition
  -> Types.local_mutation
  -> (Types.local_commit_outcome, Types.local_commit_error) result

(** Complete intent bytes are durable before the logical write. The namespace
    identifies the logical origin/account/graph, independent of execution and
    presentation generations. Reusing an identity requires identical payload,
    mutation and preconditions. No original commit point is inferred from a
    legacy idempotency receipt that did not store one. *)
type local_intent
type intent_commit
type intent_resolution = Intent_pending | Intent_committed of intent_commit
  | Intent_rejected of Types.local_commit_error

val persist_local_intent
  : t -> namespace:string -> payload:string -> expected:write_precondition
  -> Types.local_mutation -> (local_intent, Types.local_commit_error) result
val find_local_intent : t -> namespace:string -> mutation_id:Graph.Uuid.t
  -> (local_intent option, Types.local_commit_error) result
val local_intent_id : local_intent -> Graph.Uuid.t
val local_intent_payload : local_intent -> string

(** [Append_journal] resolves an existing non-recycled journal by day while
    holding the state owner lock. Only when absent may its candidate page be
    created. Trees are bounded to 2,000 unique nodes and depth 64. The complete
    root/child/status payload, one outbox entry,
    and original evidence commit together; no intermediate page or partial tree
    is observable. A retry retains the original intent and proof even after ACK
    or reopening. No client children scan or optimistic candidate UUID grants
    ownership of the resolved page. *)

(** Outbox publication and immutable original commit evidence share one SQLite
    transaction. Retrying returns that same evidence, including after reopening;
    it never replaces the commit revision with a current read revision. *)
val commit_local_intent
  : t -> local_intent -> (intent_commit, Types.local_commit_error) result
val inspect_local_intent
  : t -> local_intent -> (intent_resolution, Types.local_commit_error) result
val intent_commit_outcome : intent_commit -> Types.local_commit
val intent_commit_targets : intent_commit -> Graph.Uuid.t Rrbvec.t

type local_intent_page = private { items : local_intent list; next : int64 option }

val pending_local_intents
  : t -> namespace:string -> after:int64 option -> limit:int
  -> (local_intent_page, Types.local_commit_error) result

(** Acknowledges only an existing immutable known-not-applied rejection. Pending
    or committed intents cannot be discarded through this operation. *)
val acknowledge_rejected_local_intent
  : t -> local_intent -> (unit, Types.local_commit_error) result

(** Retains the commit proof while removing this exact intent from recovery. *)
val acknowledge_local_intent
  : t -> intent_commit -> (unit, Types.local_commit_error) result

(** Requeues an eligible blocked mutation after validating a fresh read set. *)
val retry_blocked
  :  t
  -> expected:write_precondition
  -> mutation_id:Graph.Uuid.t
  -> (Types.local_commit, Types.blocked_retry_error) result

(** Removes a blocked record from retry consideration and records its terminal
    discarded outcome. *)
val discard_blocked
  :  t
  -> mutation_id:Graph.Uuid.t
  -> (Types.blocked_discard_commit, Types.blocked_discard_error) result

(** {2 Example: appending a block tree to a page}

    Page-level insertions retain both the page revision and the children revision
    observed while planning. An unrelated commit may advance the global projection
    without invalidating either target-local token.

    {[
      let append_to_page database ~page ~mutation_id ~tree =
        let snapshot = current_snapshot database |> require_ok in
        let page_revision, revision_scope, scope_revision =
          Fun.protect
            ~finally:(fun () -> release_snapshot snapshot)
            (fun () ->
               let page_revision =
                 match get_pages snapshot [ page ] |> require_ok with
                 | [ Types.Present_page { revision; _ } ] -> revision
                 | _ -> failwith "append target page is missing"
               in
               match
                 get_structure
                   snapshot
                   (Types.Children { parent = page; limit = 64; cursor = None })
                 |> require_ok
               with
               | Types.Children_result
                   { revision_scope; scope_revision; _ } ->
                 page_revision, revision_scope, scope_revision
               | Types.Page_tree_result _ -> assert false)
        in
        let expected =
          write_precondition
            ~blocks:[]
            ~pages:[ page, page_revision ]
            ~scopes:[ revision_scope, scope_revision ]
          |> require_ok
        in
        commit_local
          database
          ~expected
          (Types.Insert_blocks { mutation_id; tree; parent = page; asset = None })
        |> require_ok
    ]} *)

(** {2 Handing cryptography to the caller}

    The database owns durable records and crypto item identities, while the sync
    layer owns encryption and decryption. Requests expose only bounded strings.
    The operation consuming returned values binds them to the exact request and
    rejects stale, foreign, duplicated, missing, reordered, or oversized output. *)

type protection_request

(** Returns the identified plaintexts in a protection request. *)
val protection_plaintexts : protection_request -> (Types.crypto_item_id * string) list

(** Returns the identified ciphertexts in an unprotection request. *)
val unprotection_ciphertexts
  :  unprotection_request
  -> (Types.crypto_item_id * string) list

(** {2 Advancing synchronization}

    Sync reads one opaque token and uses it as the compare-and-set boundary for
    either direction. Outbox transitions prepare client submissions and terminal
    responses. Authoritative transitions prepare server batches and rebase the
    remaining local overlay. Neither path mutates durable state until application. *)

(** Returns the current transport view and synchronization token. *)
val inspect_sync : t -> (Types.sync_view, Types.sync_read_error) result

(** {2 Sending the outbox} *)

type prepared_outbox_transition

(** Validates an outbox transport transition against [expected]. Submission may
    return a protection request whose result is required by
    [apply_outbox_transition]. [Retry_group] is reserved for transport-uncertain
    submitted batches and retains their identity, encrypted bytes, and baseline.
    A duplicate Stale rejection must retain the original rejection cursor. *)
val begin_outbox_transition
  :  t
  -> expected:Types.sync_token
  -> Types.outbox_transition
  -> ( prepared_outbox_transition * protection_request option
       , Types.outbox_transition_error )
       result

(** Validates optional encryption and atomically applies the prepared transport
    transition. The presence and identity of [encrypted] must exactly match the
    request returned by the begin step.

    Stale settlement is shared with authoritative progression. Below the rejection
    cursor, the frozen attempt remains pending. At or beyond that cursor, ordinary
    members with validated original-baseline and ordinal-prefix origin evidence
    are incorporated; matching current content alone never establishes execution.
    Proven-unexecuted ordinary intent retains its mutation identity and returns
    through queued planning, with a fresh submission attempt and current baseline.
    Satisfied intent becomes No_change; invalid dependencies and conflicting insert
    UUIDs become explicitly blocked, including transitive dependent intent.
    Settlement and its terminal batch receipt are durable together, so repeated
    old responses cannot modify a new attempt.

    Deletes retain their existing historical conflict priority: Remote_won,
    equivalent No_change, or Blocked Stale_barrier. An unresolved submitted delete
    holds authoritative progression unless a first-cursor conflict already earns
    a durable terminal receipt; a late rejection then confirms that receipt.
    Equivalent deletion alone does not distinguish an own transaction candidate
    from a remote deletion and does not earn an Applied execution receipt. *)
val apply_outbox_transition
  :  t
  -> prepared_outbox_transition
  -> encrypted:(protection_request * (Types.crypto_item_id * string) list) option
  -> (Types.outbox_commit, Types.outbox_transition_error) result

(** {2 Receiving authoritative history} *)

type authoritative_preparation

type authoritative_application =
  | Authoritative_applied of Types.authoritative_commit
  | Authoritative_deferred of Types.authoritative_defer

(** Stages an authoritative batch against [expected]. Encrypted values are
    returned as one optional unprotection request. *)
val begin_authoritative
  :  t
  -> expected:Types.sync_token
  -> Types.authoritative_batch
  -> ( authoritative_preparation * unprotection_request option
       , Types.authoritative_transition_error )
       result

(** Validates optional decryption, replans the overlay, and atomically persists the
    authoritative candidate, checkpoint, and logical change. A result is deferred
    when a submitted delete still awaits its terminal transport outcome. *)
val apply_authoritative
  :  t
  -> authoritative_preparation
  -> decrypted:(unprotection_request * (Types.crypto_item_id * string) list) option
  -> (authoritative_application, Types.authoritative_transition_error) result

(** {2 Examples: completing the two synchronization directions}

    An outbox submission encrypts only when the begin step requests it. The final
    operation validates the exact request and returned items before persistence.

    {[
      let apply_outbox_transition database ~encrypt transition =
        let expected = inspect_sync database |> require_ok |> Types.sync_view_token in
        let preparation, request =
          begin_outbox_transition database ~expected transition |> require_ok
        in
        let encrypted =
          match request with
          | None -> None
          | Some request ->
            Some (request, encrypt (protection_plaintexts request))
        in
        apply_outbox_transition database preparation ~encrypted |> require_ok
    ]}

    Authoritative input follows the same shape, except application may defer the
    batch until a pending submission receives its terminal outcome.

    {[
      let apply_authoritative database ~decrypt batch =
        let expected = inspect_sync database |> require_ok |> Types.sync_view_token in
        let preparation, request =
          begin_authoritative database ~expected batch |> require_ok
        in
        let decrypted =
          match request with
          | None -> None
          | Some request ->
            let plaintexts = decrypt (unprotection_ciphertexts request) in
            Some (request, plaintexts)
        in
        apply_authoritative database preparation ~decrypted |> require_ok
    ]} *)

(** {1 Observation and helpers} *)

(** Reads validated metadata for explicit asset identities. Missing/non-asset
    identities are omitted; no binary IO occurs. At most 200 identities per call. *)
val get_asset_descriptors
  :  snapshot
  -> Graph.Uuid.t list
  -> (Logseq_db_types.Asset_descriptor.t list, Types.read_error) result

type asset_page =
  { assets : Logseq_db_types.Asset_descriptor.t list
  ; next_cursor : Graph.Cursor.t option
  }

(** Enumerates direct asset references and asset-valued properties beneath explicit
    roots, including the roots themselves. With [recursive=false], only the
    supplied entities and their direct references/properties are read; descendants
    are excluded. Ordinary links are never expanded.
    Cursors bind the root list, generation and projection. Each call scans bounded
    work and may return an empty page with a continuation. Roots are bounded to 64,
    ancestry to 256 and result size to [limit] (1..200). *)
val get_assets_under_roots
  :  snapshot
  -> recursive:bool
  -> roots:Graph.Uuid.t list
  -> limit:int
  -> cursor:Graph.Cursor.t option
  -> (asset_page, Types.read_error) result

(** Publishes the already uploaded version only while the asset checksum still matches.
    The publication uses the ordinary durable mutation/outbox path. *)
val publish_asset_metadata
  :  t
  -> expected:write_precondition
  -> mutation_id:Graph.Uuid.t
  -> asset:Graph.Uuid.t
  -> version:Logseq_db_types.Asset_descriptor.version
  -> (Types.local_commit_outcome, Types.local_commit_error) result

(** Inspect a stable mutation identity without applying it. Identity reuse with
    different content is rejected, including after restart. *)
val inspect_local_mutation
  :  t
  -> Types.local_mutation
  -> (Types.existing_mutation option, Types.local_commit_error) result

(** Reuses an existing asset by changing one block's asset-valued property.
    [previous] fences the intended reference during replanning. No bytes are uploaded. *)
val set_asset_reference
  :  t
  -> expected:write_precondition
  -> mutation_id:Graph.Uuid.t
  -> block:Graph.Uuid.t
  -> previous:Graph.Uuid.t option
  -> asset:Graph.Uuid.t
  -> (Types.local_commit_outcome, Types.local_commit_error) result

(** {2 Pure lifecycle test contracts}

    These contracts run the same reducers that the database uses under its
    mutex. A test installs [transition.next] for the next event and inspects
    [transition.effects] in order. Only the database interprets instructions
    against Eio resources.

    With the [require_ok] helper from the usage example, a test can start with
    a fresh lease and observe read admission.
    {[
      let module Lease = Test.Snapshot_lease in
      let state = Lease.initial () |> require_ok in
      let { Lease.next; effects } =
        Lease.step state (Lease.Begin_read { owner_closed = false })
      in
      assert (effects = [ Lease.Capture_roots ]);
      ignore (Lease.step next Lease.Finish_read)
    ]} *)
module Test : sig
  module Snapshot_lease : sig
    type t = private
      | Open of int
      | Released of int
    (** Each count is the number of admitted reads that have yet to finish. *)

    type input_event =
      | Begin_read of { owner_closed : bool }
      | Finish_read
      | Release
      | Close_owner

    type output_instruction =
      | Capture_roots
      | Reject_read of Types.read_error
      | Unregister
      | Clear_roots
      | Register_drain
      | Resolve_drains

    type init_error = |

    (** The owner closes only registered leases. Explicit release unregisters
        before clearing roots or registering to wait for them. The last
        finishing read on a draining lease clears roots before resolving waiters.
        A closed owner takes precedence over a released lease for new reads. *)
    include Stm_spec.TEST
      with type t := t
       and type input_event := input_event
       and type output_instruction := output_instruction
       and type config = unit
       and type init_error := init_error
  end

  module Live_subscription : sig
    type t = private
      | Paused
      | Listening
      | Calling
      | Stopped
      | Draining_callback

    type input_event =
      | Activate of { owner_closed : bool }
      | Admit_callback
      | Finish_callback
      | Unlisten of { from_callback : bool }
      | Close_owner of { from_callback : bool }

    type output_instruction =
      | Start_delivery
      | Reject_activation of Types.listen_error
      | Invoke_callback
      | Clear_notify
      | Register_callback_drain
      | Resolve_callback_drains
      | Stop_delivery

    type init_error = |

    (** Stopping clears the installed callback before registering an external
        waiter or signaling the stream. Closing the owner signals all its
        subscriptions, including ones that previously unlistened. The admitted
        callback alone reports completion and releases drain waiters. *)
    include Stm_spec.TEST
      with type t := t
       and type input_event := input_event
       and type output_instruction := output_instruction
       and type config = unit
       and type init_error := init_error
  end
end
