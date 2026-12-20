/* getentropy is a BSD call both systems have: musl shows it under
 * _DEFAULT_SOURCE, Darwin in its own header. */
#define _DEFAULT_SOURCE
#define _XOPEN_SOURCE 700

#include "crypto.h"

#include <errno.h>
#include <limits.h>
#include <string.h>
#include <sys/types.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <sys/random.h>
#endif

#include <openssl/crypto.h>
#include <openssl/mem.h>

#include "lua.h"

/* AWS-LC seeds its generator from the operating system, not from CPU
 * jitter: build.zig compiles it with DISABLE_CPU_JITTER_ENTROPY, so
 * vendor/aws-lc/crypto/fipsmodule/rand/entropy/entropy_sources.c takes
 * its opt-out source, whose seed is CRYPTO_sysrand (getrandom on Linux,
 * getentropy on macOS) and whose extra entropy is RDRAND or RNDR where
 * the CPU has it, else CRYPTO_sysrand again. This names the source the
 * library chose, so a test holds every core to the kernel's. */
static int entropy_source (lua_State *L) {
  lua_pushstring(L, FIPS_is_entropy_cpu_jitter() ? "cpu jitter" : "os");
  return 1;
}

void cosmic_add_entropy_source (lua_State *L) {
  lua_pushcfunction(L, entropy_source);
  lua_setfield(L, -2, "entropy_source");
}

int cosmic_entropy (void *out, size_t len) {
  unsigned char *bytes = out;
  size_t got = 0;
  while (got < len) {
    size_t want = len - got;
    if (want > 256) {
      want = 256; /* getentropy's own ceiling */
    }
    if (getentropy(bytes + got, want) != 0) {
      /* Fails closed: a failure that set no errno is still one. */
      return errno != 0 ? errno : EIO;
    }
    got += want;
  }
  return 0;
}

/* BLAKE2s as RFC 7693 section 3 defines it, the reference
 * implementation's shape: 32-bit words, ten rounds, and the last block,
 * however short, compressed with the final flag. */

static const uint32_t blake2s_iv[8] = {
  0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
  0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
};

static const uint8_t blake2s_sigma[10][16] = {
  {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15},
  {14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3},
  {11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4},
  {7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8},
  {9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13},
  {2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9},
  {12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11},
  {13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10},
  {6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5},
  {10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0},
};

static uint32_t rotr32 (uint32_t x, int b) {
  return (x >> b) | (x << (32 - b));
}

static uint32_t load_le32 (const uint8_t *p) {
  return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 |
         (uint32_t)p[3] << 24;
}

#define BLAKE2S_G(a, b, c, d, x, y) \
  do { \
    v[a] = v[a] + v[b] + (x); \
    v[d] = rotr32(v[d] ^ v[a], 16); \
    v[c] = v[c] + v[d]; \
    v[b] = rotr32(v[b] ^ v[c], 12); \
    v[a] = v[a] + v[b] + (y); \
    v[d] = rotr32(v[d] ^ v[a], 8); \
    v[c] = v[c] + v[d]; \
    v[b] = rotr32(v[b] ^ v[c], 7); \
  } while (0)

static void blake2s_compress (struct cosmic_blake2s *state, bool last) {
  uint32_t m[16];
  uint32_t v[16];
  for (int i = 0; i < 16; i++) m[i] = load_le32(state->block + 4 * i);
  for (int i = 0; i < 8; i++) {
    v[i] = state->h[i];
    v[i + 8] = blake2s_iv[i];
  }
  v[12] ^= state->t[0];
  v[13] ^= state->t[1];
  if (last) v[14] = ~v[14];
  for (int r = 0; r < 10; r++) {
    const uint8_t *s = blake2s_sigma[r];
    BLAKE2S_G(0, 4, 8, 12, m[s[0]], m[s[1]]);
    BLAKE2S_G(1, 5, 9, 13, m[s[2]], m[s[3]]);
    BLAKE2S_G(2, 6, 10, 14, m[s[4]], m[s[5]]);
    BLAKE2S_G(3, 7, 11, 15, m[s[6]], m[s[7]]);
    BLAKE2S_G(0, 5, 10, 15, m[s[8]], m[s[9]]);
    BLAKE2S_G(1, 6, 11, 12, m[s[10]], m[s[11]]);
    BLAKE2S_G(2, 7, 8, 13, m[s[12]], m[s[13]]);
    BLAKE2S_G(3, 4, 9, 14, m[s[14]], m[s[15]]);
  }
  for (int i = 0; i < 8; i++) state->h[i] ^= v[i] ^ v[i + 8];
  OPENSSL_cleanse(m, sizeof m);
  OPENSSL_cleanse(v, sizeof v);
}

/* Counts `n` more bytes into the state's 64-bit offset. */
static void blake2s_count (struct cosmic_blake2s *state, uint32_t n) {
  state->t[0] += n;
  if (state->t[0] < n) state->t[1]++;
}

