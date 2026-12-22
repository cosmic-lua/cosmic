/* Ed25519, P-256, RSA and ML-DSA signatures over whole strings, computed
 * by the vendored AWS-LC. */

#ifndef COSMIC_SIGN_H
#define COSMIC_SIGN_H

#include "lua.h"

/* Opens the table that backs [`cosmic.key`], registered
 * under the raw [`internal.cosmic.sign`] name. */
int cosmic_open_sign (lua_State *L);

#endif
