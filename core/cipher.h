/* Authenticated encryption of whole strings and X25519 key agreement,
 * over the vendored AWS-LC, and NaCl's XSalsa20-Poly1305, which the core
 * computes itself. */

#ifndef COSMIC_CIPHER_H
#define COSMIC_CIPHER_H

#include "lua.h"

/* Opens the table that backs the [`cosmic.cipher`] wrapper, registered
 * under the raw [`internal.cosmic.cipher`] name. */
int cosmic_open_cipher (lua_State *L);

#endif
