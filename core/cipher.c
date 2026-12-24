#include "cipher.h"

#include <stdlib.h>
#include <string.h>

#include "check.h"
#include "crypto.h"
#include "fail.h"
#include "lauxlib.h"
#include "words.h"
#include <openssl/aead.h>
#include <openssl/curve25519.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/experimental/kem_deterministic_api.h>
#include <openssl/mem.h>
#include <openssl/nid.h>
#include <openssl/poly1305.h>

/* The tag every algorithm here appends to its ciphertext, in bytes. */
#define TAG_LENGTH 16
/* The longest result seal (prefix and sealed message) or open
 * (plaintext) makes in `scratch`: 64 KiB of message, with room for a tag
 * and a packet's header. */
#define SCRATCH ((64 << 10) + 256)

/* An X25519 private key, public key and shared secret alike, in bytes. */
#define X25519_LENGTH 32

/* What an algorithm name names. The one table of them: an algorithm
 * joins by a row here. A row with no AWS-LC algorithm is NaCl's
 * XSalsa20-Poly1305, which the core computes itself. */
struct aead {
  const char *name;
  const EVP_AEAD *(*algorithm) (void);
  size_t key_length;
  size_t nonce_length;
};

static const struct aead aeads[] = {
  {"chacha20-poly1305", EVP_aead_chacha20_poly1305, 32, 12},
  {"xchacha20-poly1305", EVP_aead_xchacha20_poly1305, 32, 24},
  {"xsalsa20-poly1305", NULL, 32, 24},
};

/* Salsa20 (Bernstein, "The Salsa20 family of stream ciphers") and its
 * extensions HSalsa20 and XSalsa20 ("Extending the Salsa20 nonce"), for
 * NaCl's secretbox and box, which AWS-LC does not have. */

/* "expand 32-byte k", the constant of a 32-byte key. */
static const uint32_t salsa_sigma[4] = {0x61707865, 0x3320646e, 0x79622d32,
  0x6b206574};

/* The input block of `key` and the 16 bytes `input` (a nonce and a
 * counter, or HSalsa20's 16-byte nonce). */
static void salsa_setup (uint32_t x[16], const uint8_t key[32],
                         const uint8_t input[16]) {
  x[0] = salsa_sigma[0];
  x[5] = salsa_sigma[1];
  x[10] = salsa_sigma[2];
  x[15] = salsa_sigma[3];
  for (int i = 0; i < 4; i++) {
    x[1 + i] = cosmic_load_le32(key + 4 * i);
    x[11 + i] = cosmic_load_le32(key + 16 + 4 * i);
    x[6 + i] = cosmic_load_le32(input + 4 * i);
  }
}

/* Salsa20's quarter-round of words a, b, c and d of `x`. */
#define SALSA_QR(a, b, c, d) \
  do { \
    x[b] ^= cosmic_rotl32(x[a] + x[d], 7); \
    x[c] ^= cosmic_rotl32(x[b] + x[a], 9); \
    x[d] ^= cosmic_rotl32(x[c] + x[b], 13); \
    x[a] ^= cosmic_rotl32(x[d] + x[c], 18); \
  } while (0)

/* Salsa20's twenty rounds over `x`, in place, with no feed-forward. */
static void salsa_rounds (uint32_t x[16]) {
  for (int i = 0; i < 10; i++) {
    /* Columns, then rows. */
    SALSA_QR(0, 4, 8, 12);
    SALSA_QR(5, 9, 13, 1);
    SALSA_QR(10, 14, 2, 6);
    SALSA_QR(15, 3, 7, 11);
    SALSA_QR(0, 1, 2, 3);
    SALSA_QR(5, 6, 7, 4);
    SALSA_QR(10, 11, 8, 9);
    SALSA_QR(15, 12, 13, 14);
  }
}

/* HSalsa20: the 32-byte key that `key` and a 16-byte `nonce` derive,
 * words 0, 5, 10, 15 and 6 to 9 of the rounds' output. */
