/* Decoded pixels changed as a whole, for core/image.c. Pixels are four bytes
 * each: red, green, blue and alpha, the colours not multiplied by it. */

#ifndef COSMIC_IMAGE_CHANGE_H
#define COSMIC_IMAGE_CHANGE_H

#include <stddef.h>

/* The `w` by `h` pixels at `rgba` turned and mirrored from an EXIF
 * orientation (1 to 8) to how they are shown: from 5 on, the rows are `h`
 * pixels wide. A block from cosmic_malloc that the caller frees, with a NUL
 * after the pixels, or NULL where memory runs out. */
unsigned char *cosmic_turned (const unsigned char *rgba, size_t w, size_t h, int orientation);

/* The `w` by `h` pixels at `rgba` made `new_w` by `new_h`, by a bicubic
 * filter over every pixel, which weighs colours by their alpha. No side is
 * 0. As [`cosmic_turned`] returns. */
unsigned char *cosmic_resized (const unsigned char *rgba, size_t w, size_t h, size_t new_w,
                               size_t new_h);

#endif
