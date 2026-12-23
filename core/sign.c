#include "sign.h"

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include <openssl/bn.h>
#include <openssl/curve25519.h>
#include <openssl/ec.h>
#include <openssl/ec_key.h>
#include <openssl/ecdsa.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/mem.h>
#include <openssl/nid.h>
#include <openssl/rsa.h>
#include <openssl/sha.h>
#include <stdlib.h>

#include "check.h"
#include "lauxlib.h"
#include "meta.h"

/* Fails a call with `message`, after the library's error queue is
 * cleared, so that its entries do not reach a later caller. */
_Noreturn static void raise_cleared (lua_State *L, const char *message) {
  ERR_clear_error();
  luaL_error(L, "%s", message);
  abort(); /* unreachable: luaL_error does not return */
}

/* A secret read once and signed with many times: what [`cosmic.key`]
 * holds of a key that signs beside the secret itself. Opaque to Lua,
 * so that neither half of a pair can be changed under a signature: an
 * Ed25519 signature under another public key than its secret's gives the
 * secret away. */
#define SIGNING_KEY_TYPE "cosmic.signing_key"

enum signing_key_kind {
  /* Collected: its secret is wiped. A finalizer elsewhere can hand a
   * collected key back to Lua, where it signs nothing. */
  KEY_COLLECTED,
  KEY_ED25519,
  KEY_P256,
  KEY_RSA,
  KEY_MLDSA,
};

struct signing_key {
  enum signing_key_kind kind;
  union {
    /* AWS-LC's private key: the seed, then the public key. */
    uint8_t ed25519[ED25519_PRIVATE_KEY_LEN];
    /* Each pointer is NULL until its key is read. A P-256 key holds the
     * scalar alone, not its public point. */
    EC_KEY *p256;
    /* The library keeps the key's Montgomery values and its blinding in
     * it. */
    RSA *rsa;
    /* The key a seed expands to, at any of the levels. */
    EVP_PKEY *mldsa;
  } as;
};

/* Pushes a signing key of `kind` that holds nothing yet, which the
 * collector frees and wipes from the moment it exists. */
static struct signing_key *new_signing_key (lua_State *L,
                                            enum signing_key_kind kind) {
  struct signing_key *key = lua_newuserdatauv(L, sizeof *key, 0);
  memset(key, 0, sizeof *key);
  key->kind = kind;
  luaL_setmetatable(L, SIGNING_KEY_TYPE);
  return key;
}

/* The signing key at argument 1. Raises on one of another kind. */
static struct signing_key *checked_signing_key (lua_State *L,
                                                enum signing_key_kind kind) {
  struct signing_key *key = luaL_checkudata(L, 1, SIGNING_KEY_TYPE);
  luaL_argcheck(L, key->kind != KEY_COLLECTED, 1,
                "sign: the key was collected");
  luaL_argcheck(L, key->kind == kind, 1, "sign: a key of another algorithm");
  return key;
}

static int signing_key_gc (lua_State *L) {
  struct signing_key *key = luaL_checkudata(L, 1, SIGNING_KEY_TYPE);
  /* Each wipes the secret it frees. */
  if (key->kind == KEY_P256) {
    EC_KEY_free(key->as.p256);
  } else if (key->kind == KEY_RSA) {
    RSA_free(key->as.rsa);
  } else if (key->kind == KEY_MLDSA) {
    EVP_PKEY_free(key->as.mldsa);
  }
  OPENSSL_cleanse(&key->as, sizeof key->as);
  key->kind = KEY_COLLECTED;
  return 0;
}

static int sign_ed25519_key (lua_State *L) {
  size_t size;
  const char *seed = luaL_checklstring(L, 1, &size);
  if (size != ED25519_SEED_LEN) {
    luaL_error(L, "sign: an Ed25519 seed is 32 bytes");
  }
  struct signing_key *key = new_signing_key(L, KEY_ED25519);
  uint8_t public[ED25519_PUBLIC_KEY_LEN];
  ED25519_keypair_from_seed(public, key->as.ed25519, (const uint8_t *)seed);
  return 1;
}

static int sign_ed25519_public (lua_State *L) {
  const struct signing_key *key = checked_signing_key(L, KEY_ED25519);
  lua_pushlstring(L, (const char *)key->as.ed25519 + ED25519_SEED_LEN,
                  ED25519_PUBLIC_KEY_LEN);
  return 1;
}

