#include "text.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bytes.h"
#include "chars.h"
#include "lauxlib.h"
#include "simd_text.h"

/* `lines(text, bare)`: the lines of `text` as a new list, each without its
 * newline. A last line with no newline is one too; none follows a last
 * newline. Where `bare`, a `\r` at the end of a line goes too. */
static int text_lines (lua_State *L) {
  size_t len = 0;
  const char *text = luaL_checklstring(L, 1, &len);
  int bare = lua_toboolean(L, 2);
  /* A first pass counts the lines, so the list is made at its size. */
  size_t count = 0;
  for (const char *at = text, *end = text + len; at < end; count++) {
    const char *nl = cosmic_find_byte(at, '\n', (size_t)(end - at));
    if (nl == NULL) break;
    at = nl + 1;
  }
  if (len > 0 && text[len - 1] != '\n') count++;
  if (count > INT32_MAX) return luaL_error(L, "lines: %I lines are past the most a list holds", (lua_Integer)count);
  lua_createtable(L, (int)count, 0);
  const char *at = text, *end = text + len;
  lua_Integer i = 0;
  while (at < end) {
    const char *nl = cosmic_find_byte(at, '\n', (size_t)(end - at));
    const char *stop = nl != NULL ? nl : end;
    size_t n = (size_t)(stop - at);
    if (bare && n > 0 && at[n - 1] == '\r') n--;
    lua_pushlstring(L, at, n);
    lua_rawseti(L, -2, ++i);
    if (nl == NULL) break;
    at = nl + 1;
  }
  return 1;
}

/* `newlines(text, i, j)`: how many newlines bytes `i` through `j` of `text`
 * hold (from 1, as string.sub counts, clamped to the text), and where the
 * last of them is, or 0 where none is. */
static int text_newlines (lua_State *L) {
  size_t len = 0;
  const char *text = luaL_checklstring(L, 1, &len);
  lua_Integer i = luaL_checkinteger(L, 2), j = luaL_checkinteger(L, 3);
  if (i < 1) i = 1;
  if (j > (lua_Integer)len) j = (lua_Integer)len;
  lua_Integer count = 0, last = 0;
  if (i <= j) {
    const char *at = text + i - 1, *end = text + j;
    const char *nl;
    while (at < end && (nl = cosmic_find_byte(at, '\n', (size_t)(end - at))) != NULL) {
      count++;
      last = (lua_Integer)(nl - text) + 1;
      at = nl + 1;
    }
  }
  lua_pushinteger(L, count);
  lua_pushinteger(L, last);
  return 2;
}

/* One item of a list being sorted: its bytes, which the list keeps alive,
 * and its place in the list. */
struct item {
  const char *bytes;
  size_t len;
  lua_Integer at;
};

/* The first `n` bytes of `a` and `b` by their order as unsigned bytes, as
 * memcmp orders them, eight at a time: musl's memcmp takes a byte a step,
 * and lines that share a long prefix made that most of a sort's time. */
static int bytes_order (const unsigned char *a, const unsigned char *b, size_t n) {
  while (n >= 8) {
    uint64_t x, y;
    memcpy(&x, a, 8);
    memcpy(&y, b, 8);
    if (x != y) {
#if !defined(__BYTE_ORDER__)
#error "core/text.c compares words by the byte order __BYTE_ORDER__ names"
#elif __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
      x = __builtin_bswap64(x);
      y = __builtin_bswap64(y);
#endif
      return x < y ? -1 : 1;
    }
    a += 8;
    b += 8;
    n -= 8;
  }
  for (; n > 0; a++, b++, n--)
    if (*a != *b) return *a < *b ? -1 : 1;
  return 0;
}

/* By bytes, as `LC_ALL=C sort` orders them: a prefix first. */
static int item_order (const struct item *x, const struct item *y) {
  size_t n = x->len < y->len ? x->len : y->len;
  int c = bytes_order((const unsigned char *)x->bytes, (const unsigned char *)y->bytes, n);
  if (c != 0) return c;
  return (x->len > y->len) - (x->len < y->len);
}

/* Sorts `items` stably, with `spare` as room for as many: a merge of runs
 * that double, so equal strings keep their places and no host's qsort
 * decides the order. */
static void merge_sort (struct item *items, struct item *spare, size_t n) {
  struct item *from = items, *to = spare;
  for (size_t width = 1; width < n; width *= 2) {
    for (size_t lo = 0; lo < n; lo += 2 * width) {
      size_t mid = lo + width < n ? lo + width : n;
      size_t hi = lo + 2 * width < n ? lo + 2 * width : n;
      size_t i = lo, j = mid, k = lo;
      while (i < mid && j < hi) to[k++] = item_order(&from[j], &from[i]) < 0 ? from[j++] : from[i++];
      while (i < mid) to[k++] = from[i++];
      while (j < hi) to[k++] = from[j++];
    }
    struct item *t = from;
    from = to;
    to = t;
  }
  if (from != items) memcpy(items, from, n * sizeof *items);
}

/* luaL_error's format is lua_pushfstring's, which has no %zu or %llu: a
 * count goes as %I, a lua_Integer. */

/* `sort(list)`: a new list of the strings of `list`, sorted by their bytes.
 * Raises where an item is not a string. */
static int text_sort (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_Unsigned n = lua_rawlen(L, 1);
  if (n > INT32_MAX || n > SIZE_MAX / (2 * sizeof(struct item)))
    return luaL_error(L, "sort: a list of %I items is past the most it sorts", (lua_Integer)n);
  /* Userdata, so the collector frees it however this call ends. */
  struct item *items = lua_newuserdatauv(L, 2 * (size_t)n * sizeof *items, 0);
  for (lua_Unsigned k = 0; k < n; k++) {
    if (lua_rawgeti(L, 1, (lua_Integer)k + 1) != LUA_TSTRING)
      return luaL_error(L, "sort: item %I is a %s, not a string", (lua_Integer)k + 1,
        luaL_typename(L, -1));
    items[k].bytes = lua_tolstring(L, -1, &items[k].len);
    items[k].at = (lua_Integer)k + 1;
    lua_pop(L, 1);
  }
  /* No Lua runs while it sorts, so the list still holds every string. */
  merge_sort(items, items + n, (size_t)n);
  lua_createtable(L, (int)n, 0);
  for (lua_Unsigned k = 0; k < n; k++) {
    lua_rawgeti(L, 1, items[k].at);
    lua_rawseti(L, -2, (lua_Integer)k + 1);
  }
  return 1;
}

/* The 6-bit value of each byte in base64's standard alphabet (`url` 0) and
 * its URL- and filename-safe one (`url` 1), or -1 for a byte outside it.
 * `=` is outside both: padding is found by place, not by value. Filled
 * when the table opens, so no decode tests whether they are. */
static int8_t base64_values[2][256];

static void base64_tables (void) {
  static const char *alphabets[2] = {
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/",
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_",
  };
  for (int a = 0; a < 2; a++) {
    memset(base64_values[a], -1, sizeof base64_values[a]);
    for (int i = 0; i < 64; i++) base64_values[a][(unsigned char)alphabets[a][i]] = (int8_t)i;
  }
}

/* Where a refused text went wrong, for [`text_unbase64`] to name: the
 * 1-based place in `text`, and the kind, as cosmic.codec words it. */
static int base64_refuse (lua_State *L, const char *kind, size_t at) {
  lua_pushnil(L);
  lua_pushinteger(L, (lua_Integer)at);
  lua_pushstring(L, kind);
  return 3;
}

