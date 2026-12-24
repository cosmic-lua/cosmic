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

/* The bicubic filter with a = -0.5 (Catmull and Rom's), which is 0 from 2
 * on: what Pillow's BICUBIC uses. */
static double cubic (double x) {
  if (x < 0) x = -x;
  if (x < 1) return (1.5 * x - 2.5) * x * x + 1;
  if (x < 2) return ((-0.5 * x + 2.5) * x - 4) * x + 2;
  return 0;
}

/* The pixels in that have a part in one pixel out. */
struct span {
  size_t first;
  size_t count;
};

/* The most pixels in that have a part in a pixel, of `in` made `out`. */
static size_t most_weights (size_t in, size_t out) {
  double scale = (double)in / (double)out;
  size_t most = (size_t)(2 * (scale > 1 ? scale : 1)) * 2 + 3;
  return most < in ? most : in;
}

/* Which of `in` pixels have a part in pixel `i` of the `out` they are made,
 * and in `values`, with room for most_weights, the weight of each, which sum
 * to 1. Where `out` is fewer, the filter is as much wider, so that every
 * pixel in has its part. */
static struct span weigh (size_t in, size_t out, size_t i, float *values) {
  double scale = (double)in / (double)out;
  double wide = scale > 1 ? scale : 1;
  double middle = ((double)i + 0.5) * scale;
  double from = middle - 2 * wide + 0.5, to = middle + 2 * wide + 0.5;
  size_t first = from <= 0 ? 0 : (size_t)from;
  size_t end = to >= (double)in ? in : (size_t)to;
  size_t most = most_weights(in, out);
  if (end - first > most) end = first + most;
  double sum = 0;
  for (size_t k = first; k < end; k++) sum += cubic(((double)k + 0.5 - middle) / wide);
  for (size_t k = first; k < end; k++) {
    values[k - first] = (float)(cubic(((double)k + 0.5 - middle) / wide) / sum);
  }
  return (struct span){first, end - first};
}

/* A pixel's red, green, blue and alpha. Doubles, as a sum may be of
 * millions, each of them too small a part of a float to add to it. A block
 * of the heap is not aligned for a vector of this size, so it asks for no
 * more than a double does. */
typedef double four __attribute__((vector_size(32), aligned(8)));

static inline unsigned char to_byte (double value) {
  return value <= 0 ? 0 : value >= 255 ? 255 : (unsigned char)(value + 0.5);
}

/* Writes to `row` the `w` columns of the picture's rows in `span`, each its
 * colours times its alpha and its alpha, summed by `values`. */
static void sum_rows (const unsigned char *rgba, size_t w, struct span span, const float *values, four *row) {
  memset(row, 0, w * sizeof *row);
  for (size_t k = 0; k < span.count; k++) {
    const unsigned char *from = rgba + (span.first + k) * w * 4;
    double weight = values[k];
    for (size_t x = 0; x < w; x++, from += 4) {
      double alpha = from[3];
      four pixel = {from[0], from[1], from[2], 1};
      row[x] += pixel * (alpha * weight);
    }
  }
}

/* The resize of the picture's columns made rows and its rows columns. */
static unsigned char *resized_aside (const unsigned char *rgba, size_t w, size_t h, size_t new_w, size_t new_h) {
  enum { ASIDE = 5 };
  unsigned char *aside = cosmic_turned(rgba, w, h, ASIDE);
  if (aside == NULL) return NULL;
  unsigned char *resized = cosmic_resized(aside, h, w, new_h, new_w);
  cosmic_free(aside);
  if (resized == NULL) return NULL;
  unsigned char *upright = cosmic_turned(resized, new_h, new_w, ASIDE);
  cosmic_free(resized);
  return upright;
}

unsigned char *cosmic_resized (const unsigned char *rgba, size_t w, size_t h, size_t new_w, size_t new_h) {
  if (w == 0 || h == 0 || new_w == 0 || new_h == 0 || new_w > (SIZE_MAX - 1) / 4 / new_h) return NULL;
  /* The work is about w * new_h, and h * new_w on its side. Only where the
   * first is over both pictures' pixels too, as for one long row made
   * square, is it worth to turn them. */
  uint64_t work = (uint64_t)w * new_h / 2;
  if (work > (uint64_t)h * new_w && work > w * h && work > new_w * new_h) return resized_aside(rgba, w, h, new_w, new_h);

  size_t most = most_weights(w, new_w);
  if (new_w > SIZE_MAX / sizeof(float) / most || w > SIZE_MAX / sizeof(four)) return NULL;
  /* The largest first, so that a size that does not fit costs no work. */
  unsigned char *resized = cosmic_malloc(new_w * new_h * 4 + 1);
  four *row = cosmic_malloc(w * sizeof *row);
  float *down = cosmic_calloc(most_weights(h, new_h), sizeof *down);
  /* The weights of each column out, `most` apart. */
  float *across = cosmic_malloc(new_w * most * sizeof *across);
  struct span *spans = cosmic_malloc(new_w * sizeof *spans);
  if (resized == NULL || row == NULL || down == NULL || across == NULL || spans == NULL) {
    cosmic_free(resized);
    resized = NULL;
    goto done;
  }
  for (size_t x = 0; x < new_w; x++) spans[x] = weigh(w, new_w, x, across + x * most);
  unsigned char *to = resized;
  for (size_t y = 0; y < new_h; y++) {
    struct span rows = weigh(h, new_h, y, down);
    sum_rows(rgba, w, rows, down, row);
    for (size_t x = 0; x < new_w; x++, to += 4) {
      const float *values = across + x * most;
      const four *from = row + spans[x].first;
      four sum = {0, 0, 0, 0};
      for (size_t k = 0; k < spans[x].count; k++) sum += from[k] * (double)values[k];
      double alpha = sum[3];
      to[3] = to_byte(alpha);
      /* A pixel no one sees has no colour. */
      for (int c = 0; c < 3; c++) to[c] = to[3] == 0 ? 0 : to_byte(sum[c] / alpha);
    }
  }
  *to = '\0';
  done:
  cosmic_free(row);
  cosmic_free(down);
  cosmic_free(across);
  cosmic_free(spans);
  return resized;
}
