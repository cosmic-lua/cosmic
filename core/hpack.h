/* The Huffman code of HTTP/2 header text, for [`cosmic.http.hpack`]. */

#ifndef COSMIC_HPACK_H
#define COSMIC_HPACK_H

#include "lua.h"

/* Opens the table that backs [`cosmic.http.hpack`], registered under the
 * raw [`internal.cosmic.hpack`] name. */
int cosmic_open_hpack (lua_State *L);

#endif
