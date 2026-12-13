---- MODULE JournalBackgroundWake ----
EXTENDS Integers
VARIABLES foreground, foreground_exit, phase, gate, scheduler, active_source, queued_source, buffer_source, wake_reconciled, acks
vars == <<foreground, foreground_exit, phase, gate, scheduler, active_source, queued_source, buffer_source, wake_reconciled, acks>>

Phases == {"Idle", "Running", "OutcomeQueued", "OutcomeInSwift", "OutcomeConsumed", "Done"}
Gates == {"NoTask", "Pending", "Finished"}
ForegroundExits == {"NotRequested", "Requested", "Applied"}

TypeOK ==
  /\ foreground \in BOOLEAN
  /\ foreground_exit \in ForegroundExits
  /\ phase \in Phases
  /\ gate \in Gates
  /\ scheduler \in {"Disarmed", "Armed"}
  /\ active_source \in BOOLEAN
  /\ queued_source \in BOOLEAN
  /\ buffer_source \in BOOLEAN
  /\ wake_reconciled \in BOOLEAN
  /\ acks \in 0..1

Init ==
  /\ foreground = TRUE
  /\ foreground_exit = "NotRequested"
  /\ phase = "Idle"
  /\ gate = "NoTask"
  /\ scheduler = "Disarmed"
  /\ active_source = FALSE
  /\ queued_source = FALSE
  /\ buffer_source = FALSE
  /\ wake_reconciled = FALSE
  /\ acks = 0

\* The foreground path has no per-sync completion callback. Its wake-producing
\* boundary is foreground exit, where the host reads current native demand.
ForegroundExitStarts ==
  /\ foreground = TRUE
  /\ foreground_exit = "NotRequested"
  /\ foreground' = FALSE
  /\ foreground_exit' = "Requested"
  /\ UNCHANGED <<phase, gate, scheduler, active_source, queued_source, buffer_source, wake_reconciled, acks>>

ForegroundExitAppliesWake ==
  /\ foreground_exit = "Requested"
  /\ foreground_exit' = "Applied"
  /\ scheduler' = "Armed"
  /\ UNCHANGED <<foreground, phase, gate, active_source, queued_source, buffer_source, wake_reconciled, acks>>

DeliverBackgroundTask ==
  /\ phase = "Idle"
  /\ gate = "NoTask"
  /\ phase' = "Running"
  /\ gate' = "Pending"
  /\ active_source' = TRUE
  /\ queued_source' = FALSE
  /\ buffer_source' = FALSE
  /\ wake_reconciled' = FALSE
  /\ UNCHANGED <<foreground, foreground_exit, scheduler, acks>>

\* Journal_background.finish retires the live delivery and queues one outcome.
NativeProducesOutcome ==
  /\ phase = "Running"
  /\ gate = "Pending"
  /\ phase' = "OutcomeQueued"
  /\ active_source' = FALSE
  /\ queued_source' = TRUE
  /\ UNCHANGED <<foreground, foreground_exit, gate, scheduler, buffer_source, wake_reconciled, acks>>

\* The native pump consumes the OCaml queue but the Swift callback preserves the
\* outcome seconds before scheduling executor retirement.
OutcomeReachesSwiftCallback ==
  /\ phase = "OutcomeQueued"
  /\ phase' = "OutcomeInSwift"
  /\ queued_source' = FALSE
  /\ buffer_source' = TRUE
  /\ UNCHANGED <<foreground, foreground_exit, gate, scheduler, active_source, wake_reconciled, acks>>

\* Executor consumption removes the continuation waiter. The buffer must survive
\* until the adapter's completion path or a later accepted delivery retires it.
ExecutorConsumesOutcome ==
  /\ phase = "OutcomeInSwift"
  /\ phase' = "OutcomeConsumed"
  /\ UNCHANGED <<foreground, foreground_exit, gate, scheduler, active_source, queued_source, buffer_source, wake_reconciled, acks>>

\* Normal completion reconciles the owner wake before the one native acknowledgement.
NormalCompletionWins ==
  /\ phase = "OutcomeConsumed"
  /\ gate = "Pending"
  /\ phase' = "Done"
  /\ gate' = "Finished"
  /\ scheduler' = "Armed"
  /\ active_source' = FALSE
  /\ queued_source' = FALSE
  /\ buffer_source' = FALSE
  /\ wake_reconciled' = TRUE
  /\ acks' = acks + 1
  /\ UNCHANGED <<foreground, foreground_exit>>

\* Expiration synchronously recovers the same decision from whichever boundary
\* still owns it: live delivery, OCaml queue, or Swift callback buffer.
ExpirationRecoversWake ==
  /\ phase \in {"Running", "OutcomeQueued", "OutcomeInSwift", "OutcomeConsumed"}
  /\ gate = "Pending"
  /\ active_source \/ queued_source \/ buffer_source
  /\ phase' = "Done"
  /\ gate' = "Finished"
  /\ scheduler' = "Armed"
  /\ active_source' = FALSE
  /\ queued_source' = FALSE
  /\ buffer_source' = FALSE
  /\ wake_reconciled' = TRUE
  /\ acks' = acks + 1
  /\ UNCHANGED <<foreground, foreground_exit>>

\* This is the harmful implementation shape the model must prove unreachable:
\* expiration wins after every synchronous owner copy of the outcome was dropped.
ExpirationDropsWake ==
  /\ phase \in {"Running", "OutcomeQueued", "OutcomeInSwift", "OutcomeConsumed"}
  /\ gate = "Pending"
  /\ ~(active_source \/ queued_source \/ buffer_source)
  /\ phase' = "Done"
  /\ gate' = "Finished"
  /\ active_source' = FALSE
  /\ queued_source' = FALSE
  /\ buffer_source' = FALSE
  /\ wake_reconciled' = FALSE
  /\ acks' = acks + 1
  /\ UNCHANGED <<foreground, foreground_exit, scheduler>>

Done ==
  /\ gate = "Finished"
  /\ UNCHANGED vars

Next ==
  ForegroundExitStarts \/ ForegroundExitAppliesWake \/ DeliverBackgroundTask
  \/ NativeProducesOutcome \/ OutcomeReachesSwiftCallback \/ ExecutorConsumesOutcome
  \/ NormalCompletionWins \/ ExpirationRecoversWake \/ ExpirationDropsWake \/ Done

Spec == Init /\ [][Next]_vars

AckAtMostOnce == acks <= 1
ForegroundExitWakeApplied == foreground_exit = "Applied" => scheduler = "Armed"
TerminalWakeReconciled == gate = "Finished" => wake_reconciled
TerminalWakeArmed == gate = "Finished" => scheduler = "Armed"
====