/* How many bytes of `text` are `\r` or `\n`: a loop the compiler can
 * vectorize, where a memchr per line break would cost a call each. */
static size_t base64_breaks (const unsigned char *text, size_t len) {
  size_t count = 0;
  for (size_t i = 0; i < len; i++) count += (size_t)(text[i] == '\r') + (size_t)(text[i] == '\n');
  return count;
}

static int base64_break (unsigned char c) {
  return c == '\r' || c == '\n';
}

/* `unbase64(text, url, padded, lines)`: the bytes `text` spells in base64's
 * standard alphabet, or the URL-safe one where `url`. Strict as
 * cosmic.codec documents: `padded` says the text must carry `=` padding to a
 * multiple of four characters, or must carry none; any byte outside the
 * alphabet, misplaced `=`, or nonzero bits in the last character refuse it.
 * Where `lines`, every `\r` and `\n` is skipped, as MIME and PEM break a
 * body into lines: in one pass, where four characters in the alphabet
 * decode at once and anything else goes a character at a time. Returns the
 * bytes, or nil, the 1-based place in `text` a refusal names (for `length`,
 * `over` and `bits`, the length with line breaks taken out) and its kind:
 * `length`, `over`, `padding`, `byte` or `bits`. */
static int text_unbase64 (lua_State *L) {
  size_t len = 0;
  const char *text = luaL_checklstring(L, 1, &len);
  int url = lua_toboolean(L, 2);
  int padded = lua_toboolean(L, 3);
  int lines = lua_toboolean(L, 4);
  const int8_t *value = base64_values[url ? 1 : 0];
  const unsigned char *s = (const unsigned char *)text;
  /* `total` counts the characters with line breaks taken out; `end` is
   * where the last of them that is not padding ends in `text`. */
  size_t total = lines ? len - base64_breaks(s, len) : len;
  size_t end = len;
  size_t n = total;
  if (padded) {
    if (total % 4 != 0) return base64_refuse(L, "length", total);
    for (int pad = 0; pad < 2 && end > 0;) {
      if (lines && base64_break(s[end - 1])) {
        end--;
      } else if (s[end - 1] == '=') {
        end--;
        n--;
        pad++;
      } else {
        break;
      }
    }
  } else if (total % 4 == 1) {
    return base64_refuse(L, "over", total);
  }
  size_t whole = n - n % 4;
  luaL_Buffer b;
  unsigned char *out = (unsigned char *)luaL_buffinitsize(L, &b, whole / 4 * 3 + 2);
  /* simdutf first: it skips every ASCII space, where this decoder takes
   * only line breaks and only where `lines`, so its bytes stand only when
   * there are as many as the `n` characters counted above spell. Each
   * character it skipped would leave fewer, so an equal count means it
   * decoded exactly the characters this loop would have. Anything it
   * refuses is decoded again below, which names the refusal. */
  size_t left = n - whole;
  size_t want = whole / 4 * 3 + (left == 0 ? 0 : left - 1);
  size_t got = want;
  if (cosmic_simdutf_unbase64(text, len, (char *)out, &got, url, padded) && got == want) {
    luaL_pushresultsize(&b, got);
    return 1;
  }
  size_t o = 0;
  size_t taken = 0; /* characters decoded so far, line breaks not counted */
  uint32_t v = 0;
  size_t i = 0;
  while (i < end) {
    if ((taken & 3) == 0 && i + 4 <= end && taken + 4 <= whole) {
      int v1 = value[s[i]], v2 = value[s[i + 1]], v3 = value[s[i + 2]], v4 = value[s[i + 3]];
      if ((v1 | v2 | v3 | v4) >= 0) {
        uint32_t q = ((uint32_t)v1 << 18) | ((uint32_t)v2 << 12) | ((uint32_t)v3 << 6) | (uint32_t)v4;
        out[o] = (unsigned char)(q >> 16);
        out[o + 1] = (unsigned char)(q >> 8);
        out[o + 2] = (unsigned char)q;
        o += 3;
        taken += 4;
        i += 4;
        continue;
      }
    }
    unsigned char c = s[i];
    if (lines && base64_break(c)) {
      i++;
      continue;
    }
    int x = value[c];
    if (x < 0) return base64_refuse(L, c == '=' ? "padding" : "byte", i + 1);
    v = (v << 6) | (uint32_t)x;
    taken++;
    i++;
    if ((taken & 3) == 0) {
      out[o] = (unsigned char)(v >> 16);
      out[o + 1] = (unsigned char)(v >> 8);
      out[o + 2] = (unsigned char)v;
      o += 3;
      v = 0;
    }
  }
  if (left == 2) {
    if ((v & 15) != 0) return base64_refuse(L, "bits", total);
    out[o++] = (unsigned char)(v >> 4);
  } else if (left == 3) {
    if ((v & 3) != 0) return base64_refuse(L, "bits", total);
    out[o++] = (unsigned char)(v >> 10);
    out[o++] = (unsigned char)(v >> 2);
  }
  luaL_pushresultsize(&b, o);
  return 1;
}

/* `base64(bytes, url, padded)`: `bytes` as base64 text in the standard
 * alphabet, or the URL-safe one where `url`, with `=` padding to a multiple
 * of four characters where `padded`. No line breaks. */
static int text_base64 (lua_State *L) {
  size_t len = 0;
  const char *in = luaL_checklstring(L, 1, &len);
  int url = lua_toboolean(L, 2);
  int padded = lua_toboolean(L, 3);
  size_t left = len % 3;
  if (len / 3 > (SIZE_MAX - 4) / 4) return luaL_error(L, "base64: %I bytes are too many to encode", (lua_Integer)len);
  size_t want = len / 3 * 4 + (left == 0 ? 0 : padded ? 4 : left + 1);
  luaL_Buffer b;
  char *out = luaL_buffinitsize(L, &b, want);
  luaL_pushresultsize(&b, cosmic_simdutf_base64(in, len, out, url, padded));
  return 1;
}

/* Every byte's two lowercase hex digits, in byte order, and every byte's
 * value as a hex digit (either case) or -1. Both are constant, not built at
 * open: the checked core's coverage map wants every block of
 * cosmic_open_text to keep a line of its own, and a lookup per byte runs
 * well past a branch per digit on digits in random order. */
static const char hex_pairs[513] =
  "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
  "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f"
  "404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f"
  "606162636465666768696a6b6c6d6e6f707172737475767778797a7b7c7d7e7f"
  "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"
  "a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebf"
  "c0c1c2c3c4c5c6c7c8c9cacbcccdcecfd0d1d2d3d4d5d6d7d8d9dadbdcdddedf"
  "e0e1e2e3e4e5e6e7e8e9eaebecedeeeff0f1f2f3f4f5f6f7f8f9fafbfcfdfeff";
static const int8_t hex_values[256] = {
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  0, 1, 2, 3, 4, 5, 6, 7, 8, 9, -1, -1, -1, -1, -1, -1,
  -1, 10, 11, 12, 13, 14, 15, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, 10, 11, 12, 13, 14, 15, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
  -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
};

