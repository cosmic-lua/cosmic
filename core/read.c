/* Reading a small file whole (core/read.h). */

/* O_CLOEXEC is POSIX.1-2008, which <fcntl.h> declares only when asked. */
#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE

#include "read.h"

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <unistd.h>

#include "memory.h"

ssize_t cosmic_read_small (const char *path, int flags, char *text,
                           size_t room) {
  if (room == 0) {
    errno = EINVAL;
    return -1;
  }
  int fd = open(path, O_RDONLY | O_CLOEXEC | flags);
  if (fd < 0) return -1;
  size_t have = 0;
  while (have < room - 1) {
    ssize_t got = read(fd, text + have, room - 1 - have);
    if (got < 0 && errno == EINTR) continue;
    if (got < 0) {
      int failure = errno;
      close(fd);
      errno = failure;
      return -1;
    }
    if (got == 0) break;
    have += (size_t)got;
  }
  close(fd);
  text[have] = '\0';
  return (ssize_t)have;
}

#if defined(__linux__)
int cosmic_read_whole (const char *path, char **text, size_t *used) {
  *text = NULL;
  *used = 0;
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return errno;
  size_t room = 4096, have = 0;
  char *block = cosmic_malloc(room);
  int failure = block == NULL ? ENOMEM : 0;
  while (failure == 0) {
    if (have == room) {
      char *grown = room > SIZE_MAX / 2 ? NULL : cosmic_realloc(block, room * 2);
      if (grown == NULL) {
        failure = ENOMEM;
        break;
      }
      block = grown;
      room *= 2;
    }
    ssize_t got = read(fd, block + have, room - have);
    if (got < 0 && errno == EINTR) continue;
    if (got < 0) failure = errno;
    if (got <= 0) break;
    have += (size_t)got;
  }
  close(fd);
  if (failure != 0) {
    cosmic_free(block);
    return failure;
  }
  *text = block;
  *used = have;
  return 0;
}
#endif
