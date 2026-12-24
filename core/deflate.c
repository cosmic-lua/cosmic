/* The core's own deflate (RFC 1951) compressor. Matches come from hash
 * chains over a 32 KiB window and are chosen lazily: a match is put off for
 * a better one at the next byte. Each block of tokens is written in the
 * smallest of deflate's three ways: stored, with the fixed codes, or with
 * Huffman codes made for it. */

#include "deflate.h"

#include <stdint.h>
#include <string.h>

#include "words.h"

#define MIN_MATCH 3
#define MAX_MATCH 258

/* The furthest a match reaches, and the bytes held in memory: that window
 * and as much again. */
#define WINDOW ((size_t)1 << 15)
#define HELD (2 * WINDOW)

/* Input that stays unread until more of it comes. A choice at one byte looks
 * at most 1,000 bytes ahead: each put-off match is worth more than the last
 * ([`worth`]), which can happen under 400 times, and the last reaches 258
 * bytes. So no choice depends on how the input was split. */
#define AHEAD 1024

#define HASH_BITS 15
#define SHORT_BITS 12

/* The tokens of one block. */
#define TOKENS 16384

#define LITERALS 288 /* and lengths */
#define DISTANCES 30
#define END_OF_BLOCK 256
#define LENGTH_CODES 19

/* One token: a literal byte, or a match's length above its distance. */
#define MATCH(len, dist) ((uint32_t)(len) << 16 | (uint32_t)(dist))

/* How hard a level looks. */
struct effort {
  uint16_t depth; /* how many places one search looks at */
  uint16_t nice;  /* a match this long is taken at once */
  uint16_t lazy;  /* how many bytes a match is put off to look at */
};

static const struct effort efforts[] = {
  {4, 16, 0},    {8, 32, 0},     {12, 32, 1},    {16, 64, 1},     {24, 96, 1},
  {64, 160, 1},  {100, 200, 1},  {300, 258, 2},  {1000, 258, 2},
};

/* A prefix code: each symbol's bits, reversed as deflate writes them. */
struct code {
  uint16_t bits[LITERALS];
  uint8_t len[LITERALS];
};

struct cosmic_deflater {
  struct effort effort;
  size_t reach; /* the furthest a match may */
  /* `held[0..end)` is the input kept, read up to `at`. */
  size_t at;
  size_t end;
  /* Where the open block's bytes begin, and how many they are: more than
   * are still held, for a long block. */
  size_t block_len;
  size_t count; /* tokens in it */
  /* What a literal takes, on average, in quarters of a bit, by the last
   * block or, before one, a look at the input; 0 before that. [`pays`]
   * weighs a match against it. */
  unsigned literal_cost;
  /* A place in the input, for the tables below, is its count from the
   * stream's start, mod 2^16; `held[0]` stands at `base`. */
  uint16_t base;
  bool failed;
  uint64_t bits; /* the output's last bits, short of a byte */
  int bit_count;
  size_t out_len;
  uint32_t literal_uses[LITERALS];
  uint32_t distance_uses[DISTANCES];
  /* The last place each hash of four bytes was seen, the place before it
   * with the same hash, for each of the last WINDOW places, and the last
   * place each hash of three bytes was seen. */
  uint16_t last[(size_t)1 << HASH_BITS];
  uint16_t before[WINDOW];
  uint16_t last_short[(size_t)1 << SHORT_BITS];
  uint32_t tokens[TOKENS];
  uint8_t held[HELD];
  uint8_t out[4096];
};

size_t cosmic_deflater_size (void) { return sizeof(cosmic_deflater); }

/* ---- symbols ---- */

/* The highest set bit of `v`, which is not 0. */
static unsigned top_bit (uint32_t v) { return 31u - (unsigned)__builtin_clz(v); }

/* Lengths and distances alike are written as a symbol for a range and some
 * plain bits for the place in it. Each doubling of the value, from
 * 2 << `split`, has 1 << `split` symbols. `*extra` is how many plain bits
 * follow: the low ones of `v`. */
static unsigned range_symbol (uint32_t v, unsigned split, unsigned *extra) {
  if (v < 2u << split) {
    *extra = 0;
    return v;
  }
  *extra = top_bit(v) - split;
  return (*extra << split) + (v >> *extra);
}

/* The length's code is 285 alone for the longest match. */
static unsigned length_symbol (unsigned len, unsigned *extra) {
  *extra = 0;
  if (len == MAX_MATCH) return 285;
  return 257 + range_symbol(len - MIN_MATCH, 2, extra);
}