/* `hex(bytes)`: `bytes` as lowercase hexadecimal, two digits per byte. */
static int text_hex (lua_State *L) {
  size_t len = 0;
  const unsigned char *in = (const unsigned char *)luaL_checklstring(L, 1, &len);
  if (len > (SIZE_MAX - 1) / 2) return luaL_error(L, "hex: %I bytes are too many to encode", (lua_Integer)len);
  luaL_Buffer b;
  char *out = luaL_buffinitsize(L, &b, len * 2);
  for (size_t i = 0; i < len; i++) memcpy(out + 2 * i, hex_pairs + 2 * in[i], 2);
  luaL_pushresultsize(&b, len * 2);
  return 1;
}

/* Returns nil and `at`: the 1-based place of the byte a text is refused
 * for, or 0 where no one byte is (each caller says when). */
static int hex_refuse (lua_State *L, size_t at) {
  lua_pushnil(L);
  lua_pushinteger(L, (lua_Integer)at);
  return 2;
}

/* `unhex(text)`: the bytes hexadecimal `text` spells, reading either case,
 * or nil and the 1-based position of the first byte that is not a hex
 * digit, or nil and 0 for text of odd length. */
static int text_unhex (lua_State *L) {
  size_t len = 0;
  const unsigned char *in = (const unsigned char *)luaL_checklstring(L, 1, &len);
  if (len % 2 != 0) return hex_refuse(L, 0);
  luaL_Buffer b;
  unsigned char *out = (unsigned char *)luaL_buffinitsize(L, &b, len / 2);
  /* A bad digit is -1, so OR-ing every pair's values marks any bad pair
   * with the sign bit; the place is looked for only then. */
  int bad = 0;
  for (size_t i = 0; i < len; i += 2) {
    int hi = hex_values[in[i]];
    int lo = hex_values[in[i + 1]];
    bad |= hi | lo;
    out[i / 2] = (unsigned char)(((unsigned)hi << 4) | (unsigned)lo);
  }
  if (bad < 0) {
    size_t at = 0;
    while (hex_values[in[at]] >= 0) at++;
    return hex_refuse(L, at + 1);
  }
  luaL_pushresultsize(&b, len / 2);
  return 1;
}

/* Whether a URL carries each byte as it is: RFC 3986's unreserved ones,
 * `A-Z a-z 0-9 - . _ ~`, as cosmic_uri_plain in chars.h says without a slash. */
static const uint8_t url_plain[256] = {
  ['-'] = 1, ['.'] = 1, ['_'] = 1, ['~'] = 1,
  ['0'] = 1, ['1'] = 1, ['2'] = 1, ['3'] = 1, ['4'] = 1,
  ['5'] = 1, ['6'] = 1, ['7'] = 1, ['8'] = 1, ['9'] = 1,
  ['A'] = 1, ['B'] = 1, ['C'] = 1, ['D'] = 1, ['E'] = 1, ['F'] = 1, ['G'] = 1,
  ['H'] = 1, ['I'] = 1, ['J'] = 1, ['K'] = 1, ['L'] = 1, ['M'] = 1, ['N'] = 1,
  ['O'] = 1, ['P'] = 1, ['Q'] = 1, ['R'] = 1, ['S'] = 1, ['T'] = 1, ['U'] = 1,
  ['V'] = 1, ['W'] = 1, ['X'] = 1, ['Y'] = 1, ['Z'] = 1,
  ['a'] = 1, ['b'] = 1, ['c'] = 1, ['d'] = 1, ['e'] = 1, ['f'] = 1, ['g'] = 1,
  ['h'] = 1, ['i'] = 1, ['j'] = 1, ['k'] = 1, ['l'] = 1, ['m'] = 1, ['n'] = 1,
  ['o'] = 1, ['p'] = 1, ['q'] = 1, ['r'] = 1, ['s'] = 1, ['t'] = 1, ['u'] = 1,
  ['v'] = 1, ['w'] = 1, ['x'] = 1, ['y'] = 1, ['z'] = 1,
};

/* `url_escape(text)`: `text` with every byte but the unreserved ones
 * written as `%` and two uppercase hex digits. A text with none is its own
 * escape. The escapes are counted first, so the answer is written once,
 * at its size. */
static int text_url_escape (lua_State *L) {
  size_t len = 0;
  const unsigned char *in = (const unsigned char *)luaL_checklstring(L, 1, &len);
  size_t escapes = 0;
  for (size_t i = 0; i < len; i++) escapes += url_plain[in[i]] ^ 1u;
  if (escapes == 0) {
    lua_settop(L, 1);
    return 1;
  }
  if (escapes > (SIZE_MAX - len) / 2) return luaL_error(L, "url_escape: %I bytes are too many to escape", (lua_Integer)len);
  size_t size = len + 2 * escapes;
  luaL_Buffer b;
  char *out = luaL_buffinitsize(L, &b, size);
  size_t at = 0;
  for (size_t i = 0; i < len; i++) {
    unsigned char c = in[i];
    if (url_plain[c]) {
      out[at++] = (char)c;
    } else {
      cosmic_percent_escape(c, out + at);
      at += 3;
    }
  }
  luaL_pushresultsize(&b, size);
  return 1;
}

/* Pushes the bytes percent-escaped `in[0..len)` spells, each `%` and two
 * hex digits of either case read as the byte they name, and each `+` as a
 * space where `plus`. A `%` not followed by two hex digits stays where
 * `lenient`; else the answer is its 1-based place, and what is left on the
 * stack is not for use. 0 where the bytes were pushed. */
static size_t url_push_unescaped (lua_State *L, const char *in, size_t len, bool lenient, bool plus) {
  size_t i = 0;
  while (i < len && in[i] != '%' && !(plus && in[i] == '+')) i++;
  if (i == len) {
    lua_pushlstring(L, in, len);
    return 0;
  }
  luaL_Buffer b;
  char *out = luaL_buffinitsize(L, &b, len);
  memcpy(out, in, i);
  size_t at = i;
  while (i < len) {
    if (in[i] != '%') {
      out[at++] = plus && in[i] == '+' ? ' ' : in[i];
      i++;
      continue;
    }
    int hi = i + 2 < len ? hex_values[(unsigned char)in[i + 1]] : -1;
    int lo = i + 2 < len ? hex_values[(unsigned char)in[i + 2]] : -1;
    if ((hi | lo) < 0) {
      if (!lenient) return i + 1;
      out[at++] = in[i++];
      continue;
    }
    out[at++] = (char)(((unsigned)hi << 4) | (unsigned)lo);
    i += 3;
  }
  luaL_pushresultsize(&b, at);
  return 0;
}

/* `url_unescape(text, lenient)`: the bytes percent-escaped `text` spells,
 * or nil and the 1-based place of the first `%` not followed by two hex
 * digits, which stays where `lenient`. */
static int text_url_unescape (lua_State *L) {
  size_t len = 0;
  const char *in = luaL_checklstring(L, 1, &len);
  bool lenient = lua_toboolean(L, 2);
  if (memchr(in, '%', len) == NULL) {
    lua_settop(L, 1);
    return 1;
  }
  size_t refused = url_push_unescaped(L, in, len, lenient, false);
  return refused != 0 ? hex_refuse(L, refused) : 1;
}

/* `query_pair(text, at, lenient)`: the first pair of the query `text` at or
 * after byte `at` (from 1), empty pieces passed over: where the piece after
 * it starts, its name and its value, each unescaped as a form's. Nil and 0
 * where there is none, and nil and the 1-based place of a `%` not followed
 * by two hex digits, which stays where `lenient`. */
