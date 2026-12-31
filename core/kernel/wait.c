/* How a program waits for its pipes, in a worker or a thread of its own, which
 * may block. The loop of a page may not, and waits by its events. */

#include "kernel.h"

/* How many times to look before the thread is blocked: a wake costs more than
 * ten times as much as the bytes that come meanwhile. */
enum { LOOKS = 1000 };

/* Returns the index of the first of `ends` that is ready, KERNEL_AGAIN or KERNEL_ENDED. */
static int look (int program, const int *ends, int count) {
  for (int i = 0; i < count; i++) {
    int ready = kernel_ready(program, ends[i]);
    if (ready != KERNEL_AGAIN) return ready == 0 ? i : ready;
  }
  /* With no end to ask about, whether it was ended is all there is. */
  return count == 0 && kernel_ready(program, -1) == KERNEL_ENDED ? KERNEL_ENDED : KERNEL_AGAIN;
}

int kernel_wait (int program, const int *ends, int count, double ms) {
  int found = KERNEL_AGAIN;
  for (int i = 0; i < LOOKS && found == KERNEL_AGAIN && (ms != 0 || i == 0); i++) found = look(program, ends, count);
  if (found != KERNEL_AGAIN || ms == 0) return found;
  /* One limit for the whole wait, however many wakes come. */
  double until = ms < 0 ? 0 : kernel_host_now() + ms;
  _Atomic uint32_t *stamp = kernel_stamp(program);
  kernel_rest(program, true);
  for (;;) {
    /* Before the look: a change after it moves the stamp on. */
    uint32_t was = atomic_load(stamp);
    found = look(program, ends, count);
    if (found != KERNEL_AGAIN) break;
    double left = ms < 0 ? -1 : until - kernel_host_now();
    if (ms >= 0 && left <= 0) break;
    kernel_host_block(stamp, was, left);
  }
  kernel_rest(program, false);
  return found;
}