static unsigned distance_symbol (unsigned dist, unsigned *extra) {
  return range_symbol(dist - 1, 1, extra);
}

/* ---- prefix codes ---- */

/* Sorts `n` keys, least first. */
static void sort_keys (uint32_t *key, size_t n) {
  static const size_t gaps[] = {57, 23, 10, 4, 1};
  for (size_t g = 0; g < sizeof gaps / sizeof gaps[0]; g++) {
    size_t gap = gaps[g];
    for (size_t i = gap; i < n; i++) {
      uint32_t k = key[i];
      size_t j = i;
      for (; j >= gap && key[j - gap] > k; j -= gap) key[j] = key[j - gap];
      key[j] = k;
    }
  }
}

/* Turns the `n` weights at `w`, least first and at least two, into the
 * lengths of their Huffman codes, longest first, in place (Moffat and
 * Katajainen, "In-Place Calculation of Minimum-Redundancy Codes"). */
static void huffman_lengths (uint32_t *w, size_t n) {
  /* Each inner node's weight, then the index of its parent. */
  size_t root = 0;
  size_t leaf = 0;
  for (size_t next = 0; next < n - 1; next++) {
    uint32_t sum = 0;
    for (int half = 0; half < 2; half++) {
      if (leaf >= n || (root < next && w[root] < w[leaf])) {
        sum += w[root];
        w[root++] = (uint32_t)next;
      } else {
        sum += w[leaf++];
      }
    }
    w[next] = sum;
  }
  /* Parents to depths, from the top. */
  w[n - 2] = 0;
  for (size_t i = n - 2; i > 0; i--) w[i - 1] = w[w[i - 1]] + 1;
  /* Depths of inner nodes to depths of leaves. */
  size_t open = 1;
  size_t inner = n - 1;
  size_t next = n;
  for (uint32_t depth = 0; open > 0; depth++) {
    size_t used = 0;
    for (; inner > 0 && w[inner - 1] == depth; inner--) used++;
    for (; open > used; open--) w[--next] = depth;
    open = 2 * used;
  }
}

/* Makes the prefix code of the `n` symbols used `uses` times each, no longer
 * than `limit` bits. It has at least two symbols, used or not: some readers
 * refuse a code of fewer. */
static void make_code (struct code *code, const uint32_t *uses, size_t n,
                       unsigned limit) {
  uint32_t key[LITERALS];
  uint32_t len[LITERALS];
  size_t used = 0;
  for (size_t s = 0; s < n; s++) {
    if (uses[s] > 0) key[used++] = uses[s] << 9 | (uint32_t)s;
  }
  for (uint32_t s = 0; used < 2; s++) {
    if (uses[s] == 0) key[used++] = 1u << 9 | s;
  }
  sort_keys(key, used);
  for (size_t i = 0; i < used; i++) len[i] = key[i] >> 9;
  huffman_lengths(len, used);

  /* How many codes have each length. Codes cut to the limit leave more than
   * a prefix code has room for: a shorter one made a bit longer takes in
   * one of them, until all fit. */
  unsigned counts[16] = {0};
  uint32_t room = 0;
  for (size_t i = 0; i < used; i++) {
    unsigned l = len[i] < limit ? len[i] : limit;
    counts[l]++;
    room += 1u << (limit - l);
  }
  for (; room > 1u << limit; room--) {
    unsigned l = limit - 1;
    while (counts[l] == 0) l--;
    counts[l]--;
    counts[l + 1] += 2;
    counts[limit]--;
  }

  memset(code->len, 0, sizeof code->len);
  size_t i = 0;
  for (unsigned l = limit; l > 0; l--) {
    for (unsigned c = counts[l]; c > 0; c--) code->len[key[i++] & 511] = (uint8_t)l;
  }
}

/* Gives each symbol its bits, from the lengths. */
static void number_code (struct code *code, size_t n) {
  unsigned counts[16] = {0};
  unsigned first[16] = {0};
  for (size_t s = 0; s < n; s++) counts[code->len[s]]++;
  counts[0] = 0;
  for (int l = 1; l < 16; l++) first[l] = (first[l - 1] + counts[l - 1]) << 1;
  for (size_t s = 0; s < n; s++) {
    unsigned value = first[code->len[s]]++;
    unsigned turned = 0;
    for (int l = code->len[s]; l > 0; l--) {
      turned = turned << 1 | (value & 1);
      value >>= 1;
    }
    code->bits[s] = (uint16_t)turned;
  }
}