static int sign_ed25519 (lua_State *L) {
  const struct signing_key *key = checked_signing_key(L, KEY_ED25519);
  size_t size;
  const char *message = luaL_checklstring(L, 2, &size);
  uint8_t signature[ED25519_SIGNATURE_LEN];
  if (!ED25519_sign(signature, (const uint8_t *)message, size,
                    key->as.ed25519)) {
    raise_cleared(L, "sign: Ed25519 signing failed");
  }
  lua_pushlstring(L, (const char *)signature, sizeof signature);
  return 1;
}

/* The encodings of the points of small order, the sign bit aside: y of
 * 0, 1, p - 1 and the two order-8 values. Under any of them as the key,
 * one signature (R the neutral point, S 0) verifies for some messages or
 * for all, and the library takes it. The library itself refuses the
 * other encodings of 0 and 1, p and p + 1, as it does every y of p or
 * more. */
static const uint8_t small_order[][ED25519_PUBLIC_KEY_LEN] = {
  {0},
  {1},
  {0x26, 0xe8, 0x95, 0x8f, 0xc2, 0xb2, 0x27, 0xb0, 0x45, 0xc3, 0xf4,
    0x89, 0xf2, 0xef, 0x98, 0xf0, 0xd5, 0xdf, 0xac, 0x05, 0xd3, 0xc6,
    0x33, 0x39, 0xb1, 0x38, 0x02, 0x88, 0x6d, 0x53, 0xfc, 0x05},
  {0xc7, 0x17, 0x6a, 0x70, 0x3d, 0x4d, 0xd8, 0x4f, 0xba, 0x3c, 0x0b,
    0x76, 0x0d, 0x10, 0x67, 0x0f, 0x2a, 0x20, 0x53, 0xfa, 0x2c, 0x39,
    0xcc, 0xc6, 0x4e, 0xc7, 0xfd, 0x77, 0x92, 0xac, 0x03, 0x7a},
  {0xec, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f},
};

/* Whether the 32-byte key `public` is a point of small order. */
static bool of_small_order (const uint8_t *public) {
  for (size_t i = 0; i < sizeof small_order / sizeof small_order[0]; i++) {
    if (memcmp(public, small_order[i], ED25519_PUBLIC_KEY_LEN - 1) == 0 &&
        (public[ED25519_PUBLIC_KEY_LEN - 1] & 0x7f) ==
            small_order[i][ED25519_PUBLIC_KEY_LEN - 1]) {
      return true;
    }
  }
  return false;
}

static int sign_ed25519_verify (lua_State *L) {
  size_t public_length;
  size_t message_length;
  size_t signature_length;
  const char *public = luaL_checklstring(L, 1, &public_length);
  const char *message = luaL_checklstring(L, 2, &message_length);
  const char *signature = luaL_checklstring(L, 3, &signature_length);
  bool verified = public_length == ED25519_PUBLIC_KEY_LEN &&
                  signature_length == ED25519_SIGNATURE_LEN &&
                  !of_small_order((const uint8_t *)public) &&
                  ED25519_verify((const uint8_t *)message, message_length,
                                 (const uint8_t *)signature,
                                 (const uint8_t *)public) == 1;
  ERR_clear_error();
  lua_pushboolean(L, verified);
  return 1;
}

enum {
  p256_secret_size = 32,
  p256_public_size = 65,
  p256_signature_size = 64,
  p256_scalar_size = 32,
};

/* A new P-256 key with no secret or public point, or NULL when memory
 * runs out. */
static EC_KEY *p256_new (void) {
  return EC_KEY_new_by_curve_name(NID_X9_62_prime256v1);
}

/* Reads the 32-byte secret at argument 1 into a new key, without its
 * public point. Raises on a secret of another length, or one that is not
 * a scalar from 1 to the group order less 1, and on any other failure of
 * the library. The caller holds the key in a signing key. */
static EC_KEY *p256_import (lua_State *L) {
  size_t size;
  const char *secret = luaL_checklstring(L, 1, &size);
  if (size != p256_secret_size) {
    luaL_error(L, "sign: a P-256 secret is 32 bytes");
  }
  EC_KEY *key = p256_new();
  BIGNUM *scalar = BN_bin2bn((const uint8_t *)secret, size, NULL);
  if (key == NULL || scalar == NULL) {
    EC_KEY_free(key);
    BN_clear_free(scalar);
    raise_cleared(L, "sign: importing a P-256 secret failed");
  }
  int ok = EC_KEY_set_private_key(key, scalar);
  BN_clear_free(scalar);
  if (!ok) {
    EC_KEY_free(key);
    raise_cleared(L, "sign: not a P-256 secret: no scalar from 1 to n - 1");
  }
  return key;
}

