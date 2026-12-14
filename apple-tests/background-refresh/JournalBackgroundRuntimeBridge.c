#include "../../app/journal_background_bridge.h"

#include <assert.h>
#include <pthread.h>
#include <string.h>

static journal_background_wakeup_callback wakeup;
static journal_background_outcome_callback outcome;
static int32_t starts, pumps, expires, wake_delay = -1, expiration_delay;
static int64_t delivered, active, expired, result_id;
static int32_t result_success, result_delay;
static int reject_delivery, fail_start;
void fixture_fail_start(void) { fail_start = 1; }

int32_t journal_ocaml_background_start(
    const char *data, int32_t length, journal_background_wakeup_callback on_wakeup,
    journal_background_outcome_callback on_outcome) {
  assert(pthread_main_np());
  assert(length == 4 && memcmp(data, "LDB1", 4) == 0);
  ++starts;
  if (fail_start) { fail_start = 0; return JOURNAL_BACKGROUND_START_UNAVAILABLE; }
  wakeup = on_wakeup;
  outcome = on_outcome;
  wakeup();
  assert(pumps == 0);
  return JOURNAL_BACKGROUND_STARTED;
}

int32_t journal_ocaml_background_deliver(int64_t task_id) {
  assert(pthread_main_np() && task_id > delivered);
  delivered = task_id;
  if (reject_delivery) return 0;
  active = task_id;
  return 1;
}

int32_t journal_ocaml_background_expire(int64_t task_id) {
  assert(pthread_main_np());
  ++expires;
  expired = task_id;
  if (active != task_id) return JOURNAL_BACKGROUND_EXPIRATION_IGNORED;
  active = 0;
  return expiration_delay;
}

void journal_ocaml_background_pump(void) {
  assert(pthread_main_np());
  ++pumps;
  if (result_id > 0) {
    int64_t task_id = result_id;
    result_id = 0;
    outcome(task_id, result_success, JOURNAL_BACKGROUND_COMPLETED, result_delay);
  }
}

int32_t journal_ocaml_background_wake_delay(void) {
  assert(pthread_main_np());
  return wake_delay;
}

static void *worker_wakeup(void *ignored) {
  (void)ignored;
  wakeup();
  return NULL;
}

void fixture_queue_outcome(int64_t task_id, int32_t success, int32_t delay) {
  assert(pthread_main_np());
  if (active == task_id) active = 0;
  result_id = task_id;
  result_success = success;
  result_delay = delay;
  int32_t before = pumps;
  pthread_t thread;
  int error = pthread_create(&thread, NULL, worker_wakeup, NULL);
  assert(error == 0);
  error = pthread_join(thread, NULL);
  assert(error == 0 && pumps == before);
}

int32_t fixture_starts(void) { return starts; }
int32_t fixture_pumps(void) { return pumps; }
int32_t fixture_expires(void) { return expires; }
int64_t fixture_delivered(void) { return delivered; }
int64_t fixture_expired(void) { return expired; }
void fixture_reject_delivery(void) { reject_delivery = 1; }
void fixture_set_wake_delay(int32_t delay) { wake_delay = delay; }
void fixture_set_expiration_delay(int32_t delay) { expiration_delay = delay; }
