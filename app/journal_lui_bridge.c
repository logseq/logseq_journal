#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <caml/alloc.h>
#include <caml/callback.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/printexc.h>
#include <caml/signals.h>
#include <caml/startup.h>
#include <caml/threads.h>

#include "journal_background_bridge.h"

#if defined(_WIN32)
#define LUI_EXPORT __declspec(dllexport)
#else
#define LUI_EXPORT __attribute__((visibility("default")))
#endif

typedef void (*lui_patch_callback)(const char *json);
typedef void (*journal_wakeup_callback)(void);
typedef void (*journal_platform_request_callback)(const char *data,
                                                  int32_t length);

/* Main-thread entries may synchronously reenter through a patch callback.
   Each frame commits its own result AFTER callback delivery. The getter is
   immediate and operation-matched; success clears a previous failure. */
static _Thread_local int32_t failure_operation;
static _Thread_local int32_t failure_reason;
static int operation_for(const char *name) {
  if (strcmp(name,"lui_ocaml_init")==0) return 1;
  if (strcmp(name,"lui_ocaml_dispose")==0) return 2;
  if (strcmp(name,"journal_ocaml_pump")==0) return 3;
  if (strcmp(name,"journal_ocaml_platform_event")==0) return 4;
  if (strcmp(name,"journal_ocaml_platform_response")==0) return 5;
  if (strcmp(name,"journal_ocaml_platform_failure")==0) return 6;
  if (strcmp(name,"lui_ocaml_root_node")==0) return 8;
  return 7;
}
static void completed(int operation,int reason) {
  failure_operation=operation; failure_reason=reason;
}
LUI_EXPORT int32_t journal_ocaml_failure_reason(int32_t operation) {
  return operation == failure_operation ? failure_reason : 0;
}

static atomic_bool runtime_started = 0;
static lui_patch_callback patch_callback = NULL;
static journal_wakeup_callback wakeup_callback = NULL;
static journal_platform_request_callback platform_request_callback = NULL;
static _Atomic(journal_background_wakeup_callback) background_wakeup = NULL;
static journal_background_outcome_callback background_outcome = NULL;

static void report_ocaml_exception(const char *where, int reason) {
  fprintf(stderr, "journal_lui_bridge: operation=%s code=ocamlCallbackFailed reason=%d\n", where, reason);
}

static int classify_exception(value result) {
  const value *classify = caml_named_value("journal_ocaml_classify_exception");
  if (classify == NULL) return 2;
  CAMLparam0();
  CAMLlocal2(exception, classified);
  exception = Extract_exception(result);
  classified = caml_callback_exn(*classify,exception);
  int reason = 2;
  if (!Is_exception_result(classified) && Is_long(classified)) {
    int candidate = Int_val(classified);
    if ((candidate >= 5 && candidate <= 7) ||
        (candidate >= 500 && candidate <= 531) ||
        (candidate >= 600 && candidate <= 631) ||
        (candidate >= 700 && candidate <= 731)) reason = candidate;
  }
  CAMLreturnT(int,reason);
}

typedef struct {
  int accepted;
  char *json;
  lui_patch_callback callback;
  int operation;
  int reason;
} patch_response;

static patch_response pending_response(const char *name, int invalid_input) {
  patch_response response = {0,NULL,NULL,operation_for(name),invalid_input ? 4 : 1};
  return response;
}

/* Called with the runtime held. Never hand an OCaml heap pointer to the host:
   applying a patch can synchronously dispatch another event and trigger GC. */
static patch_response copy_patch(const char *where, value result) {
  patch_response response = pending_response(where,0);
  response.callback = patch_callback;
  if (Is_exception_result(result)) {
    response.reason = classify_exception(result);
    report_ocaml_exception(where, response.reason);
    return response;
  }
  size_t length = caml_string_length(result);
  if (response.callback != NULL && length != 0) {
    response.json = malloc(length + 1);
    if (response.json == NULL) {
      fprintf(stderr, "journal_lui_bridge: cannot copy patch in %s\n", where);
      response.reason = 3;
      return response;
    }
    memcpy(response.json, String_val(result), length);
    response.json[length] = '\0';
  }
  response.accepted = 1;
  response.reason = 0;
  return response;
}