static int sign_p256_secret (lua_State *L) {
  EC_KEY *key = p256_new();
  uint8_t secret[p256_secret_size];
  int ok = key != NULL && EC_KEY_generate_key(key) &&
           BN_bn2bin_padded(secret, sizeof secret,
                            EC_KEY_get0_private_key(key));
  EC_KEY_free(key);
  if (!ok) {
    OPENSSL_cleanse(secret, sizeof secret);
    raise_cleared(L, "sign: generating a P-256 key failed");
  }
  /* A refused push raises past the wipe, leaving this frame's copy on
   * the stack; the key itself is already freed, which wipes it. */
  lua_pushlstring(L, (const char *)secret, sizeof secret);
  OPENSSL_cleanse(secret, sizeof secret);
  return 1;
}

static int sign_p256_key (lua_State *L) {
  struct signing_key *key = new_signing_key(L, KEY_P256);
  key->as.p256 = p256_import(L);
  return 1;
}

static int sign_p256_public (lua_State *L) {
  const EC_KEY *key = checked_signing_key(L, KEY_P256)->as.p256;
  const EC_GROUP *group = EC_KEY_get0_group(key);
  EC_POINT *point = EC_POINT_new(group);
  uint8_t public[p256_public_size];
  int ok = point != NULL &&
           EC_POINT_mul(group, point, EC_KEY_get0_private_key(key), NULL,
                        NULL, NULL) &&
           EC_POINT_point2oct(group, point, POINT_CONVERSION_UNCOMPRESSED,
                              public, sizeof public,
                              NULL) == sizeof public;
  EC_POINT_free(point);
  if (!ok) {
    raise_cleared(L, "sign: computing a P-256 public key failed");
  }
  lua_pushlstring(L, (const char *)public, sizeof public);
  return 1;
}

/* Signs by ECDSA with the library's nonce, which mixes the secret, the
 * digest and fresh random bytes: two signatures of one message differ,
 * and a weak random source alone does not reveal the secret. */
static int sign_p256 (lua_State *L) {
  const EC_KEY *key = checked_signing_key(L, KEY_P256)->as.p256;
  size_t size;
  const char *message = luaL_checklstring(L, 2, &size);
  uint8_t digest[SHA256_DIGEST_LENGTH];
  SHA256((const uint8_t *)message, size, digest);
  ECDSA_SIG *sig = ECDSA_do_sign(digest, sizeof digest, key);
  uint8_t signature[p256_signature_size];
  int ok = sig != NULL &&
           BN_bn2bin_padded(signature, p256_scalar_size, sig->r) &&
           BN_bn2bin_padded(signature + p256_scalar_size, p256_scalar_size,
                            sig->s);
  ECDSA_SIG_free(sig);
  if (!ok) {
    raise_cleared(L, "sign: P-256 signing failed");
  }
  lua_pushlstring(L, (const char *)signature, sizeof signature);
  return 1;
}

/* Whether `signature` (R, S) is one of the SHA-256 `digest` under the
 * uncompressed point `public`. Decoding refuses a point that is not on
 * the curve, and verifying refuses an R or S outside 1 to n - 1. */
static bool p256_verified (const uint8_t public[p256_public_size],
                           const uint8_t digest[SHA256_DIGEST_LENGTH],
                           const uint8_t signature[p256_signature_size]) {
  EC_KEY *key = p256_new();
  EC_POINT *point = key == NULL ? NULL : EC_POINT_new(EC_KEY_get0_group(key));
  ECDSA_SIG *sig = ECDSA_SIG_new();
  bool verified =
      point != NULL && sig != NULL && public[0] == 0x04 &&
      EC_POINT_oct2point(EC_KEY_get0_group(key), point, public,
                         p256_public_size, NULL) &&
      EC_KEY_set_public_key(key, point) &&
      BN_bin2bn(signature, p256_scalar_size, sig->r) != NULL &&
      BN_bin2bn(signature + p256_scalar_size, p256_scalar_size, sig->s) !=
          NULL &&
      ECDSA_do_verify(digest, SHA256_DIGEST_LENGTH, sig, key) == 1;
  ECDSA_SIG_free(sig);
  EC_POINT_free(point);
  EC_KEY_free(key);
  return verified;
}

