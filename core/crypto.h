/* Digests and HMAC over the vendored AWS-LC, through its EVP and HMAC API;
 * the core's own BLAKE2s; and the word helpers it shares with Salsa20. */

#ifndef COSMIC_CRYPTO_H
#define COSMIC_CRYPTO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include <openssl/digest.h>
#include <openssl/err.h>
#include <openssl/hmac.h>

/* The word and rotate helpers of the core's own BLAKE2s and Salsa20. */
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

/* A sha256 digest's length, in bytes. */
#define COSMIC_SHA256_LENGTH 32

/* The longest digest any algorithm here produces, in bytes. */
#define COSMIC_DIGEST_MAX 64

/* BLAKE2s (RFC 7693): its block and its longest digest and key, in bytes. */
#define COSMIC_BLAKE2S_BLOCK 64
#define COSMIC_BLAKE2S_MAX 32

/* A BLAKE2s computation in progress. The core's own: AWS-LC has no
 * BLAKE2s, and WireGuard's handshake is built on it. */
struct cosmic_blake2s {
  uint32_t h[8];
  /* Bytes compressed so far, low word first. */
  uint32_t t[2];
  uint8_t block[COSMIC_BLAKE2S_BLOCK];
  size_t used;
  size_t size;
};

/* An HMAC (RFC 2104) over BLAKE2s-256, as Noise and WireGuard use it: the
 * inner hash in progress and the key's outer pad. */
struct cosmic_hmac_blake2s {
  struct cosmic_blake2s inner;
  uint8_t outer_pad[COSMIC_BLAKE2S_BLOCK];
};

/* Starts `state` as BLAKE2s with a digest of `size` bytes, 1 to 32, under
 * `key` of 0 to 32 bytes (none for 0): RFC 7693's keyed hash, a MAC in
 * itself and not an HMAC. The caller checks both lengths. */
void cosmic_blake2s_init (struct cosmic_blake2s *state, size_t size,
                          const void *key, size_t key_len);

void cosmic_blake2s_update (struct cosmic_blake2s *state, const void *data,
                            size_t len);

/* Writes the digest, `size` bytes as the state started, to `out`, and
 * wipes the state. */
void cosmic_blake2s_final (struct cosmic_blake2s *state, uint8_t *out);

/* Starts `mac` as HMAC-BLAKE2s-256 under `key` of any length. */
void cosmic_hmac_blake2s_init (struct cosmic_hmac_blake2s *mac,
                               const void *key, size_t key_len);

void cosmic_hmac_blake2s_update (struct cosmic_hmac_blake2s *mac,
                                 const void *data, size_t len);

/* Writes the 32-byte code to `out` and wipes the state. */
void cosmic_hmac_blake2s_final (struct cosmic_hmac_blake2s *mac,
                                uint8_t out[COSMIC_BLAKE2S_MAX]);

/* The most bytes one [`sys.entropy`] call draws. */
#define COSMIC_ENTROPY_MAX (1 << 20)

/* The digest an algorithm name names, or NULL when no algorithm has that
 * name or for blake2s, the core's own, which no EVP digest computes:
 * check [`cosmic_is_blake2s`] first. Shared with the streaming hasher, so
 * the name-to-algorithm table lives in exactly one place. */
const EVP_MD *cosmic_hash_algorithm (const char *name);

/* The name of the `i`th digest algorithm, from 0, blake2s among them, or
 * NULL past the last. */
const char *cosmic_hash_algorithm_name (size_t i);

/* Fills `out` with `len` bytes from the operating system's entropy
 * source: 0 on success, an errno otherwise. */
int cosmic_entropy (void *out, size_t len);

/* Sets the field `entropy_source` of the table on top of the stack,
 * [`internal.cosmic.testing`]'s in every core: a function that names
 * where AWS-LC seeds its generator, "os" or "cpu jitter". */
struct lua_State;
void cosmic_add_entropy_source (struct lua_State *L);

/* Whether `name` is "blake2s", the one algorithm here AWS-LC does not
 * compute, which [`cosmic_hash_algorithm`] names no digest for. */
bool cosmic_is_blake2s (const char *name);

/* The raw digest of `data` under the algorithm `name` names: 0 on
 * success with `*out_len` set, -1 when no algorithm has that name, and
 * 1 when the library fails. */
int cosmic_digest (const char *name, const void *data, size_t len,
                   unsigned char out[COSMIC_DIGEST_MAX], size_t *out_len);

/* HMAC of `data` under `key`, over the algorithm `name` names. Same
 * returns as [`cosmic_digest`]. */
int cosmic_hmac (const char *name, const void *key, size_t key_len,
                 const void *data, size_t len,
                 unsigned char out[COSMIC_DIGEST_MAX], size_t *out_len);

/* Starts `ctx`, freshly initialized with HMAC_CTX_init, as an incremental
 * HMAC under `key` of any length over `md`, which [`cosmic_hash_algorithm`]
 * named: 0 on success. The context holds the key's derived pads, not the
 * key; HMAC_CTX_cleanup releases them. */
int cosmic_hmac_setup (HMAC_CTX *ctx, const EVP_MD *md, const void *key,
                       size_t key_len);

/* The sha256 of the `length` bytes at `offset` in `fd`, read in 64 KiB
 * pieces, into `out`: false on any read or digest failure. */
bool cosmic_sha256_range (int fd, uint64_t offset, uint64_t length,
                          unsigned char out[COSMIC_SHA256_LENGTH]);

/* Whether the `length` bytes at `offset` in `fd` hash, under sha256, to
 * the bytes `want` holds. False on any read or digest failure too. */
bool cosmic_sha256_range_matches (int fd, uint64_t offset, uint64_t length,
                                  const unsigned char want[COSMIC_SHA256_LENGTH]);

/* Writes `length` bytes as lowercase hex, two characters each, into
 * `out`, and a NUL after them: `out` holds 2 * length + 1. */
static inline void cosmic_hex (char *out, const unsigned char *bytes,
                               size_t length) {
  static const char digits[] = "0123456789abcdef";
  for (size_t i = 0; i < length; i++) {
    out[2 * i] = digits[bytes[i] >> 4];
    out[2 * i + 1] = digits[bytes[i] & 15];
  }
  out[2 * length] = '\0';
}

/* Empties AWS-LC's error queue and answers the last error it held, 0
 * for none. Sets `*no_memory`, where not NULL, to whether any of them
 * said an allocation failed. */
static inline uint32_t cosmic_aws_drain (bool *no_memory) {
  uint32_t last = 0;
  uint32_t e;
  bool out = false;
  while ((e = ERR_get_error()) != 0) {
    if (ERR_GET_REASON(e) == ERR_R_MALLOC_FAILURE) out = true;
    last = e;
  }
  if (no_memory != NULL) *no_memory = out;
  return last;
}

/* Writes the reason of AWS-LC's error `code` into `words`, of `size`
 * bytes, lowercase and spaced ("certificate verify failed"), or
 * `otherwise` where the library names none (`code` 0 among them). */
static inline void cosmic_aws_reason (uint32_t code, char *words,
                                      size_t size, const char *otherwise) {
  const char *reason = code != 0 ? ERR_reason_error_string(code) : NULL;
  if (reason == NULL) reason = otherwise;
  size_t i = 0;
  for (; reason[i] != '\0' && i + 1 < size; i++) {
    char c = reason[i];
    if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
    if (c == '_') c = ' ';
    words[i] = c;
  }
  words[i] = '\0';
}

#endif
