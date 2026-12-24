/* The core's own xz compressor: LZMA2 in one block of the .xz container.
 * Matches come from binary trees over a window. A stretch of input at a time,
 * the cheapest way through it is found: what each literal, match and repeat
 * would cost with the coder's odds as they are, summed along every path. */

#include "xz.h"

#include <string.h>

#include "words.h"

#define MIB ((size_t)1 << 20)
#define SHORTEST 2
#define LONGEST 273

/* The most bytes one stretch covers before its last match. */
#define STRETCH 4096

/* Input that stays unread until more of it comes: what a stretch looks at,
 * so that no choice depends on how the input was split. */
#define AHEAD (STRETCH + 2 * LONGEST)

/* An LZMA2 chunk: at most this many bytes in and out. The format has room for
 * 2 MiB in, but the least window held behind the open chunk is 1 MiB, and
 * one that does not shrink is stored from there. One is closed while another
 * stretch most likely fits; where that takes more, the chunk is stored. */
#define CHUNK_IN MIB
#define CHUNK_OUT 65536
#define STRETCH_OUT (2 * STRETCH)

#define STATES 12
#define ALIGNED 4 /* places in the input, mod 4, that some odds depend on */
#define LITERAL_STATES 7 /* states under this follow a literal */
#define ODDS_BITS 11
#define EVEN ((uint16_t)1 << (ODDS_BITS - 1))
#define SLOTS 64
#define NEAR_SLOTS 14 /* slots whose plain bits all have odds */
#define NEAR 128      /* distances in them */
#define PRICE_BITS 4  /* prices are in sixteenths of a bit */
#define NO_PRICE (UINT32_MAX / 2)

/* How hard a level looks, and how far back. */
struct effort {
  uint16_t nice;  /* a match this long is taken at once */
  uint16_t depth; /* how many places one search looks at */
  uint8_t window; /* log 2 of the bytes a match may reach back */
};

static const struct effort efforts[] = {
  {12, 4, 20},  {16, 8, 21},  {24, 12, 22}, {32, 20, 22}, {48, 32, 23},
  {64, 48, 23}, {64, 48, 24}, {64, 48, 25}, {64, 48, 26},
};

/* The odds of each bit, as the chance of a 0 in 2048ths. A symbol of n bits
 * is a walk down a tree: index 1, then twice the index and the bit. */
struct length_odds {
  uint16_t past_low;
  uint16_t past_middle;
  uint16_t low[ALIGNED][8];
  uint16_t middle[ALIGNED][8];
  uint16_t high[256];
};

struct odds {
  uint16_t match[STATES][ALIGNED];
  uint16_t repeat[STATES];
  uint16_t past_first[STATES];
  uint16_t first_long[STATES][ALIGNED];
  uint16_t past_second[STATES];
  uint16_t past_third[STATES];
  struct length_odds match_length;
  struct length_odds repeat_length;
  uint16_t slot[4][SLOTS];
  uint16_t near[NEAR_SLOTS][32];
  uint16_t align[16];
  uint16_t literal[8][0x300];
};

/* What a step is: a literal, one of the last four distances again, or a
 * match, [`KIND_MATCH`] and its distance less 1. One byte at the last distance is
 * kind 0 with length 1. */
#define KIND_LITERAL UINT32_MAX
#define KIND_MATCH 4

/* A place in the stretch: the cheapest way to it. */
struct node {
  uint32_t price;
  uint32_t from; /* the node before, and the kind of step from it */
  uint32_t kind;
  uint32_t state;
  uint32_t last[4]; /* the last four distances, each less 1 */
};

struct match {
  uint32_t len;
  uint32_t dist;
};

