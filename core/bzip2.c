/* The core's own bzip2 compressor. A block of input, its long runs cut
 * short, has its rotations sorted (the Burrows-Wheeler transform), which
 * brings like bytes together. The last byte of each then goes through a
 * move-to-front list, whose many zeros are written as runs, and what is left
 * through up to six Huffman codes. The sort takes time in proportion to the
 * block, whatever is in it. */

#include "bzip2.h"

#include <stdint.h>
#include <string.h>

#include "huffman.h"

#define LEVEL_BYTES 100000
#define SYMBOLS 258 /* two for runs, 255 places in the list, the end */
#define RUN_A 0
#define RUN_B 1
#define CODES 6
#define GROUP 50 /* symbols written with one code before the next is named */
#define LONGEST 17 /* the longest code written; readers take 20 */

struct cosmic_bzip2 {
  size_t room; /* the most bytes of a block */
  size_t len;  /* bytes in the open one */
  bool started;
  bool failed;
  int run_byte; /* the run not yet in the block */
  unsigned run;
  uint32_t crc;       /* of the open block's input */
  uint32_t whole_crc; /* of the blocks written */
  uint64_t bits;      /* the output's last bits, at the top */
  unsigned bit_count;
  size_t out_len;
  uint32_t crc_table[256];
  uint8_t out[4096];
  /* The arrays a block needs, in `memory`, `room` long. */
  uint8_t *block;
  uint8_t *turned;  /* the block's least rotation */
  uint8_t *types;   /* twice as long: see [`sort_suffixes`] */
  int32_t *order;   /* where each rotation starts, least first */
  int32_t *buckets; /* half as long; then the block's symbols, as uint16_t */
  uint8_t *choices; /* the code of each group */
  _Alignas(16) uint8_t memory[];
};

/* ---- sorting ---- */

/* A text of bytes, or of the numbers that stand for pieces of one. */
struct text {
  const uint8_t *bytes;
  const int32_t *numbers;
};

static inline int32_t text_at (struct text t, int32_t i) {
  return t.bytes != NULL ? t.bytes[i] : t.numbers[i];
}

/* Sets `bucket[c]` to where the suffixes that begin with `c` start in the
 * order, or, with `ends`, to one past where they end. */
static void find_buckets (struct text t, int32_t n, int32_t *bucket,
                          int32_t letters, bool ends) {
  memset(bucket, 0, (size_t)letters * sizeof *bucket);
  for (int32_t i = 0; i < n; i++) bucket[text_at(t, i)]++;
  int32_t sum = 0;
  for (int32_t c = 0; c < letters; c++) {
    int32_t count = bucket[c];
    bucket[c] = ends ? sum + count : sum;
    sum += count;
  }
}

/* From the suffixes named in `order` (-1 for none), places each suffix that
 * is greater than the one after it, then each that is less. */
static inline void induce (struct text t, const uint8_t *less, int32_t *order,
                           int32_t n, int32_t *bucket, int32_t letters) {
  find_buckets(t, n, bucket, letters, false);
  order[bucket[text_at(t, n - 1)]++] = n - 1;
  for (int32_t i = 0; i < n; i++) {
    int32_t j = order[i] - 1;
    if (j >= 0 && !less[j]) order[bucket[text_at(t, j)]++] = j;
  }
  find_buckets(t, n, bucket, letters, true);
  for (int32_t i = n - 1; i >= 0; i--) {
    int32_t j = order[i] - 1;
    if (j >= 0 && less[j]) order[--bucket[text_at(t, j)]] = j;
  }
}

/* Whether a run of lesser suffixes begins at `i`. */
static inline bool is_low (const uint8_t *less, int32_t i) {
  return i > 0 && less[i] && !less[i - 1];
}

