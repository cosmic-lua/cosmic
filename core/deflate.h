/* The core's own deflate (RFC 1951) compressor: bytes in, a raw deflate
 * stream out. The zlib and gzip framing around one is core/compress.c's. */

#ifndef COSMIC_DEFLATE_H
#define COSMIC_DEFLATE_H

#include <stdbool.h>
#include <stddef.h>

/* What a call leaves behind: bytes held back for a better choice, all of
 * them given out up to a byte's edge, or the stream's end. */
typedef enum {
  COSMIC_DEFLATE_MORE,
  COSMIC_DEFLATE_FLUSH,
  COSMIC_DEFLATE_FINISH,
} cosmic_deflate_mode;

/* Takes a piece of the stream; false when it cannot, which ends the
 * stream. */
typedef bool cosmic_deflate_sink (void *user, const void *data, size_t len);

typedef struct cosmic_deflater cosmic_deflater;

/* How many bytes a compressor is. It owns nothing outside them, so the
 * caller makes the block and frees it. */
size_t cosmic_deflater_size (void);

/* Starts a stream in `d`, whatever it held before, at `level`, 1 to 9, with
 * no match further back than 1 << `window_bits`, 9 to 15, bytes. */
void cosmic_deflate_start (cosmic_deflater *d, int level, int window_bits);

/* Compresses the `len` bytes at `data`, giving `sink` what is ready. The
 * stream's bytes are the same however its input was split; only where it
 * was flushed counts. Returns false once `sink` has. */
bool cosmic_deflate_write (cosmic_deflater *d, const void *data, size_t len,
                           cosmic_deflate_mode mode, cosmic_deflate_sink *sink,
                           void *user);

#endif