struct cosmic_xz {
  struct effort effort;
  size_t window;
  size_t room;      /* the bytes `held` has room for */
  size_t hash_mask; /* of `last` */
  /* `held[0..end)` is the input kept, read up to `at`. The open chunk began
   * `chunk_len` bytes ago. */
  size_t at;
  size_t end;
  size_t chunk_len;
  uint32_t place; /* how many bytes were read before, mod 4 */
  bool started;
  bool failed;
  /* What the next chunk starts anew. */
  bool new_window;
  bool new_odds;
  uint64_t total_in;
  uint64_t block_len;
  uint64_t check; /* CRC-64 of the input */
  /* The range coder. */
  uint64_t low;
  uint32_t range;
  uint8_t held_byte;
  uint32_t held_count;
  size_t out_len;
  /* The coder's state. */
  uint32_t state;
  uint32_t last[4];
  struct odds odds;
  /* What symbols cost, set for each stretch. */
  uint8_t bit_price[1 << (ODDS_BITS - PRICE_BITS)];
  uint32_t match_length_price[ALIGNED][LONGEST + 1];
  uint32_t repeat_length_price[ALIGNED][LONGEST + 1];
  uint32_t slot_price[4][SLOTS];
  uint32_t near_price[4][NEAR];
  uint32_t align_price[16];
  uint64_t check_table[256];
  struct node nodes[STRETCH + LONGEST + 1];
  uint8_t out[CHUNK_OUT + 8];
  /* The tables that find matches. A place in them is an index in `held`
   * plus 1; 0 is none. */
  uint32_t last_two[1 << 10];
  uint32_t last_three[1 << 16];
  uint32_t *last_four; /* by hash */
  uint32_t *trees;     /* two for each place, mod `window` */
  uint8_t *held;
  _Alignas(16) uint8_t memory[];
};

/* The highest set bit of `v`, which is not 0. */
static uint32_t top_bit (uint32_t v) { return 31u - (uint32_t)__builtin_clz(v); }

/* ---- the range coder ---- */

static void put_byte (cosmic_xz *z, uint8_t byte) {
  if (z->out_len < sizeof z->out) z->out[z->out_len] = byte;
  z->out_len++;
}

/* Gives out the top byte of `low`, once no carry can reach it. */
static void shift_low (cosmic_xz *z) {
  if (z->low < 0xff000000u || z->low > UINT32_MAX) {
    uint8_t carry = (uint8_t)(z->low >> 32);
    for (; z->held_count > 0; z->held_count--) {
      put_byte(z, (uint8_t)(z->held_byte + carry));
      z->held_byte = 0xff;
    }
    z->held_byte = (uint8_t)(z->low >> 24);
  }
  z->held_count++;
  z->low = (z->low & 0xffffff) << 8;
}

static void start_coder (cosmic_xz *z) {
  z->low = 0;
  z->range = UINT32_MAX;
  z->held_byte = 0;
  z->held_count = 1;
  z->out_len = 0;
}

static inline void code_bit (cosmic_xz *z, uint16_t *odds, uint32_t bit) {
  uint32_t bound = (z->range >> ODDS_BITS) * *odds;
  if (bit == 0) {
    z->range = bound;
    *odds = (uint16_t)(*odds + (((1u << ODDS_BITS) - *odds) >> 5));
  } else {
    z->low += bound;
    z->range -= bound;
    *odds = (uint16_t)(*odds - (*odds >> 5));
  }
  if (z->range < 1u << 24) {
    z->range <<= 8;
    shift_low(z);
  }
}

/* A symbol of `n` bits, highest bit first. */
static void code_tree (cosmic_xz *z, uint16_t *odds, uint32_t symbol, uint32_t n) {
  uint32_t at = 1;
  while (n-- > 0) {
    uint32_t bit = symbol >> n & 1;
    code_bit(z, &odds[at], bit);
    at = at << 1 | bit;
  }
}

/* The same, lowest bit first. */
static void code_turned (cosmic_xz *z, uint16_t *odds, uint32_t symbol, uint32_t n) {
  uint32_t at = 1;
  for (; n > 0; n--, symbol >>= 1) {
    code_bit(z, &odds[at], symbol & 1);
    at = at << 1 | (symbol & 1);
  }
}

/* ---- prices ---- */

/* A bit's cost by its odds: -log2, by repeated squaring. */
static void make_bit_prices (cosmic_xz *z) {
  for (uint32_t i = 0; i < sizeof z->bit_price; i++) {
    uint32_t w = (i << PRICE_BITS) + (1u << (PRICE_BITS - 1));
    uint32_t bits = 0;
    for (int k = 0; k < PRICE_BITS; k++) {
      w *= w;
      bits <<= 1;
      for (; w >= 1u << 16; w >>= 1) bits++;
    }
    z->bit_price[i] = (uint8_t)((ODDS_BITS << PRICE_BITS) - 15 - bits);
  }
}

static inline uint32_t price (const cosmic_xz *z, uint16_t odds, uint32_t bit) {
  return z->bit_price[(odds ^ (0u - bit & 0x7ff)) >> PRICE_BITS];
}