static int sign_p256_verify (lua_State *L) {
  size_t public_length;
  size_t message_length;
  size_t signature_length;
  const char *public = luaL_checklstring(L, 1, &public_length);
  const char *message = luaL_checklstring(L, 2, &message_length);
  const char *signature = luaL_checklstring(L, 3, &signature_length);
  bool verified = false;
  /* Any failure, the library's own included, makes verify return false:
   * the contract is that verify never raises. */
  if (public_length == p256_public_size &&
      signature_length == p256_signature_size) {
    uint8_t digest[SHA256_DIGEST_LENGTH];
    SHA256((const uint8_t *)message, message_length, digest);
    verified = p256_verified((const uint8_t *)public, digest,
                             (const uint8_t *)signature);
    ERR_clear_error();
  }
  lua_pushboolean(L, verified);
  return 1;
}

enum {
  rsa_bits_min = 2048,
  rsa_bits_max = 4096,
  rsa_bits_default = 2048,
  /* A bound on a DER RSAPrivateKey of rsa_bits_max: n and d at 513
   * bytes, the five half-size values at 257, e, and the tags and lengths
   * of each. */
  rsa_secret_max = 5 * (rsa_bits_max / 8),
  /* A bound on a DER RSAPublicKey of rsa_bits_max: n at 513 bytes, an e
   * of at most 33 bits (the most AWS-LC takes), and their tags and
   * lengths. */
  rsa_public_max = rsa_bits_max / 8 + 32,
  rsa_signature_max = rsa_bits_max / 8,
};

/* Whether `rsa` is a key that signing and verifying take: from 2048 to
 * 4096 bits, its modulus a whole number of bytes. */
static bool rsa_sized (const RSA *rsa) {
  unsigned bits = RSA_bits(rsa);
  return bits >= rsa_bits_min && bits <= rsa_bits_max && bits % 8 == 0;
}

/* Reads the DER RSAPrivateKey at argument 1 into a new key. Raises on
 * bytes the library cannot read as one or whose values are not a
 * consistent key, its public exponent of more than 33 bits included, on
 * a key of fewer than 2048 bits or more than 4096 or whose modulus is
 * not a whole number of bytes. The caller frees the key
 * before any Lua call that can raise, or holds it in a signing key. */
static RSA *rsa_import (lua_State *L) {
  size_t size;
  const char *secret = luaL_checklstring(L, 1, &size);
  RSA *rsa = RSA_private_key_from_bytes((const uint8_t *)secret, size);
  /* The library also reads a key whose e, primes and CRT values are all
   * zero, with n and d alone; it would sign under one unblinded. Such a
   * key is refused here, as Mbed TLS refused it. */
  if (rsa != NULL && RSA_get0_e(rsa) == NULL) {
    RSA_free(rsa);
    rsa = NULL;
  }
  if (rsa == NULL) {
    raise_cleared(L, "sign: not an RSA secret: no DER RSAPrivateKey");
  }
  if (!rsa_sized(rsa)) {
    RSA_free(rsa);
    raise_cleared(L, "sign: an RSA key is from 2048 to 4096 bits, in whole bytes");
  }
  return rsa;
}

static int sign_rsa_secret (lua_State *L) {
  int bits = cosmic_optint(L, 1, rsa_bits_default);
  if (bits != 2048 && bits != 3072 && bits != 4096) {
    return luaL_error(L, "sign: a new RSA key is 2048, 3072 or 4096 bits");
  }
  RSA *rsa = RSA_new();
  BIGNUM *e = BN_new();
  int ok = rsa != NULL && e != NULL && BN_set_word(e, RSA_F4) &&
           RSA_generate_key_ex(rsa, bits, e, NULL);
  BN_free(e);
  uint8_t secret[rsa_secret_max];
  size_t length = 0;
  if (ok) {
    uint8_t *der = NULL;
    ok = RSA_private_key_to_bytes(&der, &length, rsa) &&
         length <= sizeof secret;
    if (ok) {
      memcpy(secret, der, length);
    }
    if (der != NULL) {
      OPENSSL_cleanse(der, length);
      OPENSSL_free(der);
    }
  }
  RSA_free(rsa);
  if (!ok) {
    OPENSSL_cleanse(secret, sizeof secret);
    raise_cleared(L, "sign: generating an RSA key failed");
  }
  /* A refused push raises past the wipe, leaving this frame's copy on
   * the stack; the key itself is already freed, which wipes it. */
  lua_pushlstring(L, (const char *)secret, length);
  OPENSSL_cleanse(secret, sizeof secret);
  return 1;
}

