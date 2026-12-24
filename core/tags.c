/* The tokens of HTML. The loops over the bytes are core/tags.wuffs',
 * whose compiler proves that they read and write inside what they are
 * given; this file sizes the buffers and makes the Lua values. */

#include "tags.h"

#include <stddef.h>
#include <stdint.h>

#include "lauxlib.h"
#include "tags_wuffs.h"

/* The names of the modes core/tags.wuffs reads in, by their numbers. */
static const char *const modes[] = {"data", "foreign", "rcdata", "rawtext", "script", "plaintext", "cdata", NULL};

/* How the text of a token is decoded in each mode: a NUL in "data" is the
 * tree's to judge. */
static const uint32_t text_how[] = {
  WUFFS_TAGS__REFERENCES,
  WUFFS_TAGS__REFERENCES,
  WUFFS_TAGS__REFERENCES | WUFFS_TAGS__NO_NUL,
  WUFFS_TAGS__NO_NUL,
  WUFFS_TAGS__NO_NUL,
  WUFFS_TAGS__NO_NUL,
  0,
};

PARSER_CALL uint32_t scan_next (wuffs_tags__scanner *scanner, wuffs_base__slice_u8 text, uint32_t mode,
                                wuffs_base__slice_u8 tag) {
  return wuffs_tags__scanner__next(scanner, text, mode, tag);
}

PARSER_CALL uint32_t scan_attribute (wuffs_tags__scanner *scanner, wuffs_base__slice_u8 text) {
  return wuffs_tags__scanner__attribute(scanner, text);
}

PARSER_CALL void scan_decode (wuffs_tags__scanner *scanner, wuffs_base__slice_u8 to, wuffs_base__slice_u8 from,
                              uint32_t how) {
  wuffs_tags__scanner__decode(scanner, to, from, how);
}

/* Pushes what the token's part, of the bytes `token` starts with, stands
 * for, or nil where the token has no such part. */
static void push_part (lua_State *L, wuffs_tags__scanner *scanner, const char *token, uint32_t part, uint32_t how) {
  if ((wuffs_tags__scanner__parts(scanner) & ((uint32_t)1 << part)) == 0) {
    lua_pushnil(L);
    return;
  }
  /* Nothing writes through this: Wuffs has one slice type in C for both. */
  uint8_t *from = (uint8_t *)token + (size_t)wuffs_tags__scanner__start(scanner, part);
  size_t left = (size_t)wuffs_tags__scanner__length(scanner, part);
  /* A byte becomes 3 at most, and decode leaves the last 8 alone. */
  uint8_t small[256];
  if (left <= (sizeof small - 8) / 3) {
    scan_decode(scanner, wuffs_base__make_slice_u8(small, sizeof small),
                wuffs_base__make_slice_u8(from, left), how);
    lua_pushlstring(L, (const char *)small, (size_t)wuffs_tags__scanner__written(scanner));
    return;
  }
  luaL_Buffer out;
  luaL_buffinit(L, &out);
  while (left > 0) {
    size_t room = left + 8;
    uint8_t *to = (uint8_t *)luaL_prepbuffsize(&out, room);
    scan_decode(scanner, wuffs_base__make_slice_u8(to, room), wuffs_base__make_slice_u8(from, left), how);
    luaL_addsize(&out, (size_t)wuffs_tags__scanner__written(scanner));
    size_t read = (size_t)wuffs_tags__scanner__consumed(scanner);
    from += read;
    left -= read;
  }
  luaL_pushresult(&out);
}

/* As push_part, with "" where the token has no such part. */
static void push_text (lua_State *L, wuffs_tags__scanner *scanner, const char *token, uint32_t part, uint32_t how) {
  push_part(L, scanner, token, part, how);
  if (!lua_isnil(L, -1)) return;
  lua_pop(L, 1);
  lua_pushliteral(L, "");
}

/* `next(text, at, mode, tag)`: the token of `text` at `at` (from 1), read
 * as `mode` says: its kind, where the text goes on after it, and what it
 * holds, as internal/cosmic/tags.d.tl says. nil where there are no more. */
