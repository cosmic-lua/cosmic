/* The core's own bzip2 compressor: bytes in, one .bz2 stream out. */

#ifndef COSMIC_BZIP2_H
#define COSMIC_BZIP2_H

#include <stdbool.h>
#include <stddef.h>

typedef struct cosmic_bzip2 cosmic_bzip2;

/* Takes a piece of the stream; false when it cannot, which ends the
 * stream. */
typedef bool cosmic_bzip2_sink (void *user, const void *data, size_t len);

/* How many bytes a compressor of `level`, 1 to 9, is: about 1 MB for each,
 * whatever its input. It owns nothing outside them. */
size_t cosmic_bzip2_size (int level);

/* Starts a stream in `z`, a block of that size, aligned as malloc's are. */
void cosmic_bzip2_start (cosmic_bzip2 *z, int level);

/* Compresses the `len` bytes at `data`, giving `sink` what is ready, and
 * with `finish` the stream's end. The stream's bytes are the same however
 * its input was split. Returns false once `sink` has. */
bool cosmic_bzip2_write (cosmic_bzip2 *z, const void *data, size_t len,
                         bool finish, cosmic_bzip2_sink *sink, void *user);

#endif
