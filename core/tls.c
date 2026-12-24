#include "tls.h"

#include <arpa/inet.h>
#include <errno.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>

#include <openssl/asn1.h>
#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/obj.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

#include "check.h"
#include "crypto.h"
#include "errnos.h"
#include "fail.h"
#include "guard.h"
#include "retry.h"
#include "trust.h"
#include "lauxlib.h"
#include "meta.h"

#define CONFIG_TYPE "cosmic.tls.config"
#define SESSION_TYPE "cosmic.tls.session"

/* The TLS policy, which [`tls_policy`] sets on each SSL_CTX. Pinned
 * here, not taken from AWS-LC's defaults, so that a vendor bump cannot
 * reorder or drop them unseen.
 *
 * COSMIC_TLS_HYBRID_GROUPS: the key exchange groups of a connection by
 * default, the hybrid post-quantum ones only: ML-KEM joined with X25519,
 * P-256 or P-384, so that a recording of the handshake gives a quantum
 * computer no session key. Only TLS 1.3 has them, so such a connection
 * takes TLS 1.3 alone.
 *
 * COSMIC_TLS_GROUPS: the groups of a connection that opts in to
 * classical key exchange (`classical = true`): the hybrid ones first,
 * then X25519, P-256 and P-384, a fallback for a peer that offers no
 * hybrid one, whose key exchange is open to a future quantum computer.
 * Such a connection takes TLS 1.2 too.
 *
 * COSMIC_TLS13_CIPHERS: the TLS 1.3 suites, 256-bit ciphers only, as
 * Grover's search halves a key's strength: AES-256-GCM, then
 * ChaCha20-Poly1305. AES-128-GCM, which RFC 8446 has every peer
 * implement, is left out: a peer that offers only it is refused.
 *
 * COSMIC_TLS12_CIPHERS: the TLS 1.2 suites, in the same order: an ECDHE
 * key exchange, so a later key leak opens no recording, and a 256-bit
 * AEAD cipher. AWS-LC's default adds static RSA, CBC and AES-128. TLS
 * 1.2 has no post-quantum group: its key exchange is always classical,
 * and only a connection that opts in to classical key exchange takes it.
 *
 * AWS-LC's SSL_CTX_set_ciphersuites drops a name it does not know
 * rather than fail, so core/tls_session_test.tl counts the suites a
 * client offers: a typo here fails it. */
#define COSMIC_TLS_HYBRID_GROUPS                                               \
  "X25519MLKEM768:SecP256r1MLKEM768:SecP384r1MLKEM1024"
#define COSMIC_TLS_GROUPS COSMIC_TLS_HYBRID_GROUPS ":X25519:P-256:P-384"
#define COSMIC_TLS13_CIPHERS                                                   \
  "TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256"
#define COSMIC_TLS12_CIPHERS                                                   \
  "ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:"                 \
  "ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305"

/* The signature algorithms a handshake signs with and verifies a
 * peer's with: AWS-LC's defaults less SHA-1 (rsa_pkcs1_sha1,
 * ecdsa_sha1), whose collisions are practical, in AWS-LC's order. Only
 * TLS 1.2 would agree on SHA-1; TLS 1.3 never does. ML-DSA is selectable
 * in TLS 1.3 alone. Ed25519 is signed with but, as AWS-LC's default,
 * not verified: no carried root issues it. */
static const uint16_t sign_algorithms[] = {
  SSL_SIGN_ED25519,
  SSL_SIGN_ECDSA_SECP256R1_SHA256, SSL_SIGN_RSA_PSS_RSAE_SHA256,
  SSL_SIGN_RSA_PKCS1_SHA256, SSL_SIGN_ECDSA_SECP384R1_SHA384,
  SSL_SIGN_RSA_PSS_RSAE_SHA384, SSL_SIGN_RSA_PKCS1_SHA384,
  SSL_SIGN_ECDSA_SECP521R1_SHA512, SSL_SIGN_RSA_PSS_RSAE_SHA512,
  SSL_SIGN_RSA_PKCS1_SHA512, SSL_SIGN_MLDSA44, SSL_SIGN_MLDSA65,
  SSL_SIGN_MLDSA87,
};
static const uint16_t verify_algorithms[] = {
  SSL_SIGN_ECDSA_SECP256R1_SHA256, SSL_SIGN_RSA_PSS_RSAE_SHA256,
  SSL_SIGN_RSA_PKCS1_SHA256, SSL_SIGN_ECDSA_SECP384R1_SHA384,
  SSL_SIGN_RSA_PSS_RSAE_SHA384, SSL_SIGN_RSA_PKCS1_SHA384,
  SSL_SIGN_ECDSA_SECP521R1_SHA512, SSL_SIGN_RSA_PSS_RSAE_SHA512,
  SSL_SIGN_RSA_PKCS1_SHA512, SSL_SIGN_MLDSA44, SSL_SIGN_MLDSA65,
  SSL_SIGN_MLDSA87,
};

/* Sets cosmic's TLS policy on `ctx`: COSMIC_TLS_HYBRID_GROUPS and TLS 1.3
 * alone, or, where `classical`, COSMIC_TLS_GROUPS and TLS 1.2 or 1.3;
 * COSMIC_TLS13_CIPHERS and COSMIC_TLS12_CIPHERS; signature algorithms
 * with no SHA-1, to sign with and to verify a peer's; and on a server
 * its own order of groups and of TLS 1.2 suites over the client's, so
 * that a client which lists a classical group first still gets a hybrid
 * one where it offers one. (A TLS 1.3 suite follows the client's
 * order.) False where AWS-LC refused one of them, its error queued. */
static bool tls_policy (SSL_CTX *ctx, bool classical) {
  SSL_CTX_set_options(ctx, SSL_OP_CIPHER_SERVER_PREFERENCE);
  return SSL_CTX_set_min_proto_version(
             ctx, classical ? TLS1_2_VERSION : TLS1_3_VERSION) == 1 &&
         SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) == 1 &&
         SSL_CTX_set1_groups_list(ctx, classical ? COSMIC_TLS_GROUPS
                                                 : COSMIC_TLS_HYBRID_GROUPS) == 1 &&
         SSL_CTX_set_ciphersuites(ctx, COSMIC_TLS13_CIPHERS) == 1 &&
         SSL_CTX_set_strict_cipher_list(ctx, COSMIC_TLS12_CIPHERS) == 1 &&
         SSL_CTX_set_signing_algorithm_prefs(
             ctx, sign_algorithms,
             sizeof sign_algorithms / sizeof sign_algorithms[0]) == 1 &&
         SSL_CTX_set_verify_algorithm_prefs(
             ctx, verify_algorithms,
             sizeof verify_algorithms / sizeof verify_algorithms[0]) == 1;
}

/* What follows the error of a handshake that the policy without
 * `classical` may have failed ([`refused_classical`]): how to opt in. */
#define COSMIC_TLS_CLASSICAL_HINT                                             \
  "the peer may offer no hybrid ML-KEM key exchange or no TLS 1.3, "          \
  "which a connection takes by default; classical = true allows a "           \
  "classical key exchange, open to a future quantum computer"

/* Whether `words`, the error of a handshake, names a reason AWS-LC
 * gives when a peer has no group or version in common with a policy
 * without `classical`, or refuses such a ClientHello with an alert
 * less apt than handshake_failure: the hint above then follows it.
 * A server that ends or resets the connection with no alert leaves no
 * reason to name, so the caller adds that case itself. */
static bool refused_classical (const char *words) {
  /* The reasons as AWS-LC names them, in the words of [`push_error`]. */
  static const char *const reasons[] = {
    "no shared group", "unsupported protocol", "wrong curve",
    "no supported versions enabled", "sslv3 alert handshake failure",
    "tlsv1 alert protocol version", "tlsv1 alert internal error",
    "sslv3 alert illegal parameter", "unexpected eof",
  };
  for (size_t r = 0; r < sizeof reasons / sizeof reasons[0]; r++) {
    if (strstr(words, reasons[r]) != NULL) return true;
  }
  return false;
}

/* The most protocols a configuration offers by ALPN, and the most
 * certificate and key pairs it holds. */
enum { alpn_most = 8, pairs_most = 64, name_most = 255 };

/* A buffer that holds one record of any size: the library's default. */
enum { record_most = 16704 };

/* A certificate chain, its leaf apart, and the leaf's private key. */
struct pair {
  X509 *leaf;
  /* The certificates after the leaf, in order; NULL where none are. */
  STACK_OF(X509) *chain;
  EVP_PKEY *key;
};

