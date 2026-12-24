/* Pixels turned upright and resized, for core/image.c. */

#include "image_change.h"

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "memory.h"

/* Each sum is rounded as it is written, so that every platform gives the
 * same pixels. */
#pragma clang fp contract(off)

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

/* One side of a resize: for each pixel out, the first pixel in that has a
 * part in it, how many there are, and the weight of each, which sum to 1. */
struct weights {
  size_t *first;
  size_t *count;
  float *values;
  /* The room for the weights of one pixel. */
  size_t stride;
};

static void weights_free (struct weights *w) {
  cosmic_free(w->first);
  cosmic_free(w->count);
  cosmic_free(w->values);
}

/* The bicubic filter with a = -0.5 (Catmull and Rom's), which is 0 from 2
 * on: what Pillow's BICUBIC uses. */
static double cubic (double x) {
  if (x < 0) x = -x;
  if (x < 1) return (1.5 * x - 2.5) * x * x + 1;
  if (x < 2) return ((-0.5 * x + 2.5) * x - 4) * x + 2;
  return 0;
}

/* Fills `w` for `in` pixels made `out`. Where that is fewer, the filter is
 * as much wider, so that every pixel in has its part. False where memory
 * runs out, with `w` the caller's to free all the same. */
static bool weights_fill (struct weights *w, size_t in, size_t out) {
  double scale = (double)in / (double)out;
  double wide = scale > 1 ? scale : 1;
  double reach = 2 * wide;
  w->stride = (size_t)reach * 2 + 3;
  if (w->stride > in) w->stride = in;
  if (out > SIZE_MAX / sizeof(float) / w->stride) return false;
  w->first = cosmic_malloc(out * sizeof *w->first);
  w->count = cosmic_malloc(out * sizeof *w->count);
  w->values = cosmic_calloc(out * w->stride, sizeof *w->values);
  if (w->first == NULL || w->count == NULL || w->values == NULL) return false;
  for (size_t i = 0; i < out; i++) {
    double middle = ((double)i + 0.5) * scale;
    double from = middle - reach + 0.5, to = middle + reach + 0.5;
    size_t first = from <= 0 ? 0 : (size_t)from;
    size_t end = to >= (double)in ? in : (size_t)to;
    if (end - first > w->stride) end = first + w->stride;
    float *values = w->values + i * w->stride;
    double sum = 0;
    for (size_t k = first; k < end; k++) sum += cubic(((double)k + 0.5 - middle) / wide);
    for (size_t k = first; k < end; k++) {
      values[k - first] = (float)(cubic(((double)k + 0.5 - middle) / wide) / sum);
    }
    w->first[i] = first;
    w->count[i] = end - first;
  }
  return true;
}

/* A pixel's red, green, blue and alpha. */
typedef float four __attribute__((vector_size(16)));

static inline unsigned char to_byte (float value) {
  return value <= 0 ? 0 : value >= 255 ? 255 : (unsigned char)(value + 0.5f);
}

/* Writes to `row` the `w` columns of the picture's rows from `first` on,
 * each its colours times its alpha and its alpha, summed by `values`. */
static void sum_rows (const unsigned char *rgba, size_t w, size_t first, size_t count,
                      const float *values, four *row) {
  memset(row, 0, w * sizeof *row);
  for (size_t k = 0; k < count; k++) {
    const unsigned char *from = rgba + (first + k) * w * 4;
    float weight = values[k];
    for (size_t x = 0; x < w; x++, from += 4) {
      float alpha = from[3];
      four pixel = {from[0], from[1], from[2], 1};
      row[x] += pixel * (alpha * weight);
    }
  }
}

unsigned char *cosmic_resized (const unsigned char *rgba, size_t w, size_t h, size_t new_w,
                               size_t new_h) {
  struct weights across = {0}, down = {0};
  if (new_w > (SIZE_MAX - 1) / 4 / new_h) return NULL;
  /* The largest first, so that a size that does not fit costs no work. */
  unsigned char *resized = cosmic_malloc(new_w * new_h * 4 + 1);
  four *row = cosmic_malloc(w * sizeof *row);
  if (resized == NULL || row == NULL || !weights_fill(&across, w, new_w) || !weights_fill(&down, h, new_h)) {
    cosmic_free(resized);
    resized = NULL;
    goto done;
  }
  unsigned char *to = resized;
  for (size_t y = 0; y < new_h; y++) {
    sum_rows(rgba, w, down.first[y], down.count[y], down.values + y * down.stride, row);
    for (size_t x = 0; x < new_w; x++, to += 4) {
      const float *values = across.values + x * across.stride;
      const four *from = row + across.first[x];
      four sum = {0, 0, 0, 0};
      for (size_t k = 0; k < across.count[x]; k++) sum += from[k] * values[k];
      float alpha = sum[3];
      to[3] = to_byte(alpha);
      /* A pixel no one sees has no colour. */
      for (int c = 0; c < 3; c++) to[c] = to[3] == 0 ? 0 : to_byte(sum[c] / alpha);
    }
  }
  *to = '\0';
  done:
  weights_free(&across);
  weights_free(&down);
  cosmic_free(row);
  return resized;
}
