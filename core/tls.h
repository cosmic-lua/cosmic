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

/* Opens the table registered under the raw [`cosmic.internal.tls`]
 * name. */
int cosmic_open_tls (lua_State *L);

/* Empties AWS-LC's error queue, the one place cosmic's C drains it:
 * the last error it held, 0 for none. Sets `*no_memory`, where not
 * NULL, to whether any of them said an allocation failed. */
uint32_t cosmic_tls_drain (bool *no_memory);

/* Writes the reason of AWS-LC's error `code` into `words`, of `size`
 * bytes, lowercase and spaced ("certificate verify failed"), or
 * `otherwise` where the library names none (`code` 0 among them). */
void cosmic_tls_reason (uint32_t code, char *words, size_t size,
                        const char *otherwise);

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

#endif
