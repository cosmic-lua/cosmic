#include "lexer.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "lauxlib.h"

/* What a byte begins. Of the bytes an `OTHER` names, the caller reads the
 * token: `!`, a byte outside ASCII, a stray one. */
enum class { OTHER, NAME, BLANK, BREAK, SINGLE, DIGIT, QUOTE, PAIR, MINUS, DOT, COLON, BRACKET };

static const uint8_t classes[256] = {
  ['\t'] = BLANK, ['\v'] = BLANK, ['\f'] = BLANK, [' '] = BLANK, ['\n'] = BREAK, ['\r'] = BREAK,
  ['('] = SINGLE, [')'] = SINGLE, ['{'] = SINGLE, ['}'] = SINGLE, [']'] = SINGLE, [','] = SINGLE,
  ['?'] = SINGLE, [';'] = SINGLE, ['#'] = SINGLE, ['+'] = SINGLE, ['*'] = SINGLE, ['%'] = SINGLE,
  ['^'] = SINGLE, ['&'] = SINGLE, ['|'] = SINGLE,
  ['='] = PAIR, ['~'] = PAIR, ['<'] = PAIR, ['>'] = PAIR, ['/'] = PAIR,
  ['"'] = QUOTE, ['\''] = QUOTE, ['-'] = MINUS, ['.'] = DOT, [':'] = COLON, ['['] = BRACKET,
  ['0'] = DIGIT, ['1'] = DIGIT, ['2'] = DIGIT, ['3'] = DIGIT, ['4'] = DIGIT,
  ['5'] = DIGIT, ['6'] = DIGIT, ['7'] = DIGIT, ['8'] = DIGIT, ['9'] = DIGIT,
  ['_'] = NAME,
  ['a'] = NAME, ['b'] = NAME, ['c'] = NAME, ['d'] = NAME, ['e'] = NAME, ['f'] = NAME, ['g'] = NAME,
  ['h'] = NAME, ['i'] = NAME, ['j'] = NAME, ['k'] = NAME, ['l'] = NAME, ['m'] = NAME, ['n'] = NAME,
  ['o'] = NAME, ['p'] = NAME, ['q'] = NAME, ['r'] = NAME, ['s'] = NAME, ['t'] = NAME, ['u'] = NAME,
  ['v'] = NAME, ['w'] = NAME, ['x'] = NAME, ['y'] = NAME, ['z'] = NAME,
  ['A'] = NAME, ['B'] = NAME, ['C'] = NAME, ['D'] = NAME, ['E'] = NAME, ['F'] = NAME, ['G'] = NAME,
  ['H'] = NAME, ['I'] = NAME, ['J'] = NAME, ['K'] = NAME, ['L'] = NAME, ['M'] = NAME, ['N'] = NAME,
  ['O'] = NAME, ['P'] = NAME, ['Q'] = NAME, ['R'] = NAME, ['S'] = NAME, ['T'] = NAME, ['U'] = NAME,
  ['V'] = NAME, ['W'] = NAME, ['X'] = NAME, ['Y'] = NAME, ['Z'] = NAME,
};

/* The most digits a decimal integer is read with here: any number of so
 * many fits in 64 bits. */
#define DIGITS 18

/* Where `run`'s arguments and the arrays of the tokens it appends to are on
 * the stack. */
enum { SOURCE = 1, TOKENS, WORDS, POS, LINE, LINE_START, KIND, TEXT, OFFSET, Y, STARTS, VALUE, NUMBER, COMMENTS };

static bool in_name (char c) {
  uint8_t class = classes[(unsigned char)c];
  return class == NAME || class == DIGIT;
}

static bool in_break (char c) { return c == '\n' || c == '\r'; }

/* Whether a long bracket opens at `at`: `[`, any number of `=`, `[`. */
static bool opens_long (const char *at) {
  if (*at++ != '[') return false;
  while (*at == '=') at++;
  return *at == '[';
}

/* Appends the comment of the `len` bytes at `text` to those before token
 * `n`. */
static void add_comment (lua_State *L, const char *text, size_t len, lua_Integer n, lua_Integer offset,
                         lua_Integer line, lua_Integer x) {
  int held = lua_rawgeti(L, COMMENTS, n);
  luaL_argcheck(L, held == LUA_TNIL || held == LUA_TTABLE, TOKENS, "not the lexer's tokens");
  if (held == LUA_TNIL) {
    lua_pop(L, 1);
    lua_createtable(L, 1, 0);
    lua_pushvalue(L, -1);
    lua_rawseti(L, COMMENTS, n);
  }
  lua_createtable(L, 0, 5);
  lua_pushlstring(L, text, len);
  lua_setfield(L, -2, "text");
  lua_pushinteger(L, offset);
  lua_setfield(L, -2, "offset");
  lua_pushinteger(L, (lua_Integer)len);
  lua_setfield(L, -2, "length");
  lua_pushinteger(L, line);
  lua_setfield(L, -2, "y");
  lua_pushinteger(L, x);
  lua_setfield(L, -2, "x");
  lua_rawseti(L, -2, (lua_Integer)lua_rawlen(L, -2) + 1);
  lua_pop(L, 1);
}