static void hsalsa20 (uint8_t out[32], const uint8_t key[32],
                      const uint8_t nonce[16]) {
  uint32_t x[16];
  salsa_setup(x, key, nonce);
  salsa_rounds(x);
  static const int words[8] = {0, 5, 10, 15, 6, 7, 8, 9};
  for (int i = 0; i < 8; i++) cosmic_store_le32(out + 4 * i, x[words[i]]);
  OPENSSL_cleanse(x, sizeof x);
}

/* XORs `len` bytes of `in` with the XSalsa20 keystream of `key` and the
 * 24-byte `nonce`, from byte `skip` of it on, into `out`. */
static void xsalsa20_xor (uint8_t *out, const uint8_t *in, size_t len,
                          const uint8_t key[32], const uint8_t nonce[24],
                          size_t skip) {
  uint8_t subkey[32];
  hsalsa20(subkey, key, nonce);
  uint8_t input[16];
  memcpy(input, nonce + 16, 8);
  uint64_t block = skip / 64;
  size_t at = skip % 64;
  uint8_t stream[64];
  uint32_t x[16];
  uint32_t initial[16];
  size_t done = 0;
  while (done < len) {
    for (int i = 0; i < 8; i++) input[8 + i] = (uint8_t)(block >> (8 * i));
    salsa_setup(initial, subkey, input);
    memcpy(x, initial, sizeof x);
    salsa_rounds(x);
    for (int i = 0; i < 16; i++) cosmic_store_le32(stream + 4 * i, x[i] + initial[i]);
    for (; at < 64 && done < len; at++, done++) out[done] = in[done] ^ stream[at];
    at = 0;
    block++;
  }
  OPENSSL_cleanse(subkey, sizeof subkey);
  OPENSSL_cleanse(stream, sizeof stream);
  OPENSSL_cleanse(x, sizeof x);
  OPENSSL_cleanse(initial, sizeof initial);
}

/* The Poly1305 key of a secretbox: the first 32 bytes of its keystream. */
static void secretbox_mac_key (uint8_t mac_key[32], const uint8_t key[32],
                               const uint8_t nonce[24]) {
  memset(mac_key, 0, 32);
  xsalsa20_xor(mac_key, mac_key, 32, key, nonce, 0);
}

/* The Poly1305 tag of `len` bytes of ciphertext under `mac_key`. */
static void secretbox_tag (uint8_t tag[TAG_LENGTH], const uint8_t mac_key[32],
                           const uint8_t *ciphertext, size_t len) {
  poly1305_state poly;
  CRYPTO_poly1305_init(&poly, mac_key);
  CRYPTO_poly1305_update(&poly, ciphertext, len);
  CRYPTO_poly1305_finish(&poly, tag);
  OPENSSL_cleanse(&poly, sizeof poly);
}

/* NaCl's crypto_secretbox, laid out as Go's nacl/secretbox lays it out:
 * the tag, then the ciphertext, into `sealed` of `len` + 16 bytes. The
 * keystream's first 32 bytes are the tag's key; the message takes the
 * rest. */
static void secretbox_seal (uint8_t *sealed, const uint8_t *plaintext,
                            size_t len, const uint8_t key[32],
                            const uint8_t nonce[24]) {
  uint8_t mac_key[32];
  secretbox_mac_key(mac_key, key, nonce);
  xsalsa20_xor(sealed + TAG_LENGTH, plaintext, len, key, nonce, 32);
  secretbox_tag(sealed, mac_key, sealed + TAG_LENGTH, len);
  OPENSSL_cleanse(mac_key, sizeof mac_key);
}

/* Opens what secretbox_seal made, `len` bytes of it, at least a tag, into
 * `plaintext`: false, and nothing written, when the tag does not
 * authenticate. */
