/* The host of core/kernel/kernel.h for threads: a lock and a condition for all
 * words that a thread is blocked at. */
#define _POSIX_C_SOURCE 200809L

#include "kernel.h"

#include <pthread.h>
#include <time.h>

/* A condition of macOS waits by no clock but the one that people set, so a
 * wait is cut into parts, and kernel_wait() looks at its own clock after each. */
#ifndef PART_MS
#define PART_MS 1000.0
#endif

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;

void kernel_host_wake (_Atomic uint32_t *at) {
  (void)at;
  /* With the lock, no thread is between its look and its wait. */
  pthread_mutex_lock(&lock);
  pthread_cond_broadcast(&changed);
  pthread_mutex_unlock(&lock);
}

void kernel_host_block (_Atomic uint32_t *at, uint32_t was, double ms) {
  struct timespec until;
  clock_gettime(CLOCK_REALTIME, &until);
  long long ns = until.tv_nsec + (long long)((ms < 0 || ms > PART_MS ? PART_MS : ms) * 1e6);
  until.tv_sec += (time_t)(ns / 1000000000);
  until.tv_nsec = (long)(ns % 1000000000);
  pthread_mutex_lock(&lock);
  if (atomic_load(at) == was) pthread_cond_timedwait(&changed, &lock, &until);
  pthread_mutex_unlock(&lock);
}

double kernel_host_now (void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (double)now.tv_sec * 1e3 + (double)now.tv_nsec / 1e6;
}
