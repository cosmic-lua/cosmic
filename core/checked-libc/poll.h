/* The checked core's <poll.h>: musl's, then `poll` fortified
 * (cosmic_fortify.h). */
#include_next <poll.h>
#include "cosmic_fortify.h"
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_POLL_H)
#define COSMIC_CHECKED_LIBC_POLL_H
#ifdef COSMIC_FORTIFY
int cosmic_libc_poll (struct pollfd *, nfds_t, int) __asm__("poll");
COSMIC_FORTIFY_FN int poll (struct pollfd *const fds COSMIC_MEMBER_SIZED, nfds_t count, int timeout) {
  if (count > COSMIC_MEMBER_SIZE(fds) / sizeof *fds) __chk_fail();
  return cosmic_libc_poll(fds, count, timeout);
}
#endif
#endif