static bool secretbox_open (uint8_t *plaintext, const uint8_t *sealed,
                            size_t len, const uint8_t key[32],
                            const uint8_t nonce[24]) {
  uint8_t mac_key[32];
  uint8_t tag[TAG_LENGTH];
  secretbox_mac_key(mac_key, key, nonce);
  secretbox_tag(tag, mac_key, sealed + TAG_LENGTH, len - TAG_LENGTH);
  OPENSSL_cleanse(mac_key, sizeof mac_key);
  bool ok = CRYPTO_memcmp(tag, sealed, TAG_LENGTH) == 0;
  if (ok) {
    xsalsa20_xor(plaintext, sealed + TAG_LENGTH, len - TAG_LENGTH, key, nonce,
                 32);
  }
  return ok;
}

/* Where a result of up to SCRATCH bytes is made before it becomes a
 * string. Not fresh memory: the allocator hands a freed block back to
 * the kernel at once (core/entry.c), so each call would fault its pages
 * in again. Not the stack, whose locals the release core zeroes. One
 * state runs in a process, on one thread (core/surface.c), and no Lua
 * runs between the first byte written here and the string's copy of
 * them, so one buffer serves. */
static unsigned char scratch[SCRATCH];
_Noreturn static void no_such_algorithm (lua_State *L) {
  luaL_error(L, "cipher: no such algorithm");
  abort(); /* luaL_error never returns */
}

/* The arguments `seal` and `open` share: the algorithm argument 1 names,
 * with the key (argument 2) and the nonce (argument 3) it takes. A name
 * that is no algorithm, or a key or nonce of another length, raises. */
static const struct aead *checked_aead (lua_State *L, const unsigned char **key,
                                        const unsigned char **nonce) {
  size_t name_length;
  const char *name = luaL_checklstring(L, 1, &name_length);
  size_t key_length;
  size_t nonce_length;
  *key = (const unsigned char *)luaL_checklstring(L, 2, &key_length);
  *nonce = (const unsigned char *)luaL_checklstring(L, 3, &nonce_length);
  const struct aead *aead = NULL;
  for (size_t i = 0; i < sizeof aeads / sizeof *aeads; i++) {
    /* By its length too: a name with a NUL and more after it is no name. */
    if (strlen(aeads[i].name) == name_length &&
        memcmp(aeads[i].name, name, name_length) == 0) {
      aead = &aeads[i];
    }
  }
  if (aead == NULL) {
    no_such_algorithm(L);
  }
  luaL_argcheck(L, key_length == aead->key_length, 2,
                "the key is not the algorithm's length");
  luaL_argcheck(L, nonce_length == aead->nonce_length, 3,
                "the nonce is not the algorithm's length");
  return aead;
}

/* Starts `ctx` for one use of `aead` with `key`: 1 on success. The
 * caller ends it with end_aead. */
static int start_aead (const struct aead *aead, EVP_AEAD_CTX *ctx,
                       const unsigned char *key) {
  return EVP_AEAD_CTX_init(ctx, aead->algorithm(), key, aead->key_length,
                           TAG_LENGTH, NULL);
}

/* Ends `ctx`. The library's cleanup does not wipe a ChaCha20 key held in
 * the context, so the whole context is wiped here. What a failure put on
 * the library's error queue is cleared too, so that no later caller
 * reads it as its own. */
static void end_aead (EVP_AEAD_CTX *ctx) {
  EVP_AEAD_CTX_cleanup(ctx);
  OPENSSL_cleanse(ctx, sizeof *ctx);
  ERR_clear_error();
}

/* A key lives in a context on the C stack for exactly one computation:
 * started, used, cleaned up, and all of it between two calls into Lua,
 * so that no raise finds a context live. The output is made in
 * `scratch`, or past SCRATCH bytes in a userdata made before the key is
 * loaded, for the same reason.
 *
 * What is wiped: a buffer that held an opened message, once its bytes
 * are a Lua string, that string was refused its memory, or the message
 * did not authenticate; one that held a shared secret, once its bytes are
 * a Lua string or the computation failed; a seal's buffer that held a
 * message joined from its parts, where the seal failed. What is not: the
 * Lua string, which is the caller's, and a shared secret's buffer when the
 * push of its string raises for want of memory, a userdata the collector
 * frees as it is. */

