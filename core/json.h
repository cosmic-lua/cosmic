/* JSON text to Lua values and back: core/jsontape.wuffs
 * reads the tokens, and core/json.c makes the values and writes. */

#ifndef COSMIC_JSON_H
#define COSMIC_JSON_H

#include <stdbool.h>

#include "lua.h"

/* Opens the table that backs the `cosmic.json` wrapper, registered under
 * the raw `internal.cosmic.json` name. */
int cosmic_open_json (lua_State *L);

/* Pushes the table at `index` as `fractured` JSON text and returns
 * true; pushes nothing and returns false where JSON cannot say it. */
bool cosmic_json_show (lua_State *L, int index);

#endif
