#ifndef JOURNAL_BACKGROUND_BRIDGE_H
#define JOURNAL_BACKGROUND_BRIDGE_H

#include <stdint.h>

enum journal_background_start_result {
  JOURNAL_BACKGROUND_STARTED = 1,
  JOURNAL_BACKGROUND_INVALID_CONFIG = -1,
  JOURNAL_BACKGROUND_CONFIG_CONFLICT = -2,
  JOURNAL_BACKGROUND_START_UNAVAILABLE = -3,
};

enum journal_background_reason {
  JOURNAL_BACKGROUND_COMPLETED = 1,
  JOURNAL_BACKGROUND_FOREGROUND_ACTIVE = 2,
  JOURNAL_BACKGROUND_AUTHENTICATION_REQUIRED = 3,
  JOURNAL_BACKGROUND_UNLOCK_REQUIRED = 4,
  JOURNAL_BACKGROUND_STORAGE_UNAVAILABLE = 5,
  JOURNAL_BACKGROUND_INELIGIBLE = 6,
  JOURNAL_BACKGROUND_SYSTEM_EXPIRED = 7,
  JOURNAL_BACKGROUND_DEADLINE_ELAPSED = 8,
  JOURNAL_BACKGROUND_REVOKED = 9,
  JOURNAL_BACKGROUND_BUSY = 10,
  JOURNAL_BACKGROUND_WORKER_UNAVAILABLE = 11,
  JOURNAL_BACKGROUND_LOCAL_RESTORE_FAILED = 12,
};

typedef void (*journal_background_wakeup_callback)(void);
typedef void (*journal_background_outcome_callback)(
    int64_t task_id, int32_t success, int32_t reason, int32_t next_wake_seconds);

/* Use the same serialized main thread as lui_ocaml_start. Start accepts its
   startup payload and never mounts a root. Callbacks must live for the process.
   Wakeups can occur from any thread and must only schedule a pump. The outcome
   runs on the host thread outside the OCaml runtime lock. A negative
   next_wake_seconds cancels pending demand. */
int32_t journal_ocaml_background_start(
    const char *data, int32_t length, journal_background_wakeup_callback wakeup,
    journal_background_outcome_callback outcome);

/* Deliver a positive increasing per-process task ID after successful start.
   OCaml samples the monotonic clock and owns the deadline. Returns 1 for an
   accepted delivery, which queues exactly one outcome, or 0 for a
   duplicate/stale ID or bridge failure. */
int32_t journal_ocaml_background_deliver(int64_t task_id);

enum journal_background_expiration_result {
  JOURNAL_BACKGROUND_EXPIRATION_CANCEL_WAKE = -1,
  JOURNAL_BACKGROUND_EXPIRATION_IGNORED = -2,
};

/* Synchronously returns the retry delay (seconds) or CANCEL_WAKE for the live
   delivery or its still-queued outcome. IGNORED means there is neither a
   matching live delivery nor a queued outcome. iOS expiration cannot await the
   outcome queue before acknowledging the system task. An accepted delivery
   still queues one outcome for executor retirement and audit. */
int32_t journal_ocaml_background_expire(int64_t task_id);
void journal_ocaml_background_pump(void);

/* Synchronous foreground-exit demand on the serialized host thread.
   Returns an OCaml-owned delay in seconds or a negative value for no wake.
   Reads the latest observed worker state without starting the runtime,
   pumping events, accessing credentials, or invoking the outcome callback.
   Use the normal pump separately to observe queued state updates.
   Delivered tasks still check eligibility. */
int32_t journal_ocaml_background_wake_delay(void);

/* Main thread, including before headless startup. Task zero denotes scheduler
   events. Positive codes preserve journal_background_reason and its wake delay,
   negative codes describe native events. For submission failure, detail is the
   BGTaskScheduler error code, for submission the earliest delay in seconds.
   Expiration detail is elapsed ms from delivery to callback. Executor start
   is relative to delivery (-1 if not started at callback), main delay is
   relative to callback. Trigger and expiration sample low power (0/1) and
   NSProcessInfoThermalState. Unused fields are -1.
   Supply one process-wide, thread-safe callback
   for all writes. It runs once per attempt, including on failure. */
void journal_ocaml_background_log(
    const char *directory, int64_t task_id, int32_t code, int32_t detail,
    int32_t executor_start_ms, int32_t main_delay_ms, int32_t low_power, int32_t thermal,
    journal_background_wakeup_callback finished);

#endif