/* Whether the pieces from `a` and from `b` to the next low are the same. */
static bool same_piece (struct text t, const uint8_t *less, int32_t n,
                        int32_t a, int32_t b) {
  for (int32_t d = 0;; d++) {
    if (a + d == n || b + d == n) return false;
    if (text_at(t, a + d) != text_at(t, b + d) || less[a + d] != less[b + d]) return false;
    if (d > 0 && (is_low(less, a + d) || is_low(less, b + d))) return true;
  }
}

/* Writes to `order` where each of the `n` suffixes of `t` starts, least
 * first; its letters are under `letters`. This is SA-IS (Nong, Zhang and
 * Chan, 2009). A suffix is `less` when it is less than the one after it. Once
 * the lows are in order, one walk up and one down place all others; and the
 * lows, at most half of the suffixes, are put in order by this same function
 * over a text with a number for each piece between two. `less` has room for
 * 2 * n and `bucket` for the larger of `letters` and n / 2. */
static void sort_suffixes (struct text t, int32_t *order, int32_t n,
                           int32_t letters, uint8_t *less, int32_t *bucket) {
  less[n - 1] = 0;
  for (int32_t i = n - 2; i >= 0; i--) {
    int32_t here = text_at(t, i);
    int32_t next = text_at(t, i + 1);
    less[i] = here < next || (here == next && less[i + 1]);
  }
  find_buckets(t, n, bucket, letters, true);
  memset(order, -1, (size_t)n * sizeof *order);
  for (int32_t i = 1; i < n; i++) {
    if (is_low(less, i)) order[--bucket[text_at(t, i)]] = i;
  }
  induce(t, less, order, n, bucket, letters);

  /* The lows, ordered by their pieces, go to the front, and each piece's
   * number behind them, by half its place, as no two lows are neighbours. */
  int32_t lows = 0;
  for (int32_t i = 0; i < n; i++) {
    if (is_low(less, order[i])) order[lows++] = order[i];
  }
  memset(order + lows, -1, (size_t)(n - lows) * sizeof *order);
  int32_t names = 0;
  for (int32_t i = 0; i < lows; i++) {
    if (i == 0 || !same_piece(t, less, n, order[i], order[i - 1])) names++;
    order[lows + order[i] / 2] = names - 1;
  }
  int32_t *reduced = order + n - lows;
  for (int32_t i = n - 1, to = n - 1; i >= lows; i--) {
    if (order[i] >= 0) order[to--] = order[i];
  }
  if (names < lows) {
    sort_suffixes((struct text){NULL, reduced}, order, lows, names, less + n, bucket);
  } else {
    for (int32_t i = 0; i < lows; i++) order[reduced[i]] = i;
  }

  /* From places in the reduced text to places in this one. */
  for (int32_t i = 1, to = 0; i < n; i++) {
    if (is_low(less, i)) reduced[to++] = i;
  }
  for (int32_t i = 0; i < lows; i++) order[i] = reduced[order[i]];
  memset(order + lows, -1, (size_t)(n - lows) * sizeof *order);
  find_buckets(t, n, bucket, letters, true);
  for (int32_t i = lows - 1; i >= 0; i--) {
    int32_t j = order[i];
    order[i] = -1;
    order[--bucket[text_at(t, j)]] = j;
  }
  induce(t, less, order, n, bucket, letters);
}

/* Where the least rotation of the `n` bytes at `s` starts. */
static size_t least_rotation (const uint8_t *s, size_t n) {
  size_t a = 0;
  size_t b = 1;
  size_t same = 0;
  while (a < n && b < n && same < n) {
    uint8_t x = s[(a + same) % n];
    uint8_t y = s[(b + same) % n];
    if (x == y) {
      same++;
      continue;
    }
    if (x > y) {
      a += same + 1;
    } else {
      b += same + 1;
    }
    if (a == b) b++;
    same = 0;
  }
  return a < b ? a : b;
}

/* Sorts the block's rotations into `order`, as places in `turned`. In the
 * least rotation, suffixes and rotations have the same order: what follows a
 * suffix's end, the least there is, stands for the end itself. Returns which
 * one, in order, is the block as it came. */
