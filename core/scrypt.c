/* scrypt (RFC 7914), the slow hash of a password, in steps of about a
 * millisecond: a server takes them between its other tasks, where one call
 * of AWS-LC's EVP_PBE_scrypt would hold every visitor up until its end.
 *
 * A Salsa20 block is kept as the four diagonals of its 4x4 matrix, not its
 * rows, so that a round is the same few vector operations on every line. */

#include "scrypt.h"

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>

#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/mem.h>

#include "check.h"
#include "errnos.h"
#include "fail.h"
#include "lauxlib.h"
#include "meta.h"
#include "words.h"

#define SCRYPT_TYPE "cosmic.scrypt.run"

#define SALSA_BYTES 64
#define KEY_BYTES 32

/* What one step mixes: about a millisecond's work. */
#define STEP_BLOCKS (((size_t)1 << 20) / SALSA_BYTES)

typedef uint32_t line __attribute__((vector_size(16)));

struct salsa {
  line a, b, c, d;
};

/* The word of a block's bytes that each word of its diagonals is. */
static const uint8_t diagonal[16] = {0, 5, 10, 15, 4, 9, 14, 3,
  8, 13, 2, 7, 12, 1, 6, 11};

struct run {
  /* One mapping, fresh from the kernel and given back to it, so no other
   * allocation ever holds what a password led to. It holds the `lanes`
   * blocks of B as bytes, then two blocks to mix in, then the table. */
  uint8_t *map; /* NULL once finished */
  size_t size;
  size_t block; /* Salsa20 blocks in one scrypt block, 2r */
  size_t count; /* N, a power of 2 */
  size_t lanes; /* p */
  size_t lane;  /* the lane being mixed */
  size_t at;    /* how many of its 2N mixes are done */
  struct salsa *now, *next;
  struct salsa *table;
};

static inline line turned (line x, int by) {
  return (x << by) | (x >> (32 - by));
}

/* Salsa20/8 of `x`, with its feed-forward. */
static inline void salsa8 (struct salsa *x) {
  line a = x->a, b = x->b, c = x->c, d = x->d;
  for (int i = 0; i < 4; i++) {
    b ^= turned(a + d, 7);
    c ^= turned(b + a, 9);
    d ^= turned(c + b, 13);
    a ^= turned(d + c, 18);
    /* The rows, brought to where the columns were. */
    b = __builtin_shufflevector(b, b, 3, 0, 1, 2);
    c = __builtin_shufflevector(c, c, 2, 3, 0, 1);
    d = __builtin_shufflevector(d, d, 1, 2, 3, 0);
    d ^= turned(a + b, 7);
    c ^= turned(d + a, 9);
    b ^= turned(c + d, 13);
    a ^= turned(b + c, 18);
    b = __builtin_shufflevector(b, b, 1, 2, 3, 0);
    c = __builtin_shufflevector(c, c, 2, 3, 0, 1);
    d = __builtin_shufflevector(d, d, 3, 0, 1, 2);
  }
  x->a += a;
  x->b += b;
  x->c += c;
  x->d += d;
}

static inline void xor_into (struct salsa *x, const struct salsa *y) {
  x->a ^= y->a;
  x->b ^= y->b;
  x->c ^= y->c;
  x->d ^= y->d;
}

/* scryptBlockMix of `in`, or of `in` XOR `with` where given, into `out`,
 * which is neither. Each is `block` Salsa20 blocks. */
static void block_mix (struct salsa *restrict out, const struct salsa *in,
                       const struct salsa *with, size_t block) {
  struct salsa x = in[block - 1];
  if (with != NULL) xor_into(&x, &with[block - 1]);
  for (size_t i = 0; i < block; i++) {
    xor_into(&x, &in[i]);
    if (with != NULL) xor_into(&x, &with[i]);
    salsa8(&x);
    out[i / 2 + (i & 1) * (block / 2)] = x;
  }
}

static uint8_t *lane_bytes (const struct run *run) {
  return run->map + run->lane * run->block * SALSA_BYTES;
}

/* The next lane's bytes, as the table's first entry. */
static void load_lane (struct run *run) {
  const uint8_t *bytes = lane_bytes(run);
  for (size_t i = 0; i < run->block; i++) {
    uint32_t words[16];
    for (int w = 0; w < 16; w++) {
      words[w] = cosmic_load_le32(bytes + i * SALSA_BYTES + 4 * (size_t)diagonal[w]);
    }
    memcpy(&run->table[i], words, sizeof words);
  }
  run->at = 0;
}

static void store_lane (const struct run *run) {
  uint8_t *bytes = lane_bytes(run);
  for (size_t i = 0; i < run->block; i++) {
    uint32_t words[16];
    memcpy(words, &run->now[i], sizeof words);
    for (int w = 0; w < 16; w++) {
      cosmic_store_le32(bytes + i * SALSA_BYTES + 4 * (size_t)diagonal[w], words[w]);
    }
  }
}

/* One of a lane's 2N mixes: the first N fill the table, each entry from the
 * one before, and the rest read it at places the mix itself names. */