static uint32_t tree_price (const cosmic_xz *z, const uint16_t *odds,
                            uint32_t symbol, uint32_t n) {
  uint32_t sum = 0;
  for (symbol |= 1u << n; symbol > 1; symbol >>= 1) sum += price(z, odds[symbol >> 1], symbol & 1);
  return sum;
}

static uint32_t turned_price (const cosmic_xz *z, const uint16_t *odds,
                              uint32_t symbol, uint32_t n) {
  uint32_t sum = 0;
  uint32_t at = 1;
  for (; n > 0; n--, symbol >>= 1) {
    sum += price(z, odds[at], symbol & 1);
    at = at << 1 | (symbol & 1);
  }
  return sum;
}

static void set_length_prices (const cosmic_xz *z, const struct length_odds *odds,
                               uint32_t prices[ALIGNED][LONGEST + 1]) {
  uint32_t low = price(z, odds->past_low, 0);
  uint32_t middle = price(z, odds->past_low, 1) + price(z, odds->past_middle, 0);
  uint32_t high = price(z, odds->past_low, 1) + price(z, odds->past_middle, 1);
  for (uint32_t a = 0; a < ALIGNED; a++) {
    for (uint32_t i = 0; i < 8; i++) {
      prices[a][SHORTEST + i] = low + tree_price(z, odds->low[a], i, 3);
      prices[a][SHORTEST + 8 + i] = middle + tree_price(z, odds->middle[a], i, 3);
    }
    for (uint32_t i = 0; i < 256; i++) {
      prices[a][SHORTEST + 16 + i] =
          a == 0 ? high + tree_price(z, odds->high, i, 8) : prices[0][SHORTEST + 16 + i];
    }
  }
}

/* A distance, less 1, is a slot, which holds its two highest bits and where
 * they stand, and the plain bits below them. */
static uint32_t slot_of (uint32_t dist) {
  if (dist < 4) return dist;
  uint32_t top = top_bit(dist);
  return top << 1 | (dist >> (top - 1) & 1);
}

static uint32_t plain_bits (uint32_t slot) { return slot < 4 ? 0 : (slot >> 1) - 1; }

static void set_prices (cosmic_xz *z) {
  set_length_prices(z, &z->odds.match_length, z->match_length_price);
  set_length_prices(z, &z->odds.repeat_length, z->repeat_length_price);
  for (uint32_t k = 0; k < 4; k++) {
    for (uint32_t s = 0; s < SLOTS; s++) {
      z->slot_price[k][s] = tree_price(z, z->odds.slot[k], s, 6) +
                            (s < NEAR_SLOTS ? 0 : (plain_bits(s) - 4) << PRICE_BITS);
    }
    for (uint32_t d = 0; d < NEAR; d++) {
      uint32_t s = slot_of(d);
      z->near_price[k][d] = z->slot_price[k][s] + turned_price(z, z->odds.near[s], d, plain_bits(s));
    }
  }
  for (uint32_t i = 0; i < 16; i++) z->align_price[i] = turned_price(z, z->odds.align, i, 4);
}

static inline uint32_t distance_kind (uint32_t len) {
  return len - SHORTEST < 3 ? len - SHORTEST : 3;
}

static inline uint32_t distance_price (const cosmic_xz *z, uint32_t dist, uint32_t len) {
  uint32_t k = distance_kind(len);
  if (dist < NEAR) return z->near_price[k][dist];
  return z->slot_price[k][slot_of(dist)] + z->align_price[dist & 15];
}

/* What the last distance, or one of the three before it, costs to name. */
static uint32_t repeat_price (const cosmic_xz *z, uint32_t which, uint32_t state, uint32_t aligned) {
  const struct odds *o = &z->odds;
  if (which == 0) return price(z, o->past_first[state], 0) + price(z, o->first_long[state][aligned], 1);
  uint32_t sum = price(z, o->past_first[state], 1);
  if (which == 1) return sum + price(z, o->past_second[state], 0);
  return sum + price(z, o->past_second[state], 1) + price(z, o->past_third[state], which - 2);
}

/* ---- literals ---- */

/* A literal's odds are by the top three bits of the byte before. After a
 * match they are also by the byte the match would have gone on with, as long
 * as the bits of the two agree. */
static uint16_t *literal_odds (cosmic_xz *z, size_t at) {
  return z->odds.literal[at == 0 ? 0 : z->held[at - 1] >> 5];
}