/* The codes of a block written with the fixed ones. */
static void fixed_codes (struct code *literals, struct code *distances) {
  memset(literals->len, 8, 144);
  memset(literals->len + 144, 9, 112);
  memset(literals->len + 256, 7, 24);
  memset(literals->len + 280, 8, 8);
  memset(distances->len, 5, DISTANCES);
}

/* ---- output ---- */

struct output {
  cosmic_deflater *d;
  cosmic_deflate_sink *sink;
  void *user;
};

static void give_out (struct output *to) {
  cosmic_deflater *d = to->d;
  if (d->out_len > 0 && !d->failed) d->failed = !to->sink(to->user, d->out, d->out_len);
  d->out_len = 0;
}

/* Writes the whole bytes held in `bits`. */
static inline void settle (struct output *to) {
  cosmic_deflater *d = to->d;
  if (d->out_len > sizeof d->out - 8) give_out(to);
  cosmic_store_le32(d->out + d->out_len, (uint32_t)d->bits);
  cosmic_store_le32(d->out + d->out_len + 4, (uint32_t)(d->bits >> 32));
  d->out_len += (size_t)d->bit_count >> 3;
  d->bits >>= d->bit_count & ~7;
  d->bit_count &= 7;
}

/* Adds `n` bits: at most 56 between two calls of [`settle`]. */
static inline void add_bits (cosmic_deflater *d, uint64_t bits, unsigned n) {
  d->bits |= bits << d->bit_count;
  d->bit_count += (int)n;
}

static void put_bits (struct output *to, uint32_t bits, unsigned n) {
  add_bits(to->d, bits, n);
  settle(to);
}

/* ---- blocks ---- */

/* The lengths of both codes, as a dynamic block's header writes them: runs
 * of one length become a symbol and a count. */
struct header {
  size_t literals; /* how many lengths of each code are written */
  size_t distances;
  size_t lengths;
  size_t count;
  uint16_t runs[LITERALS + DISTANCES]; /* a symbol, and its count above it */
  uint32_t uses[LENGTH_CODES];
  struct code code;
};

static const uint8_t length_order[LENGTH_CODES] = {
  16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
};

/* The plain bits after each symbol that stands for a run: 16, 17 and 18. */
static const uint8_t run_bits[] = {2, 3, 7};

static void add_run (struct header *h, unsigned symbol, size_t extra) {
  h->runs[h->count++] = (uint16_t)(symbol | extra << 8);
  h->uses[symbol]++;
}

static void make_header (struct header *h, const struct code *literals,
                         const struct code *distances) {
  h->literals = LITERALS - 2;
  while (literals->len[h->literals - 1] == 0) h->literals--;
  h->distances = DISTANCES;
  while (h->distances > 1 && distances->len[h->distances - 1] == 0) h->distances--;
  uint8_t len[LITERALS + DISTANCES];
  memcpy(len, literals->len, h->literals);
  memcpy(len + h->literals, distances->len, h->distances);
  size_t n = h->literals + h->distances;
  h->count = 0;
  memset(h->uses, 0, sizeof h->uses);
  for (size_t i = 0; i < n;) {
    size_t run = 1;
    while (i + run < n && len[i + run] == len[i]) run++;
    i += run;
    if (len[i - 1] != 0) {
      add_run(h, len[i - 1], 0);
      run--;
    }
    while (run >= 3) {
      size_t most = len[i - 1] != 0 ? 6 : run > 10 ? 138 : 10;
      size_t part = run < most ? run : most;
      if (most == 6) {
        add_run(h, 16, part - 3);
      } else if (most == 10) {
        add_run(h, 17, part - 3);
      } else {
        add_run(h, 18, part - 11);
      }
      run -= part;
    }
    for (; run > 0; run--) add_run(h, len[i - 1], 0);
  }
  make_code(&h->code, h->uses, LENGTH_CODES, 7);
  h->lengths = LENGTH_CODES;
  while (h->lengths > 4 && h->code.len[length_order[h->lengths - 1]] == 0) h->lengths--;
}

static size_t header_size (const struct header *h) {
  size_t size = 14 + 3 * h->lengths;
  for (size_t s = 0; s < LENGTH_CODES; s++) {
    size += h->uses[s] * ((size_t)h->code.len[s] + (s >= 16 ? run_bits[s - 16] : 0u));
  }
  return size;
}

