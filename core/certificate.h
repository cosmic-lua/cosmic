/* What an X.509 certificate says of itself, as words and as Lua values:
 * core/certificate.c. core/tls.c tells a session's peer by it, and
 * core/trust.c the roots and what it refuses. */

#ifndef COSMIC_CERTIFICATE_H
#define COSMIC_CERTIFICATE_H

#include <stdbool.h>
#include <stddef.h>

#include <openssl/x509.h>

#include "lua.h"

/* Writes the distinguished name `dn` into `out`, of `room` bytes, as
 * "CN=example.com, O=Example": in the certificate's order, each
 * attribute by its short name or its OID, a multi-valued one joined by
 * " + ", each byte that is no printable ASCII as '?'. The one way a
 * subject or an issuer is worded. */
void cosmic_certificate_name_words (const X509_NAME *dn, char *out, size_t room);

/* Push the DER of `crt`, or of `key`, straight into a Lua buffer, so
 * that no copy of AWS-LC's leaks when Lua runs out of memory. True with
 * the DER pushed; false with "" pushed where it cannot be encoded. */
bool cosmic_certificate_push_der (lua_State *L, X509 *crt);
bool cosmic_certificate_push_key (lua_State *L, X509_PUBKEY *key);

/* Seconds since the epoch of `t`, or 0 where the library cannot read
 * it. */
lua_Integer cosmic_certificate_seconds (const ASN1_TIME *t);

/* Pushes what `crt` says of itself, as internal/cosmic/tls.d.tl's Peer
 * without its `verified`, which only the session knows. `sans` is its
 * Subject Alternative Names, NULL for none, which the caller holds in a
 * guard (core/guard.h), since every push can raise. */
void cosmic_certificate_push (lua_State *L, X509 *crt, const GENERAL_NAMES *sans);

#endif
