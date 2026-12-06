#ifndef COSMIC_HTTP_H
#define COSMIC_HTTP_H

#include <stdbool.h>
#include <stdint.h>

#include <curl/curl.h>

/* The TLS policy of core/tls.c and of curl, which [`cosmic_tls_policy`]
 * sets on each SSL_CTX. Pinned here, not taken from AWS-LC's defaults, so
 * that a vendor bump cannot reorder or drop them unseen.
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

#include <openssl/ssl.h>
#include <openssl/x509.h>

#include "lauxlib.h"

/* Opens the raw [`cosmic.internal.http`] module: `open`, returning a
 * userdata `Handle` with `status`, `url`, `headers`, `read`, `sent` and
 * `close` methods, and `check_certificate`.
 * It is a raw module registered under cosmic.internal.*, as core/sqlite.c
 * is, and listed in core/store.c's `raw_modules` the same way. See
 * cosmic/http/init.tl for the typed wrapper this backs. */
int cosmic_open_http (lua_State *L);

/* Sets cosmic's TLS policy on `ctx`: COSMIC_TLS_HYBRID_GROUPS and TLS 1.3
 * alone, or, where `classical`, COSMIC_TLS_GROUPS and TLS 1.2 or 1.3;
 * COSMIC_TLS13_CIPHERS and COSMIC_TLS12_CIPHERS; signature algorithms
 * with no SHA-1, to sign with and to verify a peer's; and on a server
 * its own order of groups and of TLS 1.2 suites over the client's, so
 * that a client which lists a classical group first still gets a hybrid
 * one where it offers one. (A TLS 1.3 suite follows the client's
 * order.) False where AWS-LC refused one of them, its error queued. */
bool cosmic_tls_policy (SSL_CTX *ctx, bool classical);

/* What follows the error of a handshake that the policy without
 * `classical` may have failed ([`cosmic_tls_refused_classical`]): how
 * to opt in. */
#define COSMIC_TLS_CLASSICAL_HINT                                             \
  "the peer may offer no hybrid ML-KEM key exchange or no TLS 1.3, "          \
  "which a connection takes by default; classical = true allows a "           \
  "classical key exchange, open to a future quantum computer"

/* Whether `words`, the error of a handshake, names a reason AWS-LC
 * gives when a peer has no group or version in common with a policy
 * without `classical`, or refuses such a ClientHello with an alert
 * less apt than handshake_failure: the hint above then follows it.
 * A server that ends or resets the connection with no alert leaves no
 * reason to name, so each caller adds that case itself. */
bool cosmic_tls_refused_classical (const char *words);

/* What [`cosmic_roots_distrust`] refused, for a failure's words: each
 * "" until it refuses so. */
struct cosmic_distrust_note {
  /* The subject of the first certificate OneCRL revokes. */
  char revoked[160];
  /* Which distrusted root refused the server's certificate, and why. */
  char distrusted[256];
};

/* Asked by the verify callbacks of core/http.c (for curl) and of
 * core/tls.c of each certificate of a chain they verify: whether OneCRL
 * revokes that certificate, at any depth, or, at depth 0, a Mozilla
 * distrust date refuses the chain's root.
 * When it refuses, it sets `ctx`'s error (X509_V_ERR_CERT_REVOKED or
 * X509_V_ERR_CERT_REJECTED), writes why to `note` and returns true.
 * Before the trust store is loaded (`roots` of cosmic.internal.http) it
 * refuses none. Defined in core/http.c. */
bool cosmic_roots_distrust (X509_STORE_CTX *ctx, struct cosmic_distrust_note *note);

#ifdef COSMIC_CHECKED
/* The checked core's count of transfers holding curl state: made by
 * `open`, and not yet released by a close, a failure or the collector.
 * [`testing.live_transfers`] reads it. */
extern lua_Integer cosmic_http_live_transfers;
#endif

#endif /* COSMIC_HTTP_H */
