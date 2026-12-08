/* The trust store of core/http.c's connections, and Mozilla's distrust
 * dates and OneCRL, which core/tls.c's connections are held to as well:
 * core/trust.c. */
#ifndef COSMIC_TRUST_H
#define COSMIC_TRUST_H

#include <stdbool.h>

#include <openssl/x509.h>

#include "lauxlib.h"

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
 * refuses none. Defined in core/trust.c. */
bool cosmic_roots_distrust (X509_STORE_CTX *ctx, struct cosmic_distrust_note *note);

/* Reads the trust store the first time it is asked for: the binary's own
 * roots, its distrust dates, OneCRL and $SSL_CERT_FILE. NULL, or why it
 * could not be made; a later call after a failure tries again. */
const char *cosmic_trust_ready (lua_State *L);

/* The trust store, once [`cosmic_trust_ready`] made it. */
X509_STORE *cosmic_trust_store (void);

/* cosmic.internal.http's check_certificate, roots and public_key. */
int cosmic_trust_check_certificate (lua_State *L);
int cosmic_trust_roots (lua_State *L);
int cosmic_trust_public_key (lua_State *L);

#endif /* COSMIC_TRUST_H */
