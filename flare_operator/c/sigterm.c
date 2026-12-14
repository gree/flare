/* A clean SIGTERM of the operator is recorded, not acted on in the handler:
   the handler only sets a flag (async-signal-safe); the Lean side polls it
   at its safe boundaries (FlareOperator/Operator/Sigterm.lean). */
#include <lean/lean.h>
#include <signal.h>
#include <string.h>

static volatile sig_atomic_t flare_sigterm_flag = 0;

static void flare_sigterm_handler(int sig) {
  (void)sig;
  flare_sigterm_flag = 1;
}

LEAN_EXPORT lean_obj_res flare_sigterm_install(lean_obj_arg w) {
  (void)w;
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = flare_sigterm_handler;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = SA_RESTART;
  sigaction(SIGTERM, &sa, NULL);
  return lean_io_result_mk_ok(lean_box(0));
}

LEAN_EXPORT lean_obj_res flare_sigterm_requested(lean_obj_arg w) {
  (void)w;
  return lean_io_result_mk_ok(lean_box(flare_sigterm_flag ? 1 : 0));
}
