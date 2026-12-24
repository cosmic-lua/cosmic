/*
** unzstd: decode one range of a file as one zstd frame onto standard output.
**
**   unzstd <fd> <offset> <stored> <length> > bytes
**
** <fd> is an inherited descriptor, 3 to 9, open on a regular file (the
** portable artifact the launcher holds). The program reads the <stored>
** bytes at <offset> with pread(2), which neither uses nor moves the
** descriptor's file offset, and writes the <length> bytes they decode to.
** All four are decimal and are held to their range: a descriptor outside 3
** to 9 or not on a regular file, a number that does not fit 63 bits, a
** <length> of zero, a <length> or <stored> over COSMIC_UNZSTD_MAX_LENGTH, and
** an offset and a stored length whose sum does not fit are refused.
**
** The range must hold exactly one zstd frame, and nothing after it: not
** a second frame, a skippable frame or any other byte. The frame must
** declare its content size, equal to <length>, and carry a checksum, which
** the decoder verifies; its window must be within COSMIC_UNZSTD_WINDOW_LOG
** (core/unzstd.h). The frame is decoded whole in memory and written only
** once it has been verified, so a range that is refused writes nothing. It
** is bounded in memory: neither the range nor <length> may be over
** COSMIC_UNZSTD_MAX_LENGTH, and the frame must declare <length> before the
** output is allocated.
**
** Any failure ends in a one-line message on standard error and a nonzero
** status: 1 the range is not the frame the arguments name (including a
** range that runs past the end of the file), 2 usage, 3 a failed read,
** write or allocation. The caller still checks the size and digest of what
** was written, which this program does not replace.
**
** Only libzstd's decoder and libc are used, so the program links static
** against musl and against libSystem on macOS. It is not part of the core:
** it is built apart, for each target at the architecture's baseline CPU.
*/

#define _POSIX_C_SOURCE 200809L
#define ZSTD_STATIC_LINKING_ONLY

#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include <zstd.h>

#include "unzstd.h"

#define STATUS_DATA 1
#define STATUS_USAGE 2
#define STATUS_IO 3

static void say (const char *text) {
  size_t left = strlen(text);
  while (left > 0) {
    ssize_t n = write(STDERR_FILENO, text, left);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return;
    text += n;
    left -= (size_t)n;
  }
}

static _Noreturn void die (int status, const char *what, const char *detail) {
  say("unzstd: ");
  say(what);
  if (detail != NULL) {
    say(": ");
    say(detail);
  }
  say("\n");
  _exit(status);
}

/* The decimal number `text` names, or dies: digits only, no sign or
** space, and at most `limit`. */
static uint64_t parse_number (const char *text, uint64_t limit, const char *name) {
  uint64_t value = 0;
  if (*text == '\0') die(STATUS_USAGE, name, "is empty");
  for (; *text != '\0'; text++) {
    if (*text < '0' || *text > '9') die(STATUS_USAGE, name, "is not a decimal number");
    uint64_t digit = (uint64_t)(*text - '0');
    if (digit > limit || value > (limit - digit) / 10) die(STATUS_USAGE, name, "is out of range");
    value = value * 10 + digit;
  }
  return value;
}

static void write_all (const unsigned char *data, size_t size) {
  while (size > 0) {
    ssize_t n = write(STDOUT_FILENO, data, size);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) die(STATUS_IO, "cannot write the output", strerror(errno));
    data += n;
    size -= (size_t)n;
  }
}

/* The `size` bytes of `fd` at `offset`, in memory of their own, or dies. */
static unsigned char *read_range (int fd, uint64_t offset, size_t size) {
  unsigned char *into = malloc(size);
  if (into == NULL) die(STATUS_IO, "no memory for the input", NULL);
  size_t have = 0;
  while (have < size) {
    ssize_t n = pread(fd, into + have, size - have, (off_t)(offset + have));
    if (n < 0 && errno == EINTR) continue;
    if (n < 0) die(STATUS_IO, "cannot read the input", strerror(errno));
    if (n == 0) die(STATUS_DATA, "the file ends inside the stored range", NULL);
    have += (size_t)n;
  }
  return into;
}