/* Call only after dropping the entry's local roots. Each stack frame owns its
   response until the callback returns, including during nested host events.
   The backend finishes a batch before delivering its deferred events, so a
   nested response follows the outer batch without overwriting its bytes. */
static int release_and_deliver(patch_response response) {
  caml_enter_blocking_section();
  if (response.json != NULL) {
    response.callback(response.json);
    free(response.json);
  }
  completed(response.operation,response.reason);
  return response.accepted;
}

static value copy_bytes(const char *data, int32_t length) {
  value text = caml_alloc_string((mlsize_t)length);
  if (length > 0) memcpy(Bytes_val(text), data, (size_t)length);
  return text;
}

static char *cognito_callback(const char *name, const char *input) {
  CAMLparam0();
  CAMLlocal2(request, result);
  const value *callback = caml_named_value(name);
  if (callback == NULL) CAMLreturnT(char *, NULL);
  request = caml_copy_string(input);
  result = caml_callback_exn(*callback, request);
  if (Is_exception_result(result)) CAMLreturnT(char *, NULL);
  CAMLreturnT(char *, strdup(String_val(result)));
}

/* Called from a native background queue, outside the application patch bridge. */
LUI_EXPORT char *journal_ocaml_cognito_json(const char *input) {
  if (!runtime_started || input == NULL || !caml_c_thread_register()) return NULL;
  caml_acquire_runtime_system();
  char *output = cognito_callback("journal_ocaml_cognito_json", input);
  caml_release_runtime_system();
  caml_c_thread_unregister();
  return output;
}

/* The runtime thread can synchronously fence a cancelled browser operation.
   This callback only modifies an atomic ticket and never waits on Keychain. */
LUI_EXPORT void journal_ocaml_cognito_cancel(const char *ticket) {
  if (!runtime_started || ticket == NULL) return;
  caml_acquire_runtime_system();
  free(cognito_callback("journal_ocaml_cognito_cancel", ticket));
  caml_release_runtime_system();
}

static void enter_or_start_runtime(void) {
  if (!runtime_started) {
    char *arguments[] = {"journal_lui_ocaml", NULL};
    caml_startup(arguments);
    runtime_started = 1;
  } else {
    caml_leave_blocking_section();
  }
}

LUI_EXPORT int32_t lui_ocaml_start(
    lui_patch_callback callback,
    int32_t platform_code,
    int32_t host_code,
    const char *payload_data,
    int32_t payload_length) {
  patch_response response;
  patch_callback = callback;
  enter_or_start_runtime();

  const value *initialize = caml_named_value("lui_ocaml_init");
  if (initialize == NULL) {
    caml_enter_blocking_section();
    completed(1,1);
    return 0;
  }
  CAMLparam0();
  CAMLlocal2(payload_value, result);
  payload_value = copy_bytes(payload_data, payload_length);
  result = caml_callback3_exn(
      *initialize,
      Val_long(platform_code),
      Val_long(host_code),
      payload_value);
  response = copy_patch("lui_ocaml_init", result);
  CAMLdrop;
  return release_and_deliver(response);
}

static _Atomic(journal_background_wakeup_callback) log_finished = NULL;

CAMLprim value journal_ml_background_log_finished(value unit) {
  (void)unit;
  journal_background_wakeup_callback finished = atomic_load(&log_finished);
  if (finished != NULL) finished();
  return Val_unit;
}

LUI_EXPORT void journal_ocaml_background_log(
    const char *directory, int64_t task_id, int32_t code, int32_t detail,
    int32_t executor_start_ms, int32_t main_delay_ms, int32_t low_power, int32_t thermal,
    journal_background_wakeup_callback finished) {
  atomic_store(&log_finished, finished);
  enter_or_start_runtime();
  const value *log = caml_named_value("journal_ocaml_background_log");
  if (log == NULL) {
    finished();
  } else {
    CAMLparam0();
    CAMLlocalN(args, 8);
    args[0] = caml_copy_string(directory);
    args[1] = caml_copy_int64(task_id);
    args[2] = Val_int(code);
    args[3] = Val_int(detail);
    args[4] = Val_int(executor_start_ms);
    args[5] = Val_int(main_delay_ms);
    args[6] = Val_int(low_power);
    args[7] = Val_int(thermal);
    value result = caml_callbackN_exn(*log, 8, args);
    if (Is_exception_result(result)) {
      report_ocaml_exception("journal_ocaml_background_log", classify_exception(result));
      finished();
    }
    CAMLdrop;
  }
  caml_enter_blocking_section();
}

