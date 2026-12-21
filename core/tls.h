/* TLS for [`cosmic.net`], over AWS-LC's libssl: a server's configuration of
 * certificates and keys, under its TLS listeners; a client's of the
 * roots it verifies a server against, under [`Net.connect`]'s `tls`;
 * and a session of either over one socket. */

#ifndef COSMIC_TLS_H
#define COSMIC_TLS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include <openssl/x509.h>

#include "lua.h"

/* Opens the table registered under the raw [`internal.cosmic.tls`]
 * name. */
int cosmic_open_tls (lua_State *L);

/* Writes the distinguished name `dn` into `out`, of `room` bytes, as
 * "CN=example.com, O=Example": in the certificate's order, each
 * attribute by its short name or its OID, a multi-valued one joined by
 * " + ", each byte that is no printable ASCII as '?'. The one way TLS
 * and HTTP word a subject or an issuer. */
void cosmic_tls_dn_words (const X509_NAME *dn, char *out, size_t room);

/* Push the DER of `crt`, or of `key`, straight into a Lua buffer, so
 * that no copy of AWS-LC's leaks when Lua runs out of memory. True with
 * the DER pushed; false with "" pushed where it cannot be encoded. */
bool cosmic_tls_push_certificate (lua_State *L, X509 *crt);
bool cosmic_tls_push_public_key (lua_State *L, X509_PUBKEY *key);

/* Reads a client's identity as [`Tls.client`] reads one: `cert`, a PEM
 * chain with the leaf first, and `key`, the leaf's private key, PEM, of
 * a type the library serves. True with the chain pushed as the library
 * writes it again (only CERTIFICATE blocks, the leaf first), so that
 * what another reader takes is what was checked; false with why pushed,
 * as "tls: the identity's <what>: <words>", or "too large: ...". */
bool cosmic_tls_identity_chain (lua_State *L, const char *cert,
                                size_t cert_size, const char *key,
                                size_t key_size);

#endif