/* A configuration, a server's or a client's: what every session made
 * of it shares. Its context and pairs are each NULL until made, so its
 * __gc frees all of them however far filling it got. A session holds
 * its configuration as its user value, so the configuration outlives
 * every session of it. A server's pairs are those it presents; a
 * client's, at most one, the certificate it presents to a server that
 * asks for one. */
struct config {
  SSL_CTX *ctx;
  /* A client's, rather than a server's. */
  bool client;
  /* Whether the peer's certificate is verified against the roots. */
  bool verify;
  /* Whether it takes a classical key exchange and TLS 1.2
   * ([`tls_policy`]). */
  bool classical;
  int count;
  /* The protocols offered by ALPN, in the wire's form: each a length
   * byte and its bytes. */
  size_t alpn_size;
  uint8_t alpn[alpn_most * (name_most + 1)];
  struct pair pair[];
};

/* A session over one accepted socket, whose descriptor it does not
 * own: the connection that holds it closes the socket, after `free`. */
struct session {
  SSL *ssl;
  struct config *config;
  /* The socket the session runs over; -1 for one over memory, whose
   * bytes the caller carries: `feed` and `drain`. */
  int fd;
  /* A memory session's: what the peer sent and the session has not
   * read, and what the session wrote and the caller has not drained. */
  BIO *in;
  BIO *out;
  /* Whether `feed_end` said the peer's bytes ended (a memory
   * session's). */
  bool ended;
  /* The errno a send or a receive last failed with, 0 for none. */
  int failure;
  /* Whether [`verified`] refused the peer's chain. */
  bool refused;
  /* Whether a receive found the peer's socket ended (recv's 0). */
  bool peer_gone;
  /* Whether a read over a socket takes only what the library already
   * holds, and leaves the socket be. */
  bool held_only;
  bool live;
  /* The name the client asked for (SNI), as it sent it; on a client's
   * session, the name or address it asked for. */
  size_t name_size;
  char name[name_most];
  /* What the trust store's distrust dates and OneCRL refused. */
  struct cosmic_distrust_note note;
};

/* Pushes the library's last error, as "tls: <what>: <words>", and
 * forgets it and those before it. */
static void push_error (lua_State *L, const char *what) {
  char words[160];
  cosmic_aws_reason(cosmic_aws_drain(NULL), words, sizeof words,
                    "an error the library does not name");
  lua_pushfstring(L, "tls: %s: %s", what, words);
}

/* nil and why, for a configuration whose pair `index` (a client's
 * identity, where `client`) cannot be read. */
static int config_failed (lua_State *L, bool client, const char *what,
                          int index) {
  char where[96];
  if (client) {
    snprintf(where, sizeof where, "the identity's %s", what);
  } else {
    snprintf(where, sizeof where, "pair %d's %s", index, what);
  }
  lua_pushnil(L);
  push_error(L, where);
  return 2;
}

/* __gc. A configuration is freed only by the collector: a session
 * holds it for as long as it lives. */
static int config_gc (lua_State *L) {
  struct config *c = luaL_checkudata(L, 1, CONFIG_TYPE);
  for (int i = 0; i < c->count; i++) {
    X509_free(c->pair[i].leaf);
    sk_X509_pop_free(c->pair[i].chain, X509_free);
    EVP_PKEY_free(c->pair[i].key);
    c->pair[i].leaf = NULL;
    c->pair[i].chain = NULL;
    c->pair[i].key = NULL;
  }
  c->count = 0;
  SSL_CTX_free(c->ctx);
  c->ctx = NULL;
  return 0;
}

/* Whether `name` is made of the letters, digits, `-`, `_`, `.` and `*`
 * a host name or a pattern of one is. */
static bool plausible (const char *name, size_t size) {
  for (size_t i = 0; i < size; i++) {
    unsigned char c = (unsigned char)name[i];
    bool fits = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' ||
                c == '*';
    if (!fits) return false;
  }
  return true;
}

/* Installs `p` on `ssl` where no pair of its key's type is installed
 * yet. False where the library refuses it otherwise. */
static bool offered (SSL *ssl, const struct pair *p) {
  if (SSL_use_cert_and_key(ssl, p->leaf, p->key, p->chain, 0) == 1) {
    return true;
  }
  uint32_t code = ERR_peek_last_error();
  if (ERR_GET_LIB(code) == ERR_LIB_SSL &&
      ERR_GET_REASON(code) == SSL_R_NOT_REPLACING_CERTIFICATE) {
    ERR_clear_error();
    return true;
  }
  return false;
}

/* The library's certificate callback, after the ClientHello: keeps the
 * name the client asked for, and offers the first pair of each key type
 * whose leaf names it, in their order, so a name with an ECDSA and an
 * RSA pair is served the one the client takes. A client that asks for
 * none, or for a name no pair has, is offered the first pair of each
 * key type. The library serves an offered pair whose key signs by an
 * algorithm the client lists. */
static int chosen (SSL *ssl, void *context) {
  (void)context;
  struct session *s = SSL_get_app_data(ssl);
  struct config *c = s->config;
  const char *host = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
  size_t size = host != NULL ? strlen(host) : 0;
  /* Kept only where it could be a host name, so what a handler reads of
   * it holds no byte a client chose to mislead a log with. */
  if (size > 0 && size <= sizeof s->name && plausible(host, size)) {
    s->name_size = size;
    memcpy(s->name, host, size);
  }
  bool any = false;
  if (size > 0) {
    for (int i = 0; i < c->count; i++) {
      if (X509_check_host(c->pair[i].leaf, host, size,
                          X509_CHECK_FLAG_NEVER_CHECK_SUBJECT, NULL) == 1) {
        if (!offered(ssl, &c->pair[i])) return 0;
        any = true;
      }
    }
  }
  if (!any) {
    for (int i = 0; i < c->count; i++) {
      if (!offered(ssl, &c->pair[i])) return 0;
    }
  }
  return 1;
}

/* Answers no password, so an encrypted key is refused, not asked for. */
static int no_password (char *buffer, int size, int writing, void *context) {
  (void)buffer;
  (void)size;
  (void)writing;
  (void)context;
  return 0;
}

/* Whether the library's last error is a PEM read's end: no more
 * certificates. Forgets it where so. */
static bool pem_ended (void) {
  uint32_t code = ERR_peek_last_error();
  if (ERR_GET_LIB(code) == ERR_LIB_PEM &&
      ERR_GET_REASON(code) == PEM_R_NO_START_LINE) {
    ERR_clear_error();
    return true;
  }
  return false;
}

/* The next certificate of `in`, read strictly as core/trust.c reads
 * one (`cosmic_x509_next_pem`), or NULL: `*found` says whether there was
 * a CERTIFICATE block at all, and `*no_memory` whether the read ran out
 * of memory. A certificate that cannot be read leaves one error in the
 * library's queue: the read's own, or a decode error where the strict
 * read refused bytes after the certificate or an extension it cannot
 * decode, which queue none. */
static X509 *next_certificate (BIO *in, bool *found, bool *no_memory) {
  ERR_clear_error();
  *no_memory = false;
  X509 *crt = cosmic_x509_next_pem(in, found);
  if (crt != NULL || !*found) return crt;
  uint32_t last = cosmic_aws_drain(no_memory);
  if (*no_memory) {
    OPENSSL_PUT_ERROR(CRYPTO, ERR_R_MALLOC_FAILURE);
  } else if (last != 0) {
    ERR_put_error(ERR_GET_LIB(last), 0, ERR_GET_REASON(last), __FILE__, __LINE__);
  } else {
    OPENSSL_PUT_ERROR(ASN1, ASN1_R_DECODE_ERROR);
  }
  return NULL;
}

/* Reads the PEM chain `pem` into `p`: its leaf, and the certificates
 * after it. False, the library's error left, where any cannot be read
 * or none is there. */
static bool chain_read (const char *pem, size_t size, struct pair *p) {
  BIO *in = BIO_new_mem_buf(pem, (ossl_ssize_t)size);
  if (in == NULL) return false;
  bool ok = false;
  for (;;) {
    bool found;
    bool no_memory;
    X509 *crt = next_certificate(in, &found, &no_memory);
    if (crt == NULL) {
      ok = !found && p->leaf != NULL && pem_ended();
      if (!found && p->leaf == NULL && pem_ended()) {
        OPENSSL_PUT_ERROR(PEM, PEM_R_NO_START_LINE);
      }
      break;
    }
    if (p->leaf == NULL) {
      p->leaf = crt;
      continue;
    }
    if (p->chain == NULL) p->chain = sk_X509_new_null();
    if (p->chain == NULL || !sk_X509_push(p->chain, crt)) {
      X509_free(crt);
      break;
    }
  }
  BIO_free(in);
  return ok;
}

