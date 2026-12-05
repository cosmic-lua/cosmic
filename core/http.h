#ifndef COSMIC_HTTP_H
#define COSMIC_HTTP_H

#include <stdbool.h>
#include <stdint.h>

#include <curl/curl.h>

/* The TLS policy of core/tls.c and of curl, which [`cosmic_tls_policy`]
 * sets on each SSL_CTX. Pinned here, not taken from AWS-LC's defaults, so
 * that a vendor bump cannot reorder or drop them unseen.
 *
 * COSMIC_TLS_GROUPS: the key exchange groups, the hybrid post-quantum
 * ones first: ML-KEM joined with X25519, P-256 or P-384, so that a
 * recording of the handshake gives a quantum computer no session key.
 * The classical groups after them are a fallback for a peer that offers
 * no hybrid one; its key exchange is open to a future quantum computer.
 *
 * COSMIC_TLS13_CIPHERS: the TLS 1.3 suites, the 256-bit ciphers first,
 * as Grover's search halves a key's strength: AES-256-GCM and
 * ChaCha20-Poly1305, then AES-128-GCM, which TLS 1.3 requires a peer to
 * have. The order is a client's: AWS-LC's TLS 1.3 server takes the
 * client's order among these, so a client that lists AES-128 first gets
 * it from a cosmic server too.
 *
 * COSMIC_TLS12_CIPHERS: the TLS 1.2 suites, in the same order: an ECDHE
 * key exchange, so a later key leak opens no recording, and an AEAD
 * cipher. AWS-LC's default adds static RSA and CBC. TLS 1.2 has no
 * post-quantum group: its key exchange is always classical. */
#define COSMIC_TLS_GROUPS                                                      \
  "X25519MLKEM768:SecP256r1MLKEM768:SecP384r1MLKEM1024:X25519:P-256:P-384"
#define COSMIC_TLS13_CIPHERS                                                   \
  "TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256"
#define COSMIC_TLS12_CIPHERS                                                   \
  "ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:"                 \
  "ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:"                 \
  "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256"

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

/* Sets cosmic's TLS policy on `ctx`: COSMIC_TLS_GROUPS,
 * COSMIC_TLS13_CIPHERS and COSMIC_TLS12_CIPHERS, and on a server its own
 * order of groups and of TLS 1.2 suites over the client's, so that a
 * client which lists a classical group first still gets a hybrid one
 * where it offers one. (A TLS 1.3 suite follows the client's order.) False where
 * AWS-LC refused one of them, its error queued. */
bool cosmic_tls_policy (SSL_CTX *ctx);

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
