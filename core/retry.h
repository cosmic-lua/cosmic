/*
 * A system call interrupted by a signal before it did anything fails
 * EINTR and is made again: these say so once, for every file that would
 * spell the loop out. Each is safe in a child between fork and exec.
 */

#ifndef COSMIC_RETRY_H
#define COSMIC_RETRY_H

#include <errno.h>
#include <stddef.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

/* Makes `call` again while it fails with EINTR, leaving its last result,
 * a negative one with errno set on failure, in `result`. */
#define COSMIC_RETRY(result, call) \
  do { (result) = (call); } while ((result) < 0 && errno == EINTR)

/* Writes the whole of `length` bytes at `bytes` to `fd`: 0, or the errno
 * of the write that failed (EIO for one that wrote nothing). */
static inline int cosmic_write_whole (int fd, const void *bytes,
                                      size_t length) {
  const char *at = bytes;
  while (length > 0) {
    ssize_t put;
    COSMIC_RETRY(put, write(fd, at, length));
    if (put < 0) return errno;
    if (put == 0) return EIO;
    at += put;
    length -= (size_t)put;
  }
  return 0;
}

/* Reads from `fd` until `length` bytes are at `into` or the file ends:
 * their count, below `length` only where it ended, or -1 with errno set by
 * the read that failed. */
static inline ssize_t cosmic_read_full (int fd, void *into, size_t length) {
  char *at = into;
  size_t have = 0;
  while (have < length) {
    ssize_t got;
    COSMIC_RETRY(got, read(fd, at + have, length - have));
    if (got < 0) return -1;
    if (got == 0) break;
    have += (size_t)got;
  }
  return (ssize_t)have;
}

/* Waits for the child `pid` to end, its status not wanted. */
static inline void cosmic_reap (pid_t pid) {
  int ignored;
  pid_t reaped;
  COSMIC_RETRY(reaped, waitpid(pid, &ignored, 0));
  (void)reaped;
}

#endif
