/* Where in a JSON value a failure is, for the files of `cosmic.json`. */

#ifndef COSMIC_JSON_PATH_H
#define COSMIC_JSON_PATH_H

#include <stdbool.h>
#include <stddef.h>

#include "lua.h"

/* Where in a value a failure is, as a JSON Pointer (RFC 6901): `/3/name`,
 * an array's index counted from 0. A walk that fails puts its own
 * segment in front at each level it returns through, so the pointer is
 * whole once the walk is out. `cut` says the outermost segments did not
 * fit. */
struct path {
  char text[200];
  size_t len;
  bool cut;
};

/* `/i`: an array's index, counted from 0. */
void cosmic_json_prepend_index (struct path *p, size_t i);

/* `/key`, with `~` written `~0` and `/` written `~1`. */
void cosmic_json_prepend_key (struct path *p, const char *s, size_t n);

/* Pushes `p` for a message: `pointer "/users/2/name"`. */
void cosmic_json_push_path (lua_State *L, const struct path *p);

#endif