static int sign_rsa_key (lua_State *L) {
  struct signing_key *key = new_signing_key(L, KEY_RSA);
  key->as.rsa = rsa_import(L);
  return 1;
}

static int sign_rsa_public (lua_State *L) {
  const struct signing_key *key = checked_signing_key(L, KEY_RSA);
  uint8_t *der = NULL;
  size_t length = 0;
  int ok = RSA_public_key_to_bytes(&der, &length, key->as.rsa);
  if (!ok) {
    raise_cleared(L, "sign: exporting an RSA public key failed");
  }
  /* The public key is no secret, and a raising push leaks only memory;
   * a copy to the stack first keeps even that from happening. */
  uint8_t public[rsa_public_max];
  bool fits = length <= sizeof public;
  if (fits) {
    memcpy(public, der, length);
  }
  OPENSSL_free(der);
  if (!fits) {
    raise_cleared(L, "sign: exporting an RSA public key failed");
  }
  lua_pushlstring(L, (const char *)public, length);
  return 1;
}

static int sign_rsa (lua_State *L) {
  RSA *rsa = checked_signing_key(L, KEY_RSA)->as.rsa;
  size_t size;
  const char *message = luaL_checklstring(L, 2, &size);
  uint8_t digest[SHA256_DIGEST_LENGTH];
  SHA256((const uint8_t *)message, size, digest);
  uint8_t signature[rsa_signature_max];
  unsigned length = 0;
  int ok = RSA_size(rsa) <= sizeof signature &&
           RSA_sign(NID_sha256, digest, sizeof digest, signature, &length,
                    rsa);
  if (!ok) {
    raise_cleared(L, "sign: RSA signing failed");
  }
  lua_pushlstring(L, (const char *)signature, length);
  return 1;
}

static int sign_rsa_verify (lua_State *L) {
  size_t public_length;
  size_t message_length;
  size_t signature_length;
  const char *public = luaL_checklstring(L, 1, &public_length);
  const char *message = luaL_checklstring(L, 2, &message_length);
  const char *signature = luaL_checklstring(L, 3, &signature_length);
  /* Any failure, the library's own included, makes verify return false:
   * the contract is that verify never raises. A key outside 2048 to 4096
   * bits makes it return false too, as signing refuses one. */
  bool verified = false;
  RSA *rsa = public_length > rsa_public_max
                 ? NULL
                 : RSA_public_key_from_bytes((const uint8_t *)public,
                                             public_length);
  if (rsa != NULL && rsa_sized(rsa) && signature_length == RSA_size(rsa)) {
    uint8_t digest[SHA256_DIGEST_LENGTH];
    SHA256((const uint8_t *)message, message_length, digest);
    verified = RSA_verify(NID_sha256, digest, sizeof digest,
                          (const uint8_t *)signature, signature_length,
                          rsa) == 1;
  }
  RSA_free(rsa);
  ERR_clear_error();
  lua_pushboolean(L, verified);
  return 1;
}

/* RSASSA-PSS (RFC 8017 section 8.1) with SHA-256, MGF1 over SHA-256
 * and a salt as long as the digest, as JWS PS256 has it (RFC 7518
 * section 3.5). */
static int sign_rsa_pss (lua_State *L) {
  RSA *rsa = checked_signing_key(L, KEY_RSA)->as.rsa;
  size_t size;
  const char *message = luaL_checklstring(L, 2, &size);
  uint8_t digest[SHA256_DIGEST_LENGTH];
  SHA256((const uint8_t *)message, size, digest);
  uint8_t signature[rsa_signature_max];
  size_t length = 0;
  int ok = RSA_size(rsa) <= sizeof signature &&
           RSA_sign_pss_mgf1(rsa, &length, signature, sizeof signature, digest, sizeof digest,
                             EVP_sha256(), EVP_sha256(), SHA256_DIGEST_LENGTH);
  if (!ok) {
    raise_cleared(L, "sign: RSA-PSS signing failed");
  }
  lua_pushlstring(L, (const char *)signature, length);
  return 1;
}

