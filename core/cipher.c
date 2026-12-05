#include "cipher.h"

#include <stdlib.h>
#include <string.h>

#include "fail.h"
#include "lauxlib.h"
#include <openssl/aead.h>
#include <openssl/curve25519.h>
#include <openssl/err.h>
#include <openssl/mem.h>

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

static const luaL_Reg module[] = {
  {"seal", cipher_seal},
  {"open", cipher_open},
  {"x25519_public", cipher_x25519_public},
  {"x25519", cipher_x25519},
  {NULL, NULL},
};

int cosmic_open_cipher (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
