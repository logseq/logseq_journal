---- MODULE JournalLifecycle ----
EXTENDS Naturals, FiniteSets
CONSTANTS Rounds, Fault
VARIABLES phase, task, acks, startup, accepted, draining, pending, retry, owed, revoked
vars == <<phase, task, acks, startup, accepted, draining, pending, retry, owed, revoked>>
owner == <<phase, task, acks, startup, accepted, draining>>
wake == <<pending, retry, owed, revoked>>
None == 3
Earlier(left, right) == IF left < right THEN left ELSE right
Dates == 1..2
Native == {"live", "queued", "buffered", "consumed", "lookup"}
Active == Native \cup {"installed", "unavailable"}

Init ==
  /\ phase = "idle" /\ task = 0 /\ acks = 0 /\ startup = "cold"
  /\ accepted = {} /\ draining = {}
  /\ pending = None /\ retry = None /\ owed = None /\ revoked = FALSE

Offer(date) ==
  LET target == IF Fault = "replace" THEN date ELSE Earlier(date, Earlier(pending, retry))
  IN /\ owed' = Earlier(owed, date)
     /\ \/ /\ pending' = target /\ retry' = None
        \/ /\ target # pending /\ pending' = pending
           /\ retry' = IF Fault = "forget" THEN None ELSE target

Exit ==
  /\ ~revoked \/ Fault = "auth"
  /\ UNCHANGED <<owner, revoked>>
  /\ \E date \in Dates : Offer(date)

ConfirmAuthentication ==
  /\ revoked /\ revoked' = FALSE
  /\ UNCHANGED <<owner, pending, retry, owed>>

Clear == pending' = None /\ retry' = None /\ owed' = None
Deliver ==
  /\ ~revoked /\ phase = "idle" /\ pending # None /\ task < Rounds
  /\ task' = task + 1
  /\ UNCHANGED <<startup, accepted, draining, revoked>>
  /\ IF Cardinality(draining) < 2 \/ Fault = "backlog"
     THEN /\ phase' = "installed" /\ UNCHANGED <<acks, retry>>
          /\ pending' = None /\ owed' = retry
     ELSE /\ phase' = "idle" /\ acks' = acks + 1
          /\ owed' = Earlier(2, retry)
          /\ \/ /\ pending' = owed' /\ retry' = None
             \/ /\ pending' = None /\ retry' = owed'

StartupFails ==
  /\ phase = "installed" /\ startup = "cold"
  /\ startup' = IF Fault = "cache" THEN "failed" ELSE "cold"
  /\ phase' = "unavailable"
  /\ UNCHANGED <<task, acks, accepted, draining, wake>>

Start ==
  /\ phase = "installed"
  /\ IF startup = "failed"
     THEN /\ phase' = "cachedFailure" /\ UNCHANGED <<startup, accepted>>
     ELSE /\ phase' = "live" /\ startup' = "ready" /\ accepted' = accepted \cup {task}
  /\ UNCHANGED <<task, acks, draining, wake>>

Advance ==
  /\ phase \in Native \ {"lookup"}
  /\ phase' = CASE phase = "live" -> "queued"
                 [] phase = "queued" -> "buffered"
                 [] phase = "buffered" -> "consumed"
                 [] phase = "consumed" -> "lookup"
  /\ UNCHANGED <<task, acks, startup, accepted, draining, wake>>

Finish ==
  /\ phase \in Active /\ phase' = "idle" /\ acks' = acks + 1
  /\ accepted' = IF Fault = "leak" THEN accepted ELSE accepted \ {task}
  /\ UNCHANGED <<task, startup>>

Expire ==
  /\ Finish /\ draining' = draining \cup {task} /\ UNCHANGED revoked
  /\ IF phase \in {"installed", "unavailable"} /\ Fault = "early"
     THEN /\ owed' = Earlier(owed, 2) /\ UNCHANGED <<pending, retry>>
     ELSE Offer(IF phase = "live" THEN 1 ELSE 2)

Complete ==
  /\ phase \in {"lookup", "unavailable"}
  /\ Finish /\ UNCHANGED <<draining, revoked>>
  /\ Offer(2)

InvalidConfiguration ==
  /\ phase = "installed" /\ startup = "cold"
  /\ Finish /\ UNCHANGED <<draining, wake>>

Cancel ==
  /\ phase \in Native /\ Finish /\ Clear /\ UNCHANGED <<draining, revoked>>

Revoke ==
  /\ revoked' = TRUE /\ Clear
  /\ \/ /\ phase = "idle" /\ UNCHANGED owner
     \/ /\ Finish /\ draining' = draining \cup {task}

Drain ==
  /\ \E old \in draining : draining' = draining \ {old}
  /\ UNCHANGED <<phase, task, acks, startup, accepted, wake>>

RetrySubmission ==
  /\ retry # None /\ ~revoked /\ Fault # "stuck"
  /\ UNCHANGED <<owner, revoked>>
  /\ Offer(retry)

SuccessfulRetry == RetrySubmission /\ retry' = None

Progress == StartupFails \/ Start \/ Advance \/ Complete
Next == Exit \/ ConfirmAuthentication \/ Deliver \/ StartupFails \/ Start \/ Advance
        \/ Complete \/ Expire \/ Revoke \/ Drain \/ InvalidConfiguration \/ Cancel \/ RetrySubmission
Spec == Init /\ [][Next]_vars /\ WF_vars(Progress) /\ WF_vars(Drain)
        /\ WF_vars(SuccessfulRetry)

TypeOK ==
  /\ phase \in Active \cup {"idle", "cachedFailure"}
  /\ startup \in {"cold", "ready", "failed"}
  /\ task \in 0..Rounds /\ acks \in 0..Rounds
  /\ accepted \subseteq 1..task /\ draining \subseteq 1..task
  /\ revoked \in BOOLEAN /\ {pending, retry, owed} \subseteq 1..None
AckBalance == task = acks + (IF phase = "idle" THEN 0 ELSE 1)
StartupRecoverable == phase # "cachedFailure"
ResourceBound == Cardinality(accepted) <= 1 /\ Cardinality(draining) + (task - acks) <= 2
DemandCovered == Earlier(pending, retry) = owed /\ (revoked => owed = None)
EventuallyAck == (task > acks) ~> (task = acks)
EventuallyReconciled == (retry # None) ~> (retry = None)
EventuallyRetired == (draining # {}) ~> (draining = {})
====