static int text_query_pair (lua_State *L) {
  size_t len = 0;
  const char *in = luaL_checklstring(L, 1, &len);
  lua_Integer from = luaL_checkinteger(L, 2);
  luaL_argcheck(L, from >= 1, 2, "a place in the text starts at 1");
  bool lenient = lua_toboolean(L, 3);
  size_t at = (lua_Unsigned)from > len ? len : (size_t)from - 1;
  while (at < len && in[at] == '&') at++;
  if (at == len) return hex_refuse(L, 0);
  size_t name_end = at;
  while (name_end < len && in[name_end] != '&' && in[name_end] != '=') name_end++;
  size_t value = name_end, end = name_end;
  if (name_end < len && in[name_end] == '=') {
    value = name_end + 1;
    const char *amp = memchr(in + value, '&', len - value);
    end = amp != NULL ? (size_t)(amp - in) : len;
  }
  lua_pushinteger(L, (lua_Integer)end + 2);
  size_t refused = url_push_unescaped(L, in + at, name_end - at, lenient, true);
  if (refused != 0) return hex_refuse(L, at + refused);
  refused = url_push_unescaped(L, in + value, end - value, lenient, true);
  if (refused != 0) return hex_refuse(L, value + refused);
  return 3;
}

/* Whether RFC 3986's reg-name holds each byte as it is: an unreserved
 * byte or one of !$&'()*+,;= */
static bool url_reg_name (unsigned char c) {
  return url_plain[c] || (c != 0 && strchr("!$&'()*+,;=", c) != NULL);
}

/* Whether a scheme holds `c`: a letter, and after its first byte a digit,
 * `+`, `.` or `-` too. */
static bool url_scheme_byte (unsigned char c, bool first) {
  if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) return true;
  return !first && ((c >= '0' && c <= '9') || c == '+' || c == '.' || c == '-');
}

/* `url_marks(text)`: where the parts of the absolute URL `text` meet, each
 * from 1: the first space or control byte, or 0 for none; the last byte of
 * its scheme, or 0 where it does not start with one and `://`; the last
 * byte of its authority; the first byte after the authority's first `@`,
 * or 0 where it has none; the last byte of the run of reg-name bytes its
 * host starts with; the last byte of its path; and its `#`, or one past
 * its end. */
static int text_url_marks (lua_State *L) {
  size_t len = 0;
  const char *in = luaL_checklstring(L, 1, &len);
  size_t unescaped = 0;
  while (unescaped < len && (unsigned char)in[unescaped] > ' ' && in[unescaped] != 0x7f) unescaped++;
  lua_pushinteger(L, unescaped < len ? (lua_Integer)unescaped + 1 : 0);
  size_t scheme = 0;
  while (scheme < len && url_scheme_byte((unsigned char)in[scheme], scheme == 0)) scheme++;
  if (scheme == 0 || len - scheme < 3 || memcmp(in + scheme, "://", 3) != 0) {
    lua_pushinteger(L, 0);
    return 2;
  }
  size_t at = scheme + 3, host = 0;
  for (; at < len && in[at] != '/' && in[at] != '?' && in[at] != '#'; at++)
    if (in[at] == '@' && host == 0) host = at + 1;
  size_t name = host != 0 ? host : scheme + 3;
  while (name < at && url_reg_name((unsigned char)in[name])) name++;
  size_t path = at;
  while (path < len && in[path] != '?' && in[path] != '#') path++;
  const char *hash = memchr(in + path, '#', len - path);
  lua_pushinteger(L, (lua_Integer)scheme);
  lua_pushinteger(L, (lua_Integer)at);
  lua_pushinteger(L, host != 0 ? (lua_Integer)host + 1 : 0);
  lua_pushinteger(L, (lua_Integer)name);
  lua_pushinteger(L, (lua_Integer)path);
  lua_pushinteger(L, (hash != NULL ? (lua_Integer)(hash - in) : (lua_Integer)len) + 1);
  return 7;
}

/* The order `runs` sorts its integers in. */
static int integer_order (const void *a, const void *b) {
  lua_Integer x = *(const lua_Integer *)a, y = *(const lua_Integer *)b;
  return (x > y) - (x < y);
}

/* Writes the run from `first` to `last` to `b`: `first` alone, or `first`,
 * a `+` and how many follow it. */
static void add_run (luaL_Buffer *b, lua_Integer first, lua_Integer last) {
  char spelled[64];
  int n = last > first
    ? snprintf(spelled, sizeof spelled, LUA_INTEGER_FMT "+" LUA_INTEGER_FMT, first, last - first)
    : snprintf(spelled, sizeof spelled, LUA_INTEGER_FMT, first);
  luaL_addlstring(b, spelled, (size_t)n);
}

/* `runs(set)`: the integer keys of `set`, ascending, comma-separated, each
 * run of adjacent ones as its first, a `+` and how many follow it (`5+3` is
 * 5 to 8), and one alone as itself; "" for an empty set. A key that is no
 * integer is an error. */
static int text_runs (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  size_t count = 0;
  lua_pushnil(L);
  while (lua_next(L, 1) != 0) {
    lua_pop(L, 1);
    count++;
  }
  if (count == 0) {
    lua_pushliteral(L, "");
    return 1;
  }
  if (count > SIZE_MAX / sizeof(lua_Integer))
    return luaL_error(L, "runs: a set of %I keys is past the most it spells", (lua_Integer)count);
  /* Userdata, so the collector frees it however this call ends. */
  lua_Integer *keys = lua_newuserdatauv(L, count * sizeof *keys, 0);
  size_t n = 0;
  lua_Integer low = LUA_MAXINTEGER, high = LUA_MININTEGER;
  lua_pushnil(L);
  while (lua_next(L, 1) != 0) {
    lua_pop(L, 1);
    if (!lua_isinteger(L, -1))
      return luaL_error(L, "runs: a key is a %s, not an integer", luaL_typename(L, -1));
    if (n == count) return luaL_error(L, "runs: the set grew while it was read");
    lua_Integer key = lua_tointeger(L, -1);
    keys[n++] = key;
    if (key < low) low = key;
    if (key > high) high = key;
  }
  /* Keys as dense as the instructions a pure store's import numbers, each on a line of its own, are marked in a
   * bitmap and read back in order; others are sorted. The bitmap is made before the buffer, which takes the top
   * of the stack. */
  lua_Unsigned span = (lua_Unsigned)high - (lua_Unsigned)low;
  luaL_Buffer b;
  if (span < 4 * (lua_Unsigned)n) {
    size_t words = (size_t)(span / 64) + 1;
    uint64_t *marks = lua_newuserdatauv(L, words * sizeof *marks, 0);
    memset(marks, 0, words * sizeof *marks);
    for (size_t i = 0; i < n; i++) {
      lua_Unsigned at = (lua_Unsigned)keys[i] - (lua_Unsigned)low;
      marks[at / 64] |= (uint64_t)1 << (at % 64);
    }
    luaL_buffinit(L, &b);
    int open = 0, written = 0;
    lua_Integer first = low;
    for (lua_Unsigned at = 0; at <= span; at++) {
      int marked = (marks[at / 64] >> (at % 64)) & 1;
      lua_Integer key = (lua_Integer)((lua_Unsigned)low + at);
      if (marked && !open) {
        first = key;
        open = 1;
      } else if (!marked && open) {
        if (written++) luaL_addchar(&b, ',');
        add_run(&b, first, key - 1);
        open = 0;
      }
    }
    if (written) luaL_addchar(&b, ',');
    add_run(&b, first, high);
    luaL_pushresult(&b);
    return 1;
  }
  qsort(keys, n, sizeof *keys, integer_order);
  luaL_buffinit(L, &b);
  lua_Integer first = keys[0], last = keys[0];
  for (size_t i = 1; i < n; i++) {
    if (keys[i] == last + 1) {
      last = keys[i];
      continue;
    }
    add_run(&b, first, last);
    luaL_addchar(&b, ',');
    first = last = keys[i];
  }
  add_run(&b, first, last);
  luaL_pushresult(&b);
  return 1;
}

