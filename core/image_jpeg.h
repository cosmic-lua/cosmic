/* Pixels written as a JPEG, for core/image.c. */

#ifndef COSMIC_IMAGE_JPEG_H
#define COSMIC_IMAGE_JPEG_H

#include <stddef.h>

/* The most pixels a side of a JPEG may have. */
#define COSMIC_JPEG_MAX_SIDE 65535

/* The `w` by `h` pixels at `rgba`, four bytes each, as a baseline JPEG of
 * `quality` 1 to 100, over white where they are not opaque. No side is 0 or
 * over COSMIC_JPEG_MAX_SIDE. A block from cosmic_malloc that the caller
 * frees, with its length in `*len` and a NUL after it; or NULL where memory
 * runs out. */
unsigned char *cosmic_jpeg (const unsigned char *rgba, size_t w, size_t h, int quality, size_t *len);

#endif
