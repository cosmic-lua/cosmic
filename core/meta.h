/*
 * The metatable of a userdata type a binding registers when its module
 * opens: `__gc`, `__close` and the methods `__index` holds, any of them
 * left out where NULL, and `__name`, as luaL_newmetatable sets it.
 */

#ifndef COSMIC_META_H
#define COSMIC_META_H

#include "lauxlib.h"
#include "lua.h"

/* Registers the metatable `name` unless one is registered already, as
 * luaL_newmetatable does, so a module opened twice keeps the table its
 * values were made with. The table is registered only once it is whole:
 * a raise while it is filled leaves nothing in the registry, never a
 * table without its `__gc` (core/guard.h holds the same rule).
 * Leaves the stack as it found it. */
static inline void cosmic_metatable (lua_State *L, const char *name,
                                     lua_CFunction gc, lua_CFunction close,
                                     const luaL_Reg *methods) {
  if (luaL_getmetatable(L, name) != LUA_TNIL) {
    lua_pop(L, 1);
    return;
  }
  lua_pop(L, 1);
  lua_createtable(L, 0, 4);
  if (gc != NULL) {
    lua_pushcfunction(L, gc);
    lua_setfield(L, -2, "__gc");
  }
  if (close != NULL) {
    lua_pushcfunction(L, close);
    lua_setfield(L, -2, "__close");
  }
  if (methods != NULL) {
    lua_newtable(L);
    luaL_setfuncs(L, methods, 0);
    lua_setfield(L, -2, "__index");
  }
  lua_pushstring(L, name);
  lua_setfield(L, -2, "__name");
  lua_setfield(L, LUA_REGISTRYINDEX, name);
}

#endif