static uint32_t literal_price (cosmic_xz *z, size_t at, uint32_t state, uint32_t dist) {
  const uint16_t *odds = literal_odds(z, at);
  uint32_t symbol = z->held[at];
  if (state < LITERAL_STATES) return tree_price(z, odds, symbol, 8);
  uint32_t guess = z->held[at - dist - 1];
  uint32_t sum = 0;
  uint32_t agree = 0x100;
  symbol |= 0x100;
  for (; symbol < 0x10000; symbol <<= 1) {
    guess <<= 1;
    sum += price(z, odds[agree + (guess & agree) + (symbol >> 8)], symbol >> 7 & 1);
    agree &= ~(guess ^ symbol << 1);
  }
  return sum;
}

static void code_literal (cosmic_xz *z, size_t at) {
  uint16_t *odds = literal_odds(z, at);
  uint32_t symbol = z->held[at];
  if (z->state < LITERAL_STATES) {
    code_tree(z, odds, symbol, 8);
    return;
  }
  uint32_t guess = z->held[at - z->last[0] - 1];
  uint32_t agree = 0x100;
  symbol |= 0x100;
  for (; symbol < 0x10000; symbol <<= 1) {
    guess <<= 1;
    code_bit(z, &odds[agree + (guess & agree) + (symbol >> 8)], symbol >> 7 & 1);
    agree &= ~(guess ^ symbol << 1);
  }
}

/* ---- steps ---- */

static uint32_t state_after (uint32_t state, uint32_t kind, uint32_t len) {
  if (kind == KIND_LITERAL) return state < 4 ? 0 : state < 10 ? state - 3 : state - 6;
  if (kind >= KIND_MATCH) return state < LITERAL_STATES ? 7 : 10;
  if (len == 1) return state < LITERAL_STATES ? 9 : 11;
  return state < LITERAL_STATES ? 8 : 11;
}

/* Puts the distance a step names at the front of the last four. */
static void use_distance (uint32_t *last, uint32_t kind) {
  if (kind == KIND_LITERAL || kind == 0) return;
  uint32_t dist = kind >= KIND_MATCH ? kind - KIND_MATCH : last[kind];
  for (uint32_t i = kind < KIND_MATCH ? kind : 3; i > 0; i--) last[i] = last[i - 1];
  last[0] = dist;
}

static void code_length (cosmic_xz *z, struct length_odds *odds, uint32_t len, uint32_t aligned) {
  len -= SHORTEST;
  code_bit(z, &odds->past_low, len >= 8);
  if (len < 8) {
    code_tree(z, odds->low[aligned], len, 3);
    return;
  }
  code_bit(z, &odds->past_middle, len >= 16);
  if (len < 16) {
    code_tree(z, odds->middle[aligned], len - 8, 3);
  } else {
    code_tree(z, odds->high, len - 16, 8);
  }
}

static void code_distance (cosmic_xz *z, uint32_t dist, uint32_t len) {
  uint32_t slot = slot_of(dist);
  uint32_t n = plain_bits(slot);
  code_tree(z, z->odds.slot[distance_kind(len)], slot, 6);
  if (slot < NEAR_SLOTS) {
    code_turned(z, z->odds.near[slot], dist, n);
    return;
  }
  while (n-- > 4) {
    z->range >>= 1;
    if ((dist >> (n) & 1) != 0) z->low += z->range;
    if (z->range < 1u << 24) {
      z->range <<= 8;
      shift_low(z);
    }
  }
  code_turned(z, z->odds.align, dist, 4);
}

/* Writes one step of `len` bytes from `at`, which it moves on. */
static void code_step (cosmic_xz *z, uint32_t kind, uint32_t len) {
  struct odds *o = &z->odds;
  uint32_t s = z->state;
  uint32_t aligned = z->place % ALIGNED;
  code_bit(z, &o->match[s][aligned], kind != KIND_LITERAL);
  if (kind == KIND_LITERAL) {
    code_literal(z, z->at);
  } else {
    code_bit(z, &o->repeat[s], kind < KIND_MATCH);
    if (kind >= KIND_MATCH) {
      code_length(z, &o->match_length, len, aligned);
      code_distance(z, kind - KIND_MATCH, len);
    } else {
      code_bit(z, &o->past_first[s], kind != 0);
      if (kind == 0) {
        code_bit(z, &o->first_long[s][aligned], len > 1);
      } else {
        code_bit(z, &o->past_second[s], kind != 1);
        if (kind != 1) code_bit(z, &o->past_third[s], kind - 2);
      }
      if (len > 1) code_length(z, &o->repeat_length, len, aligned);
    }
  }
  z->state = state_after(s, kind, len);
  use_distance(z->last, kind);
  z->at += len;
  z->place += len;
  z->chunk_len += len;
}