static int32_t start_background_locked(const char *data, int32_t length) {
  CAMLparam0();
  CAMLlocal2(payload, result);
  const value *start = caml_named_value("journal_ocaml_background_start");
  if (start == NULL) CAMLreturnT(int32_t, JOURNAL_BACKGROUND_START_UNAVAILABLE);
  payload = copy_bytes(data, length);
  result = caml_callback_exn(*start, payload);
  if (Is_exception_result(result)) {
    report_ocaml_exception("journal_ocaml_background_start", classify_exception(result));
    CAMLreturnT(int32_t, JOURNAL_BACKGROUND_START_UNAVAILABLE);
  }
  CAMLreturnT(int32_t, Int_val(result));
}

LUI_EXPORT int32_t journal_ocaml_background_start(
    const char *data, int32_t length, journal_background_wakeup_callback wakeup,
    journal_background_outcome_callback outcome) {
  if (data == NULL || length <= 0 || wakeup == NULL || outcome == NULL)
    return JOURNAL_BACKGROUND_INVALID_CONFIG;
  enter_or_start_runtime();
  int32_t result = start_background_locked(data, length);
  if (result == JOURNAL_BACKGROUND_STARTED) {
    background_outcome = outcome;
    atomic_store(&background_wakeup, wakeup);
  }
  caml_enter_blocking_section();
  if (result == JOURNAL_BACKGROUND_STARTED) wakeup();
  return result;
}

static int32_t deliver_background_locked(int64_t task_id) {
  CAMLparam0();
  CAMLlocal2(task, result);
  const value *deliver = caml_named_value("journal_ocaml_background_deliver");
  if (deliver == NULL) CAMLreturnT(int32_t, 0);
  task = caml_copy_int64(task_id);
  result = caml_callback_exn(*deliver, task);
  if (Is_exception_result(result)) {
    report_ocaml_exception("journal_ocaml_background_deliver", classify_exception(result));
    CAMLreturnT(int32_t, 0);
  }
  CAMLreturnT(int32_t, Bool_val(result));
}

LUI_EXPORT int32_t journal_ocaml_background_deliver(int64_t task_id) {
  if (background_outcome == NULL) return 0;
  caml_leave_blocking_section();
  int32_t accepted = deliver_background_locked(task_id);
  caml_enter_blocking_section();
  return accepted;
}

static int32_t expire_background_locked(int64_t task_id) {
  CAMLparam0();
  CAMLlocal2(task, result);
  const value *expire = caml_named_value("journal_ocaml_background_expire");
  if (expire == NULL) CAMLreturnT(int32_t, JOURNAL_BACKGROUND_EXPIRATION_IGNORED);
  task = caml_copy_int64(task_id);
  result = caml_callback_exn(*expire, task);
  if (Is_exception_result(result)) {
    report_ocaml_exception("journal_ocaml_background_expire", classify_exception(result));
    CAMLreturnT(int32_t, JOURNAL_BACKGROUND_EXPIRATION_IGNORED);
  }
  CAMLreturnT(int32_t, Int_val(result));
}

LUI_EXPORT int32_t journal_ocaml_background_expire(int64_t task_id) {
  if (background_outcome == NULL) return JOURNAL_BACKGROUND_EXPIRATION_IGNORED;
  caml_leave_blocking_section();
  int32_t result = expire_background_locked(task_id);
  caml_enter_blocking_section();
  return result;
}

static int32_t background_wake_delay_locked(void) {
  CAMLparam0();
  CAMLlocal1(result);
  const value *query = caml_named_value("journal_ocaml_background_wake_delay");
  if (query == NULL) CAMLreturnT(int32_t, -1);
  result = caml_callback_exn(*query, Val_unit);
  if (Is_exception_result(result)) {
    report_ocaml_exception("journal_ocaml_background_wake_delay", classify_exception(result));
    CAMLreturnT(int32_t, -1);
  }
  CAMLreturnT(int32_t, Int_val(result));
}

LUI_EXPORT int32_t journal_ocaml_background_wake_delay(void) {
  if (background_outcome == NULL) return -1;
  caml_leave_blocking_section();
  int32_t seconds = background_wake_delay_locked();
  caml_enter_blocking_section();
  return seconds;
}