/* Whether argument 3 is the RSASSA-PSS signature [`sign_rsa_pss`] makes
 * of argument 2 under the DER RSAPublicKey at argument 1: a salt of any
 * other length is refused. Never raises, as [`sign_rsa_verify`]. */
static int sign_rsa_pss_verify (lua_State *L) {
  size_t public_length;
  size_t message_length;
  size_t signature_length;
  const char *public = luaL_checklstring(L, 1, &public_length);
  const char *message = luaL_checklstring(L, 2, &message_length);
  const char *signature = luaL_checklstring(L, 3, &signature_length);
  bool verified = false;
  RSA *rsa = public_length > rsa_public_max
                 ? NULL
                 : RSA_public_key_from_bytes((const uint8_t *)public, public_length);
  if (rsa != NULL && rsa_sized(rsa) && signature_length == RSA_size(rsa)) {
    uint8_t digest[SHA256_DIGEST_LENGTH];
    SHA256((const uint8_t *)message, message_length, digest);
    verified = RSA_verify_pss_mgf1(rsa, digest, sizeof digest, EVP_sha256(), EVP_sha256(),
                                   SHA256_DIGEST_LENGTH, (const uint8_t *)signature,
                                   signature_length) == 1;
  }
  RSA_free(rsa);
  ERR_clear_error();
  lua_pushboolean(L, verified);
  return 1;
}

/* ML-DSA (FIPS 204): a key is its 32-byte seed, from which AWS-LC
 * expands the key pair; a signature is of the message itself (pure
 * ML-DSA) under a context string of at most 255 bytes, hedged with fresh
 * randomness as FIPS 204 recommends. */
enum { mldsa_seed_size = 32, mldsa_context_max = 255 };

/* The NID of the ML-DSA parameter set argument `arg` names, 44, 65 or
 * 87. Raises on another. */
static int mldsa_nid (lua_State *L, int arg) {
  lua_Integer level = luaL_checkinteger(L, arg);
  if (level == 44) return NID_MLDSA44;
  if (level == 65) return NID_MLDSA65;
  if (level == 87) return NID_MLDSA87;
  luaL_argerror(L, arg, "sign: ML-DSA is 44, 65 or 87");
  return 0;
}

/* mldsa_key(level, seed): the signing key a 32-byte seed expands to. */
static int sign_mldsa_key (lua_State *L) {
  int nid = mldsa_nid(L, 1);
  size_t size;
  const char *seed = luaL_checklstring(L, 2, &size);
  if (size != mldsa_seed_size) {
    luaL_error(L, "sign: an ML-DSA seed is 32 bytes");
  }
  struct signing_key *key = new_signing_key(L, KEY_MLDSA);
  key->as.mldsa = EVP_PKEY_pqdsa_new_raw_private_key(nid, (const uint8_t *)seed, size);
  if (key->as.mldsa == NULL) {
    raise_cleared(L, "sign: expanding an ML-DSA seed failed");
  }
  return 1;
}

/* The largest public key and signature of any parameter set (ML-DSA-87). */
enum { mldsa_public_max = 2592, mldsa_signature_max = 4627 };

static int sign_mldsa_public (lua_State *L) {
  const EVP_PKEY *key = checked_signing_key(L, KEY_MLDSA)->as.mldsa;
  uint8_t public[mldsa_public_max];
  size_t length = sizeof public;
  int ok = EVP_PKEY_get_raw_public_key(key, public, &length);
  if (!ok) {
    raise_cleared(L, "sign: exporting an ML-DSA public key failed");
  }
  lua_pushlstring(L, (const char *)public, length);
  return 1;
}

/* The expanded private key (FIPS 204's skEncode: 2560, 4032 or 4896
 * bytes) that a 32-byte seed expands to, for a reader to check a key
 * file that holds both against its seed. */
enum { mldsa_expanded_max = 4896 };

static int sign_mldsa_expanded (lua_State *L) {
  const EVP_PKEY *key = checked_signing_key(L, KEY_MLDSA)->as.mldsa;
  uint8_t expanded[mldsa_expanded_max];
  size_t length = sizeof expanded;
  int ok = EVP_PKEY_get_raw_private_key(key, expanded, &length);
  if (!ok) {
    OPENSSL_cleanse(expanded, sizeof expanded);
    raise_cleared(L, "sign: exporting an ML-DSA private key failed");
  }
  lua_pushlstring(L, (const char *)expanded, length);
  OPENSSL_cleanse(expanded, sizeof expanded);
  return 1;
}