/* Reads the decimal digits of `s` from `*at`, at least one, into `*value`,
 * and moves `*at` past them. False where there is none, or where they name
 * more than the largest integer. */
static int read_digits (const char *s, size_t len, size_t *at, lua_Integer *value) {
  size_t i = *at;
  lua_Unsigned v = 0;
  while (i < len && s[i] >= '0' && s[i] <= '9') {
    unsigned d = (unsigned)(s[i] - '0');
    if (v > ((lua_Unsigned)LUA_MAXINTEGER - d) / 10) return 0;
    v = v * 10 + d;
    i++;
  }
  if (i == *at) return 0;
  *at = i;
  *value = (lua_Integer)v;
  return 1;
}

/* Reads the item of `s` at `*at`, one of a list of lines as `runs` writes
 * it, and moves `*at` to the next, or to `len` past the last. False where
 * there is no such item: one that is no number or run of fewer than
 * `longest` past its first, or is spelled otherwise than `runs` does (a
 * leading zero, a `+0`), or begins at or before the line after `last`, the
 * last line of the item before it, which `runs` would have joined to it. */
static int read_run (const char *s, size_t len, size_t *at, lua_Integer last, lua_Integer longest,
                     lua_Integer *from, lua_Integer *to) {
  size_t low_at = *at;
  lua_Integer count = 0;
  if (!read_digits(s, len, at, from)) return 0;
  if (*at - low_at > 1 && s[low_at] == '0') return 0;
  if (*at < len && s[*at] == '+') {
    size_t more_at = ++*at;
    if (!read_digits(s, len, at, &count) || s[more_at] == '0') return 0;
  }
  if (count >= longest || *from > LUA_MAXINTEGER - count || *from - 1 <= last) return 0;
  *to = *from + count;
  if (*at == len) return 1;
  if (s[*at] != ',' || *at + 1 == len) return 0;
  ++*at;
  return 1;
}

/* `runs_end(text, most)`: the last and largest line of `text`, a list of
 * lines from 0 up as `runs` writes a set of them, one line or more, and how
 * many lines it names. Nil where `text` is no such list, or names more than
 * `most`. */
static int text_runs_end (lua_State *L) {
  size_t len = 0, at = 0;
  const char *s = luaL_checklstring(L, 1, &len);
  lua_Integer most = luaL_checkinteger(L, 2), from = 0, last = -2, count = 0;
  do {
    /* A run read is of `most - count` lines at most, so the sum stays in it. */
    if (!read_run(s, len, &at, last, most - count, &from, &last)) {
      lua_pushnil(L);
      return 1;
    }
    count += last - from + 1;
  } while (at < len);
  lua_pushinteger(L, last);
  lua_pushinteger(L, count);
  return 2;
}

/* `add_runs(set, text, base, places)`: puts each line of `text`, a list
 * `runs_end` took, in the table `set` as a key whose value is true. Where
 * `places` is given, a line past `base` is not itself put there but the
 * integer the table `places` holds at the line less `base`. Returns the
 * first of those `places` holds no integer for, which are left out, or nil.
 * An error where `text` is no list of lines: the lines before the fault are
 * then in `set`. */
static int text_add_runs (lua_State *L) {
  size_t len = 0, at = 0;
  luaL_checktype(L, 1, LUA_TTABLE);
  const char *s = luaL_checklstring(L, 2, &len);
  int placing = !lua_isnoneornil(L, 4);
  lua_Integer base = placing ? luaL_checkinteger(L, 3) : LUA_MAXINTEGER;
  if (placing) luaL_checktype(L, 4, LUA_TTABLE);
  luaL_argcheck(L, base >= 0, 3, "below 0");
  lua_Integer from = 0, last = -2, missed = -1;
  lua_settop(L, 4);
  do {
    if (!read_run(s, len, &at, last, LUA_MAXINTEGER, &from, &last))
      return luaL_argerror(L, 2, "not a list of lines");
    for (lua_Integer line = from;; line++) {
      lua_Integer put = line;
      int is_place = 1;
      if (line > base) {
        lua_rawgeti(L, 4, line - base);
        put = lua_tointegerx(L, -1, &is_place);
        lua_pop(L, 1);
        if (!is_place && missed < 0) missed = line;
      }
      if (is_place) {
        lua_pushboolean(L, 1);
        lua_rawseti(L, 1, put);
      }
      if (line == last) break;
    }
  } while (at < len);
  if (missed < 0) lua_pushnil(L);
  else lua_pushinteger(L, missed);
  return 1;
}

/* Reads the decimal digits at `*at` as `packed` does: the integer they
 * spell, or 0 where they name more than the largest one. Moves `*at` past
 * every digit. */
static lua_Integer packed_digits (const char *s, size_t end, size_t *at) {
  size_t i = *at;
  lua_Unsigned v = 0;
  int over = 0;
  while (i < end && s[i] >= '0' && s[i] <= '9') {
    unsigned d = (unsigned)(s[i] - '0');
    if (v > ((lua_Unsigned)LUA_MAXINTEGER - d) / 10) over = 1;
    else v = v * 10 + d;
    i++;
  }
  *at = i;
  return over ? 0 : (lua_Integer)v;
}

/* `packed(text)`: `text` with each line that holds a tab and ends with a
 * newline rewritten after its first tab: each integer that opens a run
 * there (digits, then optionally `+` and any digits) spelled as its
 * distance, wrapping as Number.wrapping_sub does, from the last integer the run
 * before it ended on (0 before the first), the rest of the line as it is. Every other line is kept as it is. A run's
 * end is its first plus the digits after its `+`, or its first alone. */
static int text_packed (lua_State *L) {
  size_t len = 0;
  const char *s = luaL_checklstring(L, 1, &len);
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  size_t at = 0;
  while (at < len) {
    const char *newline = memchr(s + at, '\n', len - at);
    size_t end = newline != NULL ? (size_t)(newline - s) : len;
    const char *tab = memchr(s + at, '\t', end - at);
    if (newline == NULL || tab == NULL) {
      luaL_addlstring(&b, s + at, (newline != NULL ? end + 1 : len) - at);
      at = newline != NULL ? end + 1 : len;
      continue;
    }
    size_t i = (size_t)(tab - s) + 1;
    luaL_addlstring(&b, s + at, i - at);
    lua_Unsigned last = 0;
    while (i < end) {
      if (s[i] < '0' || s[i] > '9') {
        luaL_addchar(&b, s[i]);
        i++;
        continue;
      }
      lua_Integer first = packed_digits(s, end, &i);
      char spelled[32];
      int n = snprintf(spelled, sizeof spelled, LUA_INTEGER_FMT, (lua_Integer)((lua_Unsigned)first - last));
      luaL_addlstring(&b, spelled, (size_t)n);
      last = (lua_Unsigned)first;
      if (i < end && s[i] == '+') {
        luaL_addchar(&b, '+');
        i++;
        size_t more_at = i;
        lua_Integer more = packed_digits(s, end, &i);
        luaL_addlstring(&b, s + more_at, i - more_at);
        if (i > more_at) last = (lua_Unsigned)first + (lua_Unsigned)more;
      }
    }
    luaL_addchar(&b, '\n');
    at = end + 1;
  }
  luaL_pushresult(&b);
  return 1;
}


