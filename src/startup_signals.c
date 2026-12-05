/* Which signals were ignored when agent-box started.
 *
 * Nim's runtime changes signal dispositions while it initializes, before
 * any of our code runs: it catches SIGINT, SIGSEGV, SIGABRT, SIGFPE,
 * SIGILL and SIGBUS, and ignores SIGPIPE. So by the time we look, a
 * SIGINT ignored by our caller looks caught, and SIGPIPE looks ignored
 * whatever our caller did. A constructor runs before main(), and so
 * before Nim's initialization: record the dispositions there.
 */

#include <signal.h>
#include <stddef.h>
#include <stdint.h>

static uint64_t ignored_at_start;   /* bit N-1 for signal N */

__attribute__((constructor))
static void record_ignored_signals(void)
{
  for (int sig = 1; sig <= 64; sig++) {
    struct sigaction action;
    /* Fails, with EINVAL, for the signals the C library reserves */
    if (sigaction(sig, NULL, &action) == 0 && action.sa_handler == SIG_IGN)
      ignored_at_start |= UINT64_C(1) << (sig - 1);
  }
}

int agent_box_ignored_at_start(int sig)
{
  return sig >= 1 && sig <= 64 && ((ignored_at_start >> (sig - 1)) & 1);
}
