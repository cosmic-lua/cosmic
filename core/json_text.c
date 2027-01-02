/* The room of the JSON text being written, and the marks of a table. */

#include "json_text.h"

#include <stdint.h>

#include "lauxlib.h"
#include "memory.h"

int cosmic_json_refuse_memory (struct encoding *e) {
  e->out_of_memory = 1;
  return cosmic_json_refuse(e, "out of memory");
}

/* The text's room made larger, for `n` bytes more. */
int cosmic_json_grow (struct encoding *e, size_t n) {
  size_t room = e->cap == 0 ? 256 : e->cap;
  while (room - e->len < n) {
    if (room > SIZE_MAX / 2) return cosmic_json_refuse_memory(e);
    room *= 2;
  }
  char *grown = cosmic_realloc(e->p, room);
  if (grown == NULL) return cosmic_json_refuse_memory(e);
  e->p = grown;
  e->guard->resource = grown;
  e->cap = room;
  return 0;
}

/* The array mark the table at `idx` carries: 1 for the array mark, 2 for
 * that of an array that may have holes, 0 for neither. */
int cosmic_json_array_mark (lua_State *L, int idx) {
  int mark = 0;
  if (lua_getmetatable(L, idx)) {
    luaL_getmetatable(L, ARRAY_TYPE);
    if (lua_rawequal(L, -1, -2)) {
      mark = 1;
    } else {
      luaL_getmetatable(L, HOLES_TYPE);
      if (lua_rawequal(L, -1, -3)) mark = 2;
      lua_pop(L, 1);
    }
    lua_pop(L, 2);
  }
  return mark;
}