/* Reads `cert`, a PEM chain with the leaf first, and `key`, the leaf's
 * private key, PEM, into `p`. NULL, or what of them the library refused,
 * its error left. */
static const char *pair_parse (const char *cert, size_t cert_size,
                               const char *key, size_t key_size,
                               struct pair *p) {
  if (!chain_read(cert, cert_size, p)) return "certificate";
  BIO *in = BIO_new_mem_buf(key, (ossl_ssize_t)key_size);
  if (in != NULL) {
    p->key = PEM_read_bio_PrivateKey(in, NULL, no_password, NULL);
    BIO_free(in);
  }
  if (p->key == NULL) return "key";
  if (X509_check_private_key(p->leaf, p->key) != 1) {
    return "key, which is not the certificate's";
  }
  /* Refused here, not at a handshake: the library serves only these
   * key types, and a pair of another would fail every handshake
   * offered it. */
  switch (EVP_PKEY_id(p->key)) {
    case EVP_PKEY_RSA:
    case EVP_PKEY_EC:
    case EVP_PKEY_ED25519:
    case EVP_PKEY_PQDSA:
    return NULL;
    default:
    OPENSSL_PUT_ERROR(SSL, SSL_R_UNKNOWN_CERTIFICATE_TYPE);
    return "key";
  }
}

/* Reads pair `index` of the table at argument `arg` into `p`: its `cert`,
 * a PEM chain with the leaf first, and its `key`, the leaf's private
 * key, PEM. NULL, or what of it the library refused, its error left. */
static const char *pair_read (lua_State *L, int arg, int index,
                              struct pair *p) {
  if (lua_geti(L, arg, index) != LUA_TTABLE) {
    luaL_error(L, "tls: pair %d is not a table", index);
  }
  lua_getfield(L, -1, "cert");
  lua_getfield(L, -2, "key");
  size_t cert_size;
  size_t key_size;
  const char *cert = lua_tolstring(L, -2, &cert_size);
  const char *key = lua_tolstring(L, -1, &key_size);
  if (cert == NULL || key == NULL || lua_type(L, -2) != LUA_TSTRING ||
      lua_type(L, -1) != LUA_TSTRING) {
    luaL_error(L, "tls: pair %d needs a cert and a key, each a string", index);
  }
  /* No Lua call from here to the pop: the strings stay on the stack. */
  const char *what = pair_parse(cert, cert_size, key, key_size, p);
  lua_pop(L, 3);
  return what;
}

/* The number of ALPN protocols the table at `arg` lists, at most 8;
 * 0 where it is nil. Raises on more. */
static int alpn_counted (lua_State *L, int arg) {
  if (lua_isnoneornil(L, arg)) return 0;
  luaL_checktype(L, arg, LUA_TTABLE);
  lua_Integer listed = luaL_len(L, arg);
  luaL_argcheck(L, listed >= 0 && listed <= alpn_most, arg,
                "at most 8 protocols");
  return (int)listed;
}

/* The library's ALPN callback, on a server: the first of the
 * configuration's protocols the client offers too. A client that offers
 * none of them is answered with no protocol, as mbedtls once did, and
 * the handshake goes on. */
static int alpn_chosen (SSL *ssl, const uint8_t **out, uint8_t *out_size,
                        const uint8_t *in, unsigned in_size, void *context) {
  (void)ssl;
  struct config *c = context;
  uint8_t *picked = NULL;
  uint8_t picked_size = 0;
  if (SSL_select_next_proto(&picked, &picked_size, c->alpn,
                            (unsigned)c->alpn_size, in,
                            in_size) != OPENSSL_NPN_NEGOTIATED) {
    return SSL_TLSEXT_ERR_NOACK;
  }
  *out = picked;
  *out_size = picked_size;
  return SSL_TLSEXT_ERR_OK;
}

/* The session whose verification `store` is. */
static struct session *verifying (X509_STORE_CTX *store) {
  SSL *ssl = X509_STORE_CTX_get_ex_data(store,
                                        SSL_get_ex_data_X509_STORE_CTX_idx());
  return SSL_get_app_data(ssl);
}

/* The library's verify callback, for each certificate of a chain it
 * verifies, the root first, `ok` its verdict. A client's adds what the
 * trust store's distrust dates and OneCRL refuse: Mozilla's dates are
 * for server certificates, so a client's chain is held to its roots
 * alone. The first refusal ends the verification, on a server too: see
 * [`chain_checked`]. */
static int verified (int ok, X509_STORE_CTX *store) {
  struct session *s = verifying(store);
  if (!s->config->client) {
    if (!ok) s->refused = true;
    return ok;
  }
  if (!ok) {
    /* The library checks the name before it calls here for any
     * certificate: what else is wrong with the chain is said too. */
    int error = X509_STORE_CTX_get_error(store);
    if (error == X509_V_ERR_HOSTNAME_MISMATCH ||
        error == X509_V_ERR_IP_ADDRESS_MISMATCH) {
      cosmic_roots_note(store, &s->note);
    }
    return 0;
  }
  if (cosmic_roots_distrust(store, &s->note)) return 0;
  return 1;
}

/* The library's callback that verifies a whole chain, on a server that
 * does not require a client's certificate: it takes a chain [`verified`]
 * refused, whose error stays in `store` and reports the peer unverified.
 * It takes it here, not there, because the library goes on from an error
 * that [`verified`] takes, and what is left to check of a chain no root
 * signed costs what its sender chose. A failure the library does not
 * put to [`verified`] (no memory, a key that spells out its curve) ends
 * the handshake. */
static int chain_checked (X509_STORE_CTX *store, void *context) {
  (void)context;
  int ret = X509_verify_cert(store);
  return ret <= 0 && verifying(store)->refused ? 1 : ret;
}

/* A new configuration, on the stack, a client's where `client`, with
 * room for `count` pairs, read from the table at `pairs_arg`, and the
 * `alpn_count` protocols of the table at `alpn_arg`. Nil and why on the
 * stack in its place where the library refuses it, or a pair cannot be
 * read: 2 then, 1 otherwise. Raises on arguments of the wrong shape. */
