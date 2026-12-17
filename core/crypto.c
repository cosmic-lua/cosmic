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

static const struct algorithm {
  const char *name;
  const EVP_MD *(*md) (void);
} algorithms[] = {
  {"unsafe-md5", EVP_md5},    {"unsafe-sha1", EVP_sha1},
  {"sha224", EVP_sha224},     {"sha256", EVP_sha256},
  {"sha384", EVP_sha384},     {"sha512", EVP_sha512},
  {"sha3-224", EVP_sha3_224}, {"sha3-256", EVP_sha3_256},
  {"sha3-384", EVP_sha3_384}, {"sha3-512", EVP_sha3_512},
};

const EVP_MD *cosmic_hash_algorithm (const char *name) {
  for (size_t i = 0; i < sizeof algorithms / sizeof *algorithms; i++) {
    if (strcmp(algorithms[i].name, name) == 0) {
      return algorithms[i].md();
    }
  }
  return NULL;
}

int cosmic_digest (const char *name, const void *data, size_t len,
                   unsigned char out[COSMIC_DIGEST_MAX], size_t *out_len) {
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
