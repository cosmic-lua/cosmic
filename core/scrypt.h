/* scrypt in steps, for [`cosmic.password`]. */

#ifndef COSMIC_SCRYPT_H
#define COSMIC_SCRYPT_H

#include "lua.h"

/* Opens the table that backs [`cosmic.password`], registered under the raw
 * [`internal.cosmic.scrypt`] name. */
int cosmic_open_scrypt (lua_State *L);

#endif