/* Pushes the string of the bytes argument 1 points at, argument 2 long. */
static int push_bytes (lua_State *L) {
  lua_pushlstring(L, lua_touserdata(L, 1), (size_t)lua_tointeger(L, 2));
  return 1;
}

/* Returns the `size` bytes of `plaintext` as a string and wipes them. The
 * push is protected, so that a refusal of its memory wipes them too and is
 * raised after. No finalizer runs at a C function's own lua_pcall
 * (patch/lua/30-finalizers-at-c-calls-run-predicate.txt), so none opens
 * another message into `scratch` first. */
static int return_plaintext (lua_State *L, unsigned char *plaintext,
                             size_t size) {
  lua_pushcfunction(L, push_bytes);
  lua_pushlightuserdata(L, plaintext);
  lua_pushinteger(L, (lua_Integer)size);
  int status = lua_pcall(L, 2, 1, 0);
  OPENSSL_cleanse(plaintext, size);
  if (status != LUA_OK) return lua_error(L);
  return 1;
}

static int cipher_seal (lua_State *L) {
  const unsigned char *key;
  const unsigned char *nonce;
  const struct aead *aead = checked_aead(L, &key, &nonce);
  size_t length;
  const unsigned char *plaintext =
      (const unsigned char *)luaL_checklstring(L, 4, &length);
  size_t aad_length = 0;
  const unsigned char *aad =
      (const unsigned char *)luaL_optlstring(L, 5, "", &aad_length);
  size_t prefix_length = 0;
  const char *prefix = luaL_optlstring(L, 6, "", &prefix_length);
  size_t rest_length = 0;
  const char *rest = luaL_optlstring(L, 7, "", &rest_length);
  lua_Integer rest_first = luaL_optinteger(L, 8, 1);
  lua_Integer rest_last = luaL_optinteger(L, 9, (lua_Integer)rest_length);
  lua_Integer zeros = luaL_optinteger(L, 10, 0);
  luaL_argcheck(L, rest_first >= 1, 8, "first must be at least 1");
  luaL_argcheck(L, rest_last >= 0 && (lua_Unsigned)rest_last <= rest_length, 9, "last must be within the rest");
  luaL_argcheck(L, rest_first <= rest_last + 1, 8, "first is past last");
  luaL_argcheck(L, zeros >= 0, 10, "the padding must not be negative");
  rest += rest_first - 1;
  rest_length = (size_t)(rest_last - rest_first + 1);
  size_t pad = cosmic_size((uint64_t)zeros);
  if (aead->algorithm == NULL) {
    luaL_argcheck(L, aad_length == 0, 5, "xsalsa20-poly1305 takes no aad");
  }
  luaL_argcheck(L, rest_length <= SIZE_MAX - TAG_LENGTH - length, 7, "the message and its rest are too long");
  luaL_argcheck(L, pad <= SIZE_MAX - TAG_LENGTH - length - rest_length, 10, "the padded message is too long");
  size_t whole = length + rest_length + pad;
  size_t size = whole + TAG_LENGTH;
  luaL_argcheck(L, size <= SIZE_MAX - prefix_length, 6, "the prefix and message are too long");
  /* The prefix goes first in the same buffer, so that the caller joins
   * no header to the message. A result that fits is made in `scratch`,
   * so the one allocation is the string's; a longer one in a userdata,
   * made before the key is loaded. */
  unsigned char *out = scratch;
  if (prefix_length + size > sizeof scratch) out = lua_newuserdatauv(L, prefix_length + size, 0);
  memcpy(out, prefix, prefix_length);
  unsigned char *sealed = out + prefix_length;
  bool parted = rest_length > 0 || pad > 0;
  if (parted) {
    /* A message in parts is joined where its ciphertext goes, and
     * sealed in place there, which both ciphers allow. */
    unsigned char *joined = aead->algorithm == NULL ? sealed + TAG_LENGTH : sealed;
    memcpy(joined, plaintext, length);
    memcpy(joined + length, rest, rest_length);
    memset(joined + length + rest_length, 0, pad);
    plaintext = joined;
    length = whole;
  }
  if (aead->algorithm == NULL) {
    secretbox_seal(sealed, plaintext, length, key, nonce);
    lua_pushlstring(L, (const char *)out, prefix_length + size);
    return 1;
  }
  size_t sealed_length = 0;
  EVP_AEAD_CTX ctx;
  int ok = start_aead(aead, &ctx, key);
  if (ok) {
    ok = EVP_AEAD_CTX_seal(&ctx, sealed, &sealed_length, size, nonce,
                           aead->nonce_length, plaintext, length, aad,
                           aad_length);
  }
  end_aead(&ctx);
  if (!ok) {
    /* A joined message left in the buffer is plaintext. */
    if (parted) OPENSSL_cleanse(sealed, whole);
    /* throws: with the arguments checked, what is left is the library
     * out of memory or refusing what it advertises */
    return luaL_error(L, "cipher: sealing failed");
  }
  lua_pushlstring(L, (const char *)out, prefix_length + sealed_length);
  return 1;
}

