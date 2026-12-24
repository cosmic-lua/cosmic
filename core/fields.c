/* The header lines of an HTTP/1.1 head that need no judgement. The loops
 * over the bytes are core/fields.wuffs', whose compiler proves that they
 * read and write inside what they are given; this file makes the strings
 * and keeps the counts. */

#include "fields.h"

#include <stddef.h>
#include <stdint.h>

#include "check.h"
#include "fields_wuffs.h"
#include "lauxlib.h"

PARSER_CALL void read_line (wuffs_fields__reader *reader, wuffs_base__slice_u8 lower, wuffs_base__slice_u8 line) {
  wuffs_fields__reader__read(reader, lower, line);
}

/* `read(chunk, at, line_bytes, head_left, count_left, headers)`: reads the
 * header lines of `chunk` from `at` (from 1) into `headers`, by lowercased
 * name, while each is a plain one (core/fields.wuffs) within its budget
 * (`line_bytes`, or what is left of `head_left` where that is less), of a
 * name not met before, and no more than `count_left` of them. Stops before
 * any other line, the blank one that ends the head included, for the
 * parser to read. Returns where it stopped, how many lines it took, and
 * their bytes. */
static int fields_read (lua_State *L) {
  size_t size;
  const char *text = luaL_checklstring(L, 1, &size);
  lua_Integer from = luaL_checkinteger(L, 2);
  lua_Integer line_bytes = luaL_checkinteger(L, 3);
  lua_Integer head_left = luaL_checkinteger(L, 4);
  lua_Integer count_left = luaL_checkinteger(L, 5);
  luaL_checktype(L, 6, LUA_TTABLE);
  size_t start = from < 1 ? 0 : cosmic_size((uint64_t)from - 1);
  if (start > size) start = size;
  wuffs_fields__reader reader;
  wuffs_base__status status = wuffs_fields__reader__initialize(&reader, sizeof reader, WUFFS_VERSION, 0);
  if (!wuffs_base__status__is_ok(&status)) return luaL_error(L, "%s", wuffs_base__status__message(&status));
  uint8_t lower[256];
  lua_Integer taken = 0, used = 0;
  while (taken < count_left) {
    lua_Integer budget = head_left - used < line_bytes ? head_left - used : line_bytes;
    if (budget < 1) break;
    const char *line = text + start + used;
    size_t left = size - start - (size_t)used;
    if ((lua_Unsigned)budget < left) left = (size_t)budget;
    /* Nothing writes through this: Wuffs has one slice type in C for both. */
    read_line(&reader, wuffs_base__make_slice_u8(lower, sizeof lower),
              wuffs_base__make_slice_u8((uint8_t *)line, left));
    size_t got = (size_t)wuffs_fields__reader__line(&reader);
    if (got == 0) break;
    lua_pushlstring(L, (const char *)lower, (size_t)wuffs_fields__reader__name(&reader));
    lua_pushvalue(L, -1);
    if (lua_rawget(L, 6) != LUA_TNIL) break; /* a name repeated: the parser joins it */
    lua_pop(L, 1);
    size_t value = (size_t)wuffs_fields__reader__value(&reader);
    lua_pushlstring(L, line + (size_t)wuffs_fields__reader__end(&reader) - value, value);
    lua_rawset(L, 6);
    taken++;
    used += (lua_Integer)got;
  }
  lua_pushinteger(L, (lua_Integer)start + used + 1);
  lua_pushinteger(L, taken);
  lua_pushinteger(L, used);
  return 3;
}

static const luaL_Reg module[] = {
  {"read", fields_read},
  {NULL, NULL}
};

int cosmic_open_fields (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
