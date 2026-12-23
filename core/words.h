/* 32-bit words as little-endian bytes, and their rotates: for the core's own
 * BLAKE2s and Salsa20 and gzip's trailer. */

#ifndef COSMIC_WORDS_H
#define COSMIC_WORDS_H

#include <stdint.h>

static inline uint32_t cosmic_load_le32 (const uint8_t *p) {
  return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 |
         (uint32_t)p[3] << 24;
}

static inline void cosmic_store_le32 (uint8_t *p, uint32_t x) {
  for (int i = 0; i < 4; i++) p[i] = (uint8_t)(x >> (8 * i));
}

/* For both rotates, `b` is 1 to 31: a shift by 32 is undefined. */
static inline uint32_t cosmic_rotl32 (uint32_t x, int b) {
  return (x << b) | (x >> (32 - b));
}

static inline uint32_t cosmic_rotr32 (uint32_t x, int b) {
  return (x >> b) | (x << (32 - b));
}

#endif