/* Dies unless the `size` bytes at `frame` are the one whole frame this
** program decodes to `length` bytes. */
static void check_frame (const unsigned char *frame, size_t size, uint64_t length) {
  ZSTD_FrameHeader header;
  size_t needed = ZSTD_getFrameHeader(&header, frame, size);
  if (ZSTD_isError(needed)) die(STATUS_DATA, "bad frame header", ZSTD_getErrorName(needed));
  if (needed != 0) die(STATUS_DATA, "truncated frame header", NULL);
  if (header.frameType != ZSTD_frame) die(STATUS_DATA, "a skippable frame", NULL);
  if (header.frameContentSize != length)
    die(STATUS_DATA, "the frame does not declare the content size the length names", NULL);
  if (!header.checksumFlag) die(STATUS_DATA, "the frame has no checksum", NULL);
  if (header.windowSize > ((unsigned long long)1 << COSMIC_UNZSTD_WINDOW_LOG))
    die(STATUS_DATA, "the frame's window is too large", NULL);
  /* ZSTD_decompress would decode every frame it is given. */
  size_t whole = ZSTD_findFrameCompressedSize(frame, size);
  if (ZSTD_isError(whole)) die(STATUS_DATA, "truncated or corrupt frame", ZSTD_getErrorName(whole));
  if (whole != size) die(STATUS_DATA, "bytes after the frame", NULL);
}

int main (int argc, char **argv) {
  if (argc != 5) die(STATUS_USAGE, "usage: unzstd <fd> <offset> <stored> <length> > bytes", NULL);
  int fd = (int)parse_number(argv[1], 9, "the descriptor");
  if (fd < 3) die(STATUS_USAGE, "the descriptor", "is not 3 to 9");
  uint64_t offset = parse_number(argv[2], (uint64_t)INT64_MAX, "the offset");
  uint64_t stored = parse_number(argv[3], COSMIC_UNZSTD_MAX_LENGTH, "the stored length");
  uint64_t length = parse_number(argv[4], (uint64_t)INT64_MAX, "the length");
  if (stored > (uint64_t)INT64_MAX - offset) die(STATUS_USAGE, "the stored range", "is out of range");
  if (length == 0 || length > COSMIC_UNZSTD_MAX_LENGTH) die(STATUS_USAGE, "the length", "is out of range");
  if (stored == 0) die(STATUS_DATA, "the stored range is empty", NULL);
  struct stat info;
  if (fstat(fd, &info) != 0) die(STATUS_IO, "cannot examine the descriptor", strerror(errno));
  if (!S_ISREG(info.st_mode)) die(STATUS_USAGE, "the descriptor", "is not a regular file");

  if (offset + stored > (uint64_t)info.st_size)
    die(STATUS_DATA, "the file ends inside the stored range", NULL);

  unsigned char *frame = read_range(fd, offset, (size_t)stored);
  check_frame(frame, (size_t)stored, length);
  unsigned char *out = malloc((size_t)length);
  if (out == NULL) die(STATUS_IO, "no memory for the output", NULL);
  size_t got = ZSTD_decompress(out, (size_t)length, frame, (size_t)stored);
  if (ZSTD_getErrorCode(got) == ZSTD_error_memory_allocation)
    die(STATUS_IO, "no memory for the decoder", NULL);
  if (ZSTD_isError(got)) die(STATUS_DATA, "corrupt frame", ZSTD_getErrorName(got));
  if (got != length) die(STATUS_DATA, "the frame decodes to less than the length", NULL);
  write_all(out, (size_t)length);
  if (close(STDOUT_FILENO) != 0) die(STATUS_IO, "cannot finish the output", strerror(errno));
  return 0;
}
