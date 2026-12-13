---
name: journal-background-wake-verification
description: Verify Journal foreground-exit and background wake reconciliation after sync execution, especially expiration/outcome races. Use when changing background refresh scheduling, headless background outcomes, or their native bridge.
---

# Journal Background Wake Verification

Use this skill before changing code that can affect whether Journal leaves a future `BGAppRefreshTask` armed after foreground exit or after a headless background sync delivery.

## Verified property

For every wake-producing background sync execution, the owner-selected wake decision must be reconciled with the scheduler before the single native task completion is acknowledged. In particular, expiration must not drop the decision when it races any of these ordering boundaries:

1. the live OCaml delivery;
2. the OCaml outcome queue;
3. the Swift outcome callback buffer;
4. executor consumption before the adapter completion path runs.

Foreground sync has no discrete per-completion callback in the current architecture: the foreground WebSocket session remains live after reaching `Current`. The well-defined foreground boundary verified here is foreground exit, where `JournalRuntimeHost` retires foreground execution and `JournalBackgroundRuntime.requestOnForegroundExit` reads current native wake demand. The property for that boundary is that applying foreground exit arms the scheduler when native demand is positive.

`No_wake` cancellation semantics for authentication, unlock, ineligibility and revocation are outside the TLA+ model. The Swift harness still exercises representative cancellation paths. Scheduler submission errors and iOS's decision about when or whether to deliver an armed request are outside scope; the model assumes `BGTaskScheduler.submit` succeeds when called.

## Run

From the repository root:

```sh
python3 .agents/skills/journal-background-wake-verification/scripts/check.py
```

The command runs three checks:

- TLC over `tla/JournalBackgroundWake.tla`, exhaustively checking one foreground exit and one background delivery through every ordering of the modeled ownership handoff. The model has 18 distinct states at the current abstraction.
- `test/journal_background_test.exe`, proving the OCaml controller preserves a queued outcome's wake decision for expiration without consuming the outcome.
- `tool/test_swiftui_services.py`, compiling the real Swift adapter/runtime against the isolated native fixture. Its `stale` and `consumed-stale` scenarios cover the queued/callback/consumed outcome races, and `outcomes` covers foreground-exit wake requests.

Requirements: macOS with Xcode command line tools, Java 11 or newer, opam/dune dependencies already prepared for this repository, and network access only for the first pinned `tla2tools` download. The script uses a SHA-256-pinned copy of the TLA+ tools v1.7.4 distribution. In a linked worktree it tries the main checkout's `_opam` switch automatically; set `JOURNAL_OPAM_SWITCH` when using a differently prepared switch, or `TLA2TOOLS`/`JAVA` to use existing tool binaries.

## Reading a failure

- A Swift or OCaml harness failure is a real implementation regression at the covered boundary unless the test fixture itself was intentionally changed.
- A TLC invariant violation means the modeled ownership handoff can drop or double-apply wake reconciliation. Read the result with the pstack `/statechart` skill; it renders the shortest counterexample path in the model's state words. Do not weaken `TerminalWakeReconciled`, `TerminalWakeArmed`, `ForegroundExitWakeApplied`, or `AckAtMostOnce` to make the model pass.
- If the model no longer resembles intentional implementation ordering, treat the model as stale rather than the code as wrong. Update the model and this skill in the same change, then rerun this check.

## Coverage and synchronization record

Last confirmed source commit for the covered implementation: `9d1152a55d902ea8c0815b663be0adb1350c0f6d`.

Covered implementation and harness files:

- `swift/JournalRuntimeHost.swift` — foreground-exit wake request hook.
- `swift/JournalBackgroundRefresh.swift` — completion gate, scheduler reconciliation, expiration application and revocation.
- `swift/JournalBackgroundRuntime.swift` — native delivery acceptance, outcome callback buffer, expiration lookup and executor continuation handoff.
- `logseq_db_worker/lui/journal_background.ml` — delivery lifecycle, outcome production, queued outcome lookup and expiration decisions.
- `app/journal_background_bridge.h` — native expiration contract.
- `apple-tests/background-refresh/JournalBackgroundRuntimeTests.swift` and `JournalBackgroundRuntimeBridge.c` — implementation-level ordering harness.
- `test/journal_background_test.ml` — OCaml outcome/expiration harness.
- `tool/test_swiftui_services.py` — executable harness entry point.

When any covered file changes, run this skill. Move the synchronization commit forward only after confirming that the TLA+ states and actions still describe the implementation at the new commit. If they do not, update the model, this record, and the verification in the same PR. For maintenance after an unrechecked change, use `/maintain-formal-verification-skill`.
