/* A baseline JPEG writer (ITU-T T.81), with the tables of the standard's
 * Annex K. All of it is integer arithmetic, so every platform writes the
 * same bytes. */

#include "image_jpeg.h"

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "memory.h"

/* The order in which a block's 64 numbers are written, from its lowest
 * frequency to its highest. */
static const uint8_t zigzag[64] = {
  0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,  12, 19, 26, 33, 40, 48,
  41, 34, 27, 20, 13, 6,  7,  14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23,
  30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

/* What each number is divided by at quality 50: of brightness (table K.1)
 * and of colour (K.2), row by row. */
static const uint8_t divisors[2][64] = {
  {
    16, 11, 10, 16, 24,  40,  51,  61,  12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,  14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,  24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
  },
  {
    17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
  },
};

/* A Huffman table as a JPEG holds it: how many codes have each length from
 * 1 to 16, and what they stand for, shortest first. */
struct table {
  uint8_t counts[16];
  uint8_t symbols[162];
};

/* Tables K.3 to K.6: a block's first number and then the others, of
 * brightness and then of colour. */
static const struct table tables[4] = {
  {{0, 1, 5, 1, 1, 1, 1, 1, 1}, {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11}},
  {{0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 125},
    {0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61,
      0x07, 0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52,
      0xd1, 0xf0, 0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25,
      0x26, 0x27, 0x28, 0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45,
      0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64,
      0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83,
      0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99,
      0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6,
      0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3,
      0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8,
      0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa}},
  {{0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1}, {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11}},
  {{0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 119},
    {0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61,
      0x71, 0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33,
      0x52, 0xf0, 0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18,
      0x19, 0x1a, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44,
      0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63,
      0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a,
      0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97,
      0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4,
      0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca,
      0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7,
      0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa}},
};

/* A symbol's code, and how many bits it takes. */
struct code {
  uint16_t bits;
  uint8_t length;
};

/* The most bytes one square of the picture, of six blocks at most, may take:
 * 64 numbers a block, each of up to 16 bits of code and 11 of its own, and a
 * 0 after each byte of 255. */
#define SQUARE_ROOM (6 * 64 * 27 / 8 * 2)

struct writer {
  /* Whole bytes: `len` of the `room` at `out`. */
  unsigned char *out;
  size_t len;
  size_t room;
  /* The `held` lowest bits of `bits`, fewer than 8 between two numbers. */
  uint64_t bits;
  int held;
  struct code codes[4][256];
  /* By table and by place in the block, times 8, as [`transform`] leaves
   * its numbers 8 times too large. */
  int divisors[2][64];
};

static void put_byte (struct writer *w, int byte) {
  w->out[w->len++] = (unsigned char)byte;
}

static void put_short (struct writer *w, int value) {
  put_byte(w, value >> 8);
  put_byte(w, value & 255);
}

static void put_bits (struct writer *w, unsigned bits, int length) {
  w->bits = w->bits << length | bits;
  w->held += length;
  while (w->held >= 8) {
    w->held -= 8;
    int byte = (int)(w->bits >> w->held & 255);
    put_byte(w, byte);
    /* 255 begins a marker, unless a 0 follows it. */
    if (byte == 255) put_byte(w, 0);
  }
}

/* Writes `value` after the code for `zeros` zeros before it and for the
 * number of its bits. A negative one is written as one less, in as many. */
static void put_number (struct writer *w, const struct code *codes, int zeros, int value) {
  int size = 0;
  for (int left = value < 0 ? -value : value; left > 0; left >>= 1) size++;
  struct code code = codes[zeros << 4 | size];
  put_bits(w, code.bits, code.length);
  if (size > 0) put_bits(w, (unsigned)(value < 0 ? value - 1 : value) & ((1u << size) - 1), size);
}

/* Fractions of 8192, of the cosines of sixteenths of a half turn. */
enum {
  F_0_298 = 2446, F_0_390 = 3196, F_0_541 = 4433, F_0_765 = 6270, F_0_899 = 7373, F_1_175 = 9633,
  F_1_501 = 12299, F_1_847 = 15137, F_1_961 = 16069, F_2_053 = 16819, F_2_562 = 20995, F_3_072 = 25172,
};

/* The cosine transform of the 8 numbers `step` apart at `d`, by the method
 * of Loeffler, Ligtenberg and Moschytz, times the root of 8. The even
 * numbers' two plain sums are shifted by `up`, less `down`, and the rest,
 * 8192 times too large, by 13 more down, less `up`. */
static void transform_line (int *d, int step, int up, int down) {
  int s0 = d[0] + d[7 * step], d0 = d[0] - d[7 * step];
  int s1 = d[step] + d[6 * step], d1 = d[step] - d[6 * step];
  int s2 = d[2 * step] + d[5 * step], d2 = d[2 * step] - d[5 * step];
  int s3 = d[3 * step] + d[4 * step], d3 = d[3 * step] - d[4 * step];
  int shift = 13 + down - up, half = 1 << (shift - 1);
  int plain = down == 0 ? 0 : 1 << (down - 1);

  int a0 = s0 + s3, a3 = s0 - s3, a1 = s1 + s2, a2 = s1 - s2;
  d[0] = ((a0 + a1) * (1 << up) + plain) >> down;
  d[4 * step] = ((a0 - a1) * (1 << up) + plain) >> down;
  int turn = (a2 + a3) * F_0_541;
  d[2 * step] = (turn + a3 * F_0_765 + half) >> shift;
  d[6 * step] = (turn - a2 * F_1_847 + half) >> shift;

  int z5 = (d3 + d1 + d2 + d0) * F_1_175;
  int z1 = (d3 + d0) * -F_0_899, z2 = (d2 + d1) * -F_2_562;
  int z3 = z5 - (d3 + d1) * F_1_961, z4 = z5 - (d2 + d0) * F_0_390;
  d[7 * step] = (d3 * F_0_298 + z1 + z3 + half) >> shift;
  d[5 * step] = (d2 * F_2_053 + z2 + z4 + half) >> shift;
  d[3 * step] = (d1 * F_3_072 + z2 + z3 + half) >> shift;
  d[step] = (d0 * F_1_501 + z1 + z4 + half) >> shift;
}

/* The block's 64 numbers from -128 to 127, by rows, made its frequencies, 8
 * times too large. */
static void transform (int block[64]) {
  for (int y = 0; y < 8; y++) transform_line(block + y * 8, 1, 2, 0);
  for (int x = 0; x < 8; x++) transform_line(block + x, 8, 0, 2);
}

/* Writes `block`, by the tables of brightness (`kind` 0) or colour (1).
 * `*last` is the first number of the block of its kind before it. */
static void put_block (struct writer *w, int block[64], int kind, int *last) {
  transform(block);
  const int *divisor = w->divisors[kind];
  int numbers[64];
  for (int i = 0; i < 64; i++) {
    int value = block[zigzag[i]], by = divisor[zigzag[i]];
    numbers[i] = value < 0 ? -((by / 2 - value) / by) : (value + by / 2) / by;
  }
  put_number(w, w->codes[kind * 2], 0, numbers[0] - *last);
  *last = numbers[0];
  const struct code *codes = w->codes[kind * 2 + 1];
  int zeros = 0;
  for (int i = 1; i < 64; i++) {
    if (numbers[i] == 0) {
      zeros++;
      continue;
    }
    for (; zeros > 15; zeros -= 16) put_bits(w, codes[0xf0].bits, codes[0xf0].length);
    put_number(w, codes, zeros, numbers[i]);
    zeros = 0;
  }
  if (zeros > 0) put_bits(w, codes[0].bits, codes[0].length);
}

/* Makes `w`'s codes and divisors, and writes everything before the
 * picture's data. `side` is how many pixels a colour's own stands for. */
static void put_header (struct writer *w, size_t width, size_t height, int quality, int side) {
  static const unsigned char begin[] = {0xff, 0xd8, 0xff, 0xe0, 0, 16, 'J', 'F', 'I', 'F', 0, 1, 1, 0, 0, 1, 0, 1, 0, 0};
  memcpy(w->out, begin, sizeof begin);
  w->len = sizeof begin;

  /* The scale of quality that the Independent JPEG Group's library set. */
  int percent = quality < 50 ? 5000 / quality : 200 - quality * 2;
  for (int kind = 0; kind < 2; kind++) {
    put_short(w, 0xffdb);
    put_short(w, 2 + 1 + 64);
    put_byte(w, kind);
    for (int i = 0; i < 64; i++) {
      int by = (divisors[kind][zigzag[i]] * percent + 50) / 100;
      by = by < 1 ? 1 : by > 255 ? 255 : by;
      put_byte(w, by);
      w->divisors[kind][zigzag[i]] = by * 8;
    }
  }

  put_short(w, 0xffc0);
  put_short(w, 2 + 6 + 3 * 3);
  put_byte(w, 8);
  put_short(w, (int)height);
  put_short(w, (int)width);
  put_byte(w, 3);
  for (int i = 0; i < 3; i++) {
    put_byte(w, i + 1);
    put_byte(w, i == 0 ? side << 4 | side : 0x11);
    put_byte(w, i == 0 ? 0 : 1);
  }

  for (int t = 0; t < 4; t++) {
    int total = 0;
    unsigned next = 0;
    for (int length = 1; length <= 16; length++) {
      for (int i = 0; i < tables[t].counts[length - 1]; i++) {
        w->codes[t][tables[t].symbols[total++]] = (struct code){(uint16_t)next++, (uint8_t)length};
      }
      next <<= 1;
    }
    put_short(w, 0xffc4);
    put_short(w, 2 + 1 + 16 + total);
    /* The class (1 for all but a block's first number), then the kind. */
    put_byte(w, (t & 1) << 4 | t >> 1);
    for (int i = 0; i < 16; i++) put_byte(w, tables[t].counts[i]);
    for (int i = 0; i < total; i++) put_byte(w, tables[t].symbols[i]);
  }

  static const unsigned char scan[] = {0xff, 0xda, 0, 12, 3, 1, 0x00, 2, 0x11, 3, 0x11, 0, 63, 0};
  memcpy(w->out + w->len, scan, sizeof scan);
  w->len += sizeof scan;
}

/* Writes the square of `side` times 8 pixels whose first is at `left` and
 * `top`. Past the picture's edge, its last pixels go on. */
static void put_square (struct writer *w, const unsigned char *rgba, size_t width, size_t height,
                        size_t left, size_t top, int side, int last[3]) {
  int bright[4][64], blue[64] = {0}, red[64] = {0};
  for (int y = 0; y < side * 8; y++) {
    size_t row = height - top > (size_t)y ? top + (size_t)y : height - 1;
    for (int x = 0; x < side * 8; x++) {
      size_t column = width - left > (size_t)x ? left + (size_t)x : width - 1;
      const unsigned char *from = rgba + (row * width + column) * 4;
      int r = from[0], g = from[1], b = from[2], a = from[3];
      if (a != 255) {
        r = (r * a + 255 * (255 - a) + 127) / 255;
        g = (g * a + 255 * (255 - a) + 127) / 255;
        b = (b * a + 255 * (255 - a) + 127) / 255;
      }
      /* In 65536ths: JFIF's brightness less 128, and its two colours. */
      bright[y / 8 * 2 + x / 8][y % 8 * 8 + x % 8] = ((19595 * r + 38470 * g + 7471 * b + 32768) >> 16) - 128;
      int at = y / side * 8 + x / side;
      blue[at] += -11059 * r - 21709 * g + 32768 * b;
      red[at] += 32768 * r - 27439 * g - 5329 * b;
    }
  }
  /* A colour's own pixel is the mean of those it stands for. */
  int shift = side == 2 ? 18 : 16;
  for (int i = 0; i < 64; i++) {
    blue[i] = (blue[i] + (1 << (shift - 1)) - 1) >> shift;
    red[i] = (red[i] + (1 << (shift - 1)) - 1) >> shift;
  }
  for (int i = 0; i < side * side; i++) put_block(w, bright[i], 0, &last[0]);
  put_block(w, blue, 1, &last[1]);
  put_block(w, red, 1, &last[2]);
}

unsigned char *cosmic_jpeg (const unsigned char *rgba, size_t w, size_t h, int quality, size_t *len) {
  /* Under 90 one colour stands for four pixels, which the eye does not see
   * in a photo; from 90 on each has its own, for text and thin lines. */
  int side = quality < 90 ? 2 : 1;
  size_t square = (size_t)side * 8;
  struct writer writer = {0};
  writer.room = 4096 + w * h / 4;
  writer.out = cosmic_malloc(writer.room);
  if (writer.out == NULL) return NULL;
  put_header(&writer, w, h, quality, side);
  int last[3] = {0};
  for (size_t top = 0; top < h; top += square) {
    for (size_t left = 0; left < w; left += square) {
      if (writer.room - writer.len < SQUARE_ROOM) {
        unsigned char *grown = writer.room > SIZE_MAX / 2 ? NULL : cosmic_realloc(writer.out, writer.room * 2);
        if (grown == NULL) {
          cosmic_free(writer.out);
          return NULL;
        }
        writer.out = grown;
        writer.room *= 2;
      }
      put_square(&writer, rgba, w, h, left, top, side, last);
    }
  }
  /* The last byte is filled with ones, and the end marker follows. */
  if (writer.held > 0) put_bits(&writer, (1u << (8 - writer.held)) - 1, 8 - writer.held);
  put_short(&writer, 0xffd9);
  writer.out[writer.len] = '\0';
  *len = writer.len;
  /* What is left over goes back, where the allocator can take it. */
  unsigned char *whole = cosmic_realloc(writer.out, writer.len + 1);
  return whole == NULL ? writer.out : whole;
}
