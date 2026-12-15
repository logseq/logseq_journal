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

`JournalBackgroundWake` assumes successful submission and excludes `No_wake` decisions. Keep this single-delivery ownership check separate from the lifecycle contract below. The Swift harness also exercises representative cancellation paths.

## Lifecycle Red/Green

JournalLifecycle models the Swift scheduler and runtime in the working tree based on 59daf01e. The scheduler, native startup and acknowledgement gate are outside the pure OCaml reducer, so the Swift harness exercises those boundaries directly.

- A delivery consumes the pending request, not a failed submission. Startup unavailable (-3 or Cocoa storage failure) carries that delivery forward at the normal 600-second cadence. Expiration before execution queries native demand if startup succeeds; expiration after failed startup uses the same decision without starting twice. Invalid or conflicting configuration does not create demand. Explicit cancellation and revocation clear outstanding demand.
- Exit represents a positive recommendation, including the provisional 600 seconds for a missing or restoring manager. It cannot clear revocation. ConfirmAuthentication represents successful account preparation for the current cancellation generation, not a manager snapshot. It does not itself submit a request.
- Rounds = 3 counts deliveries including overflow. At most one active and two total Swift jobs can exist. Expired jobs count until they return. A full owner reconciles a normal wake and acknowledges failure without allocating another job. Drain releases a slot, not a scheduling opportunity.
- Dates 1 and 2 order deadlines; 3 means absent. Offer merges the earliest outstanding date. Normal completion includes one cancellable retry after 100 ms on transient rejection before acknowledgement. The model treats the result as one offer. A transient submission failure retains that date in memory. While runnable, Swift retries after one second with exponential backoff capped at 300 seconds. A new demand supersedes the timer and its pending lookup. Explicit permission or availability denials wait for a new lifecycle decision.

SuccessfulRetry is a subset of RetrySubmission. Weak fairness **assumes** the process remains runnable and the scheduler eventually accepts an outstanding transient retry. Progress and Drain also assume executors advance and cancelled jobs retire. There is no fairness for authentication or iOS delivery, and no guarantee across suspension, process death or permanent denial. The stuck control removes autonomous retries and exposes indefinite stuttering.

The other negative controls drop an early wake (early), cache failed startup (cache), postpone demand (replace), lose failed submissions (forget), admit revoked exits (auth), retain accepted IDs (leak), or bypass admission (backlog). TLC checks acknowledgement balance, startup recovery, resource bounds, demand coverage and conditional progress. It abstracts wall time, stale lookups, account identities, callback bytes and native eligibility details. The separate single-delivery model assumes positive demand, no revocation and successful submission.

## Run

From the repository root:

```sh
python3 .agents/skills/journal-background-wake-verification/scripts/check.py
```

Requirements: macOS with Xcode command line tools, Java 11 or newer, opam/dune dependencies already prepared for this repository, and network access for the first `tla2tools` download. Set `JOURNAL_OPAM_SWITCH` when using a differently prepared switch, or `TLA2TOOLS`/`JAVA` to use existing tool binaries.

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

Move the synchronization commit forward only after confirming that the TLA+ states and actions still describe the implementation at the new commit. If they do not, update the model, this record, and the verification in the same PR. For maintenance after an unrechecked change, use `/maintain-formal-verification-skill`.
