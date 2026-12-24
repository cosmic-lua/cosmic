/* Whether a wait gives the thread back in place of holding it. */

#ifndef COSMIC_WAIT_H
#define COSMIC_WAIT_H

#include <poll.h>
#include <stdbool.h>
#include <stdint.h>

#include "lua.h"

/* Called by a call of the syscall table about to wait for `fds`, or for
 * `timeout_ns` alone (-1 for no limit). True where the program's thread is
 * the host's to give back, as in a web page: the call then yields, and is
 * resumed once a descriptor is ready or the time has passed, or sooner.
 * Everywhere else it is false, and the call waits itself. */
#if defined(__wasm__)
/* A descriptor's number that no file has, and that `poll` finds never ready:
 * what a guard over signals waits on, where no signal comes. */
#define COSMIC_NEVER_READY 0x7fffffff

bool cosmic_wait_parks (lua_State *L, struct pollfd *fds, nfds_t count, int64_t timeout_ns);
#else
static inline bool cosmic_wait_parks (lua_State *L, struct pollfd *fds, nfds_t count, int64_t timeout_ns) {
  (void)L;
  (void)fds;
  (void)count;
  (void)timeout_ns;
  return false;
}
#endif

#endif
