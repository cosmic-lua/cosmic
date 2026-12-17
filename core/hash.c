#include "hash.h"

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <openssl/err.h>

#include "check.h"
#include "crypto.h"
#include "fail.h"
#include "lauxlib.h"
#include "lib/sha1.h"
#include "meta.h"
#include "retry.h"

#define HASHER_TYPE "cosmic.hash.hasher"

/* One userdata type for a digest and for an HMAC (`keyed`): they have the same
 * `update` and `digest` and finish the same way. */
struct hasher {
  bool keyed;
  union {
    EVP_MD_CTX hash;
    HMAC_CTX mac;
  } operation;
  /* Set once `digest` has run, setup failed, or the hasher was closed
   * or collected: every method past that point is an error rather than
   * a crash. */
  bool finished;
};

static struct hasher *checked_hasher (lua_State *L) {
  struct hasher *h = luaL_checkudata(L, 1, HASHER_TYPE);
  if (h->finished) {
    luaL_error(L, "hash: the hasher is finished"); /* throws: a use after the
                                                end is a bug, not a
                                                runtime failure */
  }
  return h;
}

/* Pushes a hasher whose operation is initialized and not yet set up.
 * Unfinished, so the collector abandons it, from the moment it exists. */
static struct hasher *new_hasher (lua_State *L, bool keyed) {
  struct hasher *h = lua_newuserdatauv(L, sizeof *h, 0);
  h->keyed = keyed;
  if (keyed) {
    HMAC_CTX_init(&h->operation.mac);
  } else {
    EVP_MD_CTX_init(&h->operation.hash);
  }
  h->finished = false;
  luaL_setmetatable(L, HASHER_TYPE);
  return h;
}

static void abort_hasher (struct hasher *h) {
  if (h->keyed) {
    HMAC_CTX_cleanup(&h->operation.mac);
  } else {
    EVP_MD_CTX_cleanup(&h->operation.hash);
  }
  h->finished = true;
}

/* Returns, for the hasher on top of the stack set up with `status`, the
 * hasher on success, otherwise nil and a Failure. */
static int started (lua_State *L, struct hasher *h, bool ok) {
  if (!ok) {
    abort_hasher(h);
    return cosmic_failure(L, "hash: the hasher failed to start");
  }
  return 1;
}

/* Raises for `name`, which names no digest algorithm: for "md5" and
 * "sha1", the name that does, which says they are broken. */
static _Noreturn void no_algorithm (lua_State *L, const char *name) {
  if (strcmp(name, "md5") == 0 || strcmp(name, "sha1") == 0) {
    luaL_error(L,
               "hash: \"%s\" is broken, its collisions practical: name it "
               "\"unsafe-%s\" where a format needs it",
               name, name);
  }
  luaL_error(L, "hash: no such digest algorithm");
  abort();
}

static int hash_hasher (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  const EVP_MD *md = cosmic_hash_algorithm(name);
  if (md == NULL) no_algorithm(L, name);
  struct hasher *h = new_hasher(L, false);
  return started(L, h, EVP_DigestInit_ex(&h->operation.hash, md, NULL) == 1);
}

static int hash_hmac_hasher (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  size_t key_len;
  const char *key = luaL_checklstring(L, 2, &key_len);
  const EVP_MD *md = cosmic_hash_algorithm(name);
  if (md == NULL) no_algorithm(L, name);
  struct hasher *h = new_hasher(L, true);
  return started(L, h,
                 cosmic_hmac_setup(&h->operation.mac, md, key, key_len) == 0);
}

static int hasher_update (lua_State *L) {
  struct hasher *h = checked_hasher(L);
  size_t len;
  const unsigned char *data =
      (const unsigned char *)luaL_checklstring(L, 2, &len);
  int ok = h->keyed ? HMAC_Update(&h->operation.mac, data, len)
                    : EVP_DigestUpdate(&h->operation.hash, data, len);
  if (ok != 1) {
    abort_hasher(h);
    return luaL_error(L, "hash: the hasher failed"); /* throws: an update failure
                                                   here is not a shape a
                                                   correct caller meets */
  }
  return 0;
}