/* ---- matches ---- */

/* How many bytes from `a` and `b` on are the same, of the first `most`, when
 * the first `n` are. */
static inline uint32_t same (const uint8_t *a, const uint8_t *b, uint32_t n, uint32_t most) {
  for (; n + 8 <= most; n += 8) {
    uint64_t x;
    uint64_t y;
    memcpy(&x, a + n, 8);
    memcpy(&y, b + n, 8);
    if (x != y) return n + ((uint32_t)__builtin_ctzll(x ^ y) >> 3);
  }
  while (n < most && a[n] == b[n]) n++;
  return n;
}

/* Enters the place `at` in the tables, and writes to `found` the matches
 * there: each longer than the one before and the nearest of its length, none
 * over `nice`. Returns how many. `found` is NULL where none are wanted.
 *
 * The places with one hash are a binary tree, ordered by the bytes from each
 * on, the newest at its root. The walk from the root splits the tree in two,
 * lesser and greater, under the new place; both sides share with it what
 * their last steps did, so a comparison starts there. */
static uint32_t search (cosmic_xz *z, size_t at, struct match *found) {
  size_t left = z->end - at;
  if (left < 4) return 0;
  uint32_t most = left < z->effort.nice ? (uint32_t)left : z->effort.nice;
  const uint8_t *here = z->held + at;
  uint32_t bytes = cosmic_load_le32(here);
  uint32_t place = (uint32_t)at + 1;
  uint32_t *two = &z->last_two[(bytes & 0xffff) * 0x9e3779b1u >> 22];
  uint32_t *three = &z->last_three[(bytes << 8) * 0x9e3779b1u >> 16];
  uint32_t *four = &z->last_four[(bytes * 0x9e3779b1u ^ bytes >> 15) & z->hash_mask];
  uint32_t near[2] = {place - *two, place - *three};
  bool known[2] = {*two != 0, *three != 0};
  uint32_t next = *four;
  *two = place;
  *three = place;
  *four = place;
  uint32_t count = 0;
  uint32_t best = 1;
  for (int i = 0; found != NULL && i < 2; i++) {
    if (!known[i] || near[i] > z->window) continue;
    uint32_t len = same(here, here - near[i], 0, most);
    if (len > best) {
      best = len;
      found[count++] = (struct match){len, near[i]};
    }
  }
  uint32_t *pair = &z->trees[2 * (at % z->window)];
  uint32_t *lesser = &pair[0];
  uint32_t *greater = &pair[1];
  uint32_t lesser_len = 0;
  uint32_t greater_len = 0;
  for (uint32_t depth = z->effort.depth;; depth--) {
    if (depth == 0 || next == 0 || place - next >= z->window) {
      *lesser = 0;
      *greater = 0;
      return count;
    }
    uint32_t dist = place - next;
    const uint8_t *there = here - dist;
    pair = &z->trees[2 * ((next - 1) % z->window)];
    uint32_t len = same(here, there, lesser_len < greater_len ? lesser_len : greater_len, most);
    if (len > best && found != NULL) {
      best = len;
      found[count++] = (struct match){len, dist};
    }
    if (len == most) {
      /* As good as the same place: the new one takes over its sides. */
      *lesser = pair[0];
      *greater = pair[1];
      return count;
    }
    if (there[len] < here[len]) {
      *lesser = next;
      lesser = &pair[1];
      next = pair[1];
      lesser_len = len;
    } else {
      *greater = next;
      greater = &pair[0];
      next = pair[0];
      greater_len = len;
    }
  }
}

/* ---- the cheapest way ---- */

/* Fills in a node from the one its best step comes from. */
static void settle (struct node *nodes, uint32_t i) {
  struct node *node = &nodes[i];
  const struct node *from = &nodes[node->from];
  memcpy(node->last, from->last, sizeof node->last);
  use_distance(node->last, node->kind);
  node->state = state_after(from->state, node->kind, i - node->from);
}

static inline void offer (struct node *node, uint32_t cost, uint32_t from, uint32_t kind) {
  if (cost < node->price) {
    node->price = cost;
    node->from = from;
    node->kind = kind;
  }
}

/* Offers each node that one step from node `i` reaches a way through it.
 * `reach` is the last node offered one so far; returns the new last. */