/* The bytes of an HTTP token (RFC 9110 5.6.2): a method, a header's name,
 * a coding. */
static const unsigned char http_tchar[256] = {
  ['!'] = 1, ['#'] = 1, ['$'] = 1, ['%'] = 1, ['&'] = 1, ['\''] = 1,
  ['*'] = 1, ['+'] = 1, ['-'] = 1, ['.'] = 1, ['^'] = 1, ['_'] = 1,
  ['`'] = 1, ['|'] = 1, ['~'] = 1,
  ['0'] = 1, ['1'] = 1, ['2'] = 1, ['3'] = 1, ['4'] = 1, ['5'] = 1,
  ['6'] = 1, ['7'] = 1, ['8'] = 1, ['9'] = 1,
  ['A'] = 1, ['B'] = 1, ['C'] = 1, ['D'] = 1, ['E'] = 1, ['F'] = 1,
  ['G'] = 1, ['H'] = 1, ['I'] = 1, ['J'] = 1, ['K'] = 1, ['L'] = 1,
  ['M'] = 1, ['N'] = 1, ['O'] = 1, ['P'] = 1, ['Q'] = 1, ['R'] = 1,
  ['S'] = 1, ['T'] = 1, ['U'] = 1, ['V'] = 1, ['W'] = 1, ['X'] = 1,
  ['Y'] = 1, ['Z'] = 1,
  ['a'] = 1, ['b'] = 1, ['c'] = 1, ['d'] = 1, ['e'] = 1, ['f'] = 1,
  ['g'] = 1, ['h'] = 1, ['i'] = 1, ['j'] = 1, ['k'] = 1, ['l'] = 1,
  ['m'] = 1, ['n'] = 1, ['o'] = 1, ['p'] = 1, ['q'] = 1, ['r'] = 1,
  ['s'] = 1, ['t'] = 1, ['u'] = 1, ['v'] = 1, ['w'] = 1, ['x'] = 1,
  ['y'] = 1, ['z'] = 1,
};

/* Whether the `n` bytes at `s` are a token: one byte or more, each a
 * tchar. */
static int http_is_token (const char *s, size_t n) {
  if (n == 0) return 0;
  for (size_t i = 0; i < n; i++) {
    if (!http_tchar[(unsigned char)s[i]]) return 0;
  }
  return 1;
}

/* Whether byte `c` is one no header value holds: a control other than
 * HTAB, or DEL. */
static inline int http_control (unsigned char c) {
  return (c < 32 && c != '\t') || c == 127;
}

/* `http_token(text)`: whether `text` is a token. */
static int text_http_token (lua_State *L) {
  size_t n = 0;
  const char *s = luaL_checklstring(L, 1, &n);
  lua_pushboolean(L, http_is_token(s, n));
  return 1;
}

/* `http_controls(text)`: whether `text` holds a control byte other than
 * HTAB, or DEL. */
static int text_http_controls (lua_State *L) {
  size_t n = 0;
  const unsigned char *s = (const unsigned char *)luaL_checklstring(L, 1, &n);
  int found = 0;
  for (size_t i = 0; i < n && !found; i++) found = http_control(s[i]);
  lua_pushboolean(L, found);
  return 1;
}

/* `http_fields(chunk, at, line_bytes, head_left, count_left, headers)`:
 * reads the header lines of `chunk` from `at` (from 1) into `headers`, by
 * lowercased name, while each is one the head's parser would take as it
 * is: a whole line ending in CRLF within its budget (`line_bytes`, or
 * what is left of `head_left` where that is less), holding no other CR,
 * not folded, a token and a `:`, a value with no control byte but HTAB
 * once its spaces and tabs at either end are trimmed, of a name not met
 * before, and no more than `count_left` of them. Stops before any other
 * line, the blank one that ends the head included, for the parser to
 * read. Returns where it stopped, how many lines it took, and their
 * bytes. */
static int text_http_fields (lua_State *L) {
  size_t len = 0;
  const char *s = luaL_checklstring(L, 1, &len);
  lua_Integer from = luaL_checkinteger(L, 2);
  lua_Integer line_bytes = luaL_checkinteger(L, 3);
  lua_Integer head_left = luaL_checkinteger(L, 4);
  lua_Integer count_left = luaL_checkinteger(L, 5);
  luaL_checktype(L, 6, LUA_TTABLE);
  size_t at = from < 1 ? 0 : (size_t)from - 1;
  if (at > len) at = len;
  lua_Integer taken = 0, used = 0;
  char lower[256];
  while (at < len && taken < count_left) {
    const char *lf = cosmic_find_byte(s + at, '\n', len - at);
    if (lf == NULL) break;
    size_t end = (size_t)(lf - s);
    lua_Integer got = (lua_Integer)(end - at) + 1;
    lua_Integer budget = head_left - used < line_bytes ? head_left - used : line_bytes;
    if (got > budget) break;
    if (end == at || s[end - 1] != '\r') break;
    size_t stop = end - 1;
    if (stop == at) break; /* the blank line */
    if (memchr(s + at, '\r', stop - at) != NULL) break;
    if (s[at] == ' ' || s[at] == '\t') break;
    const char *colon = memchr(s + at, ':', stop - at);
    if (colon == NULL) break;
    size_t name_len = (size_t)(colon - (s + at));
    if (name_len > sizeof lower || !http_is_token(s + at, name_len)) break;
    size_t v = (size_t)(colon - s) + 1, w = stop;
    while (v < w && (s[v] == ' ' || s[v] == '\t')) v++;
    while (w > v && (s[w - 1] == ' ' || s[w - 1] == '\t')) w--;
    int bad = 0;
    for (size_t i = v; i < w && !bad; i++) bad = http_control((unsigned char)s[i]);
    if (bad) break;
    for (size_t i = 0; i < name_len; i++) {
      unsigned char c = (unsigned char)s[at + i];
      lower[i] = (char)(c >= 'A' && c <= 'Z' ? c + 32 : c);
    }
    lua_pushlstring(L, lower, name_len);
    lua_pushvalue(L, -1);
    if (lua_rawget(L, 6) != LUA_TNIL) {
      lua_pop(L, 2);
      break; /* a name repeated: the parser joins it */
    }
    lua_pop(L, 1);
    lua_pushlstring(L, s + v, w - v);
    lua_rawset(L, 6);
    taken++;
    used += got;
    at = end + 1;
  }
  lua_pushinteger(L, (lua_Integer)at + 1);
  lua_pushinteger(L, taken);
  lua_pushinteger(L, used);
  return 3;
}

typedef struct {
  const char *name;
  size_t name_len;
  int index; /* the name's value: a string, or a list of them */
} field_name;

/* Whether the `n` bytes at `s` are `lower` in any case. */
static int http_name_is (const char *s, size_t n, const char *lower) {
  size_t m = strlen(lower);
  if (n != m) return 0;
  for (size_t i = 0; i < n; i++) {
    unsigned char c = (unsigned char)s[i];
    if ((c >= 'A' && c <= 'Z' ? c + 32 : c) != (unsigned char)lower[i]) return 0;
  }
  return 1;
}

