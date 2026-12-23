/* The chunks of an HTTP/1.1 body that need no judgement, joined. The loops
 * over the bytes are core/chunks.wuffs', whose compiler proves that they
 * read and write inside what they are given; this file sizes the buffer
 * and makes the string. */

#include "chunks.h"

#include <stddef.h>
#include <stdint.h>

#include "chunks_wuffs.h"
#include "lauxlib.h"

/* `join(text, at, most)`: the data of the plain chunks of `text` from `at`
 * (from 1), as many as hold no more than `most` bytes, and where the text
 * goes on after them; nil where there is none. */
static int chunks_join (lua_State *L) {
  size_t size;
  const char *text = luaL_checklstring(L, 1, &size);
  lua_Integer at = luaL_checkinteger(L, 2);
  lua_Integer most = luaL_checkinteger(L, 3);
  if (at < 1 || (lua_Unsigned)at > size || most < 1) {
    lua_pushnil(L);
    return 1;
  }
  size_t before = (size_t)at - 1;
  /* Nothing writes through this: Wuffs has one slice type in C for both. */
  wuffs_base__slice_u8 from = wuffs_base__make_slice_u8((uint8_t *)text + before, size - before);
  wuffs_chunks__joiner joiner;
  wuffs_base__status status = wuffs_chunks__joiner__initialize(&joiner, sizeof joiner, WUFFS_VERSION, 0);
  if (!wuffs_base__status__is_ok(&status)) return luaL_error(L, "%s", wuffs_base__status__message(&status));
  wuffs_chunks__joiner__measure(&joiner, from, (uint64_t)most);
  size_t joined = (size_t)wuffs_chunks__joiner__joined(&joiner);
  if (joined == 0) {
    lua_pushnil(L);
    return 1;
  }
  luaL_Buffer out;
  uint8_t *to = (uint8_t *)luaL_buffinitsize(L, &out, joined);
  wuffs_chunks__joiner__join(&joiner, wuffs_base__make_slice_u8(to, joined), from);
  luaL_pushresultsize(&out, joined);
  lua_pushinteger(L, at + (lua_Integer)wuffs_chunks__joiner__taken(&joiner));
  return 2;
}

static const luaL_Reg module[] = {
  {"join", chunks_join},
  {NULL, NULL}
};

int cosmic_open_chunks (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
