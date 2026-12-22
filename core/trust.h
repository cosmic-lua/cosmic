/* The trust store of core/http.c's connections, and Mozilla's distrust
 * dates and OneCRL, which core/tls.c's connections are held to as well:
 * core/trust.c. */
#ifndef COSMIC_TRUST_H
#define COSMIC_TRUST_H

#include <stdbool.h>

#include <openssl/bio.h>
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
 * Before the trust store is loaded (`roots` of internal.cosmic.http) it
 * refuses none. Defined in core/trust.c. */
bool cosmic_roots_distrust (X509_STORE_CTX *ctx, struct cosmic_distrust_note *note);

/* Writes to `note` what [`cosmic_roots_distrust`] would refuse of the
 * whole chain of `ctx`, for a verification that failed before it was
 * asked. It changes no verdict. */
void cosmic_roots_note (X509_STORE_CTX *ctx, struct cosmic_distrust_note *note);

/* The next CERTIFICATE block of `bio`, read strictly, as the trust
 * store reads DER: NULL for a certificate with bytes after it, or with an
 * extension AWS-LC cannot decode (decoded here, not left until a chain
 * holding it is verified), and when there is none; blocks of
 * other names are passed over. `*found` says whether there was a
 * CERTIFICATE block at all: NULL with it false is the end of the PEM,
 * or PEM that cannot be read on, as the library's error queue tells,
 * which also tells a read that ran out of memory. The one reading of a
 * PEM certificate in core/: the trust store's and core/tls.c's. */
X509 *cosmic_x509_next_pem (BIO *bio, bool *found);

/* Reads the trust store the first time it is asked for: the binary's own
 * roots, its distrust dates, OneCRL and $SSL_CERT_FILE. NULL, or why it
 * could not be made; a later call after a failure tries again. */
const char *cosmic_trust_ready (lua_State *L);

/* The trust store, once [`cosmic_trust_ready`] made it. */
X509_STORE *cosmic_trust_store (void);

/* A store of the certificates of `pem`, `len` bytes of PEM, for a
 * transfer's CURLOPT_CAINFO_BLOB, or a client of core/tls.c; where
 * `partial`, a chain may end at any of them, and not only at one that
 * signed itself, as curl has it: a reference the caller frees, or NULL
 * when there is none, or a block is not a certificate read as strictly
 * as the trust store's roots, or the PEM cannot be read to its end.
 * Stores are kept by the exact bytes, so the same roots are read once. */
X509_STORE *cosmic_trust_chosen_store (const char *pem, size_t len, bool partial);

#ifdef COSMIC_CHECKED
/* The checked core's count of the stores [`cosmic_trust_chosen_store`]
 * read rather than found. [`testing.chosen_reads`] reads it. */
extern lua_Integer cosmic_trust_chosen_reads;
#endif

/* internal.cosmic.http's check_certificate, roots and public_key. */
int cosmic_trust_check_certificate (lua_State *L);
int cosmic_trust_roots (lua_State *L);
int cosmic_trust_public_key (lua_State *L);

/* internal.cosmic.http's verify_chain and verify_signature, which
 * cosmic.x509 wraps: a chain checked against the caller's own anchors,
 * and a signature under a certificate's key. */
int cosmic_trust_verify_chain (lua_State *L);
int cosmic_trust_verify_signature (lua_State *L);

#endif /* COSMIC_TRUST_H */