static uint32_t offer_steps (cosmic_xz *z, uint32_t i, const uint32_t *repeats,
                             const struct match *found, uint32_t count,
                             uint32_t reach) {
  const struct odds *o = &z->odds;
  const struct node *node = &z->nodes[i];
  size_t at = z->at + i;
  uint32_t aligned = (z->place + i) % ALIGNED;
  uint32_t s = node->state;
  uint32_t far = count > 0 ? found[count - 1].len : 1;
  for (int r = 0; r < 4; r++) far = repeats[r] > far ? repeats[r] : far;
  while (reach < i + far) z->nodes[++reach].price = NO_PRICE;

  uint32_t base = node->price + price(z, o->match[s][aligned], 0);
  offer(&z->nodes[i + 1], base + literal_price(z, at, s, node->last[0]), i, KIND_LITERAL);
  base = node->price + price(z, o->match[s][aligned], 1);
  uint32_t repeat = base + price(z, o->repeat[s], 1);
  if (repeats[0] > 0) {
    offer(&z->nodes[i + 1],
          repeat + price(z, o->past_first[s], 0) + price(z, o->first_long[s][aligned], 0), i, 0);
  }
  for (uint32_t r = 0; r < 4; r++) {
    uint32_t named = repeat + repeat_price(z, r, s, aligned);
    for (uint32_t len = SHORTEST; len <= repeats[r]; len++) {
      offer(&z->nodes[i + len], named + z->repeat_length_price[aligned][len], i, r);
    }
  }
  base += price(z, o->repeat[s], 0);
  uint32_t len = SHORTEST;
  for (uint32_t m = 0; m < count; m++) {
    uint32_t dist = found[m].dist - 1;
    for (; len <= found[m].len; len++) {
      offer(&z->nodes[i + len],
            base + z->match_length_price[aligned][len] + distance_price(z, dist, len), i,
            KIND_MATCH + dist);
    }
  }
  return reach;
}

/* Reads and writes one stretch of the input. */
static void code_stretch (cosmic_xz *z) {
  struct node *nodes = z->nodes;
  struct match found[LONGEST];
  size_t left = z->end - z->at;
  uint32_t i = 0;
  uint32_t reach = 0;
  uint32_t last_kind = 0; /* the long match that ends the stretch */
  uint32_t last_len = 0;
  /* Prices go stale as the odds learn, fastest in the first chunk. */
  uint32_t limit = z->new_odds ? STRETCH / 16 : STRETCH;
  set_prices(z);
  nodes[0].price = 0;
  nodes[0].state = z->state;
  memcpy(nodes[0].last, z->last, sizeof z->last);
  for (; i < limit && i < left; i++) {
    if (i > 0) settle(nodes, i);
    size_t at = z->at + i;
    uint32_t most = left - i < LONGEST ? (uint32_t)(left - i) : LONGEST;
    uint32_t count = search(z, at, found);
    uint32_t repeats[4];
    for (uint32_t r = 0; r < 4; r++) {
      size_t dist = (size_t)nodes[i].last[r] + 1;
      repeats[r] = dist > at ? 0 : same(z->held + at, z->held + at - dist, 0, most);
      if (repeats[r] > last_len) {
        last_len = repeats[r];
        last_kind = r;
      }
    }
    if (last_len < z->effort.nice && count > 0 && found[count - 1].len >= z->effort.nice) {
      size_t dist = found[count - 1].dist;
      last_kind = KIND_MATCH + (uint32_t)dist - 1;
      last_len = same(z->held + at, z->held + at - dist, z->effort.nice, most);
    }
    if (last_len >= z->effort.nice) break;
    last_len = 0;
    reach = offer_steps(z, i, repeats, found, count, reach);
  }

  /* Back along the cheapest way, turning each node's `from` into the next. */
  uint32_t next = i;
  for (uint32_t n = i; n > 0;) {
    uint32_t from = nodes[n].from;
    nodes[n].from = next;
    next = n;
    n = from;
  }
  for (uint32_t n = 0; n < i;) {
    uint32_t to = next;
    code_step(z, nodes[to].kind, to - n);
    next = nodes[to].from;
    n = to;
  }
  if (last_len > 0) {
    for (uint32_t k = 1; k < last_len; k++) search(z, z->at + k, NULL);
    code_step(z, last_kind, last_len);
  }
}

/* ---- the container ---- */

struct output {
  cosmic_xz *z;
  cosmic_xz_sink *sink;
  void *user;
};

static void give (struct output *to, const void *data, size_t len) {
  cosmic_xz *z = to->z;
  if (!z->failed) z->failed = !to->sink(to->user, data, len);
  z->block_len += len;
}