/* How much of a descriptor feed_fd reads at once, into feed_buffer. */
#define FEED_CHUNK ((size_t)1 << 16)

/* Where feed_fd reads to: one buffer for every call, so hashing a file
 * makes no Lua string per chunk, each fresh memory the allocator faults
 * in and purges again. Not on the stack, where the release core zeroes
 * every local. What a call read is cleared before it returns (the
 * hasher's context still holds a partial block until it finishes). One
 * state runs at a time, on one thread (core/surface.c), so one buffer
 * serves. */
static unsigned char feed_buffer[FEED_CHUNK];

/* feed_fd(hasher, fd, most): feeds the hasher what `fd` reads from its
 * own position, until its end or `most` bytes (at least 1), and only one
 * read of a descriptor that is no regular file, so a pipe or socket
 * returns to Lua as each read would. The count fed, 0 at the end; a
 * failed read after some were fed returns that count, and the next call
 * fails. A failed first read: nil, the error and the errno, as
 * sys.read's. Raises on a finished hasher. */
static int hash_feed_fd (lua_State *L) {
  struct hasher *h = luaL_checkudata(L, 1, HASHER_TYPE);
  if (h->finished) {
    return luaL_error(L, "hash: the hasher is finished"); /* throws: as update */
  }
  int fd = cosmic_checkfd(L, 2);
  lua_Integer most = luaL_checkinteger(L, 3);
  luaL_argcheck(L, most >= 1, 3, "must be at least 1");
  struct stat st;
  bool regular = fstat(fd, &st) == 0 && S_ISREG(st.st_mode);
  lua_Integer fed = 0;
  int failed = 0;
  int ok = 1;
  size_t used = 0; /* the most of feed_buffer a read filled */
  while (fed < most) {
    lua_Integer left = most - fed;
    size_t want = left < (lua_Integer)FEED_CHUNK ? (size_t)left : FEED_CHUNK;
    ssize_t got;
    COSMIC_RETRY(got, read(fd, feed_buffer, want));
    if (got < 0) {
      failed = errno;
      break;
    }
    if (got == 0) break;
    if ((size_t)got > used) used = (size_t)got;
    ok = h->keyed ? HMAC_Update(&h->operation.mac, feed_buffer, (size_t)got)
                  : EVP_DigestUpdate(&h->operation.hash, feed_buffer, (size_t)got);
    if (ok != 1) break;
    fed += got;
    if (!regular) break;
  }
  memset(feed_buffer, 0, used);
  if (ok != 1) {
    abort_hasher(h);
    return luaL_error(L, "hash: the hasher failed"); /* throws: as update */
  }
  if (failed != 0 && fed == 0) return cosmic_fail(L, failed);
  lua_pushinteger(L, fed);
  return 1;
}

static int hasher_digest (lua_State *L) {
  struct hasher *h = checked_hasher(L);
  unsigned char out[COSMIC_DIGEST_MAX];
  size_t out_len = 0;
  unsigned int finished = 0;
  int ok = h->keyed ? HMAC_Final(&h->operation.mac, out, &finished)
                    : EVP_DigestFinal_ex(&h->operation.hash, out, &finished);
  out_len = finished;
  abort_hasher(h); /* releases the context; the hasher is finished */
  if (ok != 1) {
    return cosmic_failure(L, "hash: the hasher failed to finish");
  }
  lua_pushlstring(L, (const char *)out, out_len);
  return 1;
}

/* `__close` and `__gc` alike: abandons an unfinished digest. A
 * finalizer elsewhere can hand a collected hasher back to Lua, where it
 * is finished like any other. */
static int hasher_gc (lua_State *L) {
  struct hasher *h = luaL_checkudata(L, 1, HASHER_TYPE);
  if (!h->finished) {
    abort_hasher(h);
  }
  return 0;
}

/* The sum of the unsigned bytes of data[first..last], 1-based and
 * inclusive, the whole string by default. A range outside the string
 * raises; an empty one (first == last + 1) sums to 0. */
