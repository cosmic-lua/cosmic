/* Git's deltas, applied, for [`cosmic.git`]. */

#ifndef COSMIC_DELTA_H
#define COSMIC_DELTA_H

#include "lua.h"

/* Opens the table that backs the deltas of [`cosmic.git`], registered
 * under the raw [`internal.cosmic.delta`] name. */
int cosmic_open_delta (lua_State *L);

#endif