static int cipher_open (lua_State *L) {
  const unsigned char *key;
  const unsigned char *nonce;
  const struct aead *aead = checked_aead(L, &key, &nonce);
  size_t whole;
  const unsigned char *message =
      (const unsigned char *)luaL_checklstring(L, 4, &whole);
  size_t aad_length = 0;
  const unsigned char *aad =
      (const unsigned char *)luaL_optlstring(L, 5, "", &aad_length);
  lua_Integer from = luaL_optinteger(L, 6, 1);
  luaL_argcheck(L, from >= 1 && (lua_Unsigned)from - 1 <= whole, 6,
                "the sealed message starts past the string");
  if (aead->algorithm == NULL) {
    luaL_argcheck(L, aad_length == 0, 5, "xsalsa20-poly1305 takes no aad");
  }
  const unsigned char *sealed = message + (from - 1);
  size_t length = whole - (size_t)(from - 1);
  if (length < TAG_LENGTH) return cosmic_failure(L, "cipher: the sealed message is shorter than its tag");
  size_t size = length - TAG_LENGTH;
  /* As in cipher_seal, a plaintext that fits is made in `scratch` and a
   * longer one in a userdata; either is wiped as the comment above
   * says. */
  unsigned char *plaintext = scratch;
  if (size > sizeof scratch) plaintext = lua_newuserdatauv(L, size, 0);
  if (aead->algorithm == NULL) {
    if (!secretbox_open(plaintext, sealed, length, key, nonce)) {
      return cosmic_failure(L, "cipher: the sealed message does not authenticate");
    }
    return return_plaintext(L, plaintext, size);
  }
  size_t plaintext_length = 0;
  EVP_AEAD_CTX ctx;
  if (!start_aead(aead, &ctx, key)) {
    end_aead(&ctx);
    return luaL_error(L, "cipher: opening failed");
  }
  int ok = EVP_AEAD_CTX_open(&ctx, plaintext, &plaintext_length, size, nonce,
                             aead->nonce_length, sealed, length, aad,
                             aad_length);
  end_aead(&ctx);
  if (!ok) {
    /* The library clears what it wrote of a message it refuses; this
     * does not rest on that. Every refusal of arguments already checked
     * is an authentication failure. */
    OPENSSL_cleanse(plaintext, size);
    return cosmic_failure(L, "cipher: the sealed message does not authenticate");
  }
  return return_plaintext(L, plaintext, plaintext_length);
}

/* The X25519 private key at argument 1, raising on one that is not 32
 * bytes. The library clamps it as RFC 7748 says. */
static const unsigned char *x25519_private (lua_State *L) {
  size_t length;
  const unsigned char *private =
      (const unsigned char *)luaL_checklstring(L, 1, &length);
  luaL_argcheck(L, length == X25519_LENGTH, 1,
                "the private key must be 32 bytes");
  return private;
}

