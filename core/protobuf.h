/* The Protocol Buffers wire format, read by number: the fields are
 * indexed once, and each is returned by its type. */

#ifndef COSMIC_PROTOBUF_H
#define COSMIC_PROTOBUF_H

#include "lua.h"

/* Opens the table that backs the [`cosmic.protobuf`] wrapper, registered
 * under the raw [`internal.cosmic.protobuf`] name. */
int cosmic_open_protobuf (lua_State *L);

#endif