/* Orders names by bytes, as Lua's `<` orders strings in the C locale. */
static int field_order (const void *pa, const void *pb) {
  const field_name *a = pa, *b = pb;
  size_t n = a->name_len < b->name_len ? a->name_len : b->name_len;
  int c = memcmp(a->name, b->name, n);
  if (c != 0) return c;
  return (a->name_len > b->name_len) - (a->name_len < b->name_len);
}

/* Whether the value at `index`, a string or a list of them, holds a
 * control byte; raises for any other value. */
static int http_value_controls (lua_State *L, int index, const field_name *f) {
  int found = 0;
  lua_Integer n = 1;
  int list = lua_type(L, index) == LUA_TTABLE;
  if (list) n = (lua_Integer)lua_rawlen(L, index);
  for (lua_Integer i = 1; i <= n && !found; i++) {
    if (list) lua_rawgeti(L, index, i);
    else lua_pushvalue(L, index);
    if (lua_type(L, -1) != LUA_TSTRING)
      luaL_error(L, "header %s: a value is a string or a list of strings", f->name);
    size_t len = 0;
    const unsigned char *v = (const unsigned char *)lua_tolstring(L, -1, &len);
    for (size_t j = 0; j < len && !found; j++) found = http_control(v[j]);
    lua_pop(L, 1);
  }
  return found;
}

/* `http_field_lines(headers)`: the lines of a reply's `headers` (name to
 * a value or a list of them) as "Name: value\r\n" text, in name order,
 * one for each value of a list, leaving Content-Length out; the
 * Content-Length's value, or false for none; and its name as given, ""
 * for none. Where the headers are any a reply may not send: nil, what is
 * wrong and the name it is wrong of, tried in this order and within each
 * by names in byte order: "unsendable" for a name that is no token or a
 * value holding a control byte, "owned" for a header the server writes
 * itself (Date, Transfer-Encoding, Connection), "twice" for Content-Length
 * under more than one name (all of them, joined by " and "), and "list"
 * for a Content-Length given as a list. Raises for a name that is not a
 * string, and for a token's value that is not a string or a list of
 * strings. */
static int text_http_field_lines (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_settop(L, 1);
  int count = 0;
  lua_pushnil(L);
  while (lua_next(L, 1) != 0) {
    if (lua_type(L, -2) != LUA_TSTRING) luaL_error(L, "a header's name is a string");
    count++;
    lua_pop(L, 1);
  }
  /* Each name and its value stay on the stack, where the names array finds the value. */
  luaL_checkstack(L, 2 * count + 8, "too many headers");
  /* A reply has a handful of names: past that many, a userdata holds them. */
  field_name few[32];
  field_name *names = count <= 32 ? few : lua_newuserdatauv(L, (size_t)count * sizeof *names, 0);
  int n = 0;
  lua_pushnil(L);
  while (n < count && lua_next(L, 1) != 0) {
    field_name *f = &names[n++];
    f->name = lua_tolstring(L, -2, &f->name_len);
    f->index = lua_gettop(L);
    lua_pushvalue(L, -2); /* the key again, for the next lua_next */
  }
  qsort(names, (size_t)n, sizeof *names, field_order);
  for (int i = 0; i < n; i++) {
    const field_name *f = &names[i];
    int t = lua_type(L, f->index);
    if (http_is_token(f->name, f->name_len) && t != LUA_TSTRING && t != LUA_TTABLE)
      luaL_error(L, "header %s: a value is a string or a list of strings", f->name);
    if (!http_is_token(f->name, f->name_len) || http_value_controls(L, f->index, f)) {
      lua_pushnil(L);
      lua_pushliteral(L, "unsendable");
      lua_pushlstring(L, f->name, f->name_len);
      return 3;
    }
  }
  for (int i = 0; i < n; i++) {
    const field_name *f = &names[i];
    if (http_name_is(f->name, f->name_len, "date") ||
        http_name_is(f->name, f->name_len, "transfer-encoding") ||
        http_name_is(f->name, f->name_len, "connection")) {
      lua_pushnil(L);
      lua_pushliteral(L, "owned");
      lua_pushlstring(L, f->name, f->name_len);
      return 3;
    }
  }
  const field_name *length = NULL;
  int lengths = 0;
  size_t total = 0;
  for (int i = 0; i < n; i++) {
    const field_name *f = &names[i];
    if (http_name_is(f->name, f->name_len, "content-length")) {
      if (lengths++ == 0) length = f;
      continue;
    }
    lua_Integer k = lua_type(L, f->index) == LUA_TTABLE ? (lua_Integer)lua_rawlen(L, f->index) : 1;
    for (lua_Integer j = 1; j <= k; j++) {
      size_t len = 0;
      if (lua_type(L, f->index) == LUA_TTABLE) {
        lua_rawgeti(L, f->index, j);
        len = lua_rawlen(L, -1);
        lua_pop(L, 1);
      } else {
        len = lua_rawlen(L, f->index);
      }
      total += f->name_len + 4 + len;
    }
  }
  if (lengths > 1) {
    luaL_Buffer b;
    lua_pushnil(L);
    lua_pushliteral(L, "twice");
    luaL_buffinit(L, &b);
    int said = 0;
    for (int i = 0; i < n; i++) {
      const field_name *f = &names[i];
      if (!http_name_is(f->name, f->name_len, "content-length")) continue;
      if (said++ > 0) luaL_addstring(&b, " and ");
      luaL_addlstring(&b, f->name, f->name_len);
    }
    luaL_pushresult(&b);
    return 3;
  }
  if (length != NULL && lua_type(L, length->index) == LUA_TTABLE) {
    lua_pushnil(L);
    lua_pushliteral(L, "list");
    lua_pushlstring(L, length->name, length->name_len);
    return 3;
  }
  luaL_Buffer b;
  char *out = luaL_buffinitsize(L, &b, total);
  size_t at = 0;
  for (int i = 0; i < n; i++) {
    const field_name *f = &names[i];
    if (f == length) continue;
    int list = lua_type(L, f->index) == LUA_TTABLE;
    lua_Integer k = list ? (lua_Integer)lua_rawlen(L, f->index) : 1;
    for (lua_Integer j = 1; j <= k; j++) {
      size_t len = 0;
      const char *v = NULL;
      if (list) lua_rawgeti(L, f->index, j);
      else lua_pushvalue(L, f->index);
      v = lua_tolstring(L, -1, &len);
      if (v == NULL || f->name_len + 4 + len > total - at)
        return luaL_error(L, "header %s: its values changed while they were written", f->name);
      memcpy(out + at, f->name, f->name_len);
      at += f->name_len;
      out[at++] = ':';
      out[at++] = ' ';
      memcpy(out + at, v, len);
      at += len;
      out[at++] = '\r';
      out[at++] = '\n';
      lua_pop(L, 1);
    }
  }
  luaL_pushresultsize(&b, at);
  if (length == NULL) {
    lua_pushboolean(L, 0);
    lua_pushliteral(L, "");
    return 3;
  }
  lua_pushvalue(L, length->index);
  lua_pushlstring(L, length->name, length->name_len);
  return 3;
}

/* `mask(data, key)`: `data` with each byte XORed with the byte of the
 * four-byte `key` at its place modulo 4, as a WebSocket frame's payload is
 * masked and unmasked (RFC 6455 5.3). A key of any other length raises. */