void cosmic_blake2s_init (struct cosmic_blake2s *state, size_t size,
                          const void *key, size_t key_len) {
  memset(state, 0, sizeof *state);
  for (int i = 0; i < 8; i++) state->h[i] = blake2s_iv[i];
  /* The parameter block's first word: digest length, key length, fanout
   * 1 and depth 1, sequential mode. */
  state->h[0] ^= 0x01010000u ^ (uint32_t)key_len << 8 ^ (uint32_t)size;
  state->size = size;
  if (key_len > 0) {
    /* The key, padded with zeros to a block, is the first block. */
    memcpy(state->block, key, key_len);
    state->used = COSMIC_BLAKE2S_BLOCK;
  }
}

void cosmic_blake2s_update (struct cosmic_blake2s *state, const void *data,
                            size_t len) {
  const uint8_t *in = data;
  while (len > 0) {
    /* A full block waits until more follows: the last one is compressed
     * by final, with its flag. */
    if (state->used == COSMIC_BLAKE2S_BLOCK) {
      blake2s_count(state, COSMIC_BLAKE2S_BLOCK);
      blake2s_compress(state, false);
      state->used = 0;
    }
    size_t take = COSMIC_BLAKE2S_BLOCK - state->used;
    if (take > len) take = len;
    memcpy(state->block + state->used, in, take);
    state->used += take;
    in += take;
    len -= take;
  }
}

void cosmic_blake2s_final (struct cosmic_blake2s *state, uint8_t *out) {
  blake2s_count(state, (uint32_t)state->used);
  memset(state->block + state->used, 0, COSMIC_BLAKE2S_BLOCK - state->used);
  blake2s_compress(state, true);
  for (size_t i = 0; i < state->size; i++) {
    out[i] = (uint8_t)(state->h[i / 4] >> (8 * (i % 4)));
  }
  OPENSSL_cleanse(state, sizeof *state);
}

void cosmic_hmac_blake2s_init (struct cosmic_hmac_blake2s *mac,
                               const void *key, size_t key_len) {
  uint8_t pad[COSMIC_BLAKE2S_BLOCK];
  memset(pad, 0, sizeof pad);
  if (key_len > COSMIC_BLAKE2S_BLOCK) {
    struct cosmic_blake2s hashed;
    cosmic_blake2s_init(&hashed, COSMIC_BLAKE2S_MAX, NULL, 0);
    cosmic_blake2s_update(&hashed, key, key_len);
    cosmic_blake2s_final(&hashed, pad);
  } else if (key_len > 0) {
    memcpy(pad, key, key_len);
  }
  for (size_t i = 0; i < sizeof pad; i++) {
    mac->outer_pad[i] = pad[i] ^ 0x5c;
    pad[i] ^= 0x36;
  }
  cosmic_blake2s_init(&mac->inner, COSMIC_BLAKE2S_MAX, NULL, 0);
  cosmic_blake2s_update(&mac->inner, pad, sizeof pad);
  OPENSSL_cleanse(pad, sizeof pad);
}

void cosmic_hmac_blake2s_update (struct cosmic_hmac_blake2s *mac,
                                 const void *data, size_t len) {
  cosmic_blake2s_update(&mac->inner, data, len);
}

void cosmic_hmac_blake2s_final (struct cosmic_hmac_blake2s *mac,
                                uint8_t out[COSMIC_BLAKE2S_MAX]) {
  uint8_t inner[COSMIC_BLAKE2S_MAX];
  cosmic_blake2s_final(&mac->inner, inner);
  struct cosmic_blake2s outer;
  cosmic_blake2s_init(&outer, COSMIC_BLAKE2S_MAX, NULL, 0);
  cosmic_blake2s_update(&outer, mac->outer_pad, sizeof mac->outer_pad);
  cosmic_blake2s_update(&outer, inner, sizeof inner);
  cosmic_blake2s_final(&outer, out);
  OPENSSL_cleanse(inner, sizeof inner);
  OPENSSL_cleanse(mac, sizeof *mac);
}

bool cosmic_is_blake2s (const char *name) {
  return strcmp(name, "blake2s") == 0;
}

static const struct algorithm {
  const char *name;
  const EVP_MD *(*md) (void);
} algorithms[] = {
  {"unsafe-md5", EVP_md5},    {"unsafe-sha1", EVP_sha1},
  {"sha224", EVP_sha224},     {"sha256", EVP_sha256},
  {"sha384", EVP_sha384},     {"sha512", EVP_sha512},
  {"sha3-224", EVP_sha3_224}, {"sha3-256", EVP_sha3_256},
  {"sha3-384", EVP_sha3_384}, {"sha3-512", EVP_sha3_512},
  /* The core's own: no EVP digest. */
  {"blake2s", NULL},
};

const char *cosmic_hash_algorithm_name (size_t i) {
  return i < sizeof algorithms / sizeof *algorithms ? algorithms[i].name : NULL;
}

