#include "hash.h"

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <openssl/err.h>
#include <openssl/mem.h>

#include "check.h"
#include "crypto.h"
#include "fail.h"
#include "lauxlib.h"
#include "lib/sha1.h"
#include "meta.h"
#include "retry.h"

#define HASHER_TYPE "cosmic.hash.hasher"

/* What a hasher computes: a digest or an HMAC through AWS-LC, or either
 * over BLAKE2s, which the core computes itself. */
enum hasher_kind { HASHER_DIGEST, HASHER_HMAC, HASHER_BLAKE2S, HASHER_HMAC_BLAKE2S };

/* One userdata type for every kind: they have the same `update` and
 * `digest` and finish the same way. */
struct hasher {
  enum hasher_kind kind;
  union {
    EVP_MD_CTX hash;
    HMAC_CTX mac;
    struct cosmic_blake2s blake2s;
    struct cosmic_hmac_blake2s hmac_blake2s;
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
static struct hasher *new_hasher (lua_State *L, enum hasher_kind kind) {
  struct hasher *h = lua_newuserdatauv(L, sizeof *h, 0);
  h->kind = kind;
  if (kind == HASHER_HMAC) {
    HMAC_CTX_init(&h->operation.mac);
  } else if (kind == HASHER_DIGEST) {
    EVP_MD_CTX_init(&h->operation.hash);
  }
  h->finished = false;
  luaL_setmetatable(L, HASHER_TYPE);
  return h;
}

static void abort_hasher (struct hasher *h) {
  if (h->kind == HASHER_HMAC) {
    HMAC_CTX_cleanup(&h->operation.mac);
  } else if (h->kind == HASHER_DIGEST) {
    EVP_MD_CTX_cleanup(&h->operation.hash);
  } else {
    OPENSSL_cleanse(&h->operation, sizeof h->operation);
  }
  h->finished = true;
}

/* Feeds `len` bytes to the hasher: 1 on success, as the library's calls
 * return. The core's BLAKE2s cannot fail. */
static int feed (struct hasher *h, const unsigned char *data, size_t len) {
  switch (h->kind) {
    case HASHER_DIGEST:
    return EVP_DigestUpdate(&h->operation.hash, data, len);
    case HASHER_HMAC:
    return HMAC_Update(&h->operation.mac, data, len);
    case HASHER_BLAKE2S:
    cosmic_blake2s_update(&h->operation.blake2s, data, len);
    return 1;
    case HASHER_HMAC_BLAKE2S:
    cosmic_hmac_blake2s_update(&h->operation.hmac_blake2s, data, len);
    return 1;
  }
  return 0;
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

/* The algorithm name argument `arg` holds. One with a NUL in it is no
 * name and raises: the lookup stops at the first NUL, and would read
 * "sha256\0x" as "sha256". */
static const char *checked_name (lua_State *L, int arg) {
  size_t len;
  const char *name = luaL_checklstring(L, arg, &len);
  if (strlen(name) != len) luaL_error(L, "hash: no such digest algorithm");
  return name;
}

static int hash_hasher (lua_State *L) {
  const char *name = checked_name(L, 1);
  if (cosmic_is_blake2s(name)) {
    struct hasher *h = new_hasher(L, HASHER_BLAKE2S);
    cosmic_blake2s_init(&h->operation.blake2s, COSMIC_BLAKE2S_MAX, NULL, 0);
    return 1;
  }
  const EVP_MD *md = cosmic_hash_algorithm(name);
  if (md == NULL) no_algorithm(L, name);
  struct hasher *h = new_hasher(L, HASHER_DIGEST);
  return started(L, h, EVP_DigestInit_ex(&h->operation.hash, md, NULL) == 1);
}

static int hash_hmac_hasher (lua_State *L) {
  const char *name = checked_name(L, 1);
  size_t key_len;
  const char *key = luaL_checklstring(L, 2, &key_len);
  if (cosmic_is_blake2s(name)) {
    struct hasher *h = new_hasher(L, HASHER_HMAC_BLAKE2S);
    cosmic_hmac_blake2s_init(&h->operation.hmac_blake2s, key, key_len);
    return 1;
  }
  const EVP_MD *md = cosmic_hash_algorithm(name);
  if (md == NULL) no_algorithm(L, name);
  struct hasher *h = new_hasher(L, HASHER_HMAC);
  return started(L, h,
                 cosmic_hmac_setup(&h->operation.mac, md, key, key_len) == 0);
}

static int hasher_update (lua_State *L) {
  struct hasher *h = checked_hasher(L);
  size_t len;
  const unsigned char *data =
      (const unsigned char *)luaL_checklstring(L, 2, &len);
  if (feed(h, data, len) != 1) {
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
    ok = feed(h, feed_buffer, (size_t)got);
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
  int ok = 1;
  switch (h->kind) {
    case HASHER_DIGEST:
    ok = EVP_DigestFinal_ex(&h->operation.hash, out, &finished);
    break;
    case HASHER_HMAC:
    ok = HMAC_Final(&h->operation.mac, out, &finished);
    break;
    case HASHER_BLAKE2S:
    cosmic_blake2s_final(&h->operation.blake2s, out);
    finished = COSMIC_BLAKE2S_MAX;
    break;
    case HASHER_HMAC_BLAKE2S:
    cosmic_hmac_blake2s_final(&h->operation.hmac_blake2s, out);
    finished = COSMIC_BLAKE2S_MAX;
    break;
  }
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

/* ones_sum(data, sum, first, last): the ones' complement sum (RFC 1071)
 * of the big-endian 16-bit words of data[first..last], 1-based and
 * inclusive, the whole string by default, added to `sum` (0 by
 * default), folded to 16 bits with its end-around carries. A last odd
 * byte is the high byte of a word whose low byte is zero. A range
 * outside the string, or a negative sum, raises. */
static int hash_ones_sum (lua_State *L) {
  size_t len;
  const unsigned char *data =
      (const unsigned char *)luaL_checklstring(L, 1, &len);
  lua_Integer sum = luaL_optinteger(L, 2, 0);
  lua_Integer first = luaL_optinteger(L, 3, 1);
  lua_Integer last = luaL_optinteger(L, 4, (lua_Integer)len);
  luaL_argcheck(L, sum >= 0, 2, "sum must not be negative");
  luaL_argcheck(L, first >= 1, 3, "first must be at least 1");
  luaL_argcheck(L, last >= 0 && (lua_Unsigned)last <= len, 4,
                "last must be within the string");
  luaL_argcheck(L, first <= last + 1, 3, "first is past last");
  /* sum < 2^63, and each word adds under 2^16: no overflow for any
   * string a process can hold. */
  uint64_t acc = (uint64_t)sum;
  const unsigned char *p = data + (first - 1);
  size_t n = (size_t)(last - first + 1);
  for (; n >= 2; p += 2, n -= 2) acc += (uint64_t)p[0] << 8 | p[1];
  if (n == 1) acc += (uint64_t)p[0] << 8;
  while (acc >> 16) acc = (acc & 0xffff) + (acc >> 16);
  lua_pushinteger(L, (lua_Integer)acc);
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
  const char *name = checked_name(L, 1);
  size_t len;
  const char *data = luaL_checklstring(L, 2, &len);
  unsigned char digest[COSMIC_DIGEST_MAX];
  size_t digest_len = 0;
  int status = cosmic_digest(name, data, len, digest, &digest_len);
  return hashed(L, name, status, digest, digest_len);
}

static int hash_hmac (lua_State *L) {
  const char *name = checked_name(L, 1);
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

/* blake2s(data, key, size): BLAKE2s of `data` with a digest of `size`
 * bytes (1 to 32, 32 by default) under `key` (0 to 32 bytes, "" by
 * default), RFC 7693's keyed hash. Raises on a length out of range. */
static int hash_blake2s (lua_State *L) {
  size_t len;
  const char *data = luaL_checklstring(L, 1, &len);
  size_t key_len = 0;
  const char *key = luaL_optlstring(L, 2, "", &key_len);
  int size = cosmic_optint(L, 3, COSMIC_BLAKE2S_MAX);
  luaL_argcheck(L, key_len <= COSMIC_BLAKE2S_MAX, 2,
                "the key must be at most 32 bytes");
  luaL_argcheck(L, size >= 1 && size <= COSMIC_BLAKE2S_MAX, 3,
                "the size must be 1 to 32 bytes");
  struct cosmic_blake2s state;
  cosmic_blake2s_init(&state, (size_t)size, key, key_len);
  cosmic_blake2s_update(&state, data, len);
  uint8_t out[COSMIC_BLAKE2S_MAX];
  cosmic_blake2s_final(&state, out);
  lua_pushlstring(L, (const char *)out, (size_t)size);
  return 1;
}

/* algorithms(): the names of the digest algorithms, as a list in the
 * core's table order. */
static int hash_algorithms (lua_State *L) {
  lua_newtable(L);
  const char *name;
  for (size_t i = 0; (name = cosmic_hash_algorithm_name(i)) != NULL; i++) {
    lua_pushstring(L, name);
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  return 1;
}

static const luaL_Reg hasher_methods[] = {
  {"update", hasher_update},
  {"digest", hasher_digest},
  {NULL, NULL},
};

/* SHA-1 of data, and of more after it where given, with collision
   detection (sha1dc): the raw digest and whether the bytes hold a block
   of a known near-collision attack. The digest is plain SHA-1 either
   way; the safe-hash mode, which changes it on a collision, is off. */
static int hash_sha1dc (lua_State *L) {
  size_t len;
  const char *data = luaL_checklstring(L, 1, &len);
  size_t more_len;
  const char *more = luaL_optlstring(L, 2, "", &more_len);
  SHA1_CTX ctx;
  SHA1DCInit(&ctx);
  SHA1DCSetSafeHash(&ctx, 0);
  SHA1DCUpdate(&ctx, data, len);
  SHA1DCUpdate(&ctx, more, more_len);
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
  {"ones_sum", hash_ones_sum},
  {"equal", hash_equal},
  {"siphash", hash_siphash},
  {"blake2s", hash_blake2s},
  {"algorithms", hash_algorithms},
  {NULL, NULL},
};

int cosmic_open_hash (lua_State *L) {
  cosmic_metatable(L, HASHER_TYPE, hasher_gc, hasher_gc, hasher_methods);

  luaL_newlib(L, module);
  return 1;
}