static int cipher_x25519_public (lua_State *L) {
  uint8_t public[X25519_LENGTH];
  X25519_public_from_private(public, x25519_private(L));
  lua_pushlstring(L, (const char *)public, sizeof public);
  return 1;
}

static int cipher_x25519 (lua_State *L) {
  const unsigned char *private = x25519_private(L);
  size_t peer_length;
  const unsigned char *peer =
      (const unsigned char *)luaL_checklstring(L, 2, &peer_length);
  luaL_argcheck(L, peer_length == X25519_LENGTH, 2,
                "the peer's public key must be 32 bytes");
  /* The secret is computed into a userdata, not a C local: a userdata
   * can be wiped after the push below, and is the collector's if that
   * push raises, where a local would be left on the stack. */
  unsigned char *secret = lua_newuserdatauv(L, X25519_LENGTH, 0);
  /* X25519 returns 0 for a point of low order, whose secret is all
   * zero: it is never returned. */
  if (!X25519(secret, private, peer)) {
    OPENSSL_cleanse(secret, X25519_LENGTH);
    return cosmic_failure(L, "cipher: the peer's public key is a point of low order");
  }
  lua_pushlstring(L, (const char *)secret, X25519_LENGTH);
  OPENSSL_cleanse(secret, X25519_LENGTH);
  return 1;
}

/* box_key(shared): NaCl's crypto_box_beforenm over an X25519 shared
 * secret, as Go's box.Precompute derives it: HSalsa20 of the secret
 * under a zero nonce, the key of a secretbox between the two parties. */
static int cipher_box_key (lua_State *L) {
  size_t length;
  const uint8_t *shared = (const uint8_t *)luaL_checklstring(L, 1, &length);
  luaL_argcheck(L, length == X25519_LENGTH, 1,
                "the shared secret must be 32 bytes");
  static const uint8_t zero[16] = {0};
  unsigned char *key = lua_newuserdatauv(L, X25519_LENGTH, 0);
  hsalsa20(key, shared, zero);
  lua_pushlstring(L, (const char *)key, X25519_LENGTH);
  OPENSSL_cleanse(key, X25519_LENGTH);
  return 1;
}

/* ML-KEM-768 (FIPS 203): a secret key is its 64-byte seed d || z, from
 * which AWS-LC expands the key pair (ML-KEM.KeyGen_internal); the
 * encapsulation key is 1184 bytes, a ciphertext 1088, a shared secret
 * 32. Each decapsulation expands the seed again. */
enum {
  mlkem_seed_size = 64, mlkem_public_size = 1184, mlkem_expanded_size = 2400,
  mlkem_ciphertext_size = 1088, mlkem_shared_size = 32, mlkem_randomness_size = 32,
};

/* The library's failure, for one this module cannot tell apart from a
 * bug or a lack of memory: raises. */
static int mlkem_raise (lua_State *L, const char *what) {
  ERR_clear_error();
  return luaL_error(L, "cipher: ML-KEM-768 %s failed", what);
}

/* The 64-byte seed at argument `arg`. Raises on another length. */
static const uint8_t *mlkem_seed (lua_State *L, int arg) {
  size_t size;
  const uint8_t *seed = (const uint8_t *)luaL_checklstring(L, arg, &size);
  luaL_argcheck(L, size == mlkem_seed_size, arg, "an ML-KEM-768 seed is 64 bytes");
  return seed;
}

/* The key pair `seed` expands to, or NULL. Calls nothing that raises:
 * the caller frees it before any Lua call that can. */
static EVP_PKEY *mlkem_expand (const uint8_t *seed) {
  size_t size = mlkem_seed_size;
  EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_id(EVP_PKEY_KEM, NULL);
  EVP_PKEY *key = NULL;
  int ok = ctx != NULL && EVP_PKEY_CTX_kem_set_params(ctx, NID_MLKEM768) && EVP_PKEY_keygen_init(ctx) &&
           EVP_PKEY_keygen_deterministic(ctx, &key, seed, &size);
  EVP_PKEY_CTX_free(ctx);
  if (!ok) {
    EVP_PKEY_free(key);
    return NULL;
  }
  return key;
}