static void write_header (struct output *to, struct header *h) {
  number_code(&h->code, LENGTH_CODES);
  put_bits(to, (uint32_t)(h->literals - 257), 5);
  put_bits(to, (uint32_t)(h->distances - 1), 5);
  put_bits(to, (uint32_t)(h->lengths - 4), 4);
  for (size_t i = 0; i < h->lengths; i++) put_bits(to, h->code.len[length_order[i]], 3);
  for (size_t i = 0; i < h->count; i++) {
    unsigned symbol = h->runs[i] & 255;
    put_bits(to, h->code.bits[symbol], h->code.len[symbol]);
    if (symbol >= 16) put_bits(to, h->runs[i] >> 8, run_bits[symbol - 16]);
  }
}

/* The bits a block's symbols take under two codes; the plain bits after them
 * are the same under any. */
static size_t body_size (const cosmic_deflater *d, const struct code *literals,
                         const struct code *distances) {
  size_t size = 0;
  for (size_t s = 0; s < LITERALS; s++) size += (size_t)d->literal_uses[s] * literals->len[s];
  for (size_t s = 0; s < DISTANCES; s++) size += (size_t)d->distance_uses[s] * distances->len[s];
  return size;
}

static size_t plain_size (const cosmic_deflater *d) {
  size_t size = 0;
  for (size_t s = 265; s < 285; s++) size += d->literal_uses[s] * ((s - 261) / 4);
  for (size_t s = 4; s < DISTANCES; s++) size += d->distance_uses[s] * (s / 2 - 1);
  return size;
}

static void write_body (struct output *to, struct code *literals,
                        struct code *distances) {
  cosmic_deflater *d = to->d;
  number_code(literals, LITERALS);
  number_code(distances, DISTANCES);
  for (size_t i = 0; i < d->count; i++) {
    uint32_t token = d->tokens[i];
    unsigned len = token >> 16;
    if (len == 0) {
      add_bits(d, literals->bits[token], literals->len[token]);
    } else {
      unsigned dist = token & 0xffff;
      unsigned extra;
      unsigned symbol = length_symbol(len, &extra);
      add_bits(d, literals->bits[symbol], literals->len[symbol]);
      add_bits(d, (len - MIN_MATCH) & ((1u << extra) - 1), extra);
      symbol = distance_symbol(dist, &extra);
      add_bits(d, distances->bits[symbol], distances->len[symbol]);
      add_bits(d, (dist - 1) & ((1u << extra) - 1), extra);
    }
    settle(to);
  }
  put_bits(to, literals->bits[END_OF_BLOCK], literals->len[END_OF_BLOCK]);
}

/* Writes `len` bytes, at most 65,535, as a stored block. */
static void write_stored (struct output *to, const uint8_t *data, size_t len,
                          bool final) {
  cosmic_deflater *d = to->d;
  put_bits(to, final, 3);
  d->bit_count = (d->bit_count + 7) & ~7;
  settle(to);
  put_bits(to, (uint32_t)len | ~(uint32_t)len << 16, 32);
  give_out(to);
  if (len > 0 && !d->failed) d->failed = !to->sink(to->user, data, len);
}

/* What the open block's literals take under `code`, on average, in quarters
 * of a bit; as in the block before where it has too few to tell. */
static unsigned cost_of_literals (const cosmic_deflater *d, const struct code *code) {
  size_t count = 0;
  size_t bits = 0;
  for (size_t s = 0; s < END_OF_BLOCK; s++) {
    count += d->literal_uses[s];
    bits += (size_t)d->literal_uses[s] * code->len[s];
  }
  return count < 512 ? d->literal_cost : (unsigned)(4 * bits / count);
}

/* Writes the open block, which ends at `at`, and opens the next. */
static void write_block (struct output *to, bool final) {
  cosmic_deflater *d = to->d;
  struct code literals;
  struct code distances;
  struct code fixed_literals;
  struct code fixed_distances;
  struct header header;
  d->literal_uses[END_OF_BLOCK] = 1;
  make_code(&literals, d->literal_uses, LITERALS - 2, 15);
  make_code(&distances, d->distance_uses, DISTANCES, 15);
  make_header(&header, &literals, &distances);
  fixed_codes(&fixed_literals, &fixed_distances);
  size_t plain = plain_size(d);
  size_t fixed = plain + body_size(d, &fixed_literals, &fixed_distances);
  size_t made = plain + header_size(&header) + body_size(d, &literals, &distances);
  size_t best = made < fixed ? made : fixed;
  /* Its bytes may have left `held`, but then a match or more covers them. */
  if (d->block_len <= d->at && d->block_len <= 65535 && 39 + 8 * d->block_len <= best) {
    write_stored(to, d->held + (d->at - d->block_len), d->block_len, final);
  } else if (made < fixed) {
    put_bits(to, 4u | final, 3);
    write_header(to, &header);
    write_body(to, &literals, &distances);
  } else {
    put_bits(to, 2u | final, 3);
    write_body(to, &fixed_literals, &fixed_distances);
  }
  d->literal_cost = cost_of_literals(d, &literals);
  d->count = 0;
  d->block_len = 0;
  memset(d->literal_uses, 0, sizeof d->literal_uses);
  memset(d->distance_uses, 0, sizeof d->distance_uses);
}

