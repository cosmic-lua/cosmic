/* The core's own xz compressor: bytes in, one .xz stream out. */

#ifndef COSMIC_XZ_H
#define COSMIC_XZ_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct cosmic_xz cosmic_xz;

/* Takes a piece of the stream; false when it cannot, which ends the
 * stream. */
typedef bool cosmic_xz_sink (void *user, const void *data, size_t len);

/* The most input of a stream whose length is not known. */
#define COSMIC_XZ_ANY UINT64_MAX

/* How many bytes a compressor of `level`, 1 to 9, is, for at most `most`
 * bytes of input: 11 to 12 for each of the window, and half a megabyte. The
 * window is as large as the `xz` command's at that level, or the least power
 * of two that holds the input where that is less, from 64 KiB on. It owns
 * nothing outside them. */
size_t cosmic_xz_size (int level, uint64_t most);

/* Starts a stream in `z`: a block of that size, all zero, aligned as
 * malloc's are. */
void cosmic_xz_start (cosmic_xz *z, int level, uint64_t most);

/* Compresses the `len` bytes at `data`, giving `sink` what is ready, and
 * with `finish` the stream's end. The stream's bytes are the same however
 * its input was split. Returns false once `sink` has. */
bool cosmic_xz_write (cosmic_xz *z, const void *data, size_t len, bool finish,
                      cosmic_xz_sink *sink, void *user);

#endif
