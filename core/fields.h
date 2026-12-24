/* The plain header lines of an HTTP/1.1 head, for cosmic/http/wire.tl. */

#ifndef COSMIC_FIELDS_H
#define COSMIC_FIELDS_H

#include "lua.h"

/* Opens the table registered under the raw [`internal.cosmic.fields`]
 * name. */
int cosmic_open_fields (lua_State *L);

#endif