/* ---- matches ---- */

struct match {
  unsigned len; /* 0 for none */
  unsigned dist;
};

static size_t hash_of (uint32_t bytes, int bits) {
  return (bytes * UINT32_C(0x9e3779b1)) >> (32 - bits);
}

/* How many bytes from `a` and `b` on are the same, up to `most`. */
static inline size_t same (const uint8_t *a, const uint8_t *b, size_t n, size_t most) {
  for (; n + 8 <= most; n += 8) {
    uint64_t x;
    uint64_t y;
    memcpy(&x, a + n, 8);
    memcpy(&y, b + n, 8);
    if (x != y) return n + ((size_t)__builtin_ctzll(x ^ y) >> 3);
  }
  while (n < most && a[n] == b[n]) n++;
  return n;
}

/* Enters the place `at` in the tables. The last three bytes of a flush have
 * no hash, and no match begins at them. */
static inline void enter (cosmic_deflater *d, size_t at) {
  if (d->end - at < 4) return;
  uint32_t bytes = cosmic_load_le32(d->held + at);
  uint16_t place = (uint16_t)(d->base + at);
  size_t h = hash_of(bytes, HASH_BITS);
  d->before[place % WINDOW] = d->last[h];
  d->last[h] = place;
  d->last_short[hash_of(bytes << 8, SHORT_BITS)] = place;
}

/* Enters the place `at`, and returns the longest match there longer than
 * `floor`, or none. A place read from the tables may be a stale one, more
 * than the window ago, but whatever it stands for now, its bytes are
 * compared before they are used. */
static inline struct match search (cosmic_deflater *d, size_t at, unsigned floor,
                                   unsigned depth) {
  struct match best = {0, 0};
  size_t left = d->end - at;
  if (left < 4) return best;
  size_t most = left < MAX_MATCH ? left : MAX_MATCH;
  size_t reach = at < d->reach ? at : d->reach;
  const uint8_t *here = d->held + at;
  uint32_t bytes = cosmic_load_le32(here);
  uint16_t place = (uint16_t)(d->base + at);
  size_t dist = (uint16_t)(place - d->last_short[hash_of(bytes << 8, SHORT_BITS)]);
  enter(d, at);
  size_t len = floor;
  if (len < MIN_MATCH && dist - 1 < reach && dist <= 4096 &&
      ((cosmic_load_le32(here - dist) ^ bytes) & 0xffffff) == 0) {
    len = same(here - dist, here, MIN_MATCH, most);
    best = (struct match){(unsigned)len, (unsigned)dist};
  }
  if (len >= most) return best;
  if (len < MIN_MATCH) len = MIN_MATCH;
  size_t nice = d->effort.nice < most ? d->effort.nice : most;
  uint32_t tail = cosmic_load_le32(here + len - 3);
  dist = 0;
  uint16_t next = d->before[place % WINDOW];
  for (; depth > 0; depth--) {
    size_t further = (uint16_t)(place - next);
    if (further <= dist || further > reach) break;
    dist = further;
    const uint8_t *there = here - dist;
    if (cosmic_load_le32(there + len - 3) == tail && cosmic_load_le32(there) == bytes) {
      size_t n = same(there, here, 4, most);
      if (n > len) {
        len = n;
        best = (struct match){(unsigned)len, (unsigned)dist};
        if (len >= nice) break;
        tail = cosmic_load_le32(here + len - 3);
      }
    }
    next = d->before[next % WINDOW];
  }
  return best;
}

/* What a match saves, about, in quarters of a byte: a further one costs
 * more bits to name. */
static int worth (struct match m) { return (int)(4 * m.len - top_bit(m.dist)); }

/* Whether a match is likely to take fewer bits than its bytes as literals:
 * about 10 for its two symbols, and its distance's plain bits. A short one
 * does not where few bytes are in use, such as hex digits. */