/* The context string at argument `arg`, "" when none; raises past 255
 * bytes. */
static const char *mldsa_context (lua_State *L, int arg, size_t *size) {
  const char *context = luaL_optlstring(L, arg, "", size);
  if (*size > mldsa_context_max) {
    luaL_argerror(L, arg, "sign: an ML-DSA context is at most 255 bytes");
  }
  return context;
}

static int sign_mldsa (lua_State *L) {
  EVP_PKEY *key = checked_signing_key(L, KEY_MLDSA)->as.mldsa;
  size_t message_length;
  size_t context_length;
  const char *message = luaL_checklstring(L, 2, &message_length);
  const char *context = mldsa_context(L, 3, &context_length);
  uint8_t signature[mldsa_signature_max];
  size_t length = sizeof signature;
  EVP_MD_CTX *md = EVP_MD_CTX_new();
  EVP_PKEY_CTX *pctx = NULL;
  int ok = md != NULL && EVP_DigestSignInit(md, &pctx, NULL, NULL, key) &&
           EVP_PKEY_CTX_set1_signature_context_string(pctx, (const uint8_t *)context, context_length) &&
           EVP_DigestSign(md, signature, &length, (const uint8_t *)message, message_length);
  EVP_MD_CTX_free(md);
  if (!ok) {
    raise_cleared(L, "sign: ML-DSA signing failed");
  }
  lua_pushlstring(L, (const char *)signature, length);
  return 1;
}

/* Whether argument 4 is an ML-DSA signature of argument 3 under the
 * raw public key at argument 2 and the context at argument 5. False for
 * a key or signature of the wrong size or form; never raises but on a
 * parameter set or a context out of range. */
static int sign_mldsa_verify (lua_State *L) {
  int nid = mldsa_nid(L, 1);
  size_t public_length;
  size_t message_length;
  size_t signature_length;
  size_t context_length;
  const char *public = luaL_checklstring(L, 2, &public_length);
  const char *message = luaL_checklstring(L, 3, &message_length);
  const char *signature = luaL_checklstring(L, 4, &signature_length);
  const char *context = mldsa_context(L, 5, &context_length);
  bool verified = false;
  EVP_PKEY *key = public_length > mldsa_public_max
                      ? NULL
                      : EVP_PKEY_pqdsa_new_raw_public_key(nid, (const uint8_t *)public, public_length);
  if (key != NULL && signature_length <= mldsa_signature_max) {
    EVP_MD_CTX *md = EVP_MD_CTX_new();
    EVP_PKEY_CTX *pctx = NULL;
    verified = md != NULL && EVP_DigestVerifyInit(md, &pctx, NULL, NULL, key) &&
               EVP_PKEY_CTX_set1_signature_context_string(pctx, (const uint8_t *)context, context_length) &&
               EVP_DigestVerify(md, (const uint8_t *)signature, signature_length,
                                (const uint8_t *)message, message_length) == 1;
    EVP_MD_CTX_free(md);
  }
  EVP_PKEY_free(key);
  ERR_clear_error();
  lua_pushboolean(L, verified);
  return 1;
}

static const luaL_Reg module[] = {
  {"ed25519_key", sign_ed25519_key},
  {"ed25519_public", sign_ed25519_public},
  {"ed25519", sign_ed25519},
  {"ed25519_verify", sign_ed25519_verify},
  {"p256_secret", sign_p256_secret},
  {"p256_key", sign_p256_key},
  {"p256_public", sign_p256_public},
  {"p256", sign_p256},
  {"p256_verify", sign_p256_verify},
  {"rsa_secret", sign_rsa_secret},
  {"rsa_key", sign_rsa_key},
  {"rsa_public", sign_rsa_public},
  {"rsa", sign_rsa},
  {"rsa_verify", sign_rsa_verify},
  {"rsa_pss", sign_rsa_pss},
  {"rsa_pss_verify", sign_rsa_pss_verify},
  {"mldsa_key", sign_mldsa_key},
  {"mldsa_public", sign_mldsa_public},
  {"mldsa_expanded", sign_mldsa_expanded},
  {"mldsa", sign_mldsa},
  {"mldsa_verify", sign_mldsa_verify},
  {NULL, NULL},
};

int cosmic_open_sign (lua_State *L) {
  cosmic_metatable(L, SIGNING_KEY_TYPE, signing_key_gc, NULL, NULL);
  luaL_newlib(L, module);
  return 1;
}