static uint32_t crc32_of (const uint8_t *p, size_t n) {
  uint32_t crc = UINT32_MAX;
  for (size_t i = 0; i < n; i++) {
    crc ^= p[i];
    for (int k = 0; k < 8; k++) crc = crc >> 1 ^ ((crc & 1) != 0 ? 0xedb88320u : 0);
  }
  return ~crc;
}

/* Fills up `p[0..n)` with zeros to a multiple of four, adds its CRC-32, and
 * returns its new length. */
static size_t seal (uint8_t *p, size_t n) {
  while (n % 4 != 0) p[n++] = 0;
  cosmic_store_le32(p + n, crc32_of(p, n));
  return n + 4;
}

static size_t put_number (uint8_t *p, uint64_t v) {
  size_t n = 0;
  for (; v >= 0x80; v >>= 7) p[n++] = (uint8_t)(v | 0x80);
  p[n++] = (uint8_t)v;
  return n;
}

/* The two bytes of a stream's flags: its check is a CRC-64. */
static const uint8_t stream_flags[2] = {0, 4};

static void write_start (struct output *to) {
  uint8_t head[12] = {0xfd, '7', 'z', 'X', 'Z', 0, stream_flags[0], stream_flags[1]};
  cosmic_store_le32(head + 8, crc32_of(stream_flags, 2));
  give(to, head, sizeof head);
  to->z->block_len = 0;
}

/* A block's header: its size in fours less one, no flags, and one filter,
 * LZMA2, with its window: a power of two, 2 to the 11 + byte / 2. */
static void write_block_start (struct output *to) {
  uint8_t head[12] = {2, 0, 0x21, 1, (uint8_t)(2 * (top_bit((uint32_t)to->z->window) - 12))};
  seal(head, 8);
  give(to, head, sizeof head);
}

static void write_end (struct output *to) {
  cosmic_xz *z = to->z;
  uint8_t tail[48] = {0}; /* the index, then the footer */
  size_t n = 2;
  if (z->total_in > 0) {
    uint8_t end[12] = {0}; /* the chunks' end, the block's padding, its check */
    size_t pad = 1 + (4 - (z->block_len + 1) % 4) % 4;
    cosmic_store_le32(end + pad, (uint32_t)~z->check);
    cosmic_store_le32(end + pad + 4, (uint32_t)(~z->check >> 32));
    uint64_t unpadded = z->block_len + 1 + 8;
    give(to, end, pad + 8);
    tail[1] = 1;
    n += put_number(tail + n, unpadded);
    n += put_number(tail + n, z->total_in);
  }
  n = seal(tail, n);
  uint8_t *foot = tail + n;
  cosmic_store_le32(foot + 4, (uint32_t)(n / 4 - 1));
  memcpy(foot + 8, stream_flags, 2);
  cosmic_store_le32(foot, crc32_of(foot + 4, 6));
  foot[10] = 'Y';
  foot[11] = 'Z';
  give(to, tail, n + 12);
}

/* ---- chunks ---- */

/* Makes every bit even odds, and forgets the last distances. */
static void forget (cosmic_xz *z) {
  uint16_t *odds = (uint16_t *)(void *)&z->odds;
  for (size_t i = 0; i < sizeof z->odds / sizeof *odds; i++) odds[i] = EVEN;
  z->state = 0;
  memset(z->last, 0, sizeof z->last);
}

/* Writes the open chunk as it was coded, or its bytes as they came if that is
 * no longer. Those leave the reader with no odds, so the next begins anew. */
static void write_chunk (struct output *to) {
  cosmic_xz *z = to->z;
  for (int i = 0; i < 5; i++) shift_low(z);
  size_t in = z->chunk_len;
  if (z->out_len < in && z->out_len <= CHUNK_OUT) {
    uint8_t head[6];
    size_t out = z->out_len - 1;
    uint32_t anew = z->new_window ? 3 : z->new_odds ? 2 : 0;
    head[0] = (uint8_t)(0x80 | anew << 5 | (in - 1) >> 16);
    head[1] = (uint8_t)((in - 1) >> 8);
    head[2] = (uint8_t)(in - 1);
    head[3] = (uint8_t)(out >> 8);
    head[4] = (uint8_t)out;
    head[5] = 93; /* the odds' shape: (2 * 5 + 0) * 9 + 3 */
    give(to, head, anew != 0 ? 6 : 5);
    give(to, z->out, z->out_len);
    z->new_window = false;
    z->new_odds = false;
  } else {
    for (size_t part; in > 0; in -= part) {
      part = in < CHUNK_OUT ? in : CHUNK_OUT;
      uint8_t head[3] = {z->new_window ? 1 : 2, (uint8_t)((part - 1) >> 8), (uint8_t)(part - 1)};
      give(to, head, sizeof head);
      give(to, z->held + z->at - in, part);
      z->new_window = false;
    }
    z->new_odds = true;
    forget(z);
  }
  z->chunk_len = 0;
  start_coder(z);
}

