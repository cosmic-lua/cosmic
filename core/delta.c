/* Git's deltas, applied. The loops over the bytes are
 * core/delta.wuffs', whose compiler proves that they read and write
 * inside what they are given; this file sizes the result and makes its
 * string. */

#include "delta.h"

#include <stddef.h>
#include <stdint.h>

#include "fail.h"
#include "lauxlib.h"

/* Not watched for coverage, and its loop is called through a function that
 * is not watched either, as core/json.c's reader: the marks take a tenth of the
 * time. */
#pragma clang attribute push(__attribute__((no_sanitize("coverage"))), apply_to = function)
#include "delta_wuffs.h"
#pragma clang attribute pop

/* Writes to `to` what `delta` makes of `base`. */
static __attribute__((noinline, no_sanitize("coverage")))
wuffs_base__status apply (wuffs_delta__applier *applier, wuffs_base__slice_u8 to,
                          wuffs_base__slice_u8 base, wuffs_base__slice_u8 delta) {
  return wuffs_delta__applier__apply(applier, to, base, delta);
}

/* The string argument `arg`, as Wuffs takes it. Nothing writes through
 * what this returns: Wuffs has one slice type in C for both. */
static wuffs_base__slice_u8 check_bytes (lua_State *L, int arg) {
  size_t size;
  const char *text = luaL_checklstring(L, arg, &size);
  return wuffs_base__make_slice_u8((uint8_t *)text, size);
}

/* nil and why `status` is an error. */
static int refused (lua_State *L, wuffs_base__status status) {
  return cosmic_refused(L, wuffs_base__status__message(&status));
}

PARSER_CALL wuffs_base__status apply (wuffs_delta__applier *applier, wuffs_base__slice_u8 to,
                                      wuffs_base__slice_u8 base, wuffs_base__slice_u8 delta) {
  return wuffs_delta__applier__apply(applier, to, base, delta);
}

static int delta_apply (lua_State *L) {
  wuffs_base__slice_u8 base = check_bytes(L, 1);
  wuffs_base__slice_u8 delta = check_bytes(L, 2);
  lua_Integer most = luaL_checkinteger(L, 3);
  luaL_argcheck(L, most >= 0, 3, "a size expected");
  wuffs_delta__applier applier;
  wuffs_base__status status = wuffs_delta__applier__initialize(&applier, sizeof applier, WUFFS_VERSION, 0);
  if (!wuffs_base__status__is_ok(&status)) return luaL_error(L, "%s", wuffs_base__status__message(&status));
  status = wuffs_delta__applier__start(&applier, delta, base.len, (uint64_t)most);
  if (!wuffs_base__status__is_ok(&status)) return refused(L, status);
  /* All of it before a step is read, as git does: `most` bounds what a
   * delta that lies can ask for, and the buffer goes when this returns. */
  size_t size = (size_t)wuffs_delta__applier__result_size(&applier);
  luaL_Buffer out;
  uint8_t *to = (uint8_t *)luaL_buffinitsize(L, &out, size);
  status = apply(&applier, wuffs_base__make_slice_u8(to, size), base, delta);
  if (wuffs_base__status__is_ok(&status)) {
    luaL_pushresultsize(&out, size);
    return 1;
  }
  return refused(L, status);
}

static const luaL_Reg module[] = {
  {"apply", delta_apply},
  {NULL, NULL}
};

int cosmic_open_delta (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
