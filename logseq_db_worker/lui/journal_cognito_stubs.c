#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/threads.h>

typedef char *(*cognito_native)(const char *);

CAMLprim value journal_cognito_native_call(value request) {
  CAMLparam1(request);
  CAMLlocal1(reply);
  char *input = strdup(String_val(request));
  char *output = NULL;
  if (input != NULL) {
    caml_release_runtime_system();
    cognito_native call = (cognito_native)dlsym(RTLD_DEFAULT, "journal_cognito_native_json");
    if (call != NULL) output = call(input);
    caml_acquire_runtime_system();
    free(input);
  }
  reply = caml_copy_string(output == NULL ? "{}" : output);
  free(output);
  CAMLreturn(reply);
}
