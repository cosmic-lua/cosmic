/* How two JSON values compare: numbers exactly, and values as Json.diff does. */

#include "json_text.h"

#include <inttypes.h>
#include <stdio.h>

#include "lauxlib.h"

/* How a value compares for `same`: what it is, as Json.diff reads it. */
enum same_kind { SAME_OTHER, SAME_SCALAR, SAME_NUMBER, SAME_OBJECT, SAME_ARRAY };

/* The kind of the value at `idx`, and for a table, its keys: `count` of
 * them, and for an array its highest integer key in `last`. SAME_OTHER
 * for a value that is not JSON, a table of mixed keys, or one with a
 * metatable other than an array mark, which `same` cannot judge. */
static enum same_kind same_kind_of (lua_State *L, int idx, lua_Integer *count,
                                    lua_Integer *last) {
  switch (lua_type(L, idx)) {
    case LUA_TNUMBER: return SAME_NUMBER;
    case LUA_TSTRING: case LUA_TBOOLEAN: return SAME_SCALAR;
    case LUA_TUSERDATA: {
      if (luaL_testudata(L, idx, NUMBER_TYPE) != NULL) return SAME_NUMBER;
      lua_getfield(L, LUA_REGISTRYINDEX, NULL_KEY);
      int null = lua_rawequal(L, idx, -1);
      lua_pop(L, 1);
      return null ? SAME_SCALAR : SAME_OTHER;
    }
    case LUA_TTABLE: break;
    default: return SAME_OTHER;
  }
  int marked = cosmic_json_array_mark(L, idx) != 0;
  /* A table with a metatable of its own may read its members through
   * it (`__index`, `__pairs`), as the walk in Teal does: left to it. */
  if (!marked && lua_getmetatable(L, idx)) {
    lua_pop(L, 1);
    return SAME_OTHER;
  }
  lua_Integer strings = 0, numbers = 0, top = 0;
  lua_pushnil(L);
  while (lua_next(L, idx) != 0) {
    lua_pop(L, 1);
    if (lua_type(L, -1) == LUA_TSTRING) {
      strings++;
    } else if (lua_isinteger(L, -1) && lua_tointeger(L, -1) >= 1) {
      numbers++;
      if (lua_tointeger(L, -1) > top) top = lua_tointeger(L, -1);
    } else {
      lua_pop(L, 1);
      return SAME_OTHER;
    }
  }
  if (strings > 0 && (numbers > 0 || marked)) return SAME_OTHER;
  *count = strings + numbers;
  *last = top;
  return marked || numbers > 0 ? SAME_ARRAY : SAME_OBJECT;
}

/* A JSON number's text taken apart: 0.d1d2d3... times ten to `point`,
 * where d1, at `at`, is its first digit that is not 0. Zero has no such
 * digit: `at` is `end`. A point may stand between two digits. */
struct decimal {
  const char *at, *end;
  int64_t point;
  bool negative;
};

/* The farthest an exponent is read: one past it is read as it. No text is
 * long enough for its digits to bring such a number back, so it still
 * compares right with every number whose exponent is nearer than it by
 * more than a text can hold digits, but two past it are told apart by
 * their digits alone. */
#define MOST_EXPONENT INT64_C(1000000000000000000)

/* The number `s[0..n)`, which is_json_number accepts, taken apart. */
static struct decimal decimal_of (const char *s, size_t n) {
  struct decimal d = { .at = s, .end = s + n, .point = 0, .negative = false };
  if (n > 0 && *s == '-') {
    d.negative = true;
    d.at++;
  }
  const char *mark = d.at;
  while (mark < d.end && *mark != 'e' && *mark != 'E') mark++;
  int64_t exponent = 0;
  if (mark < d.end) {
    const char *c = mark + 1;
    bool below = *c == '-';
    if (*c == '-' || *c == '+') c++;
    /* Under 10^18 there is room for one digit more: 10^19 - 1 fits. */
    uint64_t size = 0;
    for (; c < d.end && size < (uint64_t)MOST_EXPONENT; c++) size = size * 10 + (uint64_t)(*c - '0');
    exponent = size > (uint64_t)MOST_EXPONENT ? MOST_EXPONENT : (int64_t)size;
    if (below) exponent = -exponent;
  }
  d.end = mark;
  bool fraction = false;
  for (; d.at < d.end && (*d.at == '0' || *d.at == '.'); d.at++) {
    if (*d.at == '.') {
      fraction = true;
    } else if (fraction) {
      d.point--;
    }
  }
  for (const char *c = d.at; !fraction && c < d.end && *c != '.'; c++) d.point++;
  d.point += exponent;
  return d;
}