static int hash_byte_sum (lua_State *L) {
  size_t len;
  const unsigned char *data =
      (const unsigned char *)luaL_checklstring(L, 1, &len);
  lua_Integer first = luaL_optinteger(L, 2, 1);
  lua_Integer last = luaL_optinteger(L, 3, (lua_Integer)len);
  luaL_argcheck(L, first >= 1, 2, "first must be at least 1");
  luaL_argcheck(L, last >= 0 && (lua_Unsigned)last <= len, 3,
                "last must be within the string");
  luaL_argcheck(L, first <= last + 1, 2, "first is past last");
  lua_Integer sum = 0;
  for (lua_Integer i = first; i <= last; i++) sum += data[i - 1];
  lua_pushinteger(L, sum);
  return 1;
}

/* equal(a, b): whether two strings hold the same bytes, in a time that depends on their
 * length alone: every byte is compared and the differences accumulate, with
 * no branch on a byte. The accumulator is volatile so the compiler cannot
 * stop the loop at the first difference. For different lengths it returns
 * false at once; a length is not a secret (a MAC's is fixed by its
 * algorithm). */
static int hash_equal (lua_State *L) {
  size_t a_len;
  size_t b_len;
  /* A number would convert to a string; a MAC is never one. */
  luaL_checktype(L, 1, LUA_TSTRING);
  luaL_checktype(L, 2, LUA_TSTRING);
  const unsigned char *a =
      (const unsigned char *)luaL_checklstring(L, 1, &a_len);
  const unsigned char *b =
      (const unsigned char *)luaL_checklstring(L, 2, &b_len);
  if (a_len != b_len) {
    lua_pushboolean(L, 0);
    return 1;
  }
  volatile unsigned char difference = 0;
  for (size_t i = 0; i < a_len; i++) difference |= a[i] ^ b[i];
  lua_pushboolean(L, difference == 0);
  return 1;
}

/* An algorithm nobody has heard of is an argument-shape error and
 * raises; the library refusing a hash it advertises is a bug, and
 * raises too. Neither is a runtime failure a caller could handle. */
static int hashed (lua_State *L, const char *name, int status,
                   const unsigned char *digest, size_t len) {
  if (status == -1) no_algorithm(L, name);
  if (status != 0) {
    ERR_clear_error();
    return luaL_error(L, "hash: the digest failed");
  }
  lua_pushlstring(L, (const char *)digest, len);
  return 1;
}

static int hash_digest (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  size_t len;
  const char *data = luaL_checklstring(L, 2, &len);
  unsigned char digest[COSMIC_DIGEST_MAX];
  size_t digest_len = 0;
  int status = cosmic_digest(name, data, len, digest, &digest_len);
  return hashed(L, name, status, digest, digest_len);
}

static int hash_hmac (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  size_t key_len;
  const char *key = luaL_checklstring(L, 2, &key_len);
  size_t len;
  const char *data = luaL_checklstring(L, 3, &len);
  unsigned char mac[COSMIC_DIGEST_MAX];
  size_t mac_len = 0;
  int status = cosmic_hmac(name, key, key_len, data, len, mac, &mac_len);
  return hashed(L, name, status, mac, mac_len);
}

static uint64_t load_le64 (const unsigned char *p) {
  uint64_t x = 0;
  for (int i = 7; i >= 0; i--) x = (x << 8) | p[i];
  return x;
}

static void store_le64 (unsigned char *p, uint64_t x) {
  for (int i = 0; i < 8; i++) {
    p[i] = (unsigned char)(x & 0xff);
    x >>= 8;
  }
}

static uint64_t rotl64 (uint64_t x, int b) {
  return (x << b) | (x >> (64 - b));
}

static void sip_rounds (uint64_t v[4], int rounds) {
  for (int i = 0; i < rounds; i++) {
    v[0] += v[1]; v[1] = rotl64(v[1], 13); v[1] ^= v[0]; v[0] = rotl64(v[0], 32);
    v[2] += v[3]; v[3] = rotl64(v[3], 16); v[3] ^= v[2];
    v[0] += v[3]; v[3] = rotl64(v[3], 21); v[3] ^= v[0];
    v[2] += v[1]; v[1] = rotl64(v[1], 17); v[1] ^= v[2]; v[2] = rotl64(v[2], 32);
  }
}