static void mix_once (struct run *run) {
  if (run->at < run->count) {
    const struct salsa *entry = run->table + run->at * run->block;
    struct salsa *out = run->at + 1 < run->count ? run->table + (run->at + 1) * run->block
                                                 : run->now;
    block_mix(out, entry, NULL, run->block);
  } else {
    size_t place = (size_t)run->now[run->block - 1].a[0] & (run->count - 1);
    block_mix(run->next, run->now, run->table + place * run->block, run->block);
    struct salsa *mixed = run->next;
    run->next = run->now;
    run->now = mixed;
  }
  run->at++;
}

static void release (struct run *run) {
  if (run->map != NULL) munmap(run->map, run->size);
  run->map = NULL;
}

static int run_gc (lua_State *L) {
  release(luaL_checkudata(L, 1, SCRYPT_TYPE));
  return 0;
}

/* PBKDF2 with one round of HMAC-SHA-256, which begins and ends scrypt. It
 * fails only where the library has no memory: finishes `run` and raises
 * then, as Lua does. `salt` may lie in the run's mapping. */
static void stretch (lua_State *L, struct run *run, const char *password, size_t password_len,
                     const uint8_t *salt, size_t salt_len, uint8_t *out, size_t len) {
  if (PKCS5_PBKDF2_HMAC(password, password_len, salt, salt_len, 1, EVP_sha256(), len, out) != 1) {
    ERR_clear_error();
    release(run);
    luaL_error(L, "not enough memory");
  }
}

/* start(password, salt, log2_n, r, p): a run of scrypt that has mixed
 * nothing yet, or nil and a Failure where its memory, 128 * r * (N + p + 2)
 * bytes, is refused. Raises on a cost out of range. */
static int scrypt_start (lua_State *L) {
  size_t password_len;
  const char *password = luaL_checklstring(L, 1, &password_len);
  size_t salt_len;
  const char *salt = luaL_checklstring(L, 2, &salt_len);
  size_t log2_n = (size_t)cosmic_checkint(L, 3);
  int r = cosmic_checkint(L, 4);
  int p = cosmic_checkint(L, 5);
  luaL_argcheck(L, r >= 1 && r <= 32, 4, "r must be 1 to 32");
  /* RFC 7914 bounds N under 2^(16r). */
  luaL_argcheck(L, log2_n >= 1 && log2_n <= 24 && log2_n < 16 * (size_t)r, 3,
                "N must be 2^1 to 2^24, and under 2^(16r)");
  luaL_argcheck(L, p >= 1 && p <= 64, 5, "p must be 1 to 64");
  struct run *run = lua_newuserdatauv(L, sizeof *run, 1);
  memset(run, 0, sizeof *run);
  luaL_setmetatable(L, SCRYPT_TYPE);
  lua_pushvalue(L, 1);
  lua_setiuservalue(L, -2, 1);
  run->block = 2 * (size_t)r;
  run->count = (size_t)1 << log2_n;
  run->lanes = (size_t)p;
  size_t each = run->block * SALSA_BYTES;
  run->size = cosmic_size((uint64_t)each * (run->lanes + 2 + run->count));
  void *map = mmap(NULL, run->size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (map == MAP_FAILED) {
    return cosmic_failure(L, lua_pushfstring(L, "password: no memory for the hash: %s",
                                             cosmic_errno_describe(errno, NULL)));
  }
  run->map = map;
  run->now = (struct salsa *)(void *)(run->map + each * run->lanes);
  run->next = run->now + run->block;
  run->table = run->next + run->block;
  stretch(L, run, password, password_len, (const uint8_t *)salt, salt_len, run->map, each * run->lanes);
  load_lane(run);
  return 1;
}

/* step(run): mixes for about a millisecond. The 32-byte key once all is
 * mixed, when the run is finished, and nil before. Raises on a finished
 * run. */
static int run_step (lua_State *L) {
  struct run *run = luaL_checkudata(L, 1, SCRYPT_TYPE);
  if (run->map == NULL) return luaL_error(L, "scrypt: the run is finished");
  size_t mixes = STEP_BLOCKS / run->block;
  for (size_t i = 0; i < mixes; i++) {
    mix_once(run);
    if (run->at < 2 * run->count) continue;
    store_lane(run);
    run->lane++;
    if (run->lane < run->lanes) {
      load_lane(run);
      continue;
    }
    uint8_t key[KEY_BYTES];
    size_t password_len;
    lua_getiuservalue(L, 1, 1);
    const char *password = luaL_checklstring(L, -1, &password_len);
    stretch(L, run, password, password_len, run->map, run->lanes * run->block * SALSA_BYTES, key, sizeof key);
    release(run);
    lua_pushlstring(L, (const char *)key, sizeof key);
    OPENSSL_cleanse(key, sizeof key);
    return 1;
  }
  lua_pushnil(L);
  return 1;
}

static const luaL_Reg run_methods[] = {
  {"step", run_step},
  {NULL, NULL},
};

static const luaL_Reg module[] = {
  {"start", scrypt_start},
  {NULL, NULL},
};

int cosmic_open_scrypt (lua_State *L) {
  cosmic_metatable(L, SCRYPT_TYPE, run_gc, run_gc, run_methods);
  luaL_newlib(L, module);
  return 1;
}
