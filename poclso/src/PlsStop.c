/* PlsStop.c - PlsStop.Mod's part in C: catches SIGHUP as StopRequests.c
   catches SIGINT and SIGTERM, once (SA_RESETHAND), with system calls
   restarted (D4.4h). The handler only sets a flag; no Oberon runs in it. */

#include <signal.h>
#include <stdint.h>
#include <string.h>

static volatile sig_atomic_t hung_up = 0;

static void caught(int number)
{
  (void)number;
  hung_up = 1;
}

void plsstop_catch_hang_up(void)
{
  struct sigaction action, old;
  if (sigaction(SIGHUP, 0, &old) == 0 && old.sa_handler == SIG_IGN)
    return;   /* nohup: left ignored */
  memset(&action, 0, sizeof action);
  action.sa_handler = caught;
  sigemptyset(&action.sa_mask);
  sigaddset(&action.sa_mask, SIGINT);
  sigaddset(&action.sa_mask, SIGTERM);
  sigaddset(&action.sa_mask, SIGHUP);
  action.sa_flags = SA_RESTART | SA_RESETHAND;
  sigaction(SIGHUP, &action, 0);
}

int32_t plsstop_hung_up(void)
{
  return hung_up;
}
