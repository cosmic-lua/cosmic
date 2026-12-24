/* The Huffman code of HTTP/2 header text (RFC 7541 5.2). The loops over
 * the bytes are core/hpack.wuffs', whose compiler proves that they read
 * and write inside what they are given; this file sizes the buffers and
 * makes the strings. */

#include "hpack.h"

#include <stddef.h>
#include <stdint.h>

#include "fail.h"
#include "hpack_wuffs.h"
#include "lauxlib.h"

/* The string argument `arg`, as Wuffs takes it. Nothing writes through
 * what this returns: Wuffs has one slice type in C for both. */
static wuffs_base__slice_u8 check_bytes (lua_State *L, int arg) {
  size_t size;
  const char *text = luaL_checklstring(L, arg, &size);
  return wuffs_base__make_slice_u8((uint8_t *)text, size);
}

/* Raises where `status` is an error, which none of its callers can cause. */
static void must (lua_State *L, wuffs_base__status status) {
  if (!wuffs_base__status__is_ok(&status)) luaL_error(L, "%s", wuffs_base__status__message(&status));
}

static void start (lua_State *L, wuffs_hpack__coder *coder) {
  must(L, wuffs_hpack__coder__initialize(coder, sizeof *coder, WUFFS_VERSION, 0));
}

PARSER_CALL wuffs_base__status encode (wuffs_hpack__coder *coder, wuffs_base__slice_u8 to, wuffs_base__slice_u8 text) {
  return wuffs_hpack__coder__encode(coder, to, text);
}

PARSER_CALL wuffs_base__status decode (wuffs_hpack__coder *coder, wuffs_base__slice_u8 to, wuffs_base__slice_u8 data) {
  return wuffs_hpack__coder__decode(coder, to, data);
}

static int hpack_encoded_length (lua_State *L) {
  wuffs_base__slice_u8 text = check_bytes(L, 1);
  wuffs_hpack__coder coder;
  start(L, &coder);
  lua_pushinteger(L, (lua_Integer)wuffs_hpack__coder__encoded_length(&coder, text));
  return 1;
}

static int hpack_encode (lua_State *L) {
  wuffs_base__slice_u8 text = check_bytes(L, 1);
  wuffs_hpack__coder coder;
  start(L, &coder);
  size_t size = (size_t)wuffs_hpack__coder__encoded_length(&coder, text);
  luaL_Buffer out;
  uint8_t *to = (uint8_t *)luaL_buffinitsize(L, &out, size);
  must(L, encode(&coder, wuffs_base__make_slice_u8(to, size), text));
  luaL_pushresultsize(&out, size);
  return 1;
}

static int hpack_decode (lua_State *L) {
  wuffs_base__slice_u8 data = check_bytes(L, 1);
  wuffs_hpack__coder coder;
  start(L, &coder);
  /* The shortest code has 5 bits. */
  size_t room = data.len / 5 * 8 + 8;
  luaL_Buffer out;
  uint8_t *to = (uint8_t *)luaL_buffinitsize(L, &out, room);
  wuffs_base__status status = decode(&coder, wuffs_base__make_slice_u8(to, room), data);
  if (wuffs_base__status__is_ok(&status)) {
    luaL_pushresultsize(&out, (size_t)wuffs_hpack__coder__decoded(&coder));
    return 1;
  }
  return cosmic_refused(L, wuffs_base__status__message(&status));
}

static const luaL_Reg module[] = {
  {"encoded_length", hpack_encoded_length},
  {"encode", hpack_encode},
  {"decode", hpack_decode},
  {NULL, NULL}
};

int cosmic_open_hpack (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