struct background_outcome {
  int64_t task_id;
  int32_t success, reason, next_wake_seconds;
};

static int take_background_locked(struct background_outcome *outcome) {
  CAMLparam0();
  CAMLlocal2(result, fields);
  const value *pump = caml_named_value("journal_ocaml_background_pump");
  if (pump == NULL) CAMLreturnT(int, 0);
  result = caml_callback_exn(*pump, Val_unit);
  if (Is_exception_result(result)) {
    report_ocaml_exception("journal_ocaml_background_pump", classify_exception(result));
    CAMLreturnT(int, 0);
  }
  if (Is_long(result)) CAMLreturnT(int, 0);
  fields = Field(result, 0);
  outcome->task_id = Int64_val(Field(fields, 0));
  outcome->success = Bool_val(Field(fields, 1));
  outcome->reason = Int_val(Field(fields, 2));
  outcome->next_wake_seconds = Int_val(Field(fields, 3));
  CAMLreturnT(int, 1);
}

LUI_EXPORT void journal_ocaml_background_pump(void) {
  if (background_outcome == NULL) return;
  struct background_outcome result;
  while (1) {
    caml_leave_blocking_section();
    int available = take_background_locked(&result);
    caml_enter_blocking_section();
    if (!available) return;
    background_outcome(result.task_id, result.success, result.reason, result.next_wake_seconds);
  }
}

CAMLprim value journal_ml_background_wakeup(value unit) {
  (void)unit;
  journal_background_wakeup_callback wakeup = atomic_load(&background_wakeup);
  if (wakeup != NULL) wakeup();
  return Val_unit;
}

static int dispatch_long(const char *name, int64_t node) {
  patch_response response = pending_response(name,0);
  caml_leave_blocking_section();
  const value *dispatch = caml_named_value(name);
  if (dispatch != NULL) {
    response = copy_patch(name, caml_callback_exn(*dispatch, Val_long(node)));
  }
  return release_and_deliver(response);
}

LUI_EXPORT int32_t lui_ocaml_appear(int64_t node) {
  return dispatch_long("lui_ocaml_appear", node);
}

LUI_EXPORT int32_t lui_ocaml_press(int64_t node) {
  return dispatch_long("lui_ocaml_press", node);
}

LUI_EXPORT int32_t lui_ocaml_long_press(int64_t node) {
  return dispatch_long("lui_ocaml_long_press", node);
}

/* Root every allocated pointer argument before subsequent allocations. The
   patch callback executes only after dropping these roots and the runtime. */
static int dispatch_pointer(const char *name, int64_t node, double x, double y,
                            int32_t modifiers, int32_t button,
                            const char *target_class) {
  patch_response response = pending_response(name,target_class == NULL);
  caml_leave_blocking_section();
  const value *dispatch = caml_named_value(name);
  if (dispatch != NULL && target_class != NULL) {
    CAMLparam0();
    CAMLlocalN(arguments, 6);
    CAMLlocal1(result);
    arguments[0] = Val_long(node);
    arguments[1] = caml_copy_double(x);
    arguments[2] = caml_copy_double(y);
    arguments[3] = Val_long(modifiers);
    arguments[4] = Val_long(button);
    arguments[5] = caml_copy_string(target_class);
    result = caml_callbackN_exn(*dispatch, 6, arguments);
    response = copy_patch(name, result);
    CAMLdrop;
  }
  return release_and_deliver(response);
}