const EVP_MD *cosmic_hash_algorithm (const char *name) {
  for (size_t i = 0; i < sizeof algorithms / sizeof *algorithms; i++) {
    if (strcmp(algorithms[i].name, name) == 0) {
      return algorithms[i].md == NULL ? NULL : algorithms[i].md();
    }
  }
  return NULL;
}

int cosmic_digest (const char *name, const void *data, size_t len,
                   unsigned char out[COSMIC_DIGEST_MAX], size_t *out_len) {
  if (cosmic_is_blake2s(name)) {
    struct cosmic_blake2s state;
    cosmic_blake2s_init(&state, COSMIC_BLAKE2S_MAX, NULL, 0);
    cosmic_blake2s_update(&state, data, len);
    cosmic_blake2s_final(&state, out);
    *out_len = COSMIC_BLAKE2S_MAX;
    return 0;
  }
  const EVP_MD *md = cosmic_hash_algorithm(name);
  if (md == NULL) {
    return -1;
  }
  unsigned int got = 0;
  if (EVP_Digest(data, len, out, &got, md, NULL) != 1) {
    return 1;
  }
  *out_len = got;
  return 0;
}

/* Streaming digest of exactly `length` bytes from a positioned descriptor.
 * Same returns as [`cosmic_digest`]. */
static int digest_fd (const char *name, int fd, uint64_t offset,
                      uint64_t length, unsigned char out[COSMIC_DIGEST_MAX],
                      size_t *out_len) {
  const EVP_MD *md = cosmic_hash_algorithm(name);
  if (md == NULL) return -1;
  if (offset > (uint64_t)INT64_MAX || length > (uint64_t)INT64_MAX - offset)
    return 1;

  EVP_MD_CTX context;
  EVP_MD_CTX_init(&context);
  int ok = EVP_DigestInit_ex(&context, md, NULL);
  unsigned char bytes[64 * 1024];
  uint64_t consumed = 0;
  while (ok && consumed < length) {
    size_t take = length - consumed < sizeof bytes
                      ? (size_t)(length - consumed)
                      : sizeof bytes;
    ssize_t got;
    do {
      got = pread(fd, bytes, take, (off_t)(offset + consumed));
    } while (got < 0 && errno == EINTR);
    if (got <= 0) {
      ok = 0;
      break;
    }
    ok = EVP_DigestUpdate(&context, bytes, (size_t)got);
    consumed += (uint64_t)got;
  }
  unsigned int finished = 0;
  if (ok) ok = EVP_DigestFinal_ex(&context, out, &finished);
  EVP_MD_CTX_cleanup(&context);
  if (!ok) return 1;
  *out_len = finished;
  return 0;
}

/* HMAC takes a key of any length (RFC 2104); the library takes an empty
 * one only through a non-NULL pointer, so one is given. */
static const unsigned char no_key = 0;

int cosmic_hmac (const char *name, const void *key, size_t key_len,
                 const void *data, size_t len,
                 unsigned char out[COSMIC_DIGEST_MAX], size_t *out_len) {
  if (cosmic_is_blake2s(name)) {
    struct cosmic_hmac_blake2s mac;
    cosmic_hmac_blake2s_init(&mac, key, key_len);
    cosmic_hmac_blake2s_update(&mac, data, len);
    cosmic_hmac_blake2s_final(&mac, out);
    *out_len = COSMIC_BLAKE2S_MAX;
    return 0;
  }
  const EVP_MD *md = cosmic_hash_algorithm(name);
  if (md == NULL) {
    return -1;
  }
  unsigned int got = 0;
  if (HMAC(md, key_len == 0 ? &no_key : key, key_len, data, len, out,
           &got) == NULL) {
    return 1;
  }
  *out_len = got;
  return 0;
}

int cosmic_hmac_setup (HMAC_CTX *ctx, const EVP_MD *md, const void *key,
                       size_t key_len) {
  return HMAC_Init_ex(ctx, key_len == 0 ? &no_key : key, key_len, md,
                      NULL) == 1
             ? 0
             : 1;
}

bool cosmic_sha256_range (int fd, uint64_t offset, uint64_t length,
                          unsigned char out[COSMIC_SHA256_LENGTH]) {
  unsigned char digest[COSMIC_DIGEST_MAX];
  size_t digest_length = 0;
  if (digest_fd("sha256", fd, offset, length, digest, &digest_length) != 0 ||
      digest_length != COSMIC_SHA256_LENGTH)
    return false;
  memcpy(out, digest, COSMIC_SHA256_LENGTH);
  return true;
}

bool cosmic_sha256_range_matches (int fd, uint64_t offset, uint64_t length,
                                  const unsigned char want[COSMIC_SHA256_LENGTH]) {
  unsigned char digest[COSMIC_DIGEST_MAX];
  size_t digest_length = 0;
  return digest_fd("sha256", fd, offset, length, digest,
                          &digest_length) == 0 &&
         digest_length == COSMIC_SHA256_LENGTH &&
         memcmp(digest, want, COSMIC_SHA256_LENGTH) == 0;
}