static int cipher_mlkem_public (lua_State *L) {
  EVP_PKEY *key = mlkem_expand(mlkem_seed(L, 1));
  if (key == NULL) return mlkem_raise(L, "expanding a seed");
  uint8_t public[mlkem_public_size];
  size_t length = sizeof public;
  int ok = EVP_PKEY_get_raw_public_key(key, public, &length);
  EVP_PKEY_free(key);
  if (!ok || length != sizeof public) return mlkem_raise(L, "exporting a public key");
  lua_pushlstring(L, (const char *)public, length);
  return 1;
}

static int cipher_mlkem_expanded (lua_State *L) {
  const uint8_t *seed = mlkem_seed(L, 1);
  /* Made before the key, so a raise leaves no key unfreed. */
  unsigned char *expanded = lua_newuserdatauv(L, mlkem_expanded_size, 0);
  EVP_PKEY *key = mlkem_expand(seed);
  if (key == NULL) return mlkem_raise(L, "expanding a seed");
  size_t length = mlkem_expanded_size;
  int ok = EVP_PKEY_get_raw_private_key(key, expanded, &length);
  EVP_PKEY_free(key);
  if (!ok || length != mlkem_expanded_size) {
    OPENSSL_cleanse(expanded, mlkem_expanded_size);
    return mlkem_raise(L, "exporting a decapsulation key");
  }
  lua_pushlstring(L, (const char *)expanded, length);
  OPENSSL_cleanse(expanded, mlkem_expanded_size);
  return 1;
}

static const char mlkem_bad_public[] = "cipher: an ML-KEM-768 public key is 1184 bytes of FIPS 203's form";

/* A ciphertext and the 32-byte secret it carries to the holder of the
 * encapsulation key at argument 1; with argument 2, FIPS 203's 32 bytes
 * m, deterministically. Nil and a Failure for a key that is not 1184 bytes or
 * fails FIPS 203's modulus check, which encapsulation makes
 * (mlk_kem_check_pk). */
static int cipher_mlkem_encapsulate (lua_State *L) {
  size_t public_length;
  const uint8_t *public = (const uint8_t *)luaL_checklstring(L, 1, &public_length);
  size_t randomness_length = 0;
  const uint8_t *randomness = (const uint8_t *)luaL_optlstring(L, 2, NULL, &randomness_length);
  luaL_argcheck(L, randomness == NULL || randomness_length == mlkem_randomness_size, 2,
                "ML-KEM-768's randomness is 32 bytes");
  if (public_length != mlkem_public_size) return cosmic_failure(L, mlkem_bad_public);
  unsigned char *shared = lua_newuserdatauv(L, mlkem_shared_size, 0);
  EVP_PKEY *key = EVP_PKEY_kem_new_raw_public_key(NID_MLKEM768, public, public_length);
  EVP_PKEY_CTX *ctx = key == NULL ? NULL : EVP_PKEY_CTX_new(key, NULL);
  if (ctx == NULL) {
    EVP_PKEY_free(key);
    return mlkem_raise(L, "reading a public key");
  }
  uint8_t ciphertext[mlkem_ciphertext_size];
  size_t ciphertext_length = sizeof ciphertext;
  size_t shared_length = mlkem_shared_size;
  int ok = randomness != NULL
               ? EVP_PKEY_encapsulate_deterministic(ctx, ciphertext, &ciphertext_length, shared, &shared_length,
                                                    randomness, &randomness_length)
               : EVP_PKEY_encapsulate(ctx, ciphertext, &ciphertext_length, shared, &shared_length);
  EVP_PKEY_CTX_free(ctx);
  EVP_PKEY_free(key);
  if (!ok) {
    /* The key and context are made; what fails here is the key's
     * modulus check. */
    OPENSSL_cleanse(shared, mlkem_shared_size);
    ERR_clear_error();
    return cosmic_failure(L, mlkem_bad_public);
  }
  lua_pushlstring(L, (const char *)ciphertext, ciphertext_length);
  lua_pushlstring(L, (const char *)shared, shared_length);
  OPENSSL_cleanse(shared, mlkem_shared_size);
  return 2;
}