/* How the numbers `a` and `b` compare, exactly: -1, 0 or 1. */
static int compare_decimals (struct decimal a, struct decimal b) {
  bool a_zero = a.at == a.end, b_zero = b.at == b.end;
  if (a_zero && b_zero) return 0;
  if (a_zero) return b.negative ? 1 : -1;
  if (b_zero) return a.negative ? -1 : 1;
  if (a.negative != b.negative) return a.negative ? -1 : 1;
  int above = a.negative ? -1 : 1;
  if (a.point != b.point) return a.point > b.point ? above : -above;
  while (a.at < a.end || b.at < b.end) {
    if (a.at < a.end && *a.at == '.') a.at++;
    if (b.at < b.end && *b.at == '.') b.at++;
    char x = a.at < a.end ? *a.at++ : '0';
    char y = b.at < b.end ? *b.at++ : '0';
    if (x != y) return x > y ? above : -above;
  }
  return 0;
}

/* The number at `idx`, a Lua number or a big number, as a double: a big
 * one as tonumber reads its text. */
static lua_Number nearest_double (lua_State *L, int idx) {
  if (lua_type(L, idx) == LUA_TNUMBER) return lua_tonumber(L, idx);
  lua_Number x = 0;
  if (lua_getiuservalue(L, idx, 1) == LUA_TSTRING && lua_stringtonumber(L, lua_tostring(L, -1)) != 0) {
    x = lua_tonumber(L, -1);
    lua_pop(L, 1);
  }
  lua_pop(L, 1);
  return x;
}

/* The integer or big number at `idx` taken apart: the text of an integer
 * is written to `buffer`. Pushes one value, which holds a big one's text. */
static struct decimal push_decimal (lua_State *L, int idx, char buffer[32]) {
  size_t n;
  const char *s = buffer;
  if (lua_isinteger(L, idx)) {
    n = (size_t)snprintf(buffer, 32, LUA_INTEGER_FMT, (LUAI_UACINT)lua_tointeger(L, idx));
    lua_pushnil(L);
  } else {
    lua_getiuservalue(L, idx, 1);
    s = lua_tolstring(L, -1, &n);
  }
  return decimal_of(s, n);
}

/* How the numbers at `a` and `b`, each a Lua number or a big number,
 * compare: -1, 0 or 1, or 2 where one is NaN. Exactly, but where one is a
 * float: a float is the double nearest what a text said, so both are
 * compared as doubles. */
static int compare_numbers (lua_State *L, int a, int b) {
  bool floats = (lua_type(L, a) == LUA_TNUMBER && !lua_isinteger(L, a)) ||
                (lua_type(L, b) == LUA_TNUMBER && !lua_isinteger(L, b));
  if (floats) {
    lua_Number x = nearest_double(L, a), y = nearest_double(L, b);
    if (x != x || y != y) return 2;
    return x < y ? -1 : x > y;
  }
  if (lua_isinteger(L, a) && lua_isinteger(L, b)) {
    lua_Integer x = lua_tointeger(L, a), y = lua_tointeger(L, b);
    return x < y ? -1 : x > y;
  }
  char a_buffer[32], b_buffer[32];
  struct decimal x = push_decimal(L, a, a_buffer);
  struct decimal y = push_decimal(L, b, b_buffer);
  int found = compare_decimals(x, y);
  lua_pop(L, 2);
  return found;
}

