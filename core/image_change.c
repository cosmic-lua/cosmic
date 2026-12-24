/* Pixels turned upright, for core/image.c. */

#include "image_change.h"

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "memory.h"

unsigned char *cosmic_turned (const unsigned char *rgba, size_t w, size_t h, int orientation) {
  unsigned char *turned = cosmic_malloc(w * h * 4 + 1);
  if (turned == NULL) return NULL;
  /* The stored rows run down the shown picture from 5 on, else across it;
   * and either axis may run backwards. */
  bool aside = orientation >= 5;
  bool columns_back = orientation == 2 || orientation == 3 || orientation == 7 || orientation == 8;
  bool rows_back = orientation == 3 || orientation == 4 || orientation == 6 || orientation == 7;
  size_t across = aside ? h : 1, down = aside ? 1 : w;
  /* In squares, so that neither side of a large picture leaves the cache
   * at each pixel. */
  enum { SQUARE = 32 };
  for (size_t top = 0; top < h; top += SQUARE) {
    size_t bottom = h - top < SQUARE ? h : top + SQUARE;
    for (size_t left = 0; left < w; left += SQUARE) {
      size_t right = w - left < SQUARE ? w : left + SQUARE;
      for (size_t y = top; y < bottom; y++) {
        size_t row = (rows_back ? h - 1 - y : y) * down;
        for (size_t x = left; x < right; x++) {
          size_t column = (columns_back ? w - 1 - x : x) * across;
          memcpy(turned + (row + column) * 4, rgba + (y * w + x) * 4, 4);
        }
      }
    }
  }
  turned[w * h * 4] = '\0';
  return turned;
}