/* The 32-byte secret the ciphertext at argument 2 carries under `key`,
 * which this frees. */
static int mlkem_decapsulated (lua_State *L, EVP_PKEY *key, unsigned char *shared) {
  size_t ciphertext_length;
  const uint8_t *ciphertext = (const uint8_t *)lua_tolstring(L, 2, &ciphertext_length);
  size_t shared_length = mlkem_shared_size;
  EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new(key, NULL);
  int ok = ctx != NULL && EVP_PKEY_decapsulate(ctx, shared, &shared_length, ciphertext, ciphertext_length);
  EVP_PKEY_CTX_free(ctx);
  EVP_PKEY_free(key);
  if (!ok || shared_length != mlkem_shared_size) {
    OPENSSL_cleanse(shared, mlkem_shared_size);
    return mlkem_raise(L, "decapsulation");
  }
  lua_pushlstring(L, (const char *)shared, shared_length);
  OPENSSL_cleanse(shared, mlkem_shared_size);
  return 1;
}

/* Whether the ciphertext at argument 2 is 1088 bytes. Raises on a
 * non-string. */
static bool mlkem_ciphertext_sized (lua_State *L) {
  size_t length;
  luaL_checklstring(L, 2, &length);
  return length == mlkem_ciphertext_size;
}

static const char mlkem_bad_ciphertext[] = "cipher: an ML-KEM-768 ciphertext is 1088 bytes";

/* The secret a ciphertext carries under a 64-byte seed. A ciphertext of
 * the right size not made for this key gives another secret (FIPS 203's
 * implicit rejection), never a failure. */
static int cipher_mlkem_decapsulate (lua_State *L) {
  const uint8_t *seed = mlkem_seed(L, 1);
  if (!mlkem_ciphertext_sized(L)) return cosmic_failure(L, mlkem_bad_ciphertext);
  unsigned char *shared = lua_newuserdatauv(L, mlkem_shared_size, 0);
  EVP_PKEY *key = mlkem_expand(seed);
  if (key == NULL) return mlkem_raise(L, "expanding a seed");
  return mlkem_decapsulated(L, key, shared);
}

/* The same under a 2400-byte expanded decapsulation key, for NIST's
 * vectors, which give no seed. The library checks the key's hash
 * (mlk_kem_check_sk) as it decapsulates: a bad one raises. */
static int cipher_mlkem_decapsulate_expanded (lua_State *L) {
  size_t secret_length;
  const uint8_t *secret = (const uint8_t *)luaL_checklstring(L, 1, &secret_length);
  luaL_argcheck(L, secret_length == mlkem_expanded_size, 1, "an ML-KEM-768 decapsulation key is 2400 bytes");
  if (!mlkem_ciphertext_sized(L)) return cosmic_failure(L, mlkem_bad_ciphertext);
  unsigned char *shared = lua_newuserdatauv(L, mlkem_shared_size, 0);
  EVP_PKEY *key = EVP_PKEY_kem_new_raw_secret_key(NID_MLKEM768, secret, secret_length);
  if (key == NULL) return mlkem_raise(L, "reading a decapsulation key");
  return mlkem_decapsulated(L, key, shared);
}

static const luaL_Reg module[] = {
  {"seal", cipher_seal},
  {"open", cipher_open},
  {"x25519_public", cipher_x25519_public},
  {"x25519", cipher_x25519},
  {"box_key", cipher_box_key},
  {"mlkem_public", cipher_mlkem_public},
  {"mlkem_expanded", cipher_mlkem_expanded},
  {"mlkem_encapsulate", cipher_mlkem_encapsulate},
  {"mlkem_decapsulate", cipher_mlkem_decapsulate},
  {"mlkem_decapsulate_expanded", cipher_mlkem_decapsulate_expanded},
  {NULL, NULL},
};

int cosmic_open_cipher (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