static size_t sort_rotations (cosmic_bzip2 *z) {
  size_t n = z->len;
  size_t start = least_rotation(z->block, n);
  memcpy(z->turned, z->block + start, n - start);
  memcpy(z->turned + (n - start), z->block, start);
  sort_suffixes((struct text){z->turned, NULL}, z->order, (int32_t)n, 256, z->types, z->buckets);
  int32_t first = (int32_t)((n - start) % n);
  size_t at = 0;
  while (z->order[at] != first) at++;
  return at;
}

/* ---- output ---- */

struct output {
  cosmic_bzip2 *z;
  cosmic_bzip2_sink *sink;
  void *user;
};

static void give_out (struct output *to) {
  cosmic_bzip2 *z = to->z;
  if (z->out_len > 0 && !z->failed) z->failed = !to->sink(to->user, z->out, z->out_len);
  z->out_len = 0;
}

/* Writes the low `n` bits, 1 to 32, of `bits`, highest first. */
static inline void put_bits (struct output *to, uint32_t bits, unsigned n) {
  cosmic_bzip2 *z = to->z;
  z->bits |= (uint64_t)bits << (64 - z->bit_count - n);
  z->bit_count += n;
  while (z->bit_count >= 8) {
    if (z->out_len == sizeof z->out) give_out(to);
    z->out[z->out_len++] = (uint8_t)(z->bits >> 56);
    z->bits <<= 8;
    z->bit_count -= 8;
  }
}

/* The six bytes that open a block, or the stream's end, then a CRC. */
static void put_mark (struct output *to, uint32_t high, uint32_t low, uint32_t crc) {
  put_bits(to, high, 24);
  put_bits(to, low, 24);
  put_bits(to, crc, 32);
}

/* ---- blocks ---- */

/* Turns the sorted block into symbols, and returns how many: each last byte's
 * place in a list of the bytes used, that byte moved to the front, with a run
 * of zeros written as a number in digits of 1 and 2, least first. */
static size_t make_symbols (cosmic_bzip2 *z, uint16_t *symbols, uint8_t *list,
                            unsigned used) {
  size_t count = 0;
  size_t zeros = 0;
  for (size_t i = 0; i <= z->len; i++) {
    unsigned place = 0;
    if (i < z->len) {
      size_t at = (size_t)z->order[i];
      uint8_t byte = z->turned[at == 0 ? z->len - 1 : at - 1];
      if (byte == list[0]) {
        zeros++;
        continue;
      }
      uint8_t before = list[0];
      do {
        uint8_t here = list[++place];
        list[place] = before;
        before = here;
      } while (before != byte);
      list[0] = byte;
    }
    for (; zeros > 0; zeros = (zeros - 1) / 2) symbols[count++] = zeros % 2 != 0 ? RUN_A : RUN_B;
    symbols[count++] = (uint16_t)(i < z->len ? place + 1 : used + 1);
  }
  return count;
}

/* The codes of a block, and how each group of symbols picks one. */
struct codes {
  unsigned count;
  unsigned symbols;
  uint8_t len[CODES][SYMBOLS];
};

/* Makes 2 to 6 codes for the symbols. Each begins as a guess that favours a
 * range of them; then, four times, each group takes the code it is shortest
 * in, and each code is made anew for the groups that took it. */
