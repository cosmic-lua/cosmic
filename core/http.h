#ifndef COSMIC_HTTP_H
#define COSMIC_HTTP_H

#include <stdbool.h>
#include <stdint.h>

#include <curl/curl.h>
#include <mbedtls/x509_crt.h>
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

/* Asked by core/http.c's verify callback of each certificate of a chain
 * curl verifies, and meaningful only at depth 0: whether OneCRL revokes a
 * certificate of the chain, or a Mozilla distrust date refuses its root.
 * When it refuses, it sets `ctx`'s error (X509_V_ERR_CERT_REVOKED or
 * X509_V_ERR_CERT_REJECTED), writes why to `note` and returns true.
 * Before the trust store is loaded (`roots` of cosmic.internal.http) it
 * refuses none. Defined in core/http.c. */
bool cosmic_roots_distrust (X509_STORE_CTX *ctx, struct cosmic_distrust_note *note);

/* The same checks for one certificate of a handshake of core/tls.c's, as
 * Mbed TLS verify flags (MBEDTLS_X509_BADCERT_REVOKED or _OTHER).
 * TODO: remove with the mbedtls include above once core/tls.c runs on
 * AWS-LC libssl. */
uint32_t cosmic_roots_distrust_mbedtls (const mbedtls_x509_crt *crt, int depth,
                                        struct cosmic_distrust_note *note);

#ifdef COSMIC_CHECKED
/* The checked core's count of transfers holding curl state: made by
 * `open`, and not yet released by a close, a failure or the collector.
 * [`testing.live_transfers`] reads it. */
extern lua_Integer cosmic_http_live_transfers;
#endif

#endif /* COSMIC_HTTP_H */
