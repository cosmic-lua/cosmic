#ifndef COSMIC_HTTP_H
#define COSMIC_HTTP_H

#include <stdbool.h>
#include <stdint.h>

#include <curl/curl.h>

/* The TLS 1.2 cipher suites of core/tls.c and of curl: an ECDHE key
 * exchange, so a later key leak opens no recording, and an AEAD cipher,
 * AES-GCM or ChaCha20-Poly1305. AWS-LC's default adds static RSA and
 * CBC. TLS 1.3 has its own list, all of it ECDHE and AEAD. */
#define COSMIC_TLS12_CIPHERS                                                   \
  "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:"                 \
  "ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:"                 \
  "ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305"
#include <openssl/x509.h>

#include "lauxlib.h"

/* Opens the raw [`cosmic.internal.http`] module: `open`, returning a
 * userdata `Handle` with `status`, `url`, `headers`, `read`, `sent` and
 * `close` methods, and `check_certificate`.
 * It is a raw module registered under cosmic.internal.*, as core/sqlite.c
 * is, and listed in core/store.c's `raw_modules` the same way. See
 * cosmic/http/init.tl for the typed wrapper this backs. */
int cosmic_open_http (lua_State *L);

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