static void make_codes (struct codes *codes, const uint16_t *symbols,
                        size_t count, uint8_t *choices) {
  uint32_t uses[CODES][SYMBOLS] = {{0}};
  unsigned n = codes->symbols;
  codes->count = count < 200 ? 2 : count < 600 ? 3 : count < 1200 ? 4 : count < 2400 ? 5 : 6;
  for (size_t i = 0; i < count; i++) uses[0][symbols[i]]++;
  size_t left = count;
  unsigned from = 0;
  for (unsigned c = 0; c < codes->count; c++) {
    size_t share = left / (codes->count - c);
    size_t sum = 0;
    unsigned to = from;
    while (to < n && (sum < share || to == from)) sum += uses[0][to++];
    for (unsigned s = 0; s < n; s++) codes->len[c][s] = s >= from && s < to ? 0 : 15;
    from = to;
    left -= sum < left ? sum : left;
  }
  for (int round = 0; round < 4; round++) {
    memset(uses, 0, sizeof uses);
    for (size_t at = 0; at < count; at += GROUP) {
      size_t end = at + GROUP < count ? at + GROUP : count;
      unsigned best = 0;
      unsigned best_cost = UINT32_MAX;
      for (unsigned c = 0; c < codes->count; c++) {
        unsigned cost = 0;
        for (size_t i = at; i < end; i++) cost += codes->len[c][symbols[i]];
        if (cost < best_cost) {
          best = c;
          best_cost = cost;
        }
      }
      choices[at / GROUP] = (uint8_t)best;
      for (size_t i = at; i < end; i++) uses[best][symbols[i]]++;
    }
    for (unsigned c = 0; c < codes->count; c++) {
      /* Every symbol has a code in the format, used or not. */
      for (unsigned s = 0; s < n; s++) uses[c][s] += uses[c][s] == 0;
      cosmic_code_lengths(codes->len[c], uses[c], n, LONGEST);
    }
  }
}

/* Writes which code each group takes, as places in a move-to-front list, and
 * the codes' lengths, each as steps up or down from the last. */
static void write_codes (struct output *to, const struct codes *codes,
                         const uint8_t *choices, size_t groups) {
  put_bits(to, codes->count, 3);
  put_bits(to, (uint32_t)groups, 15);
  uint8_t list[CODES] = {0, 1, 2, 3, 4, 5};
  for (size_t g = 0; g < groups; g++) {
    unsigned place = 0;
    while (list[place] != choices[g]) place++;
    memmove(list + 1, list, place);
    list[0] = choices[g];
    put_bits(to, (1u << (place + 1)) - 2, place + 1);
  }
  for (unsigned c = 0; c < codes->count; c++) {
    unsigned len = codes->len[c][0];
    put_bits(to, len, 5);
    for (unsigned s = 0; s < codes->symbols; s++) {
      for (; len < codes->len[c][s]; len++) put_bits(to, 2, 2);
      for (; len > codes->len[c][s]; len--) put_bits(to, 3, 2);
      put_bits(to, 0, 1);
    }
  }
}

static void write_symbols (struct output *to, const struct codes *codes,
                           const uint8_t *choices, const uint16_t *symbols,
                           size_t count) {
  uint32_t bits[CODES][SYMBOLS];
  for (unsigned c = 0; c < codes->count; c++) {
    uint32_t next = 0;
    for (unsigned l = 1; l <= LONGEST; l++) {
      for (unsigned s = 0; s < codes->symbols; s++) {
        if (codes->len[c][s] == l) bits[c][s] = next++;
      }
      next <<= 1;
    }
  }
  for (size_t i = 0; i < count; i++) {
    unsigned c = choices[i / GROUP];
    put_bits(to, bits[c][symbols[i]], codes->len[c][symbols[i]]);
  }
}

static void write_block (struct output *to) {
  cosmic_bzip2 *z = to->z;
  size_t original = sort_rotations(z);
  uint32_t crc = ~z->crc;
  z->whole_crc = (z->whole_crc << 1 | z->whole_crc >> 31) ^ crc;
  put_mark(to, 0x314159, 0x265359, crc);
  put_bits(to, 0, 1);
  put_bits(to, (uint32_t)original, 24);

  /* Which bytes the block uses: which sixteens, then which of each. */
  bool seen[256] = {false};
  for (size_t i = 0; i < z->len; i++) seen[z->block[i]] = true;
  uint8_t list[256];
  unsigned used = 0;
  uint32_t rows[16] = {0};
  uint32_t row_map = 0;
  for (unsigned b = 0; b < 256; b++) {
    if (!seen[b]) continue;
    list[used++] = (uint8_t)b;
    rows[b / 16] |= 0x8000u >> b % 16;
    row_map |= 0x8000u >> b / 16;
  }
  put_bits(to, row_map, 16);
  for (unsigned r = 0; r < 16; r++) {
    if (rows[r] != 0) put_bits(to, rows[r], 16);
  }

  uint16_t *symbols = (uint16_t *)(void *)z->buckets;
  size_t count = make_symbols(z, symbols, list, used);
  struct codes codes;
  codes.symbols = used + 2;
  make_codes(&codes, symbols, count, z->choices);
  write_codes(to, &codes, z->choices, (count + GROUP - 1) / GROUP);
  write_symbols(to, &codes, z->choices, symbols, count);
  z->len = 0;
  z->crc = UINT32_MAX;
}