static int config_new (lua_State *L, bool client, int pairs_arg, int count,
                       int alpn_arg, int alpn_count, bool classical,
                       struct config **made) {
  struct config *c = lua_newuserdatauv(
      L, sizeof *c + (size_t)count * sizeof c->pair[0], 0);
  c->ctx = NULL;
  c->client = client;
  c->verify = false;
  c->classical = classical;
  c->alpn_size = 0;
  for (int i = 0; i < count; i++) {
    c->pair[i].leaf = NULL;
    c->pair[i].chain = NULL;
    c->pair[i].key = NULL;
  }
  c->count = count;
  luaL_setmetatable(L, CONFIG_TYPE);
  *made = c;
  for (int i = 0; i < alpn_count; i++) {
    lua_geti(L, alpn_arg, i + 1);
    size_t size;
    const char *name = lua_tolstring(L, -1, &size);
    if (name == NULL || lua_type(L, -1) != LUA_TSTRING || size == 0 ||
        size > name_most || memchr(name, '\0', size) != NULL) {
      return luaL_error(L,
                        "tls: ALPN protocol %d must be 1 to 255 bytes, no NUL",
                        i + 1);
    }
    c->alpn[c->alpn_size] = (uint8_t)size;
    memcpy(c->alpn + c->alpn_size + 1, name, size);
    c->alpn_size += size + 1;
    lua_pop(L, 1);
  }
  ERR_clear_error();
  c->ctx = SSL_CTX_new(TLS_method());
  if (c->ctx == NULL) {
    lua_pushnil(L);
    push_error(L, "configuring");
    return 2;
  }
  if (!tls_policy(c->ctx, classical)) {
    lua_pushnil(L);
    push_error(L, "configuring");
    return 2;
  }
  /* No resumption, by choice: each session runs the full handshake.
   * doc/design.md says why, and what it costs: ~5% of the server's
   * handshake CPU with a P-256 certificate. */
  SSL_CTX_set_options(c->ctx, SSL_OP_NO_TICKET);
  SSL_CTX_set_session_cache_mode(c->ctx, SSL_SESS_CACHE_OFF);
  /* Each read of the transport (the socket, or what a memory session
   * was fed) takes what has come, up to a buffer's length, not a
   * record's 5-byte header and then its body: one recv for the records
   * a flight or a request brings, where there were two for each. The
   * buffer is allocated for a read and goes once it is read through, so
   * an idle session holds none. The library answers WANT_READ only once
   * the transport is empty, and internal/cosmic/connection.tl waits on
   * the socket only after such an answer, so no record it holds is left
   * waiting. */
  SSL_CTX_set_read_ahead(c->ctx, 1);
  /* A server's buffer holds one full record, the library's default, so
   * that a peer that sends part of a record and stops holds no more than
   * that. A client's holds four: a large download takes a recv, and
   * `read` a string, for each 64 KiB rather than for each record. */
  if (client) SSL_CTX_set_default_read_buffer_len(c->ctx, 4 * record_most);
  /* A write takes what one record holds, and is called again with the
   * same bytes, which may have moved, where it waited. */
  SSL_CTX_set_mode(c->ctx, SSL_MODE_ENABLE_PARTIAL_WRITE |
                               SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
  SSL_CTX_set_verify(c->ctx, SSL_VERIFY_NONE, NULL);
  if (c->alpn_size > 0) {
    if (client) {
      /* 0 on success, unlike the rest. */
      if (SSL_CTX_set_alpn_protos(c->ctx, c->alpn, c->alpn_size) != 0) {
        lua_pushnil(L);
        push_error(L, "ALPN");
        return 2;
      }
    } else {
      SSL_CTX_set_alpn_select_cb(c->ctx, alpn_chosen, c);
    }
  }
  for (int i = 0; i < c->count; i++) {
    const char *what = pair_read(L, pairs_arg, i + 1, &c->pair[i]);
    if (what != NULL) return config_failed(L, client, what, i + 1);
    /* A client's identity is its context's; a server's pairs are offered
     * by name, session by session ([`chosen`]). */
    if (client && SSL_CTX_use_cert_and_key(c->ctx, c->pair[i].leaf,
                                           c->pair[i].key, c->pair[i].chain,
                                           1) != 1) {
      return config_failed(L, client, "certificate", i + 1);
    }
  }
  return 1;
}

/* Reads the PEM certificates `pem` into `c`'s roots, and verifies the
 * peer against them, asking for its certificate as `mode` says. Nil and
 * why on the stack, and 2, where `pem` holds no certificate the library
 * reads; 0 otherwise. A certificate it cannot read is left out, trusted
 * no more than a missing one. */
static int roots_set (lua_State *L, struct config *c, const char *pem,
                      size_t size, int mode) {
  X509_STORE *store = SSL_CTX_get_cert_store(c->ctx);
  BIO *in = BIO_new_mem_buf(pem, (ossl_ssize_t)size);
  int added = 0;
  if (in != NULL) {
    for (;;) {
      bool found;
      bool no_memory;
      X509 *crt = next_certificate(in, &found, &no_memory);
      if (crt == NULL) {
        /* A certificate that cannot be read is skipped; the end, a
         * failure to read on, or no memory to read one, ends it. */
        if (!found || no_memory) break;
        ERR_clear_error();
        continue;
      }
      if (X509_STORE_add_cert(store, crt) == 1) added++;
      X509_free(crt);
    }
    BIO_free(in);
  }
  if (added == 0) {
    lua_pushnil(L);
    if (ERR_peek_last_error() == 0) OPENSSL_PUT_ERROR(PEM, PEM_R_NO_START_LINE);
    push_error(L, "the roots");
    return 2;
  }
  ERR_clear_error();
  c->verify = true;
  SSL_CTX_set_verify(c->ctx, mode, verified);
  return 0;
}

/* config(pairs, alpn?, clients?, required?, classical?): a server configuration of
 * `pairs`, each a table of `cert` and `key`, PEM, offering the
 * protocols of `alpn` by ALPN; with `clients`, PEM roots, it asks each
 * client for a certificate and verifies one against them, refusing a
 * client that presents none or one that does not verify where
 * `required`, and otherwise going on with the session, its peer
 * unverified. Nil and why, where a pair cannot be read or its key is
 * not its certificate's, or `clients` holds no certificate. TLS 1.3
 * and the hybrid ML-KEM groups only, or, where `classical`, TLS 1.2
 * and the classical groups too ([`tls_policy`]). */
static int tls_config (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_Integer count = luaL_len(L, 1);
  luaL_argcheck(L, count >= 1 && count <= pairs_most, 1,
                "one pair or more, and at most 64");
  int alpn_count = alpn_counted(L, 2);
  struct config *c = NULL;
  size_t clients_size = 0;
  const char *clients = luaL_optlstring(L, 3, NULL, &clients_size);
  bool required = lua_toboolean(L, 4);
  bool classical = lua_toboolean(L, 5);
  int pushed = config_new(L, false, 1, (int)count, 2, alpn_count, classical,
                          &c);
  if (pushed != 1) return pushed;
  SSL_CTX_set_cert_cb(c->ctx, chosen, NULL);
  if (clients != NULL) {
    pushed = roots_set(L, c, clients, clients_size,
                       required ? SSL_VERIFY_PEER |
                                      SSL_VERIFY_FAIL_IF_NO_PEER_CERT
                                : SSL_VERIFY_PEER);
    if (pushed != 0) return pushed;
    if (!required) SSL_CTX_set_cert_verify_callback(c->ctx, chain_checked, NULL);
  }
  return 1;
}

/* client(roots, alpn?, identity?, classical?): a client configuration that verifies
 * a server's chain against the PEM certificates of `roots`, or, where
 * `roots` is false, verifies nothing; that offers the protocols of
 * `alpn` by ALPN; and that presents `identity`, a table of `cert` and
 * `key` as a server's pairs are, to a server that asks for a
 * certificate. Nil and why where a block of `roots` is no certificate
 * the library reads (`config`'s `clients` leaves such a one out), or
 * there is none, or the identity cannot be read or its key is not its
 * certificate's. TLS 1.3 and the hybrid ML-KEM groups only, or, where
 * `classical`, TLS 1.2 and the classical groups too. */
static int tls_client (lua_State *L) {
  size_t roots_size = 0;
  const char *roots = NULL;
  if (lua_type(L, 1) == LUA_TBOOLEAN) {
    luaL_argcheck(L, !lua_toboolean(L, 1), 1, "PEM roots, or false");
  } else {
    roots = luaL_checklstring(L, 1, &roots_size);
  }
  int alpn_count = alpn_counted(L, 2);
  bool classical = lua_toboolean(L, 4);
  int count = 0;
  if (!lua_isnoneornil(L, 3)) {
    luaL_checktype(L, 3, LUA_TTABLE);
    /* The identity is read as the only pair of a list of one. */
    lua_createtable(L, 1, 0);
    lua_pushvalue(L, 3);
    lua_rawseti(L, -2, 1);
    lua_replace(L, 3);
    count = 1;
  }
  struct config *c = NULL;
  int pushed = config_new(L, true, 3, count, 2, alpn_count, classical, &c);
  if (pushed != 1) return pushed;
  if (roots != NULL) {
    /* Read once for every client of the same roots: a client is made for
     * each connection of cosmic.http, and reading takes about 23 us a
     * root. */
    X509_STORE *store = cosmic_trust_chosen_store(roots, roots_size);
    if (store == NULL)
      return cosmic_refused(L, "tls: the roots: one is no certificate, or there "
                               "was no memory to read them");
    ERR_clear_error();
    SSL_CTX_set_cert_store(c->ctx, store);
    c->verify = true;
    SSL_CTX_set_verify(c->ctx, SSL_VERIFY_PEER, verified);
  }
  return 1;
}

/* Seconds since the epoch of `t`, or 0 where the library cannot read
 * it. */
static lua_Integer unix_seconds (const ASN1_TIME *t) {
  int64_t seconds = 0;
  if (t == NULL || ASN1_TIME_to_posix(t, &seconds) != 1) return 0;
  return (lua_Integer)seconds;
}

/* leaf(pem): what the first certificate of the PEM chain `pem` says of
 * itself: `names`, the DNS names of its Subject Alternative Names, each
 * as the certificate holds it, and `not_before` and `not_after`, seconds
 * since the epoch; or nil and why, where it cannot be read. */
static int tls_leaf (lua_State *L) {
  size_t size;
  const char *pem = luaL_checklstring(L, 1, &size);
  lua_createtable(L, 0, 3);
  lua_createtable(L, 4, 0);
  /* Read after the pushes, which can raise; freed before any other. */
  ERR_clear_error();
  X509 *crt = NULL;
  BIO *in = BIO_new_mem_buf(pem, (ossl_ssize_t)size);
  if (in != NULL) {
    bool found;
    bool no_memory;
    crt = next_certificate(in, &found, &no_memory);
    BIO_free(in);
  }
  if (crt == NULL) {
    lua_pushnil(L);
    push_error(L, "the certificate");
    return 2;
  }
  lua_Integer before = unix_seconds(X509_get0_notBefore(crt));
  lua_Integer after = unix_seconds(X509_get0_notAfter(crt));
  /* The names are copied out before any push: each push can raise. */
  enum { listed_most = 100 };
  char listed[listed_most][name_most];
  size_t listed_size[listed_most];
  int count = 0;
  GENERAL_NAMES *sans = X509_get_ext_d2i(crt, NID_subject_alt_name, NULL, NULL);
  for (size_t i = 0; i < sk_GENERAL_NAME_num(sans) && count < listed_most; i++) {
    const GENERAL_NAME *san = sk_GENERAL_NAME_value(sans, i);
    if (san->type != GEN_DNS) continue;
    const ASN1_IA5STRING *dns = san->d.dNSName;
    int length = ASN1_STRING_length(dns);
    if (length > 0 && length <= name_most) {
      memcpy(listed[count], ASN1_STRING_get0_data(dns), (size_t)length);
      listed_size[count] = (size_t)length;
      count++;
    }
  }
  GENERAL_NAMES_free(sans);
  X509_free(crt);
  ERR_clear_error();
  for (int i = 0; i < count; i++) {
    lua_pushlstring(L, listed[i], listed_size[i]);
    lua_rawseti(L, -2, i + 1);
  }
  lua_setfield(L, -2, "names");
  lua_pushinteger(L, before);
  lua_setfield(L, -2, "not_before");
  lua_pushinteger(L, after);
  lua_setfield(L, -2, "not_after");
  return 1;
}

/* The BIO's write, over the session's nonblocking socket. */
static int bio_write (BIO *bio, const char *data, int size) {
  struct session *s = BIO_get_data(bio);
  BIO_clear_retry_flags(bio);
#if defined(MSG_NOSIGNAL)
  const int flags = MSG_NOSIGNAL;
#else
  /* Every socket of core/socket.c's has SO_NOSIGPIPE where there is no
   * MSG_NOSIGNAL. */
  const int flags = 0;
#endif
  ssize_t sent;
  COSMIC_RETRY(sent, send(s->fd, data, (size_t)size, flags));
  if (sent >= 0) return (int)sent;
  if (errno == EAGAIN || errno == EWOULDBLOCK) {
    BIO_set_retry_write(bio);
  } else {
    s->failure = errno;
  }
  return -1;
}

/* The BIO's read, over the session's nonblocking socket: 0 at the
 * peer's end, which the library reads as the connection's end. */
static int bio_read (BIO *bio, char *data, int size) {
  struct session *s = BIO_get_data(bio);
  BIO_clear_retry_flags(bio);
  if (s->held_only) {
    BIO_set_retry_read(bio);
    return -1;
  }
  ssize_t got;
  COSMIC_RETRY(got, recv(s->fd, data, (size_t)size, 0));
  if (got == 0 && size > 0) s->peer_gone = true;
  if (got >= 0) return (int)got;
  if (errno == EAGAIN || errno == EWOULDBLOCK) {
    BIO_set_retry_read(bio);
  } else {
    s->failure = errno;
  }
  return -1;
}

/* The BIO's control: a flush, which a socket needs none of, succeeds;
 * BIO_eof answers whether the peer's socket ended, which the library asks
 * before it reads a 0 from bio_read as the end with no close_notify (else
 * it waits to read again); the rest are unknown. */
static long bio_ctrl (BIO *bio, int command, long number, void *pointer) {
  (void)number;
  (void)pointer;
  if (command == BIO_CTRL_FLUSH) return 1;
  if (command == BIO_CTRL_EOF) {
    struct session *s = BIO_get_data(bio);
    return s->peer_gone ? 1 : 0;
  }
  return 0;
}

static BIO_METHOD *socket_method;
static pthread_once_t socket_method_once = PTHREAD_ONCE_INIT;

static void socket_method_make (void) {
  BIO_METHOD *method = BIO_meth_new(BIO_TYPE_SOCKET, "cosmic socket");
  if (method == NULL) return;
  BIO_meth_set_write(method, bio_write);
  BIO_meth_set_read(method, bio_read);
  BIO_meth_set_ctrl(method, bio_ctrl);
  socket_method = method;
}

/* The session at argument 1, its last call's errno and the library's
 * errors forgotten, so a failure is described by what failed in this
 * call. */
static struct session *checked_session (lua_State *L) {
  struct session *s = luaL_checkudata(L, 1, SESSION_TYPE);
  if (!s->live) {
    luaL_error(L, "tls: the session is freed"); /* throws: a use after free
                                                   is a bug, not a runtime
                                                   failure */
  }
  s->failure = 0;
  /* A memory session's peer is gone once what was fed before
   * `feed_end` is taken from its BIO (into the library's read-ahead
   * buffer, perhaps unread), as a socket's is at recv's 0. */
  s->peer_gone = s->ended && BIO_pending(s->in) == 0;
  ERR_clear_error();
  return s;
}

/* Why the library's verify result `result` refused a chain. */
static const char *refusal (long result) {
  switch (result) {
    case X509_V_ERR_HOSTNAME_MISMATCH:
    return "the certificate does not match the name asked for";
    case X509_V_ERR_IP_ADDRESS_MISMATCH:
    return "the certificate does not match the address asked for";
    case X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT:
    case X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY:
    case X509_V_ERR_UNABLE_TO_VERIFY_LEAF_SIGNATURE:
    case X509_V_ERR_DEPTH_ZERO_SELF_SIGNED_CERT:
    case X509_V_ERR_SELF_SIGNED_CERT_IN_CHAIN:
    case X509_V_ERR_CERT_SIGNATURE_FAILURE:
    case X509_V_ERR_CERT_UNTRUSTED:
    return "the certificate is not correctly signed by the trusted CA";
    case X509_V_ERR_CERT_HAS_EXPIRED:
    return "the certificate has expired";
    case X509_V_ERR_CERT_NOT_YET_VALID:
    return "the certificate is not valid yet";
    case X509_V_ERR_INVALID_PURPOSE:
    return "the certificate's extendedKeyUsage does not allow this use";
    default:
    return X509_verify_cert_error_string(result);
  }
}

/* Pushes why the peer's chain was refused: what the library's verify
 * result says, or what the trust store's distrust dates or OneCRL
 * said. */
static void push_unverified (lua_State *L, struct session *s) {
  long result = SSL_get_verify_result(s->ssl);
  bool noted = s->note.revoked[0] != '\0' || s->note.distrusted[0] != '\0';
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  luaL_addstring(&b, "tls: the peer's certificate is not trusted: ");
  const char *joint = "";
  if (!noted || (result != X509_V_ERR_CERT_REVOKED &&
                 result != X509_V_ERR_CERT_REJECTED)) {
    luaL_addstring(&b, result == X509_V_OK ? "its chain does not verify"
                                           : refusal(result));
    joint = "; ";
  }
  if (s->note.revoked[0] != '\0') {
    luaL_addstring(&b, joint);
    luaL_addstring(&b, "the certificate ");
    luaL_addstring(&b, s->note.revoked);
    luaL_addstring(&b, " is revoked by Mozilla's OneCRL");
    joint = "; ";
  }
  if (s->note.distrusted[0] != '\0') {
    luaL_addstring(&b, joint);
    luaL_addstring(&b, s->note.distrusted);
  }
  luaL_pushresult(&b);
}

/* What a call that did not finish returns in its third value; the fourth
 * is the errno its socket failed with, 0 for another cause. */
enum { stop_failed = 0, stop_read = 1, stop_write = 2, stop_ended = 3 };

/* `first` (nil or false), why, and what stopped the call, of the
 * session's answer `ret`: stop_read or stop_write where it waits for
 * the socket, why "", stop_ended at the peer's end, why "", or
 * stop_failed and why; and the errno the socket failed with, 0 where that
 * is not why. `lost`, where it is not NULL, is whether the
 * socket ended or failed with the TLS over it in order: an alert that
 * could not be sent leaves the reason it was sent for. */
static int unfinished (lua_State *L, struct session *s, int ret, bool effect,
                       bool *lost) {
  if (effect) {
    lua_pushboolean(L, 0);
  } else {
    lua_pushnil(L);
  }
  int stop = stop_failed;
  uint32_t code = ERR_peek_last_error();
  int error = SSL_get_error(s->ssl, ret);
  /* A strict client's handshake that the server ended or reset with no
   * alert: some servers drop a ClientHello they cannot answer so, which
   * a missing hybrid group or TLS 1.3 may be the cause of. */
  bool strict_hello = s->config->client && !s->config->classical &&
                      !SSL_is_init_finished(s->ssl);
  bool dropped = false;
  bool gone = false;
  switch (error) {
    case SSL_ERROR_WANT_READ:
    stop = stop_read;
    break;
    case SSL_ERROR_WANT_WRITE:
    stop = stop_write;
    break;
    case SSL_ERROR_ZERO_RETURN:
    stop = stop_ended;
    break;
    default:
    /* The peer's socket ended, and nothing else failed. */
    if (s->failure == 0 && s->peer_gone &&
        (error == SSL_ERROR_SYSCALL ||
         (ERR_GET_LIB(code) == ERR_LIB_SSL &&
          ERR_GET_REASON(code) == SSL_R_UNEXPECTED_EOF_WHILE_READING))) {
      gone = true;
      dropped = strict_hello;
      stop = strict_hello ? stop_failed : stop_ended;
    }
    break;
  }
  /* With an errno and a reason of the library's, the reason came first. */
  int failure = error == SSL_ERROR_SYSCALL ? s->failure : 0;
  s->failure = 0;
  if (lost != NULL) *lost = gone || (stop == stop_failed && failure != 0);
  if (stop != stop_failed) {
    lua_pushliteral(L, "");
  } else if (dropped) {
    lua_pushliteral(L, "tls: the server ended the connection during the "
                       "handshake; " COSMIC_TLS_CLASSICAL_HINT);
  } else if (failure != 0) {
    if (strict_hello && (failure == ECONNRESET || failure == EPIPE)) {
      lua_pushfstring(L, "tls: %s; %s", cosmic_errno_describe(failure, NULL),
                      COSMIC_TLS_CLASSICAL_HINT);
    } else {
      lua_pushfstring(L, "tls: %s", cosmic_errno_describe(failure, NULL));
    }
  } else if (ERR_GET_LIB(code) == ERR_LIB_SSL &&
             ERR_GET_REASON(code) == SSL_R_CERTIFICATE_VERIFY_FAILED) {
    push_unverified(L, s);
  } else {
    push_error(L, "the session");
    const char *words = lua_tostring(L, -1);
    if (!s->config->classical && !SSL_is_init_finished(s->ssl) &&
        words != NULL && refused_classical(words)) {
      lua_pushfstring(L, "%s; %s", words, COSMIC_TLS_CLASSICAL_HINT);
      lua_replace(L, -2);
    }
  }
  ERR_clear_error();
  lua_pushinteger(L, stop);
  lua_pushinteger(L, stop == stop_failed ? failure : 0);
  return 4;
}

/* session(config, fd, server_name?): a session of `config` over the
 * socket `fd`, which it does not own: a server's over an accepted
 * socket, or a client's over a connected one. With `fd` false, a
 * session over memory: the caller carries its bytes, handing it what
 * the peer sent (`feed`, `feed_end`) and sending what it wrote
 * (`drain`), and READ means it waits for more fed. A client's asks for
 * `server_name` (SNI) and verifies that the server's certificate names
 * it, where its configuration verifies; an IP address is asked for by
 * no name, and must be among the certificate's IP Subject Alternative
 * Names. Nil and why where the library cannot set one up. Raises on a
 * client's verifying session with no `server_name`, or a name of a NUL
 * or more than 255 bytes. */
static int tls_session (lua_State *L) {
  struct config *c = luaL_checkudata(L, 1, CONFIG_TYPE);
  bool memory = lua_isboolean(L, 2) && !lua_toboolean(L, 2);
  int fd = memory ? -1 : cosmic_checkfd(L, 2);
  size_t name_size = 0;
  const char *name = luaL_optlstring(L, 3, NULL, &name_size);
  if (c->client) {
    luaL_argcheck(L, name != NULL || !c->verify, 3,
                  "a server name, which a client that verifies needs");
    luaL_argcheck(L, name == NULL || (name_size >= 1 && name_size <= name_most &&
                                      memchr(name, '\0', name_size) == NULL),
                  3, "1 to 255 bytes, no NUL");
  } else {
    luaL_argcheck(L, name == NULL, 3, "none, on a server's session");
  }
  luaL_argcheck(L, c->ctx != NULL, 1, "a configuration not yet freed");
  struct session *s = lua_newuserdatauv(L, sizeof *s, 1);
  s->ssl = NULL;
  s->config = c;
  s->fd = fd;
  s->in = NULL;
  s->out = NULL;
  s->ended = false;
  s->failure = 0;
  s->refused = false;
  s->peer_gone = false;
  s->held_only = false;
  s->live = true;
  s->name_size = 0;
  s->note.revoked[0] = '\0';
  s->note.distrusted[0] = '\0';
  luaL_setmetatable(L, SESSION_TYPE);
  lua_pushvalue(L, 1);
  lua_setiuservalue(L, -2, 1);
  /* No Lua call allocates from here on but the failures' pushes, after
   * which the session's __gc frees what is made. */
  ERR_clear_error();
  pthread_once(&socket_method_once, socket_method_make);
  s->ssl = SSL_new(c->ctx);
  /* The callbacks read the session from there: one that could not be set
   * would be NULL to them. */
  if (s->ssl == NULL || socket_method == NULL ||
      SSL_set_app_data(s->ssl, s) != 1) {
    lua_pushnil(L);
    push_error(L, "setting up a session");
    return 2;
  }
  if (memory) {
    BIO *in = BIO_new(BIO_s_mem());
    BIO *out = BIO_new(BIO_s_mem());
    if (in == NULL || out == NULL) {
      BIO_free(in);
      BIO_free(out);
      lua_pushnil(L);
      push_error(L, "setting up a session");
      return 2;
    }
    /* An empty input waits for more, until `feed_end`. */
    BIO_set_mem_eof_return(in, -1);
    s->in = in;
    s->out = out;
    /* The session owns both; `in` and `out` are borrowed. */
    SSL_set_bio(s->ssl, in, out);
  } else {
    BIO *bio = BIO_new(socket_method);
    if (bio == NULL) {
      lua_pushnil(L);
      push_error(L, "setting up a session");
      return 2;
    }
    BIO_set_data(bio, s);
    BIO_set_init(bio, 1);
    /* The session owns the one reference, for both directions. */
    SSL_set_bio(s->ssl, bio, bio);
  }
  if (c->client) {
    SSL_set_connect_state(s->ssl);
    if (name != NULL) {
      memcpy(s->name, name, name_size);
      s->name_size = name_size;
      unsigned char ip[16];
      /* An address is sent as no name (RFC 6066 3), and must be among
       * the certificate's IP addresses. */
      bool address = (strchr(name, ':') == NULL &&
                      inet_pton(AF_INET, name, ip) == 1) ||
                     inet_pton(AF_INET6, name, ip) == 1;
      bool set = true;
      if (!address) set = SSL_set_tlsext_host_name(s->ssl, name) == 1;
      if (set && c->verify) {
        X509_VERIFY_PARAM *param = SSL_get0_param(s->ssl);
        X509_VERIFY_PARAM_set_hostflags(param,
                                        X509_CHECK_FLAG_NEVER_CHECK_SUBJECT);
        set = address ? X509_VERIFY_PARAM_set1_ip_asc(param, name) == 1
                      : SSL_set1_host(s->ssl, name) == 1;
      }
      if (!set) {
        lua_pushnil(L);
        push_error(L, "the server name");
        return 2;
      }
    }
  } else {
    SSL_set_accept_state(s->ssl);
  }
  return 1;
}

/* handshake(): true once the handshake is done; false, why and what
 * stopped it otherwise, as `unfinished` says, `lost` last. */
static int session_handshake (lua_State *L) {
  struct session *s = checked_session(L);
  int ret = SSL_do_handshake(s->ssl);
  if (ret != 1) {
    bool lost = false;
    int count = unfinished(L, s, ret, true, &lost);
    lua_pushboolean(L, lost);
    return count + 1;
  }
  lua_pushboolean(L, 1);
  return 1;
}

/* What a read gives of a full buffer of a client's ([`config_new`]), so
 * that one call empties it. */
enum { read_most = 65536 };

/* Reads what the records the library read ahead hold into the `most` bytes
 * at `into`: how many came. A session over a socket takes nothing from it
 * here: a receive may find an errno or the peer's end, which is told once
 * and would be lost behind the bytes read before. What a record that fails
 * says, the library says again at the next read; it has sent its alert by
 * then, so a write before that read fails too, "protocol is shutdown". */
static size_t read_held (struct session *s, unsigned char *into, size_t most) {
  size_t got = 0;
  s->held_only = true;
  while (got < most && SSL_has_pending(s->ssl)) {
    int more = SSL_read(s->ssl, into + got, (int)(most - got));
    if (more <= 0) break;
    got += (size_t)more;
  }
  s->held_only = false;
  ERR_clear_error();
  return got;
}

/* Pushes the `got` bytes at `data`, joined with what the library still
 * holds, at most `max` in all. */
static int push_held (lua_State *L, struct session *s,
                      const unsigned char *data, size_t got, size_t max) {
  /* No more than the library's buffer can hold beside them. */
  size_t held = (size_t)(s->config->client ? 4 : 1) * record_most;
  if (max > got + held) max = got + held;
  luaL_Buffer b;
  char *into = luaL_buffinitsize(L, &b, max);
  memcpy(into, data, got);
  got += read_held(s, (unsigned char *)into + got, max - got);
  luaL_pushresultsize(&b, got);
  return 1;
}

/* read(max): at most `max` bytes of what the peer sent, at most 64 KiB,
 * handshaking first where that is not done; nil and what `handshake`
 * says otherwise. It gives the record it waited for and those the
 * library took with it, and what is still in the socket is the next
 * read's. An empty application record is no end: the library reads on
 * past it. */
static int session_read (lua_State *L) {
  struct session *s = checked_session(L);
  lua_Integer max = luaL_checkinteger(L, 2);
  luaL_argcheck(L, max >= 1, 2, "must be positive");
  unsigned char data[16384];
  int want = max < (lua_Integer)sizeof data ? (int)max : (int)sizeof data;
  int got = SSL_read(s->ssl, data, want);
  int error = got <= 0 ? SSL_get_error(s->ssl, got) : SSL_ERROR_NONE;
  uint32_t code = ERR_peek_last_error();
  /* A record the library held whole, read ahead before the end, that
   * fails on its own (a bad record, a fatal alert) says why itself. */
  bool own_failure = error == SSL_ERROR_SSL &&
                     !(ERR_GET_LIB(code) == ERR_LIB_SSL &&
                       ERR_GET_REASON(code) ==
                           SSL_R_UNEXPECTED_EOF_WHILE_READING);
  if (got <= 0 && s->peer_gone && error != SSL_ERROR_ZERO_RETURN &&
      !own_failure) {
    /* A TCP end alone is no TLS end: an attacker can cut the socket
     * where a close_notify cannot be forged, so what came may be cut
     * short. Failed, not ended, so a caller cannot take it for one. */
    ERR_clear_error();
    lua_pushnil(L);
    lua_pushliteral(L, "tls: the peer's socket ended with no close_notify");
    lua_pushinteger(L, stop_failed);
    lua_pushinteger(L, 0);
    return 4;
  }
  if (got <= 0) return unfinished(L, s, got, false, NULL);
  if (max > read_most) max = read_most;
  /* The rest goes into `data` first: what is held behind a small answer is
   * often no bytes, as a close_notify, and is worth no buffer of `max`. */
  size_t all = (size_t)got;
  all += read_held(s, data + all, (size_t)want - all);
  if (all == sizeof data && (size_t)max > all && SSL_has_pending(s->ssl)) {
    return push_held(L, s, data, all, (size_t)max);
  }
  lua_pushlstring(L, (const char *)data, all);
  return 1;
}

/* write(data, from, most?): how many bytes of `data` from `from`, at
 * most `most`, the session took, handshaking first where that is not done; nil and what
 * `handshake` says otherwise. One that waited must be called again
 * with the same bytes. An empty `data` (from 1) sends one empty
 * application record and answers 0: a peer may send such records
 * (OpenSSL once did, before each CBC record), and a reader must take
 * them, which core/tls_session_test.tl holds a session to. */
static int session_write (lua_State *L) {
  struct session *s = checked_session(L);
  size_t size;
  const char *data = luaL_checklstring(L, 2, &size);
  lua_Integer from = luaL_checkinteger(L, 3);
  luaL_argcheck(L, from >= 1 && ((lua_Unsigned)from - 1 < size ||
                                 (size == 0 && from == 1)), 3,
                "out of range");
  lua_Integer most = luaL_optinteger(L, 4, INT32_MAX);
  luaL_argcheck(L, most >= 1, 4, "must be positive");
  size_t left = size - (size_t)(from - 1);
  /* At most `most`, and what an int counts; the rest is taken by a
   * later call. */
  if (most > INT32_MAX) most = INT32_MAX;
  int asked = left > (size_t)most ? (int)most : (int)left;
  int took = SSL_write(s->ssl, data + (from - 1), asked);
  if (took > 0 || (asked == 0 && took == 0 && ERR_peek_error() == 0 &&
                   s->failure == 0 && SSL_is_init_finished(s->ssl))) {
    lua_pushinteger(L, took);
    return 1;
  }
  return unfinished(L, s, took, false, NULL);
}

/* close_notify(): true once the alert that ends the session is sent;
 * false and what `handshake` says otherwise. */
static int session_close_notify (lua_State *L) {
  struct session *s = checked_session(L);
  int ret = SSL_shutdown(s->ssl);
  if (ret < 0) return unfinished(L, s, ret, true, NULL);
  lua_pushboolean(L, 1);
  return 1;
}

/* The memory session at argument 1; raises on a socket's. */
static struct session *memory_session (lua_State *L) {
  struct session *s = checked_session(L);
  if (s->in == NULL) {
    luaL_error(L, "tls: the session is over a socket, not memory"); /* throws:
                                                                       a caller's
                                                                       bug */
  }
  return s;
}

/* feed(data): hands the session bytes the peer sent, for its next
 * call to read. Raises after `feed_end`. */
static int session_feed (lua_State *L) {
  struct session *s = memory_session(L);
  size_t size;
  const char *data = luaL_checklstring(L, 2, &size);
  if (s->ended) {
    return luaL_error(L, "tls: the peer's bytes have ended"); /* throws: a
                                                                 caller's bug */
  }
  while (size > 0) {
    int piece = size > (size_t)INT32_MAX ? INT32_MAX : (int)size;
    int wrote = BIO_write(s->in, data, piece);
    if (wrote <= 0) return luaL_error(L, "tls: out of memory"); /* throws */
    data += wrote;
    size -= (size_t)wrote;
  }
  return 0;
}

/* feed_end(): says the peer's bytes have ended, as a socket's 0 does:
 * a read past what was fed fails, or ends at a close_notify. */
static int session_feed_end (lua_State *L) {
  struct session *s = memory_session(L);
  s->ended = true;
  BIO_set_mem_eof_return(s->in, 0);
  return 0;
}

/* drain(): what the session wrote for the peer since the last drain,
 * "" for nothing, which the caller sends in order. */
static int session_drain (lua_State *L) {
  struct session *s = memory_session(L);
  const uint8_t *data = NULL;
  size_t size = 0;
  if (!BIO_mem_contents(s->out, &data, &size)) size = 0;
  lua_pushlstring(L, (const char *)data, size);
  (void)BIO_reset(s->out);
  return 1;
}

static void general_names_free (void *names) {
  GENERAL_NAMES_free(names);
}

/* Pushes the Subject Alternative Names of `sans` whose type is `type`,
 * as a list: each as the certificate holds it, an IP address in its
 * text form. */
static void push_sans (lua_State *L, const GENERAL_NAMES *sans, int type) {
  lua_newtable(L);
  int count = 0;
  for (size_t i = 0; i < sk_GENERAL_NAME_num(sans); i++) {
    const GENERAL_NAME *san = sk_GENERAL_NAME_value(sans, i);
    if (san->type != type) continue;
    const ASN1_STRING *value = san->d.ia5;
    if (type == GEN_IPADD) {
      value = san->d.iPAddress;
      int length = ASN1_STRING_length(value);
      char text[64];
      if ((length != 4 && length != 16) ||
          inet_ntop(length == 4 ? AF_INET : AF_INET6,
                    ASN1_STRING_get0_data(value), text, sizeof text) == NULL) {
        continue;
      }
      lua_pushstring(L, text);
    } else {
      lua_pushlstring(L, (const char *)ASN1_STRING_get0_data(value),
                      (size_t)ASN1_STRING_length(value));
    }
    lua_rawseti(L, -2, ++count);
  }
}

/* Appends `text` of `size` bytes to `out` at `*at`, of `room` bytes,
 * '?' for each byte that is no printable ASCII, and keeps it ended. */
static void dn_add (char *out, size_t room, size_t *at, const char *text,
                    size_t size) {
  for (size_t i = 0; i < size && *at + 1 < room; i++) {
    unsigned char c = (unsigned char)text[i];
    out[(*at)++] = c >= 0x20 && c < 0x7f ? (char)c : '?';
  }
  out[*at] = '\0';
}

void cosmic_tls_dn_words (const X509_NAME *dn, char *out, size_t room) {
  size_t at = 0;
  out[0] = '\0';
  int set = -1;
  for (int i = 0; i < X509_NAME_entry_count(dn); i++) {
    const X509_NAME_ENTRY *entry = X509_NAME_get_entry(dn, i);
    int entry_set = X509_NAME_ENTRY_set(entry);
    if (i > 0) {
      const char *joint = entry_set == set ? " + " : ", ";
      dn_add(out, room, &at, joint, strlen(joint));
    }
    set = entry_set;
    const ASN1_OBJECT *object = X509_NAME_ENTRY_get_object(entry);
    int nid = OBJ_obj2nid(object);
    const char *short_name = nid != NID_undef ? OBJ_nid2sn(nid) : NULL;
    char oid[80];
    if (short_name == NULL) {
      if (OBJ_obj2txt(oid, sizeof oid, object, 1) <= 0) oid[0] = '\0';
      short_name = oid;
    }
    dn_add(out, room, &at, short_name, strlen(short_name));
    dn_add(out, room, &at, "=", 1);
    unsigned char *utf8 = NULL;
    int length = ASN1_STRING_to_UTF8(&utf8, X509_NAME_ENTRY_get_data(entry));
    if (length >= 0) dn_add(out, room, &at, (const char *)utf8, (size_t)length);
    OPENSSL_free(utf8);
  }
}

/* Writes the serial number of `crt` into `out`, of `room` bytes, as
 * colon-separated hex pairs of its DER content ("01:AB"): a positive
 * serial whose first byte has its high bit set is "00:" first. */
static void serial_words (const X509 *crt, char *out, size_t room) {
  const ASN1_INTEGER *serial = X509_get0_serialNumber(crt);
  const unsigned char *bytes = ASN1_STRING_get0_data(serial);
  int length = ASN1_STRING_length(serial);
  size_t at = 0;
  out[0] = '\0';
  if (length > 0 && (bytes[0] & 0x80) != 0 &&
      ASN1_STRING_type(serial) == V_ASN1_INTEGER && room >= 3) {
    at += (size_t)snprintf(out, room, "00");
  }
  for (int i = 0; i < length && at + 4 <= room; i++) {
    at += (size_t)snprintf(out + at, room - at, at == 0 ? "%02X" : ":%02X",
                           bytes[i]);
  }
}

/* Pushes the DER `i2d` makes of `object`: true; or "" and false where
 * it cannot. */
static bool push_der (lua_State *L, int (*i2d) (void *, uint8_t **),
                      void *object) {
  int size = i2d(object, NULL);
  if (size <= 0) {
    lua_pushliteral(L, "");
    return false;
  }
  luaL_Buffer b;
  uint8_t *at = (uint8_t *)luaL_buffinitsize(L, &b, (size_t)size);
  uint8_t *end = at;
  if (i2d(object, &end) != size) {
    luaL_pushresultsize(&b, 0);
    return false;
  }
  luaL_pushresultsize(&b, (size_t)size);
  return true;
}

static int x509_der (void *object, uint8_t **out) {
  return i2d_X509(object, out);
}

static int public_key_der (void *object, uint8_t **out) {
  return i2d_X509_PUBKEY(object, out);
}

bool cosmic_tls_push_certificate (lua_State *L, X509 *crt) {
  return push_der(L, x509_der, crt);
}

bool cosmic_tls_push_public_key (lua_State *L, X509_PUBKEY *key) {
  return push_der(L, public_key_der, key);
}

/* Pushes what the peer's certificate `crt` says of itself, as
 * internal/cosmic/tls.d.tl's Peer, `sans` its Subject Alternative
 * Names. */
static void push_peer (lua_State *L, struct session *s, X509 *crt,
                       const GENERAL_NAMES *sans) {
  lua_createtable(L, 0, 12);
  (void)cosmic_tls_push_certificate(L, crt);
  lua_setfield(L, -2, "der");
  (void)cosmic_tls_push_public_key(L, X509_get_X509_PUBKEY(crt));
  lua_setfield(L, -2, "public_key");
  char words[1024];
  cosmic_tls_dn_words(X509_get_subject_name(crt), words, sizeof words);
  lua_pushstring(L, words);
  lua_setfield(L, -2, "subject");
  cosmic_tls_dn_words(X509_get_issuer_name(crt), words, sizeof words);
  lua_pushstring(L, words);
  lua_setfield(L, -2, "issuer");
  char serial[128];
  serial_words(crt, serial, sizeof serial);
  lua_pushstring(L, serial);
  lua_setfield(L, -2, "serial");
  push_sans(L, sans, GEN_DNS);
  lua_setfield(L, -2, "names");
  push_sans(L, sans, GEN_IPADD);
  lua_setfield(L, -2, "addresses");
  push_sans(L, sans, GEN_URI);
  lua_setfield(L, -2, "uris");
  push_sans(L, sans, GEN_EMAIL);
  lua_setfield(L, -2, "emails");
  lua_pushinteger(L, unix_seconds(X509_get0_notBefore(crt)));
  lua_setfield(L, -2, "not_before");
  lua_pushinteger(L, unix_seconds(X509_get0_notAfter(crt)));
  lua_setfield(L, -2, "not_after");
  /* Verified only where the configuration asked, and the chain passed:
   * a configuration that verifies nothing reports a peer unverified. */
  bool checked = s->config->verify &&
                 SSL_get_verify_result(s->ssl) == X509_V_OK;
  lua_pushboolean(L, checked);
  lua_setfield(L, -2, "verified");
}

/* info(): the version the handshake settled on ("TLSv1.3"), the cipher
 * suite ("TLS_AES_256_GCM_SHA384"), the group
 * its key exchange used ("X25519MLKEM768"), the protocol ALPN chose,
 * the name the client asked for, and what the peer's certificate says,
 * the last four nil where there is none. */
static int session_info (lua_State *L) {
  struct session *s = checked_session(L);
  /* Below what is returned: it holds the peer's names, decoded. */
  struct cosmic_guard *g = cosmic_guard_push(L, general_names_free);
  lua_createtable(L, 0, 6);
  lua_pushstring(L, SSL_get_version(s->ssl));
  lua_setfield(L, -2, "version");
  const SSL_CIPHER *cipher = SSL_get_current_cipher(s->ssl);
  if (cipher != NULL) {
    lua_pushstring(L, SSL_CIPHER_standard_name(cipher));
    lua_setfield(L, -2, "cipher");
  }
  const char *group = SSL_get_group_name(SSL_get_group_id(s->ssl));
  if (group != NULL) {
    lua_pushstring(L, group);
    lua_setfield(L, -2, "group");
  }
  const uint8_t *alpn = NULL;
  unsigned alpn_size = 0;
  SSL_get0_alpn_selected(s->ssl, &alpn, &alpn_size);
  if (alpn != NULL && alpn_size > 0) {
    lua_pushlstring(L, (const char *)alpn, alpn_size);
    lua_setfield(L, -2, "alpn");
  }
  if (s->name_size > 0) {
    lua_pushlstring(L, s->name, s->name_size);
    lua_setfield(L, -2, "server_name");
  }
  /* The session holds the certificate, and the session is argument 1. */
  X509 *peer = SSL_get0_peer_certificate(s->ssl);
  if (peer != NULL) {
    g->resource = X509_get_ext_d2i(peer, NID_subject_alt_name, NULL, NULL);
    ERR_clear_error();
    push_peer(L, s, peer, g->resource);
    lua_setfield(L, -2, "peer");
  }
  return 1;
}

static void session_release (struct session *s) {
  if (s->live) {
    s->live = false;
    SSL_free(s->ssl);
    s->ssl = NULL;
  }
}

/* free(), __close and __gc: frees the session, once. Its socket is the
 * caller's. */
static int session_free (lua_State *L) {
  session_release(luaL_checkudata(L, 1, SESSION_TYPE));
  return 0;
}

static const luaL_Reg session_methods[] = {
  {"handshake", session_handshake},
  {"read", session_read},
  {"write", session_write},
  {"close_notify", session_close_notify},
  {"feed", session_feed},
  {"feed_end", session_feed_end},
  {"drain", session_drain},
  {"info", session_info},
  {"free", session_free},
  {NULL, NULL},
};

static const luaL_Reg module[] = {
  {"config", tls_config},
  {"client", tls_client},
  {"session", tls_session},
  {"leaf", tls_leaf},
  {NULL, NULL},
};

int cosmic_open_tls (lua_State *L) {
  cosmic_metatable(L, CONFIG_TYPE, config_gc, NULL, NULL);
  cosmic_metatable(L, SESSION_TYPE, session_free, session_free, session_methods);
  luaL_newlib(L, module);
  lua_pushinteger(L, stop_failed);
  lua_setfield(L, -2, "FAILED");
  lua_pushinteger(L, stop_read);
  lua_setfield(L, -2, "READ");
  lua_pushinteger(L, stop_write);
  lua_setfield(L, -2, "WRITE");
  lua_pushinteger(L, stop_ended);
  lua_setfield(L, -2, "ENDED");
  return 1;
}
