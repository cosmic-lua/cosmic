/* The tokens of HTML, for cosmic/html/tree.tl. */

#ifndef COSMIC_TAGS_H
#define COSMIC_TAGS_H

#include "lua.h"

/* Opens the table registered under the raw [`internal.cosmic.tags`]
 * name. */
int cosmic_open_tags (lua_State *L);

#endif