static int tags_next (lua_State *L) {
  size_t size, tag_size;
  const char *text = luaL_checklstring(L, 1, &size);
  lua_Integer at = luaL_checkinteger(L, 2);
  int mode = luaL_checkoption(L, 3, NULL, modes);
  const char *tag = luaL_checklstring(L, 4, &tag_size);
  luaL_argcheck(L, at >= 1, 2, "a place from 1");
  lua_settop(L, 4);
  wuffs_tags__scanner scanner;
  wuffs_base__status status = wuffs_tags__scanner__initialize(&scanner, sizeof scanner, WUFFS_VERSION, 0);
  if (!wuffs_base__status__is_ok(&status)) return luaL_error(L, "%s", wuffs_base__status__message(&status));
  size_t before = (lua_Unsigned)at > size ? size : (size_t)at - 1;
  uint32_t kind = scan_next(&scanner, wuffs_base__make_slice_u8((uint8_t *)text + before, size - before),
                            (uint32_t)mode, wuffs_base__make_slice_u8((uint8_t *)tag, tag_size));
  if (kind == WUFFS_TAGS__NOTHING) {
    lua_pushnil(L);
    return 1;
  }
  const char *token = text + before;
  before += (size_t)wuffs_tags__scanner__taken(&scanner);
  const uint32_t name_how = WUFFS_TAGS__LOWER | WUFFS_TAGS__NO_NUL;
  switch (kind) {
    case WUFFS_TAGS__TEXT:
    case WUFFS_TAGS__SECTION:
    lua_pushliteral(L, "text");
    lua_pushinteger(L, (lua_Integer)before + 1);
    push_text(L, &scanner, token, WUFFS_TAGS__NAME, kind == WUFFS_TAGS__SECTION ? 0 : text_how[mode]);
    return 3;
    case WUFFS_TAGS__COMMENT:
    lua_pushliteral(L, "comment");
    lua_pushinteger(L, (lua_Integer)before + 1);
    push_text(L, &scanner, token, WUFFS_TAGS__NAME, WUFFS_TAGS__NO_NUL);
    return 3;
    case WUFFS_TAGS__DOCTYPE:
    lua_pushliteral(L, "doctype");
    lua_pushinteger(L, (lua_Integer)before + 1);
    push_part(L, &scanner, token, WUFFS_TAGS__NAME, name_how);
    lua_pushboolean(L, wuffs_tags__scanner__quirks(&scanner) != 0);
    lua_pushnil(L);
    push_part(L, &scanner, token, WUFFS_TAGS__PUBLIC, WUFFS_TAGS__NO_NUL);
    push_part(L, &scanner, token, WUFFS_TAGS__SYSTEM, WUFFS_TAGS__NO_NUL);
    return 7;
    case WUFFS_TAGS__INSTRUCTION:
    lua_pushliteral(L, "instruction");
    lua_pushinteger(L, (lua_Integer)before + 1);
    push_text(L, &scanner, token, WUFFS_TAGS__NAME, 0);
    lua_pushnil(L);
    lua_pushnil(L);
    push_text(L, &scanner, token, WUFFS_TAGS__VALUE, 0);
    return 6;
    default: break;
  }
  int is_start = kind == WUFFS_TAGS__START;
  if (is_start) lua_pushliteral(L, "start");
  else lua_pushliteral(L, "end");
  lua_pushnil(L); /* where the text goes on, known after the attributes */
  push_part(L, &scanner, token, WUFFS_TAGS__NAME, name_how);
  lua_pushnil(L); /* whether the tag closes itself, known then too */
  if (is_start) lua_newtable(L);
  for (;;) {
    token = text + before;
    kind = scan_attribute(&scanner, wuffs_base__make_slice_u8((uint8_t *)token, size - before));
    before += (size_t)wuffs_tags__scanner__taken(&scanner);
    if (kind != WUFFS_TAGS__ATTRIBUTE) break;
    if (!is_start) continue; /* an end tag's are nothing */
    push_part(L, &scanner, token, WUFFS_TAGS__NAME, name_how);
    lua_pushvalue(L, -1);
    if (lua_rawget(L, 9) != LUA_TNIL) {
      lua_pop(L, 2); /* of a name twice, the first stands */
      continue;
    }
    lua_pop(L, 1);
    push_text(L, &scanner, token, WUFFS_TAGS__VALUE,
              WUFFS_TAGS__REFERENCES | WUFFS_TAGS__ATTRIBUTES | WUFFS_TAGS__NO_NUL);
    lua_rawset(L, 9);
  }
  if (kind == WUFFS_TAGS__NOTHING) {
    lua_pushnil(L); /* the text ends in the tag, which is no token then */
    return 1;
  }
  lua_pushinteger(L, (lua_Integer)before + 1);
  lua_replace(L, 6);
  if (!is_start) return 4; /* its last value nil */
  lua_pushboolean(L, kind == WUFFS_TAGS__CLOSE_SELF);
  lua_replace(L, 8);
  return 5;
}

static const luaL_Reg module[] = {
  {"next", tags_next},
  {NULL, NULL}
};

int cosmic_open_tags (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