/* Codes the input held until `ahead` bytes or fewer are left. */
static void read_held (struct output *to, size_t ahead) {
  cosmic_xz *z = to->z;
  while (z->end - z->at > ahead && !z->failed) {
    code_stretch(z);
    if (z->out_len + z->held_count > CHUNK_OUT - STRETCH_OUT || z->chunk_len > CHUNK_IN - AHEAD) {
      write_chunk(to);
    }
  }
}

/* Drops the first window of the two held, from `held` and the tables. */
static void slide (cosmic_xz *z) {
  uint32_t gone = (uint32_t)z->window;
  memmove(z->held, z->held + gone, z->end - gone);
  z->at -= gone;
  z->end -= gone;
  /* `last_two`, `last_three`, then `last_four` and `trees`, which adjoin. */
  uint32_t *tables[] = {z->last_two, z->last_three, z->last_four};
  size_t sizes[] = {1 << 10, 1 << 16, z->hash_mask + 1 + 2 * z->window};
  for (int t = 0; t < 3; t++) {
    for (size_t i = 0; i < sizes[t]; i++) tables[t][i] = tables[t][i] > gone ? tables[t][i] - gone : 0;
  }
}

/* ---- the stream ---- */

/* The window for `most` bytes of input: the level's, or the least power of
 * two that holds them all, at least 64 KiB, which one stored chunk needs. */
static size_t window_for (int level, uint64_t most) {
  size_t window = (size_t)1 << efforts[level - 1].window;
  while (window > 65536 && window / 2 >= most) window /= 2;
  return window;
}

static size_t held_room (size_t window, uint64_t most) {
  size_t room = 2 * window + AHEAD;
  return most < room ? (size_t)most : room;
}

size_t cosmic_xz_size (int level, uint64_t most) {
  size_t window = window_for(level, most);
  return sizeof(cosmic_xz) + (window / 2 + 2 * window) * sizeof(uint32_t) + held_room(window, most);
}

void cosmic_xz_start (cosmic_xz *z, int level, uint64_t most) {
  z->effort = efforts[level - 1];
  z->window = window_for(level, most);
  z->room = held_room(z->window, most);
  z->hash_mask = z->window / 2 - 1;
  z->last_four = (uint32_t *)(void *)z->memory;
  z->trees = z->last_four + z->window / 2;
  z->held = (uint8_t *)(z->trees + 2 * z->window);
  z->new_window = true;
  z->new_odds = true;
  z->check = UINT64_MAX;
  for (uint32_t b = 0; b < 256; b++) {
    uint64_t crc = b;
    for (int k = 0; k < 8; k++) crc = crc >> 1 ^ ((crc & 1) != 0 ? UINT64_C(0xc96c5795d7870f42) : 0);
    z->check_table[b] = crc;
  }
  make_bit_prices(z);
  forget(z);
  start_coder(z);
}

bool cosmic_xz_write (cosmic_xz *z, const void *data, size_t len, bool finish,
                      cosmic_xz_sink *sink, void *user) {
  struct output to = {z, sink, user};
  const uint8_t *from = data;
  if (!z->started) write_start(&to);
  z->started = true;
  if (z->total_in == 0 && len > 0) write_block_start(&to);
  while (len > 0 && !z->failed) {
    if (z->end == z->room) slide(z);
    size_t part = z->room - z->end < len ? z->room - z->end : len;
    memcpy(z->held + z->end, from, part);
    for (size_t i = 0; i < part; i++) z->check = z->check >> 8 ^ z->check_table[(z->check ^ from[i]) & 255];
    z->end += part;
    z->total_in += part;
    from += part;
    len -= part;
    read_held(&to, AHEAD);
  }
  if (finish) {
    read_held(&to, 0);
    if (z->chunk_len > 0) write_chunk(&to);
    write_end(&to);
  }
  return !z->failed;
}