static int text_mask (lua_State *L) {
  size_t len = 0, key_len = 0;
  const unsigned char *in = (const unsigned char *)luaL_checklstring(L, 1, &len);
  const unsigned char *key = (const unsigned char *)luaL_checklstring(L, 2, &key_len);
  if (key_len != 4) return luaL_error(L, "mask: the key is %I bytes, not 4", (lua_Integer)key_len);
  luaL_Buffer b;
  unsigned char *out = (unsigned char *)luaL_buffinitsize(L, &b, len);
  uint32_t word = 0;
  memcpy(&word, key, 4);
  size_t i = 0;
  for (; i + 4 <= len; i += 4) {
    uint32_t piece = 0;
    memcpy(&piece, in + i, 4);
    piece ^= word;
    memcpy(out + i, &piece, 4);
  }
  for (; i < len; i++) out[i] = in[i] ^ key[i % 4];
  luaL_pushresultsize(&b, len);
  return 1;
}

/* The integer at `i` of the table at `arg`, raising for another value. */
static lua_Integer slice_edge (lua_State *L, int arg, lua_Integer i) {
  int whole = 0;
  lua_rawgeti(L, arg, i);
  lua_Integer edge = lua_tointegerx(L, -1, &whole);
  lua_pop(L, 1);
  if (!whole) luaL_error(L, "slices: no integer at index %I", i);
  return edge;
}

/* Pushes the string at `i` of the table at 1 and returns the slice of it
 * the tables at 2 and 3 name, raising for one outside it. The pointer
 * holds while the string is on the stack. */
static const char *slice_at (lua_State *L, lua_Integer i, size_t *n) {
  lua_Integer first = slice_edge(L, 2, i);
  lua_Integer last = slice_edge(L, 3, i);
  if (lua_rawgeti(L, 1, i) != LUA_TSTRING) luaL_error(L, "slices: no string at index %I", i);
  size_t len = 0;
  const char *text = lua_tolstring(L, -1, &len);
  if (first < 1 || last < 0 || (lua_Unsigned)last > len || first > last + 1) {
    luaL_error(L, "slices: the range at index %I is outside its string", i);
  }
  *n = (size_t)(last - first + 1);
  return text + (first - 1);
}

/* `slices(strings, firsts, lasts, from, to)`: the bytes `firsts[i]` to
 * `lasts[i]` of `strings[i]` for each `i` from `from` to `to`, joined.
 * The tables are read raw. */
static int text_slices (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  luaL_checktype(L, 2, LUA_TTABLE);
  luaL_checktype(L, 3, LUA_TTABLE);
  lua_Integer from = luaL_checkinteger(L, 4);
  lua_Integer to = luaL_checkinteger(L, 5);
  luaL_argcheck(L, to < LUA_MAXINTEGER, 5, "too large");
  size_t total = 0;
  for (lua_Integer i = from; i <= to; i++) {
    size_t n = 0;
    slice_at(L, i, &n);
    lua_pop(L, 1);
    if (n > (size_t)LUA_MAXINTEGER - total) return luaL_error(L, "slices: the result is too long");
    total += n;
  }
  luaL_Buffer b;
  char *out = luaL_buffinitsize(L, &b, total);
  size_t at = 0;
  for (lua_Integer i = from; i <= to; i++) {
    size_t n = 0;
    const char *piece = slice_at(L, i, &n);
    /* The same tables were read above, and no Lua ran since. */
    if (n > total - at) return luaL_error(L, "slices: the pieces changed");
    memcpy(out + at, piece, n);
    lua_pop(L, 1);
    at += n;
  }
  luaL_pushresultsize(&b, at);
  return 1;
}

/* pax_fields(body): the values of the keys of `pax_keys` in the records of
 * a pax header's body, each `LENGTH KEY=VALUE\n` with its own length in
 * decimal, in a table by key: the last record of a key stands. A key that
 * starts with `GNU.sparse.` is "" at that start. A record that says a
 * length it cannot have ends the records, and one with no `=` is passed
 * over. One pass, which makes nothing for a record: a body of a megabyte
 * can hold half a million of them. */
static const char *const pax_keys[] = {"path", "linkpath", "size", "mtime", "uid", "gid"};
#define PAX_KEYS (sizeof pax_keys / sizeof *pax_keys)
static const char pax_sparse[] = "GNU.sparse.";

static int text_pax_fields (lua_State *L) {
  size_t n;
  const char *s = luaL_checklstring(L, 1, &n);
  const char *values[PAX_KEYS] = {NULL};
  size_t lengths[PAX_KEYS] = {0};
  bool sparse = false;
  size_t at = 0;
  while (at < n) {
    size_t left = n - at;
    size_t length = 0;
    size_t space = at;
    for (; space < n && s[space] >= '0' && s[space] <= '9'; space++) {
      /* Past `left` the record is refused, whatever digits follow. */
      if (length <= left) length = length * 10 + (size_t)(s[space] - '0');
    }
    /* A record holds its own digits and the space after them. */
    if (space == n || s[space] != ' ' || length > left || length <= space - at) break;
    const char *key = s + space + 1;
    size_t rest = length - (space - at) - 1;
    const char *equals = rest > 0 ? memchr(key, '=', rest) : NULL;
    at += length;
    if (equals == NULL) continue;
    size_t key_length = (size_t)(equals - key);
    size_t value_length = rest - key_length - 1;
    /* The record's last byte should be a newline, and is no part of the
     * value whatever it is. */
    if (value_length > 0) value_length--;
    if (key_length >= sizeof pax_sparse - 1 &&
        memcmp(key, pax_sparse, sizeof pax_sparse - 1) == 0) {
      sparse = true;
      continue;
    }
    for (size_t i = 0; i < PAX_KEYS; i++) {
      if (strlen(pax_keys[i]) == key_length && memcmp(key, pax_keys[i], key_length) == 0) {
        values[i] = equals + 1;
        lengths[i] = value_length;
        break;
      }
    }
  }
  lua_newtable(L);
  for (size_t i = 0; i < PAX_KEYS; i++) {
    if (values[i] == NULL) continue;
    lua_pushlstring(L, values[i], lengths[i]);
    lua_setfield(L, -2, pax_keys[i]);
  }
  if (sparse) {
    lua_pushliteral(L, "");
    lua_setfield(L, -2, pax_sparse);
  }
  return 1;
}

static const luaL_Reg module[] = {
  {"add_runs", text_add_runs},
  {"base64", text_base64},
  {"hex", text_hex},
  {"http_controls", text_http_controls},
  {"http_field_lines", text_http_field_lines},
  {"http_fields", text_http_fields},
  {"http_token", text_http_token},
  {"lines", text_lines},
  {"mask", text_mask},
  {"newlines", text_newlines},
  {"packed", text_packed},
  {"pax_fields", text_pax_fields},
  {"query_pair", text_query_pair},
  {"runs", text_runs},
  {"runs_end", text_runs_end},
  {"slices", text_slices},
  {"sort", text_sort},
  {"unbase64", text_unbase64},
  {"unhex", text_unhex},
  {"url_escape", text_url_escape},
  {"url_marks", text_url_marks},
  {"url_unescape", text_url_unescape},
  {NULL, NULL},
};

int cosmic_open_text (lua_State *L) {
  base64_tables();
  luaL_newlib(L, module);
  return 1;
}