/* Whether the values at `a` and `b`, `level` tables deep, are one JSON
 * value as Json.diff compares them: 1 when they are, 0 when they differ,
 * -1 when it cannot tell (a value that is not JSON, a table of mixed
 * keys or with a metatable of its own, or nesting past MAX_DEPTH), for the walk in Teal to judge and
 * refuse as it does. */
static int same_values (lua_State *L, int a, int b, int level) {
  /* same_kind_of's scan and cosmic_json_array_mark, and a member of each side. */
  luaL_checkstack(L, 8, "JSON nests too deeply");
  lua_Integer a_count = 0, a_last = 0, b_count = 0, b_last = 0;
  enum same_kind ka = same_kind_of(L, a, &a_count, &a_last);
  enum same_kind kb = same_kind_of(L, b, &b_count, &b_last);
  if (ka == SAME_OTHER || kb == SAME_OTHER) return -1;
  if (ka != kb) return 0;
  if (ka == SAME_NUMBER) {
    int found = compare_numbers(L, a, b);
    if (found != 2) return found == 0;
    /* NaN is itself, so that no value differs from itself. */
    lua_Number x = nearest_double(L, a), y = nearest_double(L, b);
    return x != x && y != y;
  }
  if (ka == SAME_SCALAR) return lua_rawequal(L, a, b);
  if (level + 1 > MAX_DEPTH) return -1;
  if (ka == SAME_ARRAY) {
    lua_Integer last = a_last > b_last ? a_last : b_last;
    for (lua_Integer i = 1; i <= last; i++) {
      int na = lua_rawgeti(L, a, i) == LUA_TNIL;
      int nb = lua_rawgeti(L, b, i) == LUA_TNIL;
      int found = na && nb ? 1 : (na || nb) ? 0
                  : same_values(L, lua_gettop(L) - 1, lua_gettop(L), level + 1);
      lua_pop(L, 2);
      if (found != 1) return found;
    }
    return 1;
  }
  if (a_count != b_count) return 0;
  lua_pushnil(L);
  while (lua_next(L, a) != 0) {
    lua_pushvalue(L, -2);
    int found = lua_rawget(L, b) == LUA_TNIL
                    ? 0
                    : same_values(L, lua_gettop(L) - 1, lua_gettop(L), level + 1);
    lua_pop(L, 2);
    if (found != 1) {
      lua_pop(L, 1);
      return found;
    }
  }
  return 1;
}

/* same(a, b, level?): true when `a` and `b` are one JSON value as
 * Json.diff compares them, false when they differ, nil when it cannot
 * tell: a value that is not JSON, a table of mixed keys, or nesting past
 * MAX_DEPTH, counting `level` tables (default 0) around them, which the
 * walk in Teal refuses with its own message. */
int cosmic_json_same (lua_State *L) {
  lua_Integer level = luaL_optinteger(L, 3, 0);
  luaL_argcheck(L, level >= 0, 3, "a level is counted from 0");
  lua_settop(L, 2);
  int found = level > MAX_DEPTH ? -1 : same_values(L, 1, 2, (int)level);
  if (found < 0) {
    lua_pushnil(L);
  } else {
    lua_pushboolean(L, found);
  }
  return 1;
}

/* compare_numbers(a, b): -1, 0 or 1 as `a` is below, equal to or above
 * `b`, each a Lua number or a big number; nil where one is anything else,
 * or NaN. */
int cosmic_json_compare_numbers (lua_State *L) {
  for (int i = 1; i <= 2; i++) {
    if (lua_type(L, i) != LUA_TNUMBER && luaL_testudata(L, i, NUMBER_TYPE) == NULL) {
      lua_pushnil(L);
      return 1;
    }
  }
  int found = compare_numbers(L, 1, 2);
  if (found == 2) {
    lua_pushnil(L);
  } else {
    lua_pushinteger(L, found);
  }
  return 1;
}
