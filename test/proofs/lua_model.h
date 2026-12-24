/* The Lua C API as CBMC sees it in the proofs of test/proofs/run.tl: an
 * argument is any value, a string is any bytes in a block of exactly its
 * size, and the bytes that the C gives to Lua must be readable. A refusal
 * of an argument ends the path. luaL_error is a fault: the C under proof
 * raises by it only where it says that no caller can cause it.
 *
 * There is no stack here, so a push past the stack's room is not seen,
 * and a read of a value on it gives any value. The string at a negative
 * index is argument 1, and the integer at -1 is the one pushed last. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "lauxlib.h"
#include "lua.h"

/* The most bytes a string argument has. */
#ifndef MOST
#error "MOST is the bound of the proof"
#endif

int nondet_int (void);
size_t nondet_size (void);
lua_Integer nondet_integer (void);

static const char *args[10];
static size_t sizes[10];
static lua_Integer pushed;

/* The same string each time it is asked for. */
const char *luaL_checklstring (lua_State *L, int arg, size_t *n) {
  if (args[arg] == NULL) {
    sizes[arg] = nondet_size();
    __CPROVER_assume(sizes[arg] <= MOST);
    args[arg] = malloc(sizes[arg]);
    __CPROVER_assume(args[arg] != NULL);
  }
  if (n != NULL) *n = sizes[arg];
  return args[arg];
}

const char *lua_tolstring (lua_State *L, int arg, size_t *n) {
  return luaL_checklstring(L, arg < 0 ? 1 : arg, n);
}

lua_Integer luaL_checkinteger (lua_State *L, int arg) {
  return nondet_integer();
}

lua_Integer lua_tointegerx (lua_State *L, int arg, int *is) {
  if (is != NULL) *is = nondet_int();
  if (arg == -1) return pushed;
  return nondet_integer();
}

int luaL_checkoption (lua_State *L, int arg, const char *def, const char *const list[]) {
  int count = 0;
  while (list[count] != NULL) count++;
  int at = nondet_int();
  __CPROVER_assume(at >= 0 && at < count);
  return at;
}

int luaL_error (lua_State *L, const char *format, ...) {
  __CPROVER_assert(0, "the C raises where no caller can cause it");
  __CPROVER_assume(0);
  return 0;
}

int luaL_argerror (lua_State *L, int arg, const char *why) {
  __CPROVER_assume(0);
  return 0;
}

const char *lua_pushlstring (lua_State *L, const char *s, size_t n) {
  __CPROVER_assert(n == 0 || __CPROVER_r_ok(s, n), "the bytes pushed lie inside their block");
  return s;
}

const char *lua_pushstring (lua_State *L, const char *s) {
  __CPROVER_assert(__CPROVER_r_ok(s, 1), "the text pushed starts inside its block");
  return s;
}

int lua_type (lua_State *L, int index) {
  return nondet_int();
}

int lua_rawget (lua_State *L, int index) {
  return nondet_int();
}

int lua_absindex (lua_State *L, int index) {
  return index;
}

char *luaL_buffinitsize (lua_State *L, luaL_Buffer *B, size_t n) {
  __CPROVER_assume(n < (size_t)1 << 48);
  B->L = L;
  B->n = 0;
  B->size = n;
  B->b = malloc(n);
  __CPROVER_assume(B->b != NULL);
  return B->b;
}

void luaL_buffinit (lua_State *L, luaL_Buffer *B) {
  B->L = L;
  B->n = 0;
  B->size = 0;
  B->b = NULL;
}

/* Forgets the bytes before: the caller has only the room it asks for. */
char *luaL_prepbuffsize (luaL_Buffer *B, size_t n) {
  __CPROVER_assert(B->n <= B->size, "the bytes added fit their room");
  return luaL_buffinitsize(B->L, B, n);
}

void luaL_pushresult (luaL_Buffer *B) {
  __CPROVER_assert(B->n <= B->size, "the bytes added fit their room");
}

void luaL_pushresultsize (luaL_Buffer *B, size_t n) {
  __CPROVER_assert(n <= B->size, "the result fits its buffer");
}

/* What gives the C nothing to index by does nothing. */

void lua_pushinteger (lua_State *L, lua_Integer n) {
  pushed = n;
}

const char *lua_pushfstring (lua_State *L, const char *format, ...) {
  return format;
}

int lua_getiuservalue (lua_State *L, int index, int n) {
  return nondet_int();
}

int lua_setiuservalue (lua_State *L, int index, int n) {
  return 1;
}

void lua_pushnil (lua_State *L) {
}

void lua_pushboolean (lua_State *L, int b) {
}

void lua_pushvalue (lua_State *L, int index) {
}

void lua_settop (lua_State *L, int index) {
}

void lua_rotate (lua_State *L, int index, int n) {
}

void lua_copy (lua_State *L, int from, int to) {
}

void lua_createtable (lua_State *L, int items, int fields) {
}

void lua_rawset (lua_State *L, int index) {
}

void luaL_setmetatable (lua_State *L, const char *name) {
}

void luaL_checktype (lua_State *L, int arg, int type) {
}