static bool pays (const cosmic_deflater *d, struct match m) {
  return m.len * d->literal_cost >= 4 * (10 + top_bit(m.dist));
}

static inline void add_token (struct output *to, uint32_t token, size_t len) {
  cosmic_deflater *d = to->d;
  d->tokens[d->count++] = token;
  d->at += len;
  d->block_len += len;
  if (d->count == TOKENS) write_block(to, false);
}

static inline void add_literal (struct output *to) {
  uint8_t byte = to->d->held[to->d->at];
  to->d->literal_uses[byte]++;
  add_token(to, byte, 1);
}

static void add_match (struct output *to, struct match m) {
  unsigned extra;
  to->d->literal_uses[length_symbol(m.len, &extra)]++;
  to->d->distance_uses[distance_symbol(m.dist, &extra)]++;
  add_token(to, MATCH(m.len, m.dist), m.len);
}

/* A first guess at what a literal takes, in quarters of a bit: enough to
 * tell apart the byte values in the next AHEAD bytes, but at most 6 bits. */
static unsigned guess_cost (const cosmic_deflater *d) {
  bool seen[256] = {false};
  uint32_t values = 1;
  for (size_t i = d->at; i < d->end && i < d->at + AHEAD; i++) {
    values += !seen[d->held[i]];
    seen[d->held[i]] = true;
  }
  return values >= 64 ? 4 * 6 : 4 * (top_bit(values) + 1);
}

/* Turns the input held into tokens until `ahead` bytes or fewer are left. */
static void read_held (struct output *to, size_t ahead) {
  cosmic_deflater *d = to->d;
  if (d->literal_cost == 0 && d->end - d->at > ahead) d->literal_cost = guess_cost(d);
  while (d->end - d->at > ahead) {
    struct match m = search(d, d->at, 0, d->effort.depth);
    if (m.len == 0 || !pays(d, m)) {
      add_literal(to);
      continue;
    }
    size_t entered = d->at + 1;
    for (unsigned tries = d->effort.lazy; tries > 0 && m.len < d->effort.nice;) {
      /* A look one byte on, then for the slow levels two. */
      size_t skip = entered - d->at;
      struct match later = search(d, entered++, m.len - 1, d->effort.depth >> skip);
      if (later.len > 0 && worth(later) > worth(m) + (skip == 1 ? 2 : 6)) {
        for (; skip > 0; skip--) add_literal(to);
        m = later;
        tries = d->effort.lazy;
      } else {
        tries--;
      }
    }
    size_t after = d->at + m.len;
    for (; entered < after; entered++) enter(d, entered);
    add_match(to, m);
  }
}

/* ---- the stream ---- */

void cosmic_deflate_start (cosmic_deflater *d, int level, int window_bits) {
  memset(d, 0, offsetof(cosmic_deflater, before));
  memset(d->last_short, 0, sizeof d->last_short);
  /* The tables name place 0 where they name none, so a search may ask what
   * came before it when it was never entered. */
  d->before[0] = 0;
  d->effort = efforts[level - 1];
  d->reach = (size_t)1 << window_bits;
}

bool cosmic_deflate_write (cosmic_deflater *d, const void *data, size_t len,
                           cosmic_deflate_mode mode, cosmic_deflate_sink *sink,
                           void *user) {
  struct output to = {d, sink, user};
  const uint8_t *from = data;
  while (len > 0 && !d->failed) {
    if (d->end == HELD) {
      /* At most AHEAD bytes are unread, so there is a window to drop. */
      size_t gone = d->at - WINDOW;
      memmove(d->held, d->held + gone, HELD - gone);
      d->base = (uint16_t)(d->base + gone);
      d->at -= gone;
      d->end -= gone;
    }
    size_t part = HELD - d->end < len ? HELD - d->end : len;
    memcpy(d->held + d->end, from, part);
    d->end += part;
    from += part;
    len -= part;
    read_held(&to, AHEAD);
  }
  if (mode != COSMIC_DEFLATE_MORE) {
    read_held(&to, 0);
    if (mode == COSMIC_DEFLATE_FINISH || d->count > 0) write_block(&to, mode == COSMIC_DEFLATE_FINISH);
    if (mode == COSMIC_DEFLATE_FLUSH) write_stored(&to, NULL, 0, false);
    d->bit_count = (d->bit_count + 7) & ~7;
    settle(&to);
  }
  give_out(&to);
  return !d->failed;
}
