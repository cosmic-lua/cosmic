/* The plain chunks of an HTTP/1.1 body, for cosmic/http/wire.tl. */

#ifndef COSMIC_CHUNKS_H
#define COSMIC_CHUNKS_H

#include "lua.h"

/* Opens the table registered under the raw [`internal.cosmic.chunks`]
 * name. */
int cosmic_open_chunks (lua_State *L);

#endif
