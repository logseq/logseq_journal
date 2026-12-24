# Native list checks

`python3 tool/test_swiftui_list.py` exercises application row-index projection and token-scoped scroll completion through public OCaml interfaces. It does not execute native geometry.

`JournalListViewportTests.swift` now verifies visible-row identity and accepted Capture scrolling through the public native List in the isolated fixture host. The retired viewport accumulator has no production owner; invalid ranges, empty dates, loading rows and terminal scroll outcomes are covered by the OCaml tests, while actual geometry remains in XCTest.

`JournalListNavigationAcceptance.swift` is the physical XCTest regression for
native detail-return UI retention. The original public OCaml route/timeline probe
preserved state for the reproduced scenarios; only the native row lifecycle
reproduced the loss. The final implementation retains the native List and removes
unused restoration state. Do not duplicate this regression in the reducer or worker suites.

Build the existing isolated full-runtime Release host following
`../warm-start/README.md`. Prepare a 500-root, zero-child encrypted graph with the
existing fixture generator. Copy its descriptor as `Documents/batch41-performance.json`
and its complete support directory as `Documents/batch41-support` into
`org.logseq.journal.warm-start-probe`. Keep the SQLite preparation connection open
while copying the committed WAL and SHM sidecars. Never use devicectl's
`--remove-existing-content` option. No production container is a test target.

For Favorites, generate a separate 100-root graph using the existing built-in `$$$favorites` page
and ordered membership blocks linking to its roots. Copy it as
`Documents/batch42-favorites-v2.json` and `Documents/batch42-favorites-support-v2`.
The batch 42 report retains the exact generator used. The Favorites test waits
for the asynchronous list load before scrolling.

Add this file to the existing DeviceAcceptance XCTest target, build for testing,
and run its four methods on the connected iPhone. Middle and final-root tests
are read-only. The Capture/lifecycle case inserts one uniquely named disposable
entry and checks the existing explicit scroll-to-top behavior. Retain screenshots and
read back the graph afterward to verify that only the expected uniquely named inserts were queued.

Batch 42 retains its exact target project path, commands, source, RED/GREEN
results and signed-binary hashes in the standardization test report. Use the
current host build rather than historical device installation state.

## List-owned date headers and floating controls

`JournalDateHeaderAcceptance.swift` checks native section pinning/push-off,
reverse and fast scrolling, Detail/Back position retention, row actions, Capture,
refresh, route-scoped toolbar visibility and floating Account/error controls.
Dates use `YYYY.MM.DD` and exist only as Native_list section headers. Review real
content underlap and date/control clearance in retained screenshots. Native List
reports full-width header accessibility bounds, not tight date glyph bounds.
Initial section spacing is native; alignment is asserted after reaching the pin line.

Use the isolated Release host with `--rows 8 --children 0 --history-days 4`.
Copy `valid.json` as `date-headers-final.json` and its complete `support-valid`
directory as `date-headers-final-support` into the test app Documents container.
Regenerate after midnight. Use `--application-only` to remove diagnostic chrome,
`--light-appearance` for normal-size and `--accessibility-size --dark-appearance`
for large-text acceptance. The error layout test uses `--auth-failure`, a host-only
failure of the real token request, to exercise production error feedback and details.
All graph mutations are confined to disposable fixture data.

`JournalScrollPerformance` uses the same bidirectional gesture sequence on both
Release binaries and the same fixture/device. It records native
`XCTOSSignpostMetric.scrollingAndDecelerationMetric` and `XCTHitchMetric(application:)`
with three measured iterations. These are native frame/hitch measurements;
XCTest wall-clock duration is not a performance proxy. Retain both result bundles,
binary/object hashes and metrics; avoid other device interaction during measurement.

Semantic dates, empty Today, midnight presentation, hidden-day restoration,
Capture projection and slot mapping are covered once at the public OCaml view
boundary. Native layout is not owned by the pure timeline reducer. Only control
cluster size is measured in the application chrome; no row/date frame tracking remains.


## Timeline top scroll-edge regression

`JournalTopEdgeEffectAcceptance.swift` drives the isolated full Application
(`org.logseq.journal.pr47-application-fixture`, `timeline-images.json`, memory
keys) with public XCTest taps and drags. Use an iPhone 13 / iOS 26.1 fixture for
the fixed coordinates. It covers repeated native Back at the top, scrolled text,
images under the date/account glass, edge-back cancellation/completion, shared Favorites/Timeline chrome navigation, actual account-menu taps, and
rotation back to portrait, and the current inline Capture composer above the actual software keyboard (TextField, trash and button.send identifiers).
Native render/compositing is outside the public pure OCaml route reducer; the
retained Timeline state and List identity remain correct in the reproduced case.
This regression therefore belongs at the narrow native Application UI boundary.

The XCTest navigation assertions alone cannot detect the short blur interruption:
record the Simulator during `testTextBack`, then run
`python3 apple-tests/native-list/check_top_edge_video.py --video <recording.mov> --trace <passive-frame-log.jsonl>`. The diagnostic host's Git-external frame log
reads public collection identity, contentOffset and adjustedContentInset without
injecting events or adding a view. The oracle checks the 646-point scrolled
fixture, stable normal-area glyphs and the top glyphs that should stay blurred.
It fails for the original automatic/explicit-soft controls; a hard-edge control
passed, but changes the visual style. The validated soft candidate retains an
empty transparent native navigation bar and uses the outer container safe area;
its repeated native Back recording has zero sharp top frames. Inspect retained image and interactive-transition frames too;
after-return screenshots alone do not establish absence of the transient.
Keep hard only as a diagnostic control: it changes the cutoff/divider and is not
an accepted replacement for the requested soft design.

