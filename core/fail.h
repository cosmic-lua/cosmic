/*
 * The two failure shapes every binding in the syscall table returns.
 * A value that failed is `nil, error, errno`; an effect that failed is
 * `false, error, errno`. Nothing else shares a slot. The error is
 * core/errnos.h's message, the same words on every OS.
 *
 * A binding outside that table whose Teal type is `(T) | (nil, Failure)`
 * returns `nil, Failure` through cosmic_failure: no errno, and no Teal
 * re-wrap of its words.
 */

#ifndef COSMIC_FAIL_H
#define COSMIC_FAIL_H

#include <errno.h>

#include "errnos.h"
#include "lauxlib.h"
#include "lua.h"

static inline int cosmic_fail (lua_State *L, int number) {
  lua_pushnil(L);
  lua_pushstring(L, cosmic_errno_describe(number, NULL));
  lua_pushinteger(L, number);
  return 3;
}

static inline int cosmic_fail_effect (lua_State *L, int number) {
  lua_pushboolean(L, 0);
  lua_pushstring(L, cosmic_errno_describe(number, NULL));
  lua_pushinteger(L, number);
  return 3;
}

/* nil and the message on top of the stack: what a binding outside that
 * table returns where it has no errno to give and its Teal wrapper, not
 * the binding, makes the Failure. */
static inline int cosmic_refused_from_top (lua_State *L) {
  lua_pushnil(L);
  lua_insert(L, -2);
  return 2;
}

/* nil and `why`, as [`cosmic_refused_from_top`]. */
static inline int cosmic_refused (lua_State *L, const char *why) {
  lua_pushnil(L);
  lua_pushstring(L, why);
  return 2;
}

static inline int cosmic_ok (lua_State *L) {
  lua_pushboolean(L, 1);
  return 1;
}

/* A success in the `value, ""` shape the Teal wrappers return: the
 * value already on top, then "" in the error's slot. */
static inline int cosmic_succeeded (lua_State *L) {
  lua_pushliteral(L, "");
  return 2;
}

/* An effect that succeeded, in the same shape: `true, ""`. */
static inline int cosmic_done (lua_State *L) {
  lua_pushboolean(L, 1);
  return cosmic_succeeded(L);
}

/* Turns the message on top of the stack into nil and a cosmic.failure
 * Failure of it (`Failure.new(message)`, kind "other"): what a binding
 * returns where its Teal type is `(T) | (nil, Failure)`, so no wrapper
 * re-wraps the words. The module is the one already loaded, or is
 * required; where it cannot be (core/bridge.lua runs before the Teal
 * searcher is there), the message stays the words it is. Returns 2. */
static inline int cosmic_failure_from_top (lua_State *L) {
  lua_getfield(L, LUA_REGISTRYINDEX, LUA_LOADED_TABLE);
  lua_getfield(L, -1, "cosmic.failure");
  lua_remove(L, -2);
  if (!lua_istable(L, -1)) {
    lua_pop(L, 1);
    lua_getglobal(L, "require");
    lua_pushliteral(L, "cosmic.failure");
    if (lua_pcall(L, 1, 1, 0) != LUA_OK || !lua_istable(L, -1)) {
      lua_pop(L, 1);
      return cosmic_refused_from_top(L);
    }
  }
  lua_getfield(L, -1, "new");
  lua_remove(L, -2);
  lua_insert(L, -2);
  lua_call(L, 1, 1);
  return cosmic_refused_from_top(L);
}

/* nil and a Failure of `message`, as [`cosmic_failure_from_top`]. */
static inline int cosmic_failure (lua_State *L, const char *message) {
  lua_pushstring(L, message);
  return cosmic_failure_from_top(L);
}

#endif