#define JOURNAL_POINTER_ENTRY(entry) \
  LUI_EXPORT int32_t entry(int64_t node, double x, double y, \
                           int32_t modifiers, int32_t button, \
                           const char *target_class) { \
    return dispatch_pointer(#entry, node, x, y, modifiers, button, target_class); \
  }

JOURNAL_POINTER_ENTRY(lui_ocaml_press_detail)
JOURNAL_POINTER_ENTRY(lui_ocaml_pointer_down)
JOURNAL_POINTER_ENTRY(lui_ocaml_pointer_up)
JOURNAL_POINTER_ENTRY(lui_ocaml_context_menu_press)

LUI_EXPORT int32_t lui_ocaml_pointer_enter(int64_t node) {
  return dispatch_long("lui_ocaml_pointer_enter", node);
}

LUI_EXPORT int32_t lui_ocaml_pointer_leave(int64_t node) {
  return dispatch_long("lui_ocaml_pointer_leave", node);
}

static int dispatch_string(const char *name, int64_t node, const char *text) {
  patch_response response = pending_response(name,text == NULL);
  caml_leave_blocking_section();
  const value *dispatch = caml_named_value(name);
  if (dispatch != NULL && text != NULL) {
    CAMLparam0();
    CAMLlocal2(text_value, callback_result);
    text_value = caml_copy_string(text);
    callback_result = caml_callback2_exn(*dispatch, Val_long(node), text_value);
    response = copy_patch(name, callback_result);
    CAMLdrop;
  }
  return release_and_deliver(response);
}

LUI_EXPORT int32_t lui_ocaml_text_changed(int64_t node, const char *text) {
  return dispatch_string("lui_ocaml_text_changed", node, text);
}

LUI_EXPORT int32_t lui_ocaml_submit(int64_t node) {
  return dispatch_long("lui_ocaml_submit", node);
}

LUI_EXPORT int32_t lui_ocaml_dismiss(int64_t node) {
  return dispatch_long("lui_ocaml_dismiss", node);
}

LUI_EXPORT int32_t lui_ocaml_double_press(int64_t node) {
  return dispatch_long("lui_ocaml_double_press", node);
}

LUI_EXPORT int32_t lui_ocaml_toggle_changed(int64_t node, int32_t checked) {
  patch_response response = pending_response("lui_ocaml_toggle_changed",0);
  caml_leave_blocking_section();
  const value *dispatch = caml_named_value("lui_ocaml_toggle_changed");
  if (dispatch != NULL) {
    response = copy_patch("lui_ocaml_toggle_changed", caml_callback2_exn(
        *dispatch, Val_long(node), Val_bool(checked)));
  }
  return release_and_deliver(response);
}

LUI_EXPORT int32_t lui_ocaml_radio_changed(int64_t node) {
  return dispatch_long("lui_ocaml_radio_changed", node);
}

LUI_EXPORT int32_t lui_ocaml_slider_changed(int64_t node, double fraction) {
  patch_response response = pending_response("lui_ocaml_slider_changed",0);
  caml_leave_blocking_section();
  const value *dispatch = caml_named_value("lui_ocaml_slider_changed");
  if (dispatch != NULL) {
    response = copy_patch("lui_ocaml_slider_changed", caml_callback2_exn(
        *dispatch, Val_long(node), caml_copy_double(fraction)));
  }
  return release_and_deliver(response);
}

LUI_EXPORT int32_t lui_ocaml_scroll_completed(int64_t node, int64_t token,
                                            const char *outcome) {
  patch_response response = pending_response("lui_ocaml_scroll_completed",outcome == NULL);
  caml_leave_blocking_section();
  const value *dispatch = caml_named_value("lui_ocaml_scroll_completed");
  if (dispatch != NULL && outcome != NULL) {
    CAMLparam0();
    CAMLlocal2(outcome_value, callback_result);
    outcome_value = caml_copy_string(outcome);
    callback_result = caml_callback3_exn(
        *dispatch, Val_long(node), Val_long(token), outcome_value);
    response = copy_patch("lui_ocaml_scroll_completed", callback_result);
    CAMLdrop;
  }
  return release_and_deliver(response);
}

LUI_EXPORT int32_t lui_ocaml_visible_range(int64_t node, int64_t first,
                                         int64_t last) {
  patch_response response = pending_response("lui_ocaml_visible_range",0);
  caml_leave_blocking_section();
  const value *dispatch = caml_named_value("lui_ocaml_visible_range");
  if (dispatch != NULL) {
    response = copy_patch("lui_ocaml_visible_range", caml_callback3_exn(
        *dispatch, Val_long(node), Val_long(first), Val_long(last)));
  }
  return release_and_deliver(response);
}

LUI_EXPORT int32_t lui_ocaml_picked(int64_t node, const char *payload) {
  return dispatch_string("lui_ocaml_picked", node, payload);
}

LUI_EXPORT int32_t lui_ocaml_virtual_rows_version(void) {
  return 1;
}

LUI_EXPORT int32_t lui_ocaml_virtual_window(int64_t node, int64_t generation,
                                          int64_t first, int64_t last,
                                          const int64_t *pins, int32_t count) {
  const char *name = "lui_ocaml_virtual_window";
  if (!runtime_started || node <= 0 || node > Max_long || generation <= 0 ||
      generation > Max_long || first < 0 || last < first || last > Max_long ||
      count < 0 || (count > 0 && pins == NULL)) {
    completed(operation_for(name),4);
    return 0;
  }
  for (int32_t index = 0; index < count; index++) {
    if (pins[index] <= 0 || pins[index] > Max_long) {
      completed(operation_for(name),4);
      return 0;
    }
  }
  patch_response response = pending_response(name,0);
  caml_leave_blocking_section();
  const value *dispatch = caml_named_value(name);
  if (dispatch != NULL) {
    CAMLparam0();
    CAMLlocal3(list, cell, result);
    CAMLlocalN(arguments, 5);
    list = Val_emptylist;
    for (int32_t index = count; index > 0; index--) {
      cell = caml_alloc_small(2,0);
      Field(cell,0) = Val_long(pins[index - 1]);
      Field(cell,1) = list;
      list = cell;
    }
    arguments[0] = Val_long(node);
    arguments[1] = Val_long(generation);
    arguments[2] = Val_long(first);
    arguments[3] = Val_long(last);
    arguments[4] = list;
    result = caml_callbackN_exn(*dispatch,5,arguments);
    response = copy_patch(name,result);
    CAMLdrop;
  }
  return release_and_deliver(response);
}

LUI_EXPORT int32_t lui_ocaml_virtual_retention_utf8(
    int64_t owner, int64_t ticket, const char *receipt, int32_t length) {
  const char *name = "lui_ocaml_virtual_retention_utf8";
  if (!runtime_started || owner <= 0 || owner > Max_long ||
      ticket <= 0 || ticket > Max_long || receipt == NULL || length < 0) {
    completed(operation_for(name), 4);
    return 0;
  }
  patch_response response = pending_response(name, 0);
  caml_leave_blocking_section();
  const value *dispatch = caml_named_value(name);
  if (dispatch != NULL) {
    CAMLparam0();
    CAMLlocal2(receipt_value, result);
    receipt_value = caml_alloc_initialized_string((mlsize_t)length, receipt);
    result = caml_callback3_exn(*dispatch, Val_long(owner), Val_long(ticket), receipt_value);
    response = copy_patch(name, result);
    CAMLdrop;
  }
  return release_and_deliver(response);
}

LUI_EXPORT int32_t lui_ocaml_stop(void) {
  patch_response response = pending_response("lui_ocaml_dispose",0);
  caml_leave_blocking_section();
  const value *dispose = caml_named_value("lui_ocaml_dispose");
  if (dispose != NULL) {
    response = copy_patch("lui_ocaml_dispose",
                        caml_callback_exn(*dispose, Val_unit));
  }
  return release_and_deliver(response);
}

LUI_EXPORT int64_t lui_ocaml_root_node(void) {
  int64_t node = 0;
  caml_leave_blocking_section();
  const value *root = caml_named_value("lui_ocaml_root_node");
  if (root != NULL) {
    value result = caml_callback_exn(*root, Val_unit);
    if (Is_exception_result(result)) {
      report_ocaml_exception("lui_ocaml_root_node", classify_exception(result));
    } else {
      node = (int64_t)Long_val(result);
    }
  }
  caml_enter_blocking_section();
  return node;
}


/* Forwards a journal extension event: node id, extension event name, and a
   JSON object of wire values decoded by the OCaml side. */
LUI_EXPORT int32_t journal_ocaml_extension_event(
    int64_t node,
    const char *name,
    const char *payload) {
  patch_response response = pending_response("journal_ocaml_extension_event",name == NULL || payload == NULL);
  caml_leave_blocking_section();
  const value *dispatch = caml_named_value("journal_ocaml_extension_event");
  if (dispatch != NULL && name != NULL && payload != NULL) {
    CAMLparam0();
    CAMLlocal3(name_value, payload_value, callback_result);
    name_value = caml_copy_string(name);
    payload_value = caml_copy_string(payload);
    callback_result = caml_callback3_exn(
        *dispatch, Val_long(node), name_value, payload_value);
    response = copy_patch("journal_ocaml_extension_event", callback_result);
    CAMLdrop;
  }
  return release_and_deliver(response);
}

/* Drains the cross-thread work queue on the app thread and flushes pending
   patches. The host schedules this on the UI thread when the wakeup callback
   fires. */
LUI_EXPORT int32_t journal_ocaml_pump(void) {
  patch_response response = pending_response("journal_ocaml_pump",0);
  caml_leave_blocking_section();
  const value *pump = caml_named_value("journal_ocaml_pump");
  if (pump != NULL) {
    response = copy_patch("journal_ocaml_pump",
                        caml_callback_exn(*pump, Val_unit));
  }
  return release_and_deliver(response);
}

static int32_t deliver_platform(const char *name, const char *data,
                                int32_t length) {
  if (length < 0 || (length > 0 && data == NULL)) { completed(operation_for(name),4); return 0; }
  int32_t accepted = 0, reason = 1;
  caml_leave_blocking_section();
  const value *handler = caml_named_value(name);
  if (handler != NULL) {
    value payload = copy_bytes(data, length);
    value result = caml_callback_exn(*handler, payload);
    if (Is_exception_result(result)) {
      reason = classify_exception(result);
      report_ocaml_exception(name, reason);
    } else {
      accepted = 1; reason = 0;
    }
  }
  caml_enter_blocking_section();
  completed(operation_for(name),reason);
  return accepted;
}

LUI_EXPORT int32_t journal_ocaml_platform_event(const char *data,
                                               int32_t length) {
  return deliver_platform("journal_ocaml_platform_event", data, length);
}

LUI_EXPORT int32_t journal_ocaml_platform_response(const char *data,
                                                  int32_t length) {
  return deliver_platform("journal_ocaml_platform_response", data, length);
}

/* The host reports a failed platform request with a finite LJF1 envelope.
   The legacy original-request form remains supported by the OCaml decoder. */
LUI_EXPORT int32_t journal_ocaml_platform_failure(const char *data,
                                                 int32_t length) {
  return deliver_platform("journal_ocaml_platform_failure", data, length);
}

LUI_EXPORT void journal_ocaml_set_wakeup_callback(
    journal_wakeup_callback callback) {
  wakeup_callback = callback;
}

LUI_EXPORT void journal_ocaml_set_platform_request_callback(
    journal_platform_request_callback callback) {
  platform_request_callback = callback;
}

CAMLprim value journal_ml_wakeup(value unit) {
  (void)unit;
  if (wakeup_callback != NULL) {
    wakeup_callback();
  }
  return Val_unit;
}

typedef int32_t (*journal_filter_commit_callback)(const char *, int32_t);
typedef int64_t (*journal_unread_cutoff_callback)(void);
typedef void (*journal_unread_update_callback)(const char *, int32_t);
static journal_unread_cutoff_callback unread_cutoff = NULL;
static journal_unread_update_callback unread_update = NULL;

LUI_EXPORT void journal_ocaml_set_unread_callbacks(
    journal_unread_cutoff_callback cutoff, journal_unread_update_callback update) {
  unread_cutoff = cutoff;
  unread_update = update;
}

CAMLprim value journal_ml_unread_cutoff(value unit) {
  (void)unit;
  return caml_copy_int64(unread_cutoff == NULL ? 0 : unread_cutoff());
}

CAMLprim value journal_ml_unread_update(value payload) {
  if (unread_update != NULL) {
    unread_update(String_val(payload), (int32_t)caml_string_length(payload));
  }
  return Val_unit;
}

static journal_filter_commit_callback filter_commit_callback = NULL;

LUI_EXPORT void journal_ocaml_set_filter_commit_callback(journal_filter_commit_callback callback) {
  filter_commit_callback = callback;
}

CAMLprim value journal_ml_commit_timeline_filter(value payload) {
  return Val_bool(filter_commit_callback != NULL && filter_commit_callback(
      (const char *)Bytes_val(payload), (int32_t)caml_string_length(payload)));
}

CAMLprim value journal_ml_platform_request(value payload) {
  if (platform_request_callback != NULL) {
    platform_request_callback(
        (const char *)Bytes_val(payload),
        (int32_t)caml_string_length(payload));
  }
  return Val_unit;
}