The final main-aligned acceptance uses main `efb97631d9f1814803abe814bd3305fc6d17b8ae`, its complete current OCaml object, freshly rebuilt LUI Swift `adbdf63`, and the real locked Amplify/AWS dependencies. The real App.swift host compiles/links separately; UI operations use the synthetic offline scene with the same production host/chrome. Production contains no fixture controls or frame probe.

The Git-external runner also toggles an outer sign-in notice with exactly the production App.swift safeAreaInset shape. This verifies insertion/removal and native Back geometry; it does not claim to execute a real account authentication failure. That fixture-only method is not part of this repository test file.

The current-main unmodified control reproduces 17 sharp top frames in 348 matching normal-content frames across two native Back operations; the coherent soft candidate has zero in 301. Final image/top/menu/rotation/preview and software-keyboard acceptance also pass. With the outer notice and no diagnostic overlay, the collection container reports isHittable=false before and after navigation while actual menu taps and a second Detail navigation from root text succeed. This container flag alone is not an acceptance criterion for those fixture controls.

## Resident graph scroll ownership

`JournalResidentGraphAcceptance.swift` exercises the isolated four-catalog,
three-resident full-runtime host with native right swipes, cancellation, vertical
scrolling and the Switch graph controls. Supply the current loopback fixture's
certificate pin through `JOURNAL_SYNTHETIC_TLS_SHA256`; use synthetic data only.
The List's pixel offset cannot be reproduced by the pure OCaml reducer. The
original native regression loses row8's offset after a complete graph cycle.
SwiftUI `ScrollPosition` did not restore this List in the same failing case, so
restoration reuses the existing resolved `UIScrollView` and native offset API.
`JournalListSnapshotTests.swift` also verifies runtime separation,
resident-generation retirement and rejection of late offset writes after logout.

## Graph name feedback

`JournalGraphNameAcceptance.swift` drives the actual native right-swipe capsule
through an isolated three-resident offline warm-start host. Supply its bundle ID
via `JOURNAL_GRAPH_NAME_APP` (default `org.logseq.journal.graph-name-probe`).
Install generated `valid.json` and `support-valid` in that bundle's Documents;
for the long-name case use `long.json` and an independent `support-long` with
catalog graph 2 named `Reading & Research — 工作笔记 and long-term notes`.
The tests cover target identity, commit/fade, cancellation, a full resident
cycle, native dark appearance, long-name bounds and touches reaching Options.
Transient timing and smooth page motion also require local screen-recording
inspection; XCTest idle waits alone are not a timing/performance measurement.

Run `python3 tool/test_graph_name.py` for deterministic native feedback ownership:
delayed focus, cancellation, stale fade IDs, external selection, catalog names
and retired graph/account scopes. This small native presentation owner is
outside the OCaml reducer; catalog-to-native name transport is covered once at
the real Application renderer in `application_view_test.ml`.

## Detail keyboard append regression

`JournalDetailKeyboardAppendTests.testSecondKeyboardTextAppendAtRevealedBottomStaysResponsive`
exercises two text-only appends at the revealed Detail bottom with the software
keyboard visible. It asserts both sends settle without stuck `Saving`, each new
row is hit-testable inside the app frame, and a fresh relaunch shows both rows
exactly once plus the eight unchanged `camera.jpg` rows. The regression lives at
the native UI boundary because the reducer and graph runtime complete both
writes while SwiftUI layout does not settle with the keyboard open.

Build the disposable host and an encrypted offline fixture following
`../warm-start/README.md`. Use synthetic data only. The fixture has one journal
page and one timeline root with four text children titled `camera.jpg`. Each
text child holds one `#Asset` grandchild block whose content references a real
portrait 1536x2048 JPEG asset staged through the production asset cache under
the graph support directory. This yields eight `camera.jpg` Detail rows and
no personal media. Copy the descriptor to the host Documents as
`detail-nested.json` and its support directory as `detail-nested-support`. The
timeline root identifier is `block:80000000-0000-4000-a000-000000000001` and
its Detail row identifier is
`detail-block:80000000-0000-4000-a000-000000000001`. Run with the owned
Simulator's hardware keyboard disabled so the software keyboard stays visible
for both sends. The test inserts two disposable ASCII rows into that fixture
only.

## Journals reselect during native momentum

The OCaml reducer issues the scroll request. Only the native List sees
whether a finger is down or the list is coasting.

Use the [isolated warm-start host](../warm-start/README.md) with 500 roots,
135 children and two graphs. Use memory-only key storage and launch with
`--fixture valid.json --support-root support-valid --application-only
--light-appearance`. For each trial start fresh, record the date heading,
first root, child 01 and `Native row 0002` positions, then tap
`Jump downward in journal`. Confirm row 0500 and flick toward the first
entry. On iPhone 17 we dragged from (200, 160) to (200, 760) in 0.18 s.

1. On the parent, wait for two matching accessibility reads 0.8 s apart
   away from the top. Tap `Journals` once and record the four positions
   after 2.5 s and 4.5 s. Repeat on the candidate.
2. Repeat on both builds, tapping `Journals` once 0.30 s after release
   without an intervening accessibility read. At both checks the candidate
   should match the settled return and preserve the three launch offsets
   from the date within 1 pt. The pinned date alone cannot prove a return.
3. Touch the list instead of tapping `Journals` at 0.30 s. Momentum should
   stop away from the top. A later tap should return to the first entry.
   A fresh drag should interrupt a pending return.
