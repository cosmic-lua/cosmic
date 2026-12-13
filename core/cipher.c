#include "cipher.h"

#include <stdlib.h>
#include <string.h>

#include "fail.h"
#include "lauxlib.h"
#include <openssl/aead.h>
#include <openssl/curve25519.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/experimental/kem_deterministic_api.h>
#include <openssl/mem.h>
#include <openssl/nid.h>

/* The tag every algorithm here appends to its ciphertext, in bytes. */
#define TAG_LENGTH 16

/* An X25519 private key, public key and shared secret alike, in bytes. */
#define X25519_LENGTH 32

/* What an algorithm name names. The one table of them: an algorithm
 * joins by a row here. */
struct aead {
  const char *name;
  const EVP_AEAD *(*algorithm) (void);
  size_t key_length;
  size_t nonce_length;
};

static const struct aead aeads[] = {
  {"chacha20-poly1305", EVP_aead_chacha20_poly1305, 32, 12},
};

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
 * so that no raise finds a context live. The output is a userdata made
 * before the key is loaded, for the same reason.
 *
 * What is wiped: a userdata that held plaintext or a shared secret, once
 * its bytes are a Lua string or the computation failed. What is not: the
 * Lua string, which is the caller's, and that userdata when the push of
 * the string raises for want of memory, where the collector frees it as
 * it is. */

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
  size_t size = length + TAG_LENGTH;
  unsigned char *sealed = lua_newuserdatauv(L, size, 0);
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
    /* throws: with the arguments checked, what is left is the library
     * out of memory or refusing what it advertises */
    return luaL_error(L, "cipher: sealing failed");
  }
  lua_pushlstring(L, (const char *)sealed, sealed_length);
  return 1;
}

static int cipher_open (lua_State *L) {
  const unsigned char *key;
  const unsigned char *nonce;
  const struct aead *aead = checked_aead(L, &key, &nonce);
  size_t length;
  const unsigned char *sealed =
      (const unsigned char *)luaL_checklstring(L, 4, &length);
  size_t aad_length = 0;
  const unsigned char *aad =
      (const unsigned char *)luaL_optlstring(L, 5, "", &aad_length);
  if (length < TAG_LENGTH) {
    lua_pushnil(L);
    lua_pushstring(L, "cipher: the sealed message is shorter than its tag");
    return 2;
  }
  size_t size = length - TAG_LENGTH;
  unsigned char *plaintext = lua_newuserdatauv(L, size, 0);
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
    lua_pushnil(L);
    lua_pushstring(L, "cipher: the sealed message does not authenticate");
    return 2;
  }
  lua_pushlstring(L, (const char *)plaintext, plaintext_length);
  OPENSSL_cleanse(plaintext, size);
  return cosmic_succeeded(L);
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
    lua_pushnil(L);
    lua_pushstring(L, "cipher: the peer's public key is a point of low order");
    return 2;
  }
  lua_pushlstring(L, (const char *)secret, X25519_LENGTH);
  OPENSSL_cleanse(secret, X25519_LENGTH);
  return cosmic_succeeded(L);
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
 * m, deterministically. Nil and why for a key that is not 1184 bytes or
 * fails FIPS 203's modulus check, which encapsulation makes
 * (mlk_kem_check_pk). */
static int cipher_mlkem_encapsulate (lua_State *L) {
  size_t public_length;
  const uint8_t *public = (const uint8_t *)luaL_checklstring(L, 1, &public_length);
  size_t randomness_length = 0;
  const uint8_t *randomness = (const uint8_t *)luaL_optlstring(L, 2, NULL, &randomness_length);
  luaL_argcheck(L, randomness == NULL || randomness_length == mlkem_randomness_size, 2,
                "ML-KEM-768's randomness is 32 bytes");
  if (public_length != mlkem_public_size) {
    lua_pushnil(L);
    lua_pushstring(L, mlkem_bad_public);
    return 2;
  }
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
    lua_pushnil(L);
    lua_pushstring(L, mlkem_bad_public);
    return 2;
  }
  lua_pushlstring(L, (const char *)ciphertext, ciphertext_length);
  lua_pushlstring(L, (const char *)shared, shared_length);
  OPENSSL_cleanse(shared, mlkem_shared_size);
  return 2;
}

/* The 32-byte secret the ciphertext at argument 2 carries under `key`,
 * which this frees: as `secret, ""`, or nil and why for a ciphertext
 * not 1088 bytes. */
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
  return cosmic_succeeded(L);
}

/* Whether the ciphertext at argument 2 is 1088 bytes; pushes nil and why
 * where not. Raises on a non-string. */
static bool mlkem_ciphertext_sized (lua_State *L) {
  size_t length;
  luaL_checklstring(L, 2, &length);
  if (length == mlkem_ciphertext_size) return true;
  lua_pushnil(L);
  lua_pushstring(L, "cipher: an ML-KEM-768 ciphertext is 1088 bytes");
  return false;
}

/* The secret a ciphertext carries under a 64-byte seed. A ciphertext of
 * the right size not made for this key gives another secret (FIPS 203's
 * implicit rejection), never a failure. */
static int cipher_mlkem_decapsulate (lua_State *L) {
  const uint8_t *seed = mlkem_seed(L, 1);
  if (!mlkem_ciphertext_sized(L)) return 2;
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
  if (!mlkem_ciphertext_sized(L)) return 2;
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