/* ---- the stream ---- */

/* Moves the run read last into the block, one of four or more as four bytes
 * and how many follow, and writes the block if another might not fit. */
static void end_run (struct output *to) {
  cosmic_bzip2 *z = to->z;
  uint8_t byte = (uint8_t)z->run_byte;
  for (unsigned i = 0; i < z->run; i++) z->crc = z->crc << 8 ^ z->crc_table[z->crc >> 24 ^ byte];
  for (unsigned i = 0; i < z->run && i < 4; i++) z->block[z->len++] = byte;
  if (z->run >= 4) z->block[z->len++] = (uint8_t)(z->run - 4);
  z->run = 0;
  if (z->len > z->room - 5) write_block(to);
}

/* Lays the arrays out from the end of the struct; returns their size. */
static size_t lay_out (cosmic_bzip2 *z, size_t room) {
  /* The buckets hold the symbols after the sort: one a byte, and the end. */
  size_t buckets = (room / 2 + 8) * sizeof(int32_t);
  size_t order = room * sizeof(int32_t);
  if (z != NULL) {
    z->order = (int32_t *)(void *)z->memory;
    z->buckets = (int32_t *)(void *)(z->memory + order);
    z->block = z->memory + order + buckets;
    z->turned = z->block + room;
    z->types = z->turned + room;
    z->choices = z->types + 2 * room;
  }
  return order + buckets + 4 * room + room / GROUP + 2;
}

size_t cosmic_bzip2_size (int level) {
  return sizeof(cosmic_bzip2) + lay_out(NULL, (size_t)level * LEVEL_BYTES);
}

void cosmic_bzip2_start (cosmic_bzip2 *z, int level) {
  memset(z, 0, sizeof *z);
  z->room = (size_t)level * LEVEL_BYTES;
  lay_out(z, z->room);
  z->crc = UINT32_MAX;
  for (uint32_t b = 0; b < 256; b++) {
    uint32_t crc = b << 24;
    for (int i = 0; i < 8; i++) crc = crc << 1 ^ ((crc >> 31) != 0 ? UINT32_C(0x04c11db7) : 0);
    z->crc_table[b] = crc;
  }
}

bool cosmic_bzip2_write (cosmic_bzip2 *z, const void *data, size_t len,
                         bool finish, cosmic_bzip2_sink *sink, void *user) {
  struct output to = {z, sink, user};
  const uint8_t *from = data;
  if (!z->started) {
    put_bits(&to, 0x425a6830 + (uint32_t)(z->room / LEVEL_BYTES), 32); /* "BZh" */
    z->started = true;
  }
  for (size_t i = 0; i < len && !z->failed; i++) {
    if (z->run > 0 && (from[i] != z->run_byte || z->run == 255)) end_run(&to);
    z->run_byte = from[i];
    z->run++;
  }
  if (finish) {
    if (z->run > 0) end_run(&to);
    if (z->len > 0) write_block(&to);
    put_mark(&to, 0x177245, 0x385090, z->whole_crc);
    if (z->bit_count > 0) put_bits(&to, 0, 8 - z->bit_count);
  }
  give_out(&to);
  return !z->failed;
}
