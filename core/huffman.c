/* The lengths of Huffman codes, for the core's own compressors: deflate's
 * and bzip2's. */

#include "huffman.h"

#include <string.h>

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

void cosmic_code_lengths (uint8_t *out, const uint32_t *uses, size_t n,
                          unsigned limit) {
  uint32_t key[COSMIC_CODE_SYMBOLS];
  uint32_t len[COSMIC_CODE_SYMBOLS];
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
  unsigned counts[32] = {0};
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

  memset(out, 0, n);
  size_t i = 0;
  for (unsigned l = limit; l > 0; l--) {
    for (unsigned c = counts[l]; c > 0; c--) out[key[i++] & 511] = (uint8_t)l;
  }
}