/* `run(source, tokens, words, pos, line, line_start)`: appends to `tokens`
 * what begins at byte `pos` of `source`, on `line`, whose first byte is at
 * `line_start`, up to the first token it does not read, and returns where
 * that one is as the same three numbers. `words` holds the reserved words.
 *
 * Every read past `at` stops at the zero byte a Lua string ends in, which
 * is of class `OTHER`. */
static int lexer_run (lua_State *L) {
  size_t len = 0;
  const char *source = luaL_checklstring(L, SOURCE, &len);
  luaL_checktype(L, TOKENS, LUA_TTABLE);
  luaL_checktype(L, WORDS, LUA_TTABLE);
  lua_Integer pos = luaL_checkinteger(L, POS);
  lua_Integer line = luaL_checkinteger(L, LINE);
  lua_Integer line_start = luaL_checkinteger(L, LINE_START);
  luaL_argcheck(L, pos >= 1 && (lua_Unsigned)pos <= (lua_Unsigned)len + 1, POS, "outside the source");
  /* A line begins after the break of the one before, so none passes `pos`. */
  luaL_argcheck(L, line >= 1 && line <= pos, LINE, "past the place");
  luaL_argcheck(L, line_start >= 1 && line_start <= pos, LINE_START, "past the place");
  lua_settop(L, LINE_START);
  static const char *const arrays[] = {"kind", "text", "offset", "y", "line", "value", "number", "comments"};
  for (size_t i = 0; i < sizeof arrays / sizeof *arrays; i++) {
    luaL_argcheck(L, lua_getfield(L, TOKENS, arrays[i]) == LUA_TTABLE, TOKENS, "not the lexer's tokens");
  }
  luaL_checkstack(L, 8, NULL);
  lua_Integer n = (lua_Integer)lua_rawlen(L, KIND) + 1;
  lua_Integer starts = (lua_Integer)lua_rawlen(L, STARTS);
  const char *at = source + pos - 1, *end = source + len;
  while (at < end) {
    const char *stop = at + 1;
    const char *kind = "op";
    lua_Integer offset = at - source + 1;
    switch ((enum class)classes[(unsigned char)*at]) {
      case BLANK:
      at = stop;
      continue;
      case BREAK:
      if (in_break(*stop) && *stop != *at) stop++;
      at = stop;
      line++;
      line_start = at - source + 1;
      lua_pushinteger(L, line_start);
      lua_rawseti(L, STARTS, ++starts);
      continue;
      case NAME:
      while (in_name(*stop)) stop++;
      kind = NULL;
      break;
      case DIGIT:
      while (classes[(unsigned char)*stop] == DIGIT) stop++;
      if (stop - at > DIGITS || *stop == '.' || in_name(*stop)) goto done;
      lua_Integer value = 0;
      for (const char *d = at; d < stop; d++) value = value * 10 + (*d - '0');
      lua_pushinteger(L, value);
      lua_rawseti(L, NUMBER, n);
      kind = "integer";
      break;
      case QUOTE:
      while (stop < end && *stop != *at && *stop != '\\' && !in_break(*stop)) stop++;
      if (stop == end || *stop != *at) goto done;
      lua_pushlstring(L, at + 1, (size_t)(stop - at - 1));
      lua_rawseti(L, VALUE, n);
      stop++;
      kind = "string";
      break;
      case SINGLE:
      switch (*at) {
        case '(': kind = "("; break;
        case ')': kind = ")"; break;
        case '{': kind = "{"; break;
        case '}': kind = "}"; break;
        case ']': kind = "]"; break;
        case ',': kind = ","; break;
        case '?': kind = "?"; break;
        case ';': kind = ";"; break;
        default: break;
      }
      break;
      case PAIR:
      if (*at == '/' || *at == '<' || *at == '>' ? *stop == *at || (*stop == '=' && *at != '/') : *stop == '=') stop++;
      break;
      case MINUS:
      if (*stop != '-') break;
      if (opens_long(++stop)) goto done;
      while (stop < end && !in_break(*stop)) stop++;
      add_comment(L, at, (size_t)(stop - at), n, offset, line, offset - line_start + 1);
      at = stop;
      continue;
      case DOT:
      if (classes[(unsigned char)*stop] == DIGIT) goto done;
      kind = ".";
      if (*stop == '.') {
        kind = "op";
        if (*++stop == '.') {
          kind = "...";
          stop++;
        }
      }
      break;
      case COLON:
      if (*stop == ':') goto done;
      kind = ":";
      break;
      case BRACKET:
      if (opens_long(at)) goto done;
      kind = "[";
      break;
      case OTHER:
      goto done;
    }
    lua_pushlstring(L, at, (size_t)(stop - at));
    if (kind == NULL) {
      lua_pushvalue(L, -1);
      kind = lua_rawget(L, WORDS) == LUA_TNIL ? "identifier" : "keyword";
      lua_pop(L, 1);
    }
    lua_rawseti(L, TEXT, n);
    lua_pushstring(L, kind);
    lua_rawseti(L, KIND, n);
    lua_pushinteger(L, offset);
    lua_rawseti(L, OFFSET, n);
    lua_pushinteger(L, line);
    lua_rawseti(L, Y, n);
    n++;
    at = stop;
  }
  done:
  lua_pushinteger(L, at - source + 1);
  lua_pushinteger(L, line);
  lua_pushinteger(L, line_start);
  return 3;
}

static const luaL_Reg module[] = {
  {"run", lexer_run},
  {NULL, NULL},
};

int cosmic_open_lexer (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}