/* SipHash (Aumasson and Bernstein, "SipHash: a fast short-input PRF") as
 * its reference implementation computes it: `c` compression rounds per
 * 8-byte word, `d` finalization rounds, and an 8- or 16-byte tag. */
static int hash_siphash (lua_State *L) {
  size_t key_len;
  const unsigned char *key =
      (const unsigned char *)luaL_checklstring(L, 1, &key_len);
  size_t len;
  const unsigned char *data =
      (const unsigned char *)luaL_checklstring(L, 2, &len);
  int c = cosmic_optint(L, 3, 2);
  int d = cosmic_optint(L, 4, 4);
  int size = cosmic_optint(L, 5, 8);
  luaL_argcheck(L, key_len == 16, 1, "the key must be 16 bytes");
  luaL_argcheck(L, c >= 1 && c <= 64, 3, "compression rounds must be 1 to 64");
  luaL_argcheck(L, d >= 1 && d <= 64, 4, "finalization rounds must be 1 to 64");
  luaL_argcheck(L, size == 8 || size == 16, 5, "the tag must be 8 or 16 bytes");
  uint64_t k0 = load_le64(key);
  uint64_t k1 = load_le64(key + 8);
  uint64_t v[4] = {
    k0 ^ UINT64_C(0x736f6d6570736575),
    k1 ^ UINT64_C(0x646f72616e646f6d),
    k0 ^ UINT64_C(0x6c7967656e657261),
    k1 ^ UINT64_C(0x7465646279746573),
  };
  if (size == 16) v[1] ^= 0xee;
  size_t whole = len - len % 8;
  for (size_t at = 0; at < whole; at += 8) {
    uint64_t m = load_le64(data + at);
    v[3] ^= m;
    sip_rounds(v, c);
    v[0] ^= m;
  }
  uint64_t b = (uint64_t)len << 56;
  for (size_t i = 0; i < len % 8; i++) b |= (uint64_t)data[whole + i] << (8 * i);
  v[3] ^= b;
  sip_rounds(v, c);
  v[0] ^= b;
  v[2] ^= size == 16 ? 0xee : 0xff;
  sip_rounds(v, d);
  unsigned char tag[16];
  store_le64(tag, v[0] ^ v[1] ^ v[2] ^ v[3]);
  if (size == 16) {
    v[1] ^= 0xdd;
    sip_rounds(v, d);
    store_le64(tag + 8, v[0] ^ v[1] ^ v[2] ^ v[3]);
  }
  lua_pushlstring(L, (const char *)tag, (size_t)size);
  return 1;
}

static const luaL_Reg hasher_methods[] = {
  {"update", hasher_update},
  {"digest", hasher_digest},
  {NULL, NULL},
};

/* SHA-1 of data with collision detection (sha1dc): the raw digest and
   whether data holds a block of a known near-collision attack. The
   digest is plain SHA-1 either way; the safe-hash mode, which changes
   it on a collision, is off. */
static int hash_sha1dc (lua_State *L) {
  size_t len;
  const char *data = luaL_checklstring(L, 1, &len);
  SHA1_CTX ctx;
  SHA1DCInit(&ctx);
  SHA1DCSetSafeHash(&ctx, 0);
  SHA1DCUpdate(&ctx, data, len);
  unsigned char digest[20];
  int collision = SHA1DCFinal(digest, &ctx);
  lua_pushlstring(L, (const char *)digest, sizeof digest);
  lua_pushboolean(L, collision != 0);
  return 2;
}

static const luaL_Reg module[] = {
  {"sha1dc", hash_sha1dc},
  {"digest", hash_digest},
  {"hmac", hash_hmac},
  {"hasher", hash_hasher},
  {"hmac_hasher", hash_hmac_hasher},
  {"feed_fd", hash_feed_fd},
  {"byte_sum", hash_byte_sum},
  {"equal", hash_equal},
  {"siphash", hash_siphash},
  {NULL, NULL},
};

int cosmic_open_hash (lua_State *L) {
  cosmic_metatable(L, HASHER_TYPE, hasher_gc, hasher_gc, hasher_methods);

  luaL_newlib(L, module);
  return 1;
}
