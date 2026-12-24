/*
 * Reading a small file whole: the core's own files, the stamps a start
 * checks and the /proc files a binding parses. Each opens the file
 * close-on-exec, retries a read a signal interrupted, and calls nothing of
 * Lua's, so no descriptor is left open where a caller's Lua call raises.
 */

#ifndef COSMIC_READ_H
#define COSMIC_READ_H

#include <stddef.h>
#include <sys/types.h>

/* Reads at most `room` - 1 bytes of the file at `path` into `text` and ends
 * them with a NUL: their count, or -1 with errno set. `flags` are added to
 * open(2)'s O_RDONLY | O_CLOEXEC, such as O_NOFOLLOW. A longer file is cut
 * at `room` - 1 bytes. */
ssize_t cosmic_read_small (const char *path, int flags, char *text,
                           size_t room);

#if defined(__linux__)
/* Reads the file at `path` whole into a block of the core's C heap, which
 * the caller frees, ended with a NUL, and its length without that NUL into
 * `used`: 0, or the errno that
 * refused it, ENOMEM for a block refused. Linux only: only /proc's files
 * are read whole, which have no size to ask for first. */
int cosmic_read_whole (const char *path, char **text, size_t *used);
#endif

#endif
