#include "json.h"

#include <limits.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bytes.h"
#include "chars.h"
#include "fail.h"
#include "fault.h"
#include "decimal.h"
#include "guard.h"
#include "lauxlib.h"
#include "memory.h"
#include "shortest.h"
#include "simd_text.h"

/* The reader is not watched for the coverage of core/coverage.c, as no
 * library is: a mark for each of its blocks takes up to half as long again
 * over a text. */
#pragma clang attribute push(__attribute__((no_sanitize("coverage"))), apply_to = function)
#include "jsontape_wuffs.h"
#pragma clang attribute pop

/* The metatable that marks a table as a JSON array, so an empty one
 * encodes as `[]` rather than `{}`. Every array decode builds carries
 * it; objects carry none. */
#define ARRAY_TYPE "cosmic.json.array"

/* The mark of an array that may have holes, which encode writes as
 * `null`; it is set only by `with_holes`, never by decode. */
#define HOLES_TYPE "cosmic.json.array_with_holes"

/* The stand-in a caller may ask decode to put where JSON says `null`,
 * and that encodes as `null`: a userdata, so indexing it by mistake
 * raises instead of returning nil. Held in the registry under this
 * name, its metatable under NULL_TYPE. */
#define NULL_KEY "cosmic.json.null.value"
#define NULL_TYPE "cosmic.json.null"

/* The metatable of a number JSON holds past what a Lua number keeps
 * exactly: a userdata whose one user value is the number's text, which
 * encode writes as it is. decode builds one for a big number when
 * asked; `number` builds one from a text. */
#define NUMBER_TYPE "cosmic.json.number"

/* How many arrays and objects may nest when the caller names no limit,
 * and the most any caller may name: what writes a value recurses once
 * per level, on the C stack. */
#define DEFAULT_DEPTH 64
#define MAX_DEPTH 1000

/* The nesting limit at `arg`: DEFAULT_DEPTH when absent, and a raise
 * when outside 1 to MAX_DEPTH. The raise names the option, not the
 * argument: callers pass it in an options table, where a position
 * would point at nothing they wrote. */
static int checked_depth (lua_State *L, int arg) {
  if (lua_isnoneornil(L, arg)) return DEFAULT_DEPTH;
  int exact = 0;
  lua_Integer depth = lua_tointegerx(L, arg, &exact);
  if (!exact || depth < 1 || depth > MAX_DEPTH) {
    luaL_error(L, "json: max_depth must be an integer from 1 to %d", MAX_DEPTH);
  }
  return (int)depth;
}

/* ---- paths ------------------------------------------------------ */

/* Where in a value a failure is, as a JSON Pointer (RFC 6901): `/3/name`,
 * an array's index counted from 0. A walk that fails puts its own
 * segment in front at each level it returns through, so the pointer is
 * whole once the walk is out. `cut` says the outermost segments did not
 * fit. */
struct path {
  char text[200];
  size_t len;
  bool cut;
};

/* Makes room for `n` bytes in front of `p`, and returns where they go;
 * NULL, the path cut, when they do not fit. */
static char *path_room (struct path *p, size_t n) {
  if (p->cut || n >= sizeof p->text - p->len) {
    p->cut = true;
    return NULL;
  }
  memmove(p->text + n, p->text, p->len);
  p->len += n;
  return p->text;
}

/* `/i`: an array's index, counted from 0. */
static void prepend_index (struct path *p, size_t i) {
  char segment[32];
  int n = snprintf(segment, sizeof segment, "/%zu", i);
  char *at = path_room(p, (size_t)n);
  if (at != NULL) memcpy(at, segment, (size_t)n);
}

/* The most bytes of a key a path keeps when the key alone does not fit:
 * its start, then `...`, the path cut. */
#define KEPT_KEY 40

/* `/key`, with `~` written `~0` and `/` written `~1`. A key too long
 * for the path even alone, the innermost, keeps its first KEPT_KEY
 * bytes or fewer, ending on a whole escape and a whole UTF-8 character,
 * and `...`. */
static void prepend_key (struct path *p, const char *s, size_t n) {
  size_t escapes = 0;
  for (size_t i = 0; i < n; i++) escapes += s[i] == '~' || s[i] == '/';
  if (p->len == 0 && !p->cut && 1 + n + escapes >= sizeof p->text) {
    size_t used = 0;
    p->text[used++] = '/';
    for (size_t i = 0; i < n && used < 1 + KEPT_KEY; i++) {
      unsigned char c = (unsigned char)s[i];
      if (c == '~' || c == '/') {
        if (used + 2 > 1 + KEPT_KEY) break;
        p->text[used++] = '~';
        p->text[used++] = c == '~' ? '0' : '1';
      } else if (c >= 0x80 && (c & 0xc0) == 0xc0) {
        /* A lead byte: the character fits whole, or not at all. */
        size_t width = c >= 0xf0 ? 4 : c >= 0xe0 ? 3 : 2;
        if (i + width > n || used + width > 1 + KEPT_KEY) break;
        memcpy(p->text + used, s + i, width);
        used += width;
        i += width - 1;
      } else {
        p->text[used++] = (char)c;
      }
    }
    memcpy(p->text + used, "...", 3);
    p->len = used + 3;
    p->cut = true;
    return;
  }
  char *at = path_room(p, 1 + n + escapes);
  if (at == NULL) return;
  *at++ = '/';
  for (size_t i = 0; i < n; i++) {
    if (s[i] == '~' || s[i] == '/') {
      *at++ = '~';
      *at++ = s[i] == '~' ? '0' : '1';
    } else {
      *at++ = s[i];
    }
  }
}

/* The code point of the character at `s`, `n` bytes from the end of its
 * text, where a terminal would obey it or it turns the direction of the
 * text around it: U+0080 to U+009F, the line separators and the bidi marks,
 * as internal/cosmic/quoted.tl has them. 0 for any other character. */
static unsigned terminal_character (const unsigned char *s, size_t n) {
  if (n >= 2 && s[0] == 0xc2 && s[1] >= 0x80 && s[1] <= 0x9f) return s[1];
  if (n >= 2 && s[0] == 0xd8 && s[1] == 0x9c) return 0x061c;
  if (n < 3 || s[0] != 0xe2 || (s[2] & 0xc0) != 0x80) return 0;
  unsigned low = s[2] & 0x3fu;
  if (s[1] == 0x80 && (low == 0x0e || low == 0x0f || (low >= 0x28 && low <= 0x2e))) return 0x2000 + low;
  if (s[1] == 0x81 && low >= 0x26 && low <= 0x29) return 0x2040 + low;
  return 0;
}

/* Pushes `p` for a message, a JSON string as RFC 6901 writes a pointer
 * in JSON, a control character or a mark that turns text around as its
 * \u escape: `pointer "/users/2/name"`, or `pointer ending "..."` when the
 * outermost segments were cut. */
static void push_path (lua_State *L, const struct path *p) {
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  luaL_addstring(&b, p->cut ? "pointer ending \"" : "pointer \"");
  for (size_t i = 0; i < p->len; i++) {
    unsigned char c = (unsigned char)p->text[i];
    unsigned obeyed = terminal_character((const unsigned char *)p->text + i, p->len - i);
    if (obeyed != 0) {
      char escape[8];
      snprintf(escape, sizeof escape, "\\u%04x", obeyed);
      luaL_addstring(&b, escape);
      i += obeyed < 0x800 ? 1 : 2;
    } else if (c == '"' || c == '\\') {
      luaL_addchar(&b, '\\');
      luaL_addchar(&b, (char)c);
    } else if (c < 0x20 || c == 0x7f) {
      char escape[8];
      snprintf(escape, sizeof escape, "\\u%04x", c);
      luaL_addstring(&b, escape);
    } else {
      luaL_addchar(&b, (char)c);
    }
  }
  luaL_addchar(&b, '"');
  luaL_pushresult(&b);
}

/* ---- reading ----------------------------------------------------- */

/* A text is read by core/jsontape.wuffs, which writes its tokens on a tape of
 * bounded size, as often as the text needs; this file makes Lua values of
 * them as they come. So nothing grows with the text but the values, and the
 * keys of an object that is only checked and has more than SPANS_EACH; and
 * what is refused first in the text is what a refusal names. */

/* How much of a value is made. */
enum keep {
  /* All of it. */
  KEEP_ALL,
  /* In an array or object, what a selection names (Selection in
   * internal/cosmic/json.d.tl). */
  KEEP_CHOSEN,
  /* Nothing: it is only checked. */
  KEEP_NONE,
};

/* The most keys of null members kept on the stack for one object. */
#define NULLS_KEPT 8

/* The most keys of one object of which nothing is made that are told apart
 * by their text rather than in a table, and the most of all open ones. */
#define SPANS_EACH 64
#define SPANS_KEPT 512

/* A key's bytes in the text, which hold no escape. */
struct span {
  size_t at;
  size_t len;
};

/* An array or object that is open. */
struct frame {
  /* The elements or members read. */
  size_t count;
  /* The key read last: its bytes in the text, before any escape is read. */
  size_t key;
  size_t key_len;
  /* A bit for each key read, by key_bit, or every bit once a key held an
   * escape: a key whose bit is not set is new. */
  uint64_t key_bits;
  bool key_escaped;
  /* Whether a key was read and its value was not. */
  bool keyed;
  bool object;
  /* How many keys whose member is null, and so is not in the table, are on
   * the stack above it, for a key read later to be told apart from. */
  unsigned char nulls;
  /* With KEEP_NONE, the first of its keys in the reader's `spans`, which are
   * all its keys, or -1 when they are in a table at `top`. */
  int spans;
  /* Whether a member holds `null_member`, as each null one does past
   * NULLS_KEPT. */
  bool held;
  enum keep keep;
  /* The stack's top while no element is being read. The table being made
   * is there, unless it is KEEP_NONE. */
  int top;
};

/* What a read works in. One is kept in the registry between reads. */
struct reader {
  wuffs_jsontape__reader tokens;
  struct frame frames[MAX_DEPTH];
  /* The keys of the open objects that hold theirs here, innermost last. */
  struct span spans[SPANS_KEPT];
  int spans_used;
};

/* The registry's key for the struct reader that no read uses. */
static const char spare_reader = 0;

/* How a decoded text is laid out in lines, for a failure to say where
 * it is. */
struct layout {
  /* Whether the text is JSON5, which ends a line at U+2028 and U+2029
   * too. */
  bool json5;
  /* 0 when the text is a whole, its own lines counted from 1; else the
   * text is this one line of a larger one, a JSON Lines record, which
   * nothing inside ends. */
  lua_Integer record;
};

/* What a read of a text is told. */
struct reading {
  lua_State *L;
  const char *text;
  size_t len;
  struct layout layout;
  /* The options of core/jsontape.wuffs' `begin`. */
  uint32_t options;
  int max_depth;
  /* Whether an object may hold a key twice, the last member standing. */
  bool duplicate_keys;
  /* Whether a number no Lua number holds exactly as an integer, or at
   * all, decodes as its text rather than the nearest float. */
  bool big_numbers;
  /* The stack slot holding the caller's stand-in for `null`, or 0 when
   * `null` decodes to nil. */
  int null_index;
  /* The stack slot holding the array metatable, which every array the
   * value holds is given. */
  int array_index;
  /* On the stack, or in the registry with nothing to take it out. */
  struct reader *reader;
};

/* What a member read as `null` holds while its object is built, when
 * `null` decodes to nil and keys are checked: a nil would leave the key
 * out, and a key twice after it unseen. */
static const char null_member = 0;

/* Pushes a struct reader for `r`: the spare one, which a read inside this
 * one, by a finalizer, then finds gone, or a new one. A raise leaves it to
 * the collector. */
static void push_reader (struct reading *r) {
  lua_State *L = r->L;
  if (lua_rawgetp(L, LUA_REGISTRYINDEX, &spare_reader) == LUA_TUSERDATA) {
    r->reader = lua_touserdata(L, -1);
    lua_pushnil(L);
    lua_rawsetp(L, LUA_REGISTRYINDEX, &spare_reader);
    return;
  }
  lua_pop(L, 1);
  r->reader = lua_newuserdatauv(L, sizeof *r->reader, 0);
  /* Its tape and stacks are written before they are read. */
  wuffs_base__status status = wuffs_jsontape__reader__initialize(
      &r->reader->tokens, sizeof r->reader->tokens, WUFFS_VERSION,
      WUFFS_INITIALIZE__LEAVE_INTERNAL_BUFFERS_UNINITIALIZED);
  if (!wuffs_base__status__is_ok(&status)) {
    luaL_error(L, "%s", wuffs_base__status__message(&status));
  }
}

/* Keeps the struct reader at `index` for the next read. */
static void keep_reader (lua_State *L, int index) {
  lua_pushvalue(L, index);
  lua_rawsetp(L, LUA_REGISTRYINDEX, &spare_reader);
}

/* The line and column of byte `pos` of `text`, both counted from 1,
 * the column in bytes. A line ends at \n, \r, or \r\n taken as one:
 * the line ends JSON's whitespace holds. In JSON5 it ends at U+2028 or
 * U+2029 (E2 80 A8, E2 80 A9) too, which JSON5 reads as line
 * terminators even raw inside a quoted string, as an editor breaks the
 * line there. In RFC 8259 either can appear only inside a string, where
 * it is a character like any other and adds its three bytes to the
 * column. A record is one line whatever it holds. */
static void position (const char *text, size_t pos,
                      const struct layout *layout, size_t *line,
                      size_t *column) {
  if (layout->record > 0) {
    *line = (size_t)layout->record;
    *column = pos + 1;
    return;
  }
  *line = 1;
  *column = 1;
  bool json5 = layout->json5;
  for (size_t i = 0; i < pos; i++) {
    unsigned char c = (unsigned char)text[i];
    if (c == '\r' && i + 1 < pos && text[i + 1] == '\n') i++;
    if (c == 0xe2 && json5 && i + 2 < pos &&
        (unsigned char)text[i + 1] == 0x80 &&
        ((unsigned char)text[i + 2] == 0xa8 ||
         (unsigned char)text[i + 2] == 0xa9)) {
      i += 2;
      c = '\n';
    }
    if (c == '\n' || c == '\r') {
      (*line)++;
      *column = 1;
    } else {
      (*column)++;
    }
  }
}

/* The `n` bytes from `at` of the text, which the reader named. Its
 * compiler proves what it reads, not that these numbers are in the text. */
static inline const char *bytes_at (const struct reading *r, size_t at, size_t n) {
  if (at > r->len || n > r->len - at) luaL_error(r->L, "json: a token outside the text");
  return r->text + at;
}

/* A call into the reader's C, held out of its caller: what is inlined into
 * a function that coverage watches is watched with it. */
#define READER_CALL static __attribute__((noinline, no_sanitize("coverage")))

/* Reads the text on, until its tape is full, or what is left is read or
 * refused. */
READER_CALL wuffs_base__status read_tape (wuffs_jsontape__reader *tokens, wuffs_base__slice_u8 text) {
  return wuffs_jsontape__reader__read(tokens, text);
}

/* Writes the `n` bytes at `s` to `into`, which has as much room, with their
 * escapes read, and returns how many bytes that makes. */
READER_CALL size_t unescape (wuffs_jsontape__reader *tokens, char *into, const char *s, size_t n) {
  /* Nothing writes through the second: Wuffs has one slice type in C for
   * both. */
  wuffs_jsontape__reader__unescape(tokens, wuffs_base__make_slice_u8((uint8_t *)into, n),
                                   wuffs_base__make_slice_u8((uint8_t *)s, n));
  return (size_t)wuffs_jsontape__reader__unescaped(tokens);
}

/* Pushes the string whose `n` bytes, from `at` in the text, hold an
 * escape. Never inlined: a luaL_Buffer is a kilobyte of stack. */
__attribute__((noinline)) static void push_escaped (const struct reading *r, size_t at, size_t n) {
  luaL_Buffer b;
  const char *s = bytes_at(r, at, n);
  char *into = luaL_buffinitsize(r->L, &b, n);
  size_t used = unescape(&r->reader->tokens, into, s, n);
  luaL_pushresultsize(&b, used <= n ? used : n);
}

static inline void push_text (const struct reading *r, size_t at, size_t n, bool escaped) {
  if (escaped) {
    push_escaped(r, at, n);
  } else {
    lua_pushlstring(r->L, bytes_at(r, at, n), n);
  }
}

/* Pushes a big number whose text is the `n` bytes at `s`. */
static void push_big_number (lua_State *L, const char *s, size_t n) {
  lua_newuserdatauv(L, 0, 1);
  lua_pushlstring(L, s, n);
  lua_setiuservalue(L, -2, 1);
  luaL_setmetatable(L, NUMBER_TYPE);
}

static bool is_json_number (const char *s, size_t n);

/* The most hex digits, after leading zeros, of a JSON5 number past 64
 * bits that are written out as decimal digits, at a cost that grows as
 * their square. A longer one, far past a double's range (256 digits),
 * reads as an infinity, as a double. */
#define HEX_DIGITS_KEPT 1024

/* Adds to `b` the integer that the `n` hex digits at `s` name, in decimal
 * digits, a `-` before it when `negative` and it is not 0; or returns false
 * when they are more than HEX_DIGITS_KEPT. */
static bool add_hex (luaL_Buffer *b, bool negative, const char *s, size_t n) {
  size_t i = 0;
  while (i < n && s[i] == '0') i++;
  if (n - i > HEX_DIGITS_KEPT) return false;
  /* The digits in base 10^9, lowest first: 4 bits a hex digit. */
  uint32_t limbs[HEX_DIGITS_KEPT * 4 / 29 + 2];
  size_t used = 0;
  for (; i < n; i++) {
    unsigned char c = (unsigned char)s[i];
    uint64_t carry = c <= '9' ? (uint64_t)(c - '0') : (uint64_t)((c | 0x20) - 'a' + 10);
    for (size_t k = 0; k < used; k++) {
      uint64_t v = (uint64_t)limbs[k] * 16 + carry;
      limbs[k] = (uint32_t)(v % 1000000000u);
      carry = v / 1000000000u;
    }
    if (carry != 0) limbs[used++] = (uint32_t)carry;
  }
  char part[16];
  if (used == 0) {
    luaL_addchar(b, '0');
    return true;
  }
  if (negative) luaL_addchar(b, '-');
  luaL_addlstring(b, part, (size_t)snprintf(part, sizeof part, "%u", (unsigned)limbs[used - 1]));
  for (size_t k = used - 1; k-- > 0;) {
    luaL_addlstring(b, part, (size_t)snprintf(part, sizeof part, "%09u", (unsigned)limbs[k]));
  }
  return true;
}

/* Pushes a big number that JSON5 read as the `n` bytes at `s`, which
 * may be spelled as RFC 8259 does not: a `+`, a hex `0x`, a point with no
 * digit on one side. The text it holds is the RFC 8259 one, so that
 * encode writes it and tonumber reads it as the same number: hex in
 * decimal digits, `+` dropped, `.5` as `0.5` and `5.` as `5`. */
static void push_raw_number (lua_State *L, const char *s, size_t n) {
  if (is_json_number(s, n)) {
    push_big_number(L, s, n);
    return;
  }
  luaL_checkstack(L, 4, "JSON number");
  size_t i = 0;
  bool negative = false;
  if (i < n && (s[i] == '+' || s[i] == '-')) negative = s[i++] == '-';
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  if (n - i > 2 && s[i] == '0' && (s[i + 1] == 'x' || s[i + 1] == 'X')) {
    if (!add_hex(&b, negative, s + i + 2, n - i - 2)) {
      luaL_pushresult(&b);
      lua_pop(L, 1);
      lua_pushnumber(L, negative ? -HUGE_VAL : HUGE_VAL);
      return;
    }
  } else {
    if (negative) luaL_addchar(&b, '-');
    if (i < n && s[i] == '.') luaL_addchar(&b, '0');
    for (; i < n; i++) {
      if (s[i] == '.' && (i + 1 >= n || s[i + 1] < '0' || s[i + 1] > '9')) continue;
      luaL_addchar(&b, s[i]);
    }
  }
  luaL_pushresult(&b);
  size_t m;
  const char *t = lua_tolstring(L, -1, &m);
  if (is_json_number(t, m)) {
    push_big_number(L, t, m);
  } else {
    lua_pushnumber(L, cosmic_decimal_read(t, m));
  }
  lua_remove(L, -2);
}

/* The double nearest a DECIMAL token's number: its first word, its digits
 * and its text. */
static inline double nearest (uint64_t word, uint64_t digits, const char *text, size_t n) {
  if ((word & WUFFS_JSONTAPE__INEXACT) != 0) return cosmic_decimal_read(text, n);
  int32_t power = (int32_t)(uint32_t)(word >> 32);
  double f;
  if (!cosmic_decimal_exact(digits, power, &f)) f = cosmic_decimal_scaled(digits, power);
  return (word & WUFFS_JSONTAPE__NEGATIVE) != 0 ? -f : f;
}

/* Whether a DECIMAL token's number is one that push_decimal_token pushes,
 * of which nothing is made. */
static bool decimal_fits (const struct reading *r, uint64_t word, uint64_t digits, size_t at, size_t n) {
  if (r->big_numbers || r->layout.json5) return true;
  /* 64 bits of digits times ten to the 288 are in range. */
  if ((word & WUFFS_JSONTAPE__INEXACT) == 0 && (int32_t)(uint32_t)(word >> 32) <= 288) return true;
  return isfinite(nearest(word, digits, bytes_at(r, at, n), n));
}

/* Pushes a DECIMAL token's number, whose text is the `n` bytes at `at`; or
 * pushes nothing and returns false when it is past a double's range, which
 * RFC 8259's reader refuses. */
static bool push_decimal_token (const struct reading *r, uint64_t word, uint64_t digits,
                                size_t at, size_t n) {
  const char *text = bytes_at(r, at, n);
  /* An INTEGER token holds each integer that fits. */
  if (r->big_numbers && (word & WUFFS_JSONTAPE__WHOLE) != 0) {
    push_raw_number(r->L, text, n);
    return true;
  }
  double f = nearest(word, digits, text, n);
  if (isinf(f)) {
    if (r->big_numbers) {
      push_raw_number(r->L, text, n);
      return true;
    }
    if (!r->layout.json5) return false;
  }
  lua_pushnumber(r->L, f);
  return true;
}

/* Pushes the NaN or infinity that JSON5 names in the `n` bytes at `at`. */
static void push_named_number (const struct reading *r, size_t at, size_t n) {
  const char *s = bytes_at(r, at, n);
  bool negative = n > 0 && *s == '-';
  if (n > 0 && (*s == '-' || *s == '+')) s++;
  double f = *s == 'n' || *s == 'N' ? (double)NAN : HUGE_VAL;
  lua_pushnumber(r->L, negative ? -f : f);
}

/* Whether the key on top of the stack is in the table at `table`. */
static bool has_key (lua_State *L, int table) {
  lua_pushvalue(L, -1);
  bool found = lua_rawget(L, table) != LUA_TNIL;
  lua_pop(L, 1);
  return found;
}

/* Takes each member set to `null_member` out of the table on top of the
 * stack. */
static void drop_nulls (lua_State *L) {
  lua_pushnil(L);
  while (lua_next(L, -2) != 0) {
    bool null = lua_touserdata(L, -1) == (const void *)&null_member;
    lua_pop(L, 1);
    if (null) {
      lua_pushvalue(L, -1);
      lua_pushnil(L);
      lua_rawset(L, -4);
    }
  }
}

/* Where the slots of a KEEP_CHOSEN frame are, below its top: the keys it
 * read, or nil where they are not checked, and the steps of its
 * selection. */
#define KEYS_BELOW 2
#define STEPS_BELOW 1

/* Pushes what an array or object that opens in `r` needs, `depth` others
 * open around it, and fills its frame. `size` is about how much it holds,
 * or 0. With KEEP_CHOSEN, its selection is on top of the stack. */
static void open_frame (const struct reading *r, struct frame *f, bool object, enum keep keep,
                        uint64_t size) {
  lua_State *L = r->L;
  luaL_checkstack(L, 10 + NULLS_KEPT, "JSON nests too deeply");
  bool check = object && !r->duplicate_keys;
  if (keep == KEEP_ALL) {
    int room = size > INT32_MAX ? INT32_MAX : (int)size;
    lua_createtable(L, object ? 0 : room, object ? room : 0);
    if (!object) {
      lua_pushvalue(L, r->array_index);
      lua_setmetatable(L, -2);
    }
  } else if (keep == KEEP_CHOSEN) {
    int chosen = lua_gettop(L);
    if (check) {
      lua_newtable(L);
    } else {
      lua_pushnil(L);
    }
    lua_getfield(L, chosen, object ? "names" : "positions");
    if (!lua_istable(L, -1)) luaL_error(L, "json: a selection without its steps");
    lua_newtable(L);
    /* An array keeps each element at its position. */
    if (!object) luaL_setmetatable(L, HOLES_TYPE);
  } else if (check) {
    /* Room for the table of its keys. */
    lua_pushnil(L);
  }
  f->count = 0;
  f->key_bits = 0;
  f->keyed = false;
  f->object = object;
  f->held = false;
  f->nulls = 0;
  f->spans = r->reader->spans_used;
  f->keep = keep;
  f->top = lua_gettop(L);
}

/* One bit of 64, the same for the same `n` bytes at `s`, whose first and
 * last eight tell most keys of one object apart. */
static uint64_t key_bit (const char *s, size_t n) {
  uint64_t head = 0;
  uint64_t tail = 0;
  if (n >= 8) {
    memcpy(&head, s, 8);
    memcpy(&tail, s + n - 8, 8);
  } else if (n >= 4) {
    uint32_t four;
    memcpy(&four, s, 4);
    head = four;
    memcpy(&four, s + n - 4, 4);
    tail = four;
  } else if (n > 0) {
    head = (unsigned char)s[0];
    tail = (uint64_t)(unsigned char)s[n / 2] << 8 | (unsigned char)s[n - 1];
  }
  uint64_t mix = (head ^ (tail << 23 | tail >> 41) ^ n) * UINT64_C(0x9E3779B97F4A7C15);
  mix = (mix ^ mix >> 32) * UINT64_C(0x9E3779B97F4A7C15);
  return (uint64_t)1 << (mix >> 58);
}

/* Takes the key the reader read into `f`, whose text is the `n` bytes at
 * `at`, and pushes it where the frame needs it; or returns false when an
 * earlier member of the object has it. */
static bool take_key (const struct reading *r, struct frame *f, size_t at, size_t n, bool escaped) {
  lua_State *L = r->L;
  f->key = at;
  f->key_len = n;
  f->key_escaped = escaped;
  f->keyed = true;
  if (r->duplicate_keys) {
    if (f->keep != KEEP_NONE) push_text(r, at, n, escaped);
    return true;
  }
  uint64_t bit = escaped ? ~(uint64_t)0 : key_bit(bytes_at(r, at, n), n);
  bool new = (f->key_bits & bit) == 0;
  f->key_bits |= bit;
  if (f->keep == KEEP_NONE && f->spans >= 0) {
    struct span *spans = r->reader->spans;
    int used = r->reader->spans_used;
    if (!escaped && used < SPANS_KEPT && used - f->spans < SPANS_EACH) {
      if (!new) {
        for (int i = f->spans; i < used; i++) {
          if (spans[i].len == n && memcmp(r->text + spans[i].at, r->text + at, n) == 0) return false;
        }
      }
      spans[used] = (struct span){at, n};
      r->reader->spans_used = used + 1;
      return true;
    }
    lua_newtable(L);
    for (int i = f->spans; i < used; i++) {
      push_text(r, spans[i].at, spans[i].len, false);
      lua_pushboolean(L, 1);
      lua_rawset(L, -3);
    }
    lua_replace(L, f->top);
    r->reader->spans_used = f->spans;
    f->spans = -1;
  }
  push_text(r, at, n, escaped);
  int keys = f->keep == KEEP_CHOSEN ? f->top - KEYS_BELOW : f->top;
  if (!new) {
    if (has_key(L, keys)) return false;
    for (int i = 1; i <= f->nulls; i++) {
      if (lua_rawequal(L, -1, f->top + i)) return false;
    }
  }
  if (f->keep == KEEP_ALL) return true;
  lua_pushvalue(L, -1);
  lua_pushboolean(L, 1);
  lua_rawset(L, keys);
  return true;
}

/* How much is made of the next element or member of `f`, a KEEP_CHOSEN
 * frame: KEEP_CHOSEN too where its selection, which this pushes, does not
 * take it whole. */
static enum keep keep_next (lua_State *L, const struct frame *f) {
  if (f->object) {
    lua_pushvalue(L, f->top + 1);
  } else {
    lua_pushinteger(L, (lua_Integer)f->count + 1);
  }
  if (lua_rawget(L, f->top - STEPS_BELOW) != LUA_TTABLE) return KEEP_NONE;
  lua_getfield(L, -1, "whole");
  bool whole = lua_toboolean(L, -1);
  lua_pop(L, 1);
  return whole ? KEEP_ALL : KEEP_CHOSEN;
}

/* What a read refuses. */
struct refusal {
  /* What is wrong, in a string that is never freed. */
  const char *why;
  /* Where, in the text. */
  size_t at;
  /* How many containers are open around it. */
  int depth;
};

/* The words of the refusals this file words itself. */
static const char repeated_key[] = "duplicate key";
static const char too_deep[] = "too deep";
static const char no_value[] = "no value";
static const char past_range[] = "number is infinity when parsed as double";
static const char not_utf8[] = "invalid UTF-8 encoding";

/* What the reader refused, of `r`'s text. */
static struct refusal reader_refusal (const struct reading *r, wuffs_base__status status, int depth) {
  size_t at = (size_t)wuffs_jsontape__reader__at(&r->reader->tokens);
  if (at > r->len) at = r->len;
  const char *why = wuffs_base__status__message(&status);
  if (status.repr == wuffs_jsontape__error__too_deep) {
    why = too_deep;
  } else if (status.repr == wuffs_jsontape__error__the_text_holds_no_value) {
    why = no_value;
  } else if (status.repr == wuffs_jsontape__error__trailing_comma_is_not_allowed) {
    /* The reader is at the bracket after it. */
    while (at > 0 && r->text[at] != ',') at--;
  }
  static const char prefix[] = "jsontape: ";
  if (strncmp(why, prefix, sizeof prefix - 1) == 0) why += sizeof prefix - 1;
  return (struct refusal){why, at, depth};
}

/* Reads `r`'s text and pushes what `keep` says is made of the value it
 * holds: one value, or with KEEP_NONE none. With KEEP_CHOSEN, the selection
 * is on top of the stack, and is left below the value; a text that holds no
 * array or object is its value whole. Returns true; or false, `*refused`
 * filled and anything on the stack above where it was. */
static bool read_value (const struct reading *r, enum keep keep, struct refusal *refused) {
  lua_State *L = r->L;
  struct reader *reader = r->reader;
  const bool check = !r->duplicate_keys;
  const int bottom = lua_gettop(L);
  int depth = 0;
  /* The innermost open container, or NULL. */
  struct frame *f = NULL;
  reader->spans_used = 0;
  wuffs_jsontape__reader__begin(&reader->tokens, (uint32_t)r->max_depth, r->options);
  /* Nothing writes through this: Wuffs has one slice type in C for both. */
  wuffs_base__slice_u8 text = wuffs_base__make_slice_u8((uint8_t *)r->text, r->len);
  for (;;) {
    wuffs_base__status status = read_tape(&reader->tokens, text);
    const uint64_t *word = reader->tokens.private_impl.f_f_tape;
    const uint64_t *end = word + wuffs_jsontape__reader__wrote(&reader->tokens);
    while (word < end) {
      const uint64_t first = *word;
      const unsigned kind = first & 15;
      if (kind == WUFFS_JSONTAPE__STRING && f != NULL && f->object && !f->keyed) {
        size_t at = (size_t)word[1];
        if (!take_key(r, f, at, (size_t)(first >> 8), (first & WUFFS_JSONTAPE__ESCAPED) != 0)) {
          /* An unquoted key begins where its text does. */
          if (at > 0 && (r->text[at - 1] == '"' || r->text[at - 1] == '\'')) at--;
          *refused = (struct refusal){repeated_key, at, depth};
          return false;
        }
        word += 2;
        continue;
      }
      /* How much is made of the value this token is, or begins. */
      enum keep now = f == NULL ? keep : f->keep;
      if (kind == WUFFS_JSONTAPE__CLOSE) {
        if (f == NULL) luaL_error(L, "json: a close with nothing open");
        if (f->spans >= 0) reader->spans_used = f->spans;
        if (f->nulls > 0) lua_settop(L, f->top);
        if (f->held) drop_nulls(L);
        depth--;
        f = depth > 0 ? &reader->frames[depth - 1] : NULL;
        word++;
      } else {
        if (now == KEEP_CHOSEN && f != NULL) now = keep_next(L, f);
        switch (kind) {
          case WUFFS_JSONTAPE__NULL:
          if (now == KEEP_NONE) {
          } else if (r->null_index != 0) {
            lua_pushvalue(L, r->null_index);
          } else if (check && f != NULL && f->object && f->keep == KEEP_ALL) {
            if (f->nulls < NULLS_KEPT) {
              /* Its key stays where it is. */
              f->nulls++;
              f->count++;
              f->keyed = false;
              word++;
              continue;
            }
            lua_pushlightuserdata(L, (void *)&null_member);
            f->held = true;
          } else {
            lua_pushnil(L);
          }
          word++;
          break;
          case WUFFS_JSONTAPE__FALSE:
          case WUFFS_JSONTAPE__TRUE:
          if (now != KEEP_NONE) lua_pushboolean(L, kind == WUFFS_JSONTAPE__TRUE);
          word++;
          break;
          case WUFFS_JSONTAPE__ARRAY:
          case WUFFS_JSONTAPE__OBJECT:
          if (depth >= MAX_DEPTH) luaL_error(L, "json: more open than may be");
          f = &reader->frames[depth++];
          open_frame(r, f, kind == WUFFS_JSONTAPE__OBJECT, now, first >> 8);
          word++;
          continue;
          case WUFFS_JSONTAPE__STRING:
          if (now != KEEP_NONE) {
            push_text(r, (size_t)word[1], (size_t)(first >> 8), (first & WUFFS_JSONTAPE__ESCAPED) != 0);
          }
          word += 2;
          break;
          case WUFFS_JSONTAPE__INTEGER:
          if (now != KEEP_NONE) lua_pushinteger(L, (lua_Integer)word[1]);
          word += 2;
          break;
          case WUFFS_JSONTAPE__DECIMAL:
          if (now == KEEP_NONE ? !decimal_fits(r, first, word[1], (size_t)word[2], (size_t)word[3])
                               : !push_decimal_token(r, first, word[1], (size_t)word[2], (size_t)word[3])) {
            *refused = (struct refusal){past_range, (size_t)word[2], depth};
            return false;
          }
          word += 4;
          break;
          case WUFFS_JSONTAPE__TEXT:
          if (now != KEEP_NONE) push_named_number(r, (size_t)word[1], (size_t)word[2]);
          word += 3;
          break;
          default:
          luaL_error(L, "json: no such token");
        }
        /* A step into a value that is no array or object reaches
         * nothing. */
        if (now == KEEP_CHOSEN && f != NULL) lua_pushnil(L);
      }
      /* The value is whole, and on top of the stack unless nothing is made
       * of it. */
      if (f == NULL) continue;
      f->count++;
      f->keyed = false;
      if (f->keep == KEEP_ALL) {
        if (f->object) {
          lua_rawset(L, f->top);
        } else {
          lua_rawseti(L, f->top, (lua_Integer)f->count);
        }
        continue;
      }
      if (f->keep == KEEP_CHOSEN && now != KEEP_NONE) {
        if (f->object) {
          lua_pushvalue(L, f->top + 1);
          lua_insert(L, -2);
          lua_rawset(L, f->top);
        } else {
          lua_rawseti(L, f->top, (lua_Integer)f->count);
        }
      }
      lua_settop(L, f->top);
    }
    if (!wuffs_base__status__is_ok(&status)) {
      *refused = reader_refusal(r, status, depth);
      return false;
    }
    if (wuffs_jsontape__reader__done(&reader->tokens) != 0) break;
  }
  if (keep == KEEP_NONE) {
    lua_settop(L, bottom);
  } else {
    lua_copy(L, -1, bottom + 1);
    lua_settop(L, bottom + 1);
  }
  return true;
}

/* How many of the `len` bytes at `text`, which are not well-formed UTF-8,
 * come before the first that is not. */
static size_t well_formed (const char *text, size_t len) {
  const unsigned char *s = (const unsigned char *)text;
  size_t low = 0;
  while (low < len) {
    uint32_t code;
    size_t n = cosmic_utf8_decode(s + low, len - low, &code);
    if (n == 0) break;
    low += n;
  }
  return low;
}

/* The pointer to where `refused` is. */
static void refusal_path (const struct reading *r, const struct refusal *refused, struct path *path) {
  memset(path, 0, sizeof *path);
  for (int i = refused->depth; i-- > 0;) {
    const struct frame *f = &r->reader->frames[i];
    if (f->object) {
      size_t n;
      push_text(r, f->key, f->key_len, f->key_escaped);
      const char *s = lua_tolstring(r->L, -1, &n);
      prepend_key(path, s, n);
      lua_pop(r->L, 1);
    } else {
      prepend_index(path, f->count);
    }
  }
}

/* Pushes why `r`'s text is refused, with the line and column of bytes, both
 * counted from 1. A record that holds no value (where comments are read,
 * only a comment) names its line alone. */
static void push_refusal (const struct reading *r, struct refusal refused) {
  lua_State *L = r->L;
  if (refused.why == no_value) {
    if (r->layout.record > 0) {
      lua_pushfstring(L, "invalid JSON at line %I: the line holds no value", r->layout.record);
    } else {
      lua_pushliteral(L, "invalid JSON: the text is empty");
    }
    return;
  }
  size_t line, column;
  position(r->text, refused.at, &r->layout, &line, &column);
  if (refused.why == repeated_key) {
    lua_pushfstring(L, "duplicate key at line %I, column %I (", (lua_Integer)line, (lua_Integer)column);
  } else if (refused.why == too_deep) {
    lua_pushfstring(L, "JSON nests deeper than %d level%s at line %I, column %I (", r->max_depth,
                    r->max_depth == 1 ? "" : "s", (lua_Integer)line, (lua_Integer)column);
  } else {
    const char *why = refused.why;
    if (refused.at == 0) {
      /* RFC 8259: JSON text MUST be encoded using UTF-8. */
      if (r->len >= 3 && memcmp(r->text, "\xef\xbb\xbf", 3) == 0) {
        why = "UTF-8 byte order mark (BOM) is not supported";
      } else if (r->len >= 4 && (memcmp(r->text, "\0\0\xfe\xff", 4) == 0 || memcmp(r->text, "\xff\xfe\0\0", 4) == 0)) {
        why = "UTF-32 encoding is not supported";
      } else if (r->len >= 2 && (memcmp(r->text, "\xfe\xff", 2) == 0 || memcmp(r->text, "\xff\xfe", 2) == 0)) {
        why = "UTF-16 encoding is not supported";
      }
    }
    lua_pushfstring(L, "invalid JSON at line %I, column %I: %s", (lua_Integer)line, (lua_Integer)column, why);
    return;
  }
  struct path path;
  refusal_path(r, &refused, &path);
  push_path(L, &path);
  lua_pushliteral(L, ")");
  lua_concat(L, 3);
}

/* As [`read_value`], or pushes why the text is refused and returns false. */
static bool read_text (struct reading *r, enum keep keep) {
  struct refusal refused = {NULL, 0, 0};
  if (cosmic_utf8_valid((const unsigned char *)r->text, r->len)) {
    if (read_value(r, keep, &refused)) return true;
  } else {
    /* What is refused before the first byte that is not UTF-8 comes first. */
    struct reading before = *r;
    before.len = well_formed(r->text, r->len);
    if (read_value(&before, KEEP_NONE, &refused) || refused.at >= before.len || refused.why == no_value) {
      refused = (struct refusal){not_utf8, before.len, 0};
    }
  }
  push_refusal(r, refused);
  return false;
}

/* Reads the options every read takes from the arguments at `at`:
 * `max_depth`, `json5`, `lone_surrogates`, `hash_comments` and
 * `duplicate_keys`, in that order. */
static struct reading reading_of (lua_State *L, int at) {
  struct reading r;
  memset(&r, 0, sizeof r);
  r.L = L;
  r.max_depth = checked_depth(L, at);
  r.layout.json5 = lua_toboolean(L, at + 1);
  if (r.layout.json5) r.options |= WUFFS_JSONTAPE__JSON5;
  if (lua_toboolean(L, at + 2)) r.options |= WUFFS_JSONTAPE__LONE;
  if (lua_toboolean(L, at + 3)) r.options |= WUFFS_JSONTAPE__HASH;
  r.duplicate_keys = lua_toboolean(L, at + 4);
  return r;
}

/* decode(text, null?, max_depth?, json5?, big_numbers?,
 * lone_surrogates?, record?, hash_comments?, duplicate_keys?, only?):
 * the value `text` holds, and "". nil and a message when it is not one JSON
 * value -- RFC 8259, or JSON5 when `json5` is true, either with `#`
 * line comments when `hash_comments` is -- holds an object with a key
 * twice unless `duplicate_keys`, or nests past
 * `max_depth` (64 by default). JSON `null` is `null` when given, and
 * nil when not. With `big_numbers`, an integer past 64 bits, or a
 * number past a double's range, is a big number holding its text. With `record`, the
 * text is that line of a JSON Lines text, and a failure names it. With
 * `only`, a selection (Selection in internal/cosmic/json.d.tl), the text is checked whole, and only
 * what it selects is built. */
static int json_decode (lua_State *L) {
  struct reading r;
  memset(&r, 0, sizeof r);
  r.L = L;
  r.text = luaL_checklstring(L, 1, &r.len);
  r.null_index = lua_isnoneornil(L, 2) ? 0 : 2;
  r.max_depth = checked_depth(L, 3);
  r.layout.json5 = lua_toboolean(L, 4);
  r.big_numbers = lua_toboolean(L, 5);
  r.layout.record = luaL_optinteger(L, 7, 0);
  luaL_argcheck(L, r.layout.record >= 0, 7, "a record's line is not negative");
  if (r.layout.json5) r.options |= WUFFS_JSONTAPE__JSON5;
  if (lua_toboolean(L, 6)) r.options |= WUFFS_JSONTAPE__LONE;
  if (lua_toboolean(L, 8)) r.options |= WUFFS_JSONTAPE__HASH;
  r.duplicate_keys = lua_toboolean(L, 9);
  bool only = !lua_isnoneornil(L, 10);
  if (only) luaL_checktype(L, 10, LUA_TTABLE);
  lua_settop(L, 10);
  luaL_getmetatable(L, ARRAY_TYPE);
  r.array_index = lua_gettop(L);
  push_reader(&r);
  int reader = lua_gettop(L);
  if (only) lua_pushvalue(L, 10);
  bool read = read_text(&r, only ? KEEP_CHOSEN : KEEP_ALL);
  keep_reader(L, reader);
  return read ? cosmic_succeeded(L) : cosmic_refused_from_top(L);
}

/* Whether s[0..n) is blank as a JSON Lines reader skips a line: only
 * the bytes Lua's `%s` matches (space, \t, \n, \v, \f, \r). */
static bool blank (const char *s, size_t n) {
  for (size_t i = 0; i < n; i++) {
    switch (s[i]) {
      case ' ': case '\t': case '\n': case '\v': case '\f': case '\r':
      continue;
      default:
      return false;
    }
  }
  return true;
}

/* decode_lines(text, null?, max_depth?, json5?, big_numbers?,
 * lone_surrogates?, hash_comments?, duplicate_keys?, only?, at?, line?,
 * most?): the values of the JSON Lines text `text`, from byte `at` (1
 * when absent), which begins line `line` (1 when absent): one to each
 * line that is not blank, `most` of them at most (all when absent), in
 * an array, then "", then the byte and the line the next value is read
 * from, or nil and nil where the text is done. Each line is decoded as
 * `decode` decodes a record, its number the line's: a `null` line
 * without `null` leaves a hole. nil and the first line's message when
 * one does not decode. */
static int json_decode_lines (lua_State *L) {
  size_t len = 0;
  const char *text = luaL_checklstring(L, 1, &len);
  struct reading r;
  memset(&r, 0, sizeof r);
  r.L = L;
  r.null_index = lua_isnoneornil(L, 2) ? 0 : 2;
  r.max_depth = checked_depth(L, 3);
  r.layout.json5 = lua_toboolean(L, 4);
  r.big_numbers = lua_toboolean(L, 5);
  if (r.layout.json5) r.options |= WUFFS_JSONTAPE__JSON5;
  if (lua_toboolean(L, 6)) r.options |= WUFFS_JSONTAPE__LONE;
  if (lua_toboolean(L, 7)) r.options |= WUFFS_JSONTAPE__HASH;
  r.duplicate_keys = lua_toboolean(L, 8);
  bool only = !lua_isnoneornil(L, 9);
  if (only) luaL_checktype(L, 9, LUA_TTABLE);
  lua_Integer from = luaL_optinteger(L, 10, 1);
  luaL_argcheck(L, from >= 1 && from <= (lua_Integer)len + 1, 10,
                "a byte of the text, or the one past its end");
  lua_Integer number = luaL_optinteger(L, 11, 1) - 1;
  luaL_argcheck(L, number >= 0, 11, "a line is counted from 1");
  lua_Integer most = luaL_optinteger(L, 12, LUA_MAXINTEGER);
  luaL_argcheck(L, most >= 1, 12, "at least one value");
  lua_settop(L, 12);
  luaL_getmetatable(L, ARRAY_TYPE);
  r.array_index = lua_gettop(L);
  push_reader(&r);
  int reader = lua_gettop(L);
  lua_newtable(L);
  lua_pushvalue(L, r.array_index);
  lua_setmetatable(L, -2);
  int values = lua_gettop(L);
  lua_Integer count = 0;
  const char *at = text + from - 1, *end = text + len;
  bool done = false;
  while (count < most) {
    const char *nl = cosmic_find_byte(at, '\n', (size_t)(end - at));
    const char *stop = nl != NULL ? nl : end;
    number++;
    if (!blank(at, (size_t)(stop - at))) {
      count++;
      r.text = at;
      r.len = (size_t)(stop - at);
      r.layout.record = number;
      if (only) lua_pushvalue(L, 9);
      if (!read_text(&r, only ? KEEP_CHOSEN : KEEP_ALL)) {
        keep_reader(L, reader);
        return cosmic_refused_from_top(L);
      }
      /* A `null` line without `null` is a hole: nil is not stored. */
      lua_rawseti(L, values, count);
      lua_settop(L, values);
    }
    if (nl == NULL) {
      done = true;
      break;
    }
    at = nl + 1;
  }
  keep_reader(L, reader);
  lua_pushvalue(L, values);
  lua_pushliteral(L, "");
  if (done) {
    lua_pushnil(L);
    lua_pushnil(L);
  } else {
    lua_pushinteger(L, (lua_Integer)(at - text) + 1);
    lua_pushinteger(L, number + 1);
  }
  return 4;
}

/* check(text, max_depth?, json5?, lone_surrogates?, hash_comments?,
 * duplicate_keys?, big_numbers?): true and "" when `decode` would read
 * `text` under the same options; else false and the message it would
 * fail with. It builds no value. */
static int json_check (lua_State *L) {
  struct reading r = reading_of(L, 2);
  r.text = luaL_checklstring(L, 1, &r.len);
  r.big_numbers = lua_toboolean(L, 7);
  lua_settop(L, 7);
  push_reader(&r);
  bool read = read_text(&r, KEEP_NONE);
  keep_reader(L, 8);
  if (!read) {
    lua_pushboolean(L, 0);
    lua_insert(L, -2);
    return 2;
  }
  return cosmic_done(L);
}

/* ---- encoding ---------------------------------------------------- */

struct encoding {
  lua_State *L;
  /* Holds `p`, so a raise anywhere in the walk frees it. */
  struct cosmic_guard *guard;
  char *p;
  size_t len;
  size_t cap;
  /* The stack slot holding the `null` stand-in. */
  int null_index;
  /* Whether to lay the text out over lines, two spaces a level. */
  int pretty;
  int max_depth;
  /* Whether to write every non-ASCII character as \uXXXX escapes, a
   * surrogate pair above U+FFFF, so the text is ASCII throughout. */
  int ascii;
  /* Why the value cannot be encoded, once it cannot. */
  char failure[160];
  /* Where. `out_of_memory` says the failure was not the value's, so no
   * path is told. */
  struct path path;
  int out_of_memory;
  /* Whether to write RFC 8785's form: keys in the order of their UTF-16
   * code units, and each number as ECMAScript writes the double nearest. */
  bool canonical;
  /* The length of compact text past which it writes no other value; 0 for
   * no limit. */
  size_t max_len;
  /* The two array marks, which the registry holds alive. */
  const void *array_mark;
  const void *holes_mark;
};

/* Records why the value cannot be encoded, and returns -1 for the
 * caller to pass up. */
static int refuse (struct encoding *e, const char *why) {
  snprintf(e->failure, sizeof e->failure, "%s", why);
  return -1;
}

static int refuse_memory (struct encoding *e) {
  e->out_of_memory = 1;
  return refuse(e, "out of memory");
}

/* The text's room made larger, for `n` bytes more. */
static __attribute__((noinline)) int grow (struct encoding *e, size_t n) {
  size_t room = e->cap == 0 ? 256 : e->cap;
  while (room - e->len < n) {
    if (room > SIZE_MAX / 2) return refuse_memory(e);
    room *= 2;
  }
  char *grown = cosmic_realloc(e->p, room);
  if (grown == NULL) return refuse_memory(e);
  e->p = grown;
  e->guard->resource = grown;
  e->cap = room;
  return 0;
}

/* Sees to it that `n` bytes, 1 or more, may be written at `e->p + e->len`. */
static inline int make_room (struct encoding *e, size_t n) {
  return n <= e->cap - e->len ? 0 : grow(e, n);
}

static inline int put_byte (struct encoding *e, char c) {
  if (make_room(e, 1) < 0) return -1;
  e->p[e->len++] = c;
  return 0;
}

static inline int put (struct encoding *e, const char *s, size_t n) {
  /* Nothing to copy, and `e->p` is still NULL before the first byte:
   * memcpy takes no null pointer, even for no bytes. */
  if (n == 0) return 0;
  if (make_room(e, n) < 0) return -1;
  memcpy(e->p + e->len, s, n);
  e->len += n;
  return 0;
}

#define PUT_LITERAL(e, s) put((e), (s), sizeof(s) - 1)

/* A newline and `depth` levels of indentation, when laying out. */
static int put_break (struct encoding *e, int depth) {
  if (!e->pretty) return 0;
  if (PUT_LITERAL(e, "\n") < 0) return -1;
  for (int i = 0; i < depth; i++) {
    if (PUT_LITERAL(e, "  ") < 0) return -1;
  }
  return 0;
}

/* Sixteen bytes, as the compiler's vector extension holds them: one
 * SSE2 or NEON register, which every target cosmic ships has, so the
 * scan below takes sixteen bytes a step with no runtime dispatch. */
typedef unsigned char bytes16 __attribute__((vector_size(16)));

/* Whether any of the sixteen bytes of `v` must be escaped in a JSON
 * string: a control byte, `"` or `\`, or, when `ascii`, one 0x80 or
 * above. */
static inline bool any_special (bytes16 v, bool ascii) {
  bytes16 hit = (bytes16)((v < 0x20) | (v == '"') | (v == '\\'));
  if (ascii) hit |= (bytes16)(v >= 0x80);
  return __builtin_reduce_or(hit) != 0;
}

/* The words below hold a string's first byte in their lowest. */
_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "every target is little-endian");

#define EACH_BYTE(b) (UINT64_C(0x0101010101010101) * (b))

/* The first eight bytes of the `n` at `u`, with 0 past their end. */
static inline uint64_t word_at (const unsigned char *u, size_t n) {
  if (n >= 8) {
    uint64_t word;
    memcpy(&word, u, 8);
    return word;
  }
  if (n >= 4) {
    uint32_t low, high;
    memcpy(&low, u, 4);
    memcpy(&high, u + n - 4, 4);
    return low | (uint64_t)high << 8 * (n - 4);
  }
  if (n == 0) return 0;
  return u[0] | (uint64_t)u[n / 2] << 8 * (n / 2) | (uint64_t)u[n - 1] << 8 * (n - 1);
}

/* How many of `word`'s bytes stand before the first that any_special
 * tells of, 8 for all. A subtraction borrows only from a byte past one it
 * marks, so the lowest mark is right. */
static inline size_t plain_bytes (uint64_t word, bool ascii) {
  uint64_t hit = (word - EACH_BYTE(0x20)) | ((word ^ EACH_BYTE('"')) - EACH_BYTE(1)) |
                 ((word ^ EACH_BYTE('\\')) - EACH_BYTE(1));
  hit &= ~word;
  if (ascii) hit |= word;
  hit &= EACH_BYTE(0x80);
  return hit == 0 ? 8 : (size_t)__builtin_ctzll(hit) / 8;
}

static const char hex[] = "0123456789abcdef";

/* Writes `unit` as \uXXXX, six bytes, at `out`. */
static void write_unit (char *out, uint32_t unit) {
  out[0] = '\\';
  out[1] = 'u';
  out[2] = hex[unit >> 12];
  out[3] = hex[unit >> 8 & 0xf];
  out[4] = hex[unit >> 4 & 0xf];
  out[5] = hex[unit & 0xf];
}

/* The code point of the UTF-8 sequence at `s`, which is well formed. */
static uint32_t code_point (const unsigned char *s) {
  if (s[0] < 0x80) return s[0];
  if (s[0] < 0xe0) return (uint32_t)(s[0] & 0x1f) << 6 | (s[1] & 0x3f);
  if (s[0] < 0xf0) {
    return (uint32_t)(s[0] & 0x0f) << 12 | (uint32_t)(s[1] & 0x3f) << 6 |
           (s[2] & 0x3f);
  }
  return (uint32_t)(s[0] & 0x07) << 18 | (uint32_t)(s[1] & 0x3f) << 12 |
         (uint32_t)(s[2] & 0x3f) << 6 | (s[3] & 0x3f);
}

/* The most bytes one step of put_utf8_string writes past what it has read:
 * a surrogate pair's two escapes, the closing quote, and the rest of the
 * eight bytes it copies at once. */
#define STRING_SLACK 24

/* The room put_float asks for: more than a number is long, and than the
 * slack of a string. */
#define SCALAR_ROOM 64
_Static_assert(STRING_SLACK <= SCALAR_ROOM, "a text's last string fits in json_format's first room");

/* s[0..n), which is UTF-8, as a JSON string: quoted, with what JSON must
 * escape escaped, and every byte from 0x80 up too when `e->ascii`. */
static int put_utf8_string (struct encoding *e, const char *s, size_t n) {
  const unsigned char *u = (const unsigned char *)s;
  const bool ascii = e->ascii;
  if (n > SIZE_MAX / 2) return refuse_memory(e);
  if (make_room(e, n + STRING_SLACK) < 0) return -1;
  char *out = e->p + e->len;
  *out++ = '"';
  size_t i = 0;
  for (;;) {
    /* Here `n - i` bytes and the slack, less the opening quote, fit at
     * `out`. */
    while (n - i >= 16) {
      bytes16 v;
      memcpy(&v, u + i, 16);
      memcpy(out, &v, 16);
      if (any_special(v, ascii)) break;
      out += 16;
      i += 16;
    }
    const uint64_t word = word_at(u + i, n - i);
    memcpy(out, &word, 8);
    const size_t plain = plain_bytes(word, ascii);
    if (plain >= n - i) {
      out += n - i;
      break;
    }
    out += plain;
    i += plain;
    if (plain == 8) continue;
    const unsigned char c = u[i];
    if (c >= 0x80) {
      uint32_t code = code_point(u + i);
      i += c >= 0xf0 ? 4 : c >= 0xe0 ? 3 : 2;
      if (code >= 0x10000) {
        write_unit(out, 0xd800 + ((code - 0x10000) >> 10));
        out += 6;
        code = 0xdc00 + ((code - 0x10000) & 0x3ff);
      }
      write_unit(out, code);
      out += 6;
    } else {
      i++;
      char name;
      switch (c) {
        case '"': name = '"'; break;
        case '\\': name = '\\'; break;
        case '\b': name = 'b'; break;
        case '\f': name = 'f'; break;
        case '\n': name = 'n'; break;
        case '\r': name = 'r'; break;
        case '\t': name = 't'; break;
        default: name = 'u'; break;
      }
      if (name == 'u') {
        write_unit(out, c);
        out += 6;
      } else {
        *out++ = '\\';
        *out++ = name;
      }
    }
    e->len = (size_t)(out - e->p);
    if (make_room(e, n - i + STRING_SLACK) < 0) return -1;
    out = e->p + e->len;
  }
  *out++ = '"';
  e->len = (size_t)(out - e->p);
  return 0;
}

/* Whether the `n` bytes at `s` are few and all ASCII, as most keys are: to
 * see that takes less than the call that checks UTF-8. */
static inline bool short_ascii (const unsigned char *s, size_t n) {
  if (n > 16) return false;
  uint64_t bytes = word_at(s, n);
  if (n > 8) bytes |= word_at(s + n - 8, 8);
  return (bytes & EACH_BYTE(0x80)) == 0;
}

/* s[0..n) as a JSON string, refused when it is not UTF-8. */
static int put_string (struct encoding *e, const char *s, size_t n) {
  const unsigned char *u = (const unsigned char *)s;
  if (!short_ascii(u, n) && !cosmic_utf8_valid(u, n)) {
    return refuse(e, "cannot encode a string that is not UTF-8");
  }
  if (e->max_len != 0 && n > e->max_len) return refuse(e, "longer than the limit");
  return put_utf8_string(e, s, n);
}

static int put_float (struct encoding *e, double f);

static int put_integer (struct encoding *e, lua_Integer n) {
  enum { MOST = 20 }; /* the lowest integer has a sign and 19 digits */
  char text[2 * MOST] = {0};
  char *start = text + MOST;
  lua_Unsigned rest = n < 0 ? 0 - (lua_Unsigned)n : (lua_Unsigned)n;
  for (; rest >= 10; rest /= 100) {
    unsigned pair = (unsigned)(rest % 100);
    *--start = (char)('0' + pair % 10);
    *--start = (char)('0' + pair / 10);
  }
  if (rest != 0 || n == 0) *--start = (char)('0' + rest);
  if (n < 0) *--start = '-';
  if (make_room(e, MOST) < 0) return -1;
  /* One fixed length, which the compiler writes in place of a call; what
   * it copies past the digits is written over. */
  memcpy(e->p + e->len, start, MOST);
  e->len += (size_t)(text + MOST - start);
  return 0;
}

static int put_number (struct encoding *e, int idx) {
  lua_State *L = e->L;
  if (e->canonical) {
    double f = (double)lua_tonumber(L, idx);
    if (!isfinite(f)) {
      return refuse(e, isnan(f) ? "cannot format NaN"
                                : "cannot format an infinite number");
    }
    return put_float(e, f);
  }
  if (lua_isinteger(L, idx)) return put_integer(e, lua_tointeger(L, idx));
  double f = (double)lua_tonumber(L, idx);
  if (!isfinite(f)) {
    return refuse(e, isnan(f) ? "cannot encode NaN"
                              : "cannot encode an infinite number");
  }
  return put_float(e, f);
}

static int put_value (struct encoding *e, int idx, int depth);
static int put_raw_number (struct encoding *e, const char *s, size_t n);
static bool is_json_number (const char *s, size_t n);

/* The array at `idx`, `top` elements long, none of them missing. */
static int put_array (struct encoding *e, int idx, lua_Integer top,
                      int depth) {
  lua_State *L = e->L;
  const int slot = lua_gettop(L) + 1;
  if (put_byte(e, '[') < 0) return -1;
  for (lua_Integer i = 1; i <= top; i++) {
    if (i > 1 && put_byte(e, ',') < 0) return -1;
    if (put_break(e, depth + 1) < 0) return -1;
    lua_rawgeti(L, idx, i);
    int status = put_value(e, slot, depth + 1);
    lua_pop(L, 1);
    if (status < 0) {
      prepend_index(&e->path, (size_t)(i - 1));
      return -1;
    }
  }
  if (put_break(e, depth) < 0) return -1;
  return put_byte(e, ']');
}

/* One member: the key of the `n` bytes at `s`, the value at `value`. */
static int put_member (struct encoding *e, const char *s, size_t n,
                       int value, int first, int depth) {
  if (!first && put_byte(e, ',') < 0) return -1;
  if (put_break(e, depth + 1) < 0) return -1;
  if (put_string(e, s, n) < 0) {
    if (!e->out_of_memory) refuse(e, "cannot encode a key that is not UTF-8");
    return -1;
  }
  if (put_byte(e, ':') < 0) return -1;
  if (e->pretty && put_byte(e, ' ') < 0) return -1;
  if (put_value(e, value, depth + 1) < 0) {
    prepend_key(&e->path, s, n);
    return -1;
  }
  return 0;
}

/* The first eight bytes of the `n` at `s` as a big-endian number, with 0
 * past their end: two keys whose heads differ are in the order of their
 * heads, so most comparisons read no bytes. */
static inline uint64_t key_head (const char *s, size_t n) {
  return __builtin_bswap64(word_at((const unsigned char *)s, n));
}

/* One key of an object being sorted: its bytes, which the object holds
 * alive, its head, and where its value is (the key, where only the keys
 * are listed): `slot` of the stack, or position `at` of a list. */
struct sorted_key {
  const char *s;
  size_t n;
  uint64_t head;
  lua_Integer at;
  int slot;
};

/* The order RFC 8785 sorts keys in: by their UTF-16 code units. It is
 * the order of their code points, which is UTF-8's byte order, but for
 * one case: a character past U+FFFF is a surrogate pair, whose first
 * unit (U+D800 to U+DBFF) sorts before U+E000 to U+FFFF. Both keys are
 * well-formed UTF-8. */
static int compare_utf16 (const char *a, size_t an, const char *b, size_t bn) {
  size_t n = an < bn ? an : bn;
  size_t i = 0;
  while (i < n && a[i] == b[i]) i++;
  if (i == n) return (an > bn) - (an < bn);
  /* The keys share every byte before `i`, so the character holding
   * byte `i` starts at the same place in both. */
  while (i > 0 && ((unsigned char)a[i] & 0xc0) == 0x80) i--;
  uint32_t x = code_point((const unsigned char *)a + i);
  uint32_t y = code_point((const unsigned char *)b + i);
  if ((x > 0xffff) != (y > 0xffff)) {
    uint32_t bmp = x > 0xffff ? y : x;
    int pair_first = bmp >= 0xe000 ? -1 : 1;
    return x > 0xffff ? pair_first : -pair_first;
  }
  return (x > y) - (x < y);
}

/* Whether `x` goes before `y`: by their bytes, eight at a time, then by
 * their lengths, or as compare_utf16 orders them when `canonical`. */
static inline bool key_before (const struct sorted_key *x, const struct sorted_key *y, bool canonical) {
  if (canonical) return compare_utf16(x->s, x->n, y->s, y->n) < 0;
  if (x->head != y->head) return x->head < y->head;
  const size_t least = x->n < y->n ? x->n : y->n;
  for (size_t i = 8; i < least; i += 8) {
    const uint64_t a = key_head(x->s + i, x->n - i);
    const uint64_t b = key_head(y->s + i, y->n - i);
    if (a != b) return a < b;
  }
  return x->n < y->n;
}

/* Puts `key` in its place among the `n` sorted ones at `keys`, which has
 * room for it. */
static inline void insert_key (struct sorted_key *keys, size_t n, struct sorted_key key, bool canonical) {
  while (n > 0 && key_before(&key, &keys[n - 1], canonical)) {
    keys[n] = keys[n - 1];
    n--;
  }
  keys[n] = key;
}

/* Sorts the `n` keys at `keys`, with `n` more of room at `spare`: runs of
 * eight, then merged two by two. Answers which of the two holds them. */
static struct sorted_key *sort_keys (struct sorted_key *keys, struct sorted_key *spare, size_t n, bool canonical) {
  enum { RUN = 8 };
  for (size_t start = 0; start < n; start += RUN) {
    const size_t length = n - start < RUN ? n - start : RUN;
    for (size_t i = 1; i < length; i++) insert_key(keys + start, i, keys[start + i], canonical);
  }
  for (size_t run = RUN; run < n; run *= 2) {
    for (size_t start = 0; start < n; start += 2 * run) {
      size_t x = start;
      const size_t middle = n - start < run ? n : start + run;
      size_t y = middle;
      const size_t end = n - middle < run ? n : middle + run;
      for (size_t to = start; to < end; to++) {
        const bool second = x == middle || (y < end && key_before(&keys[y], &keys[x], canonical));
        spare[to] = second ? keys[y++] : keys[x++];
      }
    }
    struct sorted_key *merged = spare;
    spare = keys;
    keys = merged;
  }
  return keys;
}

/* The most members an object is written of from the stack: each one's
 * key and value are left there as the table is walked, and sorted in
 * place, with no second lookup of a value by its key. */
#define STACKED_MEMBERS 32

/* What put_small_object answers for a table that is not one. */
#define NOT_SMALL 1

/* The table at `idx`, its members in byte order of their keys, where it is
 * an object of no more than STACKED_MEMBERS: it is walked once. Writes
 * nothing and answers NOT_SMALL for any other table. Kept out of its caller,
 * so that a nested array holds no room for members on the C stack. */
static __attribute__((noinline)) int put_small_object (struct encoding *e, int idx, int depth) {
  lua_State *L = e->L;
  struct sorted_key members[STACKED_MEMBERS];
  luaL_checkstack(L, 2 * STACKED_MEMBERS + 2, "JSON nests too deeply");
  const int base = lua_gettop(L);
  int n = 0;
  lua_pushnil(L);
  while (lua_next(L, idx) != 0) {
    if (n == STACKED_MEMBERS || lua_type(L, -2) != LUA_TSTRING) {
      lua_settop(L, base);
      return NOT_SMALL;
    }
    struct sorted_key m;
    m.at = 0;
    m.slot = base + 1 + 2 * n;
    m.s = lua_tolstring(L, m.slot, &m.n);
    m.head = key_head(m.s, m.n);
    /* The key, the value, and a copy of the key that the next step takes. */
    lua_pushvalue(L, m.slot);
    insert_key(members, (size_t)n, m, e->canonical);
    n++;
  }
  if (put_byte(e, '{') < 0) return -1;
  for (int i = 0; i < n; i++) {
    const struct sorted_key *m = &members[i];
    if (put_member(e, m->s, m->n, m->slot + 1, i == 0, depth) < 0) {
      lua_settop(L, base);
      return -1;
    }
  }
  lua_settop(L, base);
  if (n > 0 && put_break(e, depth) < 0) return -1;
  return put_byte(e, '}');
}

/* The object at `idx`, which has `count` string keys and nothing else,
 * its members in byte order of their keys. */
static int put_object (struct encoding *e, int idx, lua_Integer count,
                       int depth) {
  lua_State *L = e->L;
  if (put_byte(e, '{') < 0) return -1;
  luaL_checkstack(L, 4, "JSON nests too deeply");
  struct sorted_key *keys =
      lua_newuserdatauv(L, 2 * (size_t)count * sizeof *keys, 0);
  /* The values as they are met, each read back by its key's position:
   * no key is made again to look its value up. The keys' bytes live in
   * the object, which is on the stack and which encoding does not change
   * (as before, a finalizer that a collection runs could). */
  lua_createtable(L, count > INT_MAX ? INT_MAX : (int)count, 0);
  int list = lua_gettop(L);
  lua_Integer n = 0;
  lua_pushnil(L);
  while (lua_next(L, idx) != 0) {
    if (n == count || lua_type(L, -2) != LUA_TSTRING) {
      lua_settop(L, list - 2);
      return refuse(e, "cannot encode a table changed while it is read");
    }
    lua_rawseti(L, list, n + 1);
    keys[n].s = lua_tolstring(L, -1, &keys[n].n);
    keys[n].head = key_head(keys[n].s, keys[n].n);
    keys[n].at = n;
    keys[n].slot = 0;
    n++;
  }
  keys = sort_keys(keys, keys + count, (size_t)n, e->canonical);
  for (lua_Integer i = 0; i < n; i++) {
    lua_rawgeti(L, list, keys[i].at + 1);
    int status =
        put_member(e, keys[i].s, keys[i].n, lua_gettop(L), i == 0, depth);
    lua_pop(L, 1);
    if (status < 0) {
      lua_settop(L, list - 2);
      return -1;
    }
  }
  lua_settop(L, list - 2);
  if (put_break(e, depth) < 0) return -1;
  return put_byte(e, '}');
}

/* The lowest index of 1..top the array at `idx` holds nothing at. */
static lua_Integer first_hole (lua_State *L, int idx, lua_Integer top) {
  lua_Integer i = 1;
  for (; i <= top; i++) {
    int absent = lua_rawgeti(L, idx, i) == LUA_TNIL;
    lua_pop(L, 1);
    if (absent) break;
  }
  return i;
}

/* The most holes an array that may have them writes as `null`: its
 * highest key is no cost to make, so the bytes of a text could be many
 * times the memory of the array it came from. */
#define MAX_HOLES 1048576

/* The array mark the table at `idx` carries: 1 for the array mark, 2 for
 * that of an array that may have holes, 0 for neither. */
static int array_mark (lua_State *L, int idx) {
  int mark = 0;
  if (lua_getmetatable(L, idx)) {
    luaL_getmetatable(L, ARRAY_TYPE);
    if (lua_rawequal(L, -1, -2)) {
      mark = 1;
    } else {
      luaL_getmetatable(L, HOLES_TYPE);
      if (lua_rawequal(L, -1, -3)) mark = 2;
      lua_pop(L, 1);
    }
    lua_pop(L, 2);
  }
  return mark;
}

/* As array_mark, with the marks that `e` holds in place of two lookups by
 * name for each table. */
static int encoded_mark (struct encoding *e, int idx) {
  if (!lua_getmetatable(e->L, idx)) return 0;
  const void *mark = lua_topointer(e->L, -1);
  lua_pop(e->L, 1);
  return mark == e->array_mark ? 1 : mark == e->holes_mark ? 2 : 0;
}

/* A table is an object when every key is a string, and an array when
 * every key is an integer from 1 up or it carries the array mark; an
 * empty unmarked table is an object. Anything else is refused. An array
 * that may have holes is as long as its highest key and writes `null`
 * at each position it holds nothing at. */
static int put_table (struct encoding *e, int idx, int depth) {
  lua_State *L = e->L;
  if (depth >= e->max_depth) {
    snprintf(e->failure, sizeof e->failure,
             "cannot encode a value nested deeper than %d levels"
             " (does it contain itself?)",
             e->max_depth);
    return -1;
  }
  luaL_checkstack(L, 6, "JSON nests too deeply");
  int mark = encoded_mark(e, idx);
  int marked = mark != 0;
  if (!marked) {
    int status = put_small_object(e, idx, depth);
    if (status != NOT_SMALL) return status;
  }
  lua_Integer count = 0;
  lua_Integer strings = 0;
  lua_Integer top = 0;
  const char *other = NULL;
  lua_pushnil(L);
  while (lua_next(L, idx) != 0) {
    lua_pop(L, 1);
    count++;
    if (lua_type(L, -1) == LUA_TSTRING) {
      strings++;
    } else if (lua_isinteger(L, -1) && lua_tointeger(L, -1) >= 1) {
      lua_Integer i = lua_tointeger(L, -1);
      if (i > top) top = i;
    } else if (other == NULL) {
      other = lua_isinteger(L, -1)               ? "an integer key below 1"
              : lua_type(L, -1) == LUA_TNUMBER ? "a fractional number key"
                                                 : lua_typename(L, lua_type(L, -1));
    }
  }
  if (other != NULL) {
    snprintf(e->failure, sizeof e->failure, "cannot encode a table with %s%s",
             other[0] == 'a' ? "" : "a ", other);
    if (other[0] != 'a') {
      size_t used = strlen(e->failure);
      snprintf(e->failure + used, sizeof e->failure - used, " key");
    }
    return -1;
  }
  if (strings > 0) {
    if (marked) return refuse(e, "cannot encode an array with a string key");
    if (strings < count) {
      return refuse(e, "cannot encode a table with both string and "
                       "integer keys");
    }
    return put_object(e, idx, count, depth);
  }
  if (mark == 2 && top > 0) {
    if (top - count > MAX_HOLES) {
      snprintf(e->failure, sizeof e->failure,
               "cannot encode an array with more than %d holes (its highest"
               " key is %lld and it holds %lld items); use an object, or"
               " fill the holes",
               MAX_HOLES, (long long)top, (long long)count);
      return -1;
    }
    return put_array(e, idx, top, depth);
  }
  if (count == 0) return marked ? PUT_LITERAL(e, "[]") : PUT_LITERAL(e, "{}");
  if (top > count) {
    snprintf(e->failure, sizeof e->failure,
             "cannot encode an array with a hole (index %lld is nil)",
             (long long)first_hole(L, idx, top));
    return -1;
  }
  return put_array(e, idx, top, depth);
}

static int put_value (struct encoding *e, int idx, int depth) {
  lua_State *L = e->L;
  if (e->max_len != 0 && e->len > e->max_len) return refuse(e, "longer than the limit");
  switch (lua_type(L, idx)) {
    case LUA_TNIL:
    return PUT_LITERAL(e, "null");
    case LUA_TBOOLEAN:
    return lua_toboolean(L, idx) ? PUT_LITERAL(e, "true")
                                 : PUT_LITERAL(e, "false");
    case LUA_TNUMBER:
    return put_number(e, idx);
    case LUA_TSTRING: {
      size_t n;
      const char *s = lua_tolstring(L, idx, &n);
      return put_string(e, s, n);
    }
    case LUA_TTABLE:
    return put_table(e, idx, depth);
    default:
    if (lua_rawequal(L, idx, e->null_index)) return PUT_LITERAL(e, "null");
    if (luaL_testudata(L, idx, NUMBER_TYPE) != NULL) {
      lua_getiuservalue(L, idx, 1);
      size_t n;
      const char *s = lua_tolstring(L, -1, &n);
      int status = e->max_len != 0 && n > e->max_len ? refuse(e, "longer than the limit") : put_raw_number(e, s, n);
      lua_pop(L, 1);
      return status;
    }
    snprintf(e->failure, sizeof e->failure, "cannot encode a %s",
             luaL_typename(L, idx));
    return -1;
  }
}

/* ---- the fractured layout ---------------------------------------- */

/* FracturedJson's layout (https://github.com/j-brooke/FracturedJson),
 * written again here from its rules: compact text, as this file's
 * writers write it, laid out for people to read. cosmic/json.tl's
 * [`Json.TextLayout`] says what each rule does; the limits below are
 * FracturedJson's defaults, but for the indent, two spaces as
 * `expanded` writes it. Its input is this file's own compact text, so a
 * byte out of place is a fault of this file, refused all the same. */

/* The most complex value written on one line, the most complex array
 * written several elements to a line, the fewest elements that is done
 * for, the most complex row of a table, and the most an object's keys
 * are padded to line its values up. */
enum {
  FJ_INLINE_COMPLEXITY = 2,
  FJ_COMPACT_COMPLEXITY = 2,
  FJ_COMPACT_ITEMS = 3,
  FJ_ROW_COMPLEXITY = 2,
  FJ_NAME_PADDING = 16,
  FJ_INDENT = 2,
};

enum fj_kind { FJ_ARRAY, FJ_OBJECT, FJ_NUMBER, FJ_STRING, FJ_LITERAL };

/* What a column of a table holds, over its rows: nothing yet but null,
 * numbers, strings or booleans, arrays, objects, or more than one of
 * those. */
enum fj_column {
  FJ_UNKNOWN, FJ_NUMBERS, FJ_SIMPLE, FJ_ARRAYS, FJ_OBJECTS, FJ_MIXED
};

#define FJ_NONE SIZE_MAX

/* One value of the text. Its children follow it, the first at the next
 * index, each linked to the next by `next`. */
struct fj_node {
  /* A scalar's text, or a member's key, quoted, in the input. */
  size_t at;
  size_t len;
  size_t key_at;
  size_t key_len;
  size_t key_width;
  /* How many characters it takes on one line. */
  size_t width;
  size_t count;
  size_t next;
  int complexity;
  enum fj_kind kind;
  bool null;
};

/* How the values in one column of a table are written. Its columns are
 * linked from `first` by `next`. */
struct fj_template {
  enum fj_column kind;
  size_t rows;
  size_t longest;
  /* A number column's widest part before its `.`, `e` or `E`, and from
   * there on. */
  size_t before;
  size_t after;
  size_t width;
  size_t first;
  size_t last;
  size_t count;
  size_t next;
  /* The column's key, in an object row: a node holding it. */
  size_t key_node;
  /* Whether a row nests, so its brackets are padded; whether one is an
   * array or an object; whether its columns are written aligned. */
  /* The width of a split row's brackets and cells, which `width`
   * may exceed for a narrower or a null row; the last object row that
   * filled this column, to find a key twice in one row. */
  size_t inner;
  size_t stamp;
  bool padded;
  bool nests;
  bool split;
};

struct fractured {
  struct encoding *out;
  const char *text;
  size_t len;
  struct fj_node *nodes;
  size_t n;
  size_t cap;
  struct cosmic_guard *node_guard;
  struct fj_template *t;
  size_t tn;
  size_t tcap;
  struct cosmic_guard *t_guard;
  long long width;
  size_t line_start;
  /* Counts object rows measured, to stamp the columns each fills. */
  size_t rows;
};

/* Characters, not bytes: UTF-8 code points. */
static size_t fj_chars (const char *s, size_t n) {
  size_t count = 0;
  for (size_t i = 0; i < n; i++) {
    if (((unsigned char)s[i] & 0xc0) != 0x80) count++;
  }
  return count;
}

/* Refuses text that is not compact JSON: never this file's own. */
#define fj_malformed(f) \
  refuse((f)->out, "cannot lay out text that is not compact JSON")

static size_t fj_new_node (struct fractured *f) {
  if (f->n == f->cap) {
    size_t cap = f->cap == 0 ? 256 : f->cap;
    if (cap > SIZE_MAX / 2 / sizeof *f->nodes) {
      refuse_memory(f->out);
      return FJ_NONE;
    }
    cap *= 2;
    struct fj_node *grown = cosmic_realloc(f->nodes, cap * sizeof *grown);
    if (grown == NULL) {
      refuse_memory(f->out);
      return FJ_NONE;
    }
    f->nodes = grown;
    f->node_guard->resource = grown;
    f->cap = cap;
  }
  memset(&f->nodes[f->n], 0, sizeof *f->nodes);
  return f->n++;
}

/* The end of the string opening at `at`: the index past its closing
 * quote, or 0 when it has none. */
static size_t fj_string_end (struct fractured *f, size_t at) {
  for (size_t i = at + 1; i < f->len; i++) {
    if (f->text[i] == '\\') {
      i++;
    } else if (f->text[i] == '"') {
      return i + 1;
    }
  }
  return 0;
}

/* Reads the value at `*at` into a node, its index in `*index`, and
 * moves `*at` past it. */
static int fj_read (struct fractured *f, size_t *at, int depth,
                    size_t *index) {
  if (*at >= f->len || depth > MAX_DEPTH) return fj_malformed(f);
  size_t self = fj_new_node(f);
  if (self == FJ_NONE) return -1;
  *index = self;
  char c = f->text[*at];
  if (c == '[' || c == '{') {
    bool object = c == '{';
    char close = object ? '}' : ']';
    f->nodes[self].kind = object ? FJ_OBJECT : FJ_ARRAY;
    (*at)++;
    if (*at < f->len && f->text[*at] == close) {
      (*at)++;
      f->nodes[self].width = 2;
      return 0;
    }
    size_t previous = FJ_NONE;
    size_t count = 0;
    size_t width = 0;
    int most = 0;
    for (;;) {
      size_t key_at = 0;
      size_t key_len = 0;
      if (object) {
        size_t end = *at < f->len && f->text[*at] == '"'
                       ? fj_string_end(f, *at) : 0;
        if (end == 0 || end >= f->len || f->text[end] != ':') {
          return fj_malformed(f);
        }
        key_at = *at;
        key_len = end - *at;
        *at = end + 1;
      }
      size_t child;
      if (fj_read(f, at, depth + 1, &child) < 0) return -1;
      struct fj_node *node = &f->nodes[child];
      if (object) {
        node->key_at = key_at;
        node->key_len = key_len;
        node->key_width = fj_chars(f->text + key_at, key_len);
        width += node->key_width + 2;
      }
      width += node->width;
      if (node->complexity > most) most = node->complexity;
      if (previous != FJ_NONE) f->nodes[previous].next = child;
      previous = child;
      count++;
      if (*at >= f->len) return fj_malformed(f);
      if (f->text[*at] == ',') {
        (*at)++;
        continue;
      }
      if (f->text[*at] != close) return fj_malformed(f);
      (*at)++;
      break;
    }
    struct fj_node *node = &f->nodes[self];
    node->count = count;
    node->complexity = most + 1;
    node->width = width + 2 + 2 * (count - 1) + (most + 1 >= 2 ? 2 : 0);
    return 0;
  }
  struct fj_node *node = &f->nodes[self];
  node->at = *at;
  if (c == '"') {
    size_t end = fj_string_end(f, *at);
    if (end == 0) return fj_malformed(f);
    node->kind = FJ_STRING;
    *at = end;
  } else {
    size_t end = *at;
    while (end < f->len && strchr(",:]}", f->text[end]) == NULL) end++;
    if (end == *at) return fj_malformed(f);
    node->kind = c == '-' || (c >= '0' && c <= '9') ? FJ_NUMBER : FJ_LITERAL;
    node->null = end - *at == 4 && memcmp(f->text + *at, "null", 4) == 0;
    *at = end;
  }
  node->len = *at - node->at;
  node->width = fj_chars(f->text + node->at, node->len);
  return 0;
}

/* ---- writing */

static int fj_spaces (struct fractured *f, long long n) {
  static const char blank[] = "                                ";
  while (n > 0) {
    size_t chunk = n > (long long)(sizeof blank - 1) ? sizeof blank - 1
                                                     : (size_t)n;
    if (put(f->out, blank, chunk) < 0) return -1;
    n -= (long long)chunk;
  }
  return 0;
}

/* Drops the spaces that end the line being written. */
static void fj_trim (struct fractured *f) {
  struct encoding *e = f->out;
  while (e->len > f->line_start && e->p[e->len - 1] == ' ') e->len--;
}

/* Ends the line being written, if any, and begins one `depth` levels
 * in. */
static int fj_line (struct fractured *f, int depth) {
  if (f->out->len > 0) {
    fj_trim(f);
    if (PUT_LITERAL(f->out, "\n") < 0) return -1;
  }
  f->line_start = f->out->len;
  return fj_spaces(f, (long long)depth * FJ_INDENT);
}

static long long fj_room (struct fractured *f, int depth) {
  return f->width - (long long)depth * FJ_INDENT;
}

static int fj_text (struct fractured *f, size_t at, size_t len) {
  return put(f->out, f->text + at, len);
}

static int fj_key (struct fractured *f, size_t node, long long pad) {
  struct fj_node *n = &f->nodes[node];
  if (fj_text(f, n->key_at, n->key_len) < 0) return -1;
  if (fj_spaces(f, pad) < 0) return -1;
  return PUT_LITERAL(f->out, ": ");
}

static int fj_open (struct fractured *f, bool object, bool pad) {
  if (object) return pad ? PUT_LITERAL(f->out, "{ ") : PUT_LITERAL(f->out, "{");
  return pad ? PUT_LITERAL(f->out, "[ ") : PUT_LITERAL(f->out, "[");
}

static int fj_close (struct fractured *f, bool object, bool pad) {
  if (object) return pad ? PUT_LITERAL(f->out, " }") : PUT_LITERAL(f->out, "}");
  return pad ? PUT_LITERAL(f->out, " ]") : PUT_LITERAL(f->out, "]");
}

/* `node` on one line. */
static int fj_inline (struct fractured *f, size_t node) {
  struct fj_node *n = &f->nodes[node];
  if (n->kind != FJ_ARRAY && n->kind != FJ_OBJECT) {
    return fj_text(f, n->at, n->len);
  }
  bool object = n->kind == FJ_OBJECT;
  if (n->count == 0) {
    return object ? PUT_LITERAL(f->out, "{}") : PUT_LITERAL(f->out, "[]");
  }
  bool pad = n->complexity >= 2;
  if (fj_open(f, object, pad) < 0) return -1;
  size_t child = node + 1;
  for (size_t i = 0; i < f->nodes[node].count; i++) {
    if (i > 0 && PUT_LITERAL(f->out, ", ") < 0) return -1;
    if (object && fj_key(f, child, 0) < 0) return -1;
    if (fj_inline(f, child) < 0) return -1;
    child = f->nodes[child].next;
  }
  return fj_close(f, object, pad);
}

/* ---- tables */

static size_t fj_new_template (struct fractured *f) {
  if (f->tn == f->tcap) {
    size_t cap = f->tcap == 0 ? 32 : f->tcap;
    if (cap > SIZE_MAX / 2 / sizeof *f->t) {
      refuse_memory(f->out);
      return FJ_NONE;
    }
    cap *= 2;
    struct fj_template *grown = cosmic_realloc(f->t, cap * sizeof *grown);
    if (grown == NULL) {
      refuse_memory(f->out);
      return FJ_NONE;
    }
    f->t = grown;
    f->t_guard->resource = grown;
    f->tcap = cap;
  }
  struct fj_template *t = &f->t[f->tn];
  memset(t, 0, sizeof *t);
  t->kind = FJ_UNKNOWN;
  t->first = FJ_NONE;
  t->last = FJ_NONE;
  t->next = FJ_NONE;
  t->key_node = FJ_NONE;
  return f->tn++;
}

/* Appends a new column to `t`, keyed by `key_node`'s key, or FJ_NONE
 * when memory refuses. */
static size_t fj_add_column (struct fractured *f, size_t t, size_t key_node) {
  size_t column = fj_new_template(f);
  if (column == FJ_NONE) return FJ_NONE;
  f->t[column].key_node = key_node;
  if (f->t[t].last == FJ_NONE) {
    f->t[t].first = column;
  } else {
    f->t[f->t[t].last].next = column;
  }
  f->t[t].last = column;
  f->t[t].count++;
  return column;
}

static bool fj_same_key (struct fractured *f, size_t a, size_t b) {
  struct fj_node *x = &f->nodes[a];
  struct fj_node *y = &f->nodes[b];
  return x->key_len == y->key_len &&
         memcmp(f->text + x->key_at, f->text + y->key_at, x->key_len) == 0;
}

/* The column of `t` keyed as `key_node` is, trying `hint` first, or
 * FJ_NONE. */
static size_t fj_find (struct fractured *f, size_t t, size_t key_node,
                       size_t hint) {
  if (hint != FJ_NONE && fj_same_key(f, f->t[hint].key_node, key_node)) {
    return hint;
  }
  for (size_t c = f->t[t].first; c != FJ_NONE; c = f->t[c].next) {
    if (fj_same_key(f, f->t[c].key_node, key_node)) return c;
  }
  return FJ_NONE;
}

/* The child of `node`, an object, keyed as the column `column` is,
 * trying `hint` first, or FJ_NONE. */
static size_t fj_member (struct fractured *f, size_t node, size_t column,
                         size_t hint) {
  if (f->nodes[node].count == 0) return FJ_NONE;
  size_t key = f->t[column].key_node;
  if (hint != 0 && hint != FJ_NONE && fj_same_key(f, hint, key)) return hint;
  size_t child = node + 1;
  for (size_t i = 0; i < f->nodes[node].count; i++) {
    if (fj_same_key(f, child, key)) return child;
    child = f->nodes[child].next;
  }
  return FJ_NONE;
}

static enum fj_column fj_column_of (struct fj_node *n) {
  if (n->null) return FJ_UNKNOWN;
  switch (n->kind) {
    case FJ_ARRAY:
    return FJ_ARRAYS;
    case FJ_OBJECT:
    return FJ_OBJECTS;
    case FJ_NUMBER:
    return FJ_NUMBERS;
    default:
    return FJ_SIMPLE;
  }
}

/* The length of a number's integer part: up to its `.`, `e` or `E`. */
static size_t fj_integer_length (const char *s, size_t n) {
  for (size_t i = 0; i < n; i++) {
    if (s[i] == '.' || s[i] == 'e' || s[i] == 'E') return i;
  }
  return n;
}

/* Adds `node`, one row's value in the column `t`, to what `t`
 * measures. */
static int fj_add_row (struct fractured *f, size_t t, size_t node) {
  struct fj_node *n = &f->nodes[node];
  struct fj_template *m = &f->t[t];
  enum fj_column kind = fj_column_of(n);
  m->rows++;
  if (n->width > m->longest) m->longest = n->width;
  if (kind != FJ_UNKNOWN) {
    if (m->kind == FJ_UNKNOWN) {
      m->kind = kind;
    } else if (m->kind != kind) {
      m->kind = FJ_MIXED;
    }
  }
  if (n->complexity >= 2) m->padded = true;
  if (kind == FJ_ARRAYS || kind == FJ_OBJECTS) m->nests = true;
  if (kind == FJ_NUMBERS) {
    size_t before = fj_integer_length(f->text + n->at, n->len);
    if (before > m->before) m->before = before;
    if (n->len - before > m->after) m->after = n->len - before;
    return 0;
  }
  if (kind != FJ_ARRAYS && kind != FJ_OBJECTS) return 0;
  if (f->t[t].kind == FJ_MIXED) return 0;
  size_t count = n->count;
  size_t stamp = ++f->rows;
  size_t child = node + 1;
  size_t column = f->t[t].first;
  for (size_t i = 0; i < count; i++) {
    if (kind == FJ_OBJECTS) {
      column = fj_find(f, t, child, column);
    }
    if (column == FJ_NONE) {
      /* Rows with more columns than a line has characters are no
       * table, and measuring them on would cost the square of their
       * count. */
      if ((long long)f->t[t].count >= f->width) {
        f->t[t].kind = FJ_MIXED;
        return 0;
      }
      column = fj_add_column(f, t, child);
      if (column == FJ_NONE) return -1;
    }
    if (kind == FJ_OBJECTS) {
      /* A key twice in one row has one column for two values: written
       * inline, the row keeps both. */
      if (f->t[column].stamp == stamp) {
        f->t[t].kind = FJ_MIXED;
        return 0;
      }
      f->t[column].stamp = stamp;
    }
    if (fj_add_row(f, column, child) < 0) return -1;
    column = f->t[column].next;
    child = f->nodes[child].next;
  }
  return 0;
}

/* How deep the columns of `t` nest: 0 for a leaf. */
static int fj_depth (struct fractured *f, size_t t) {
  int most = 0;
  if (f->t[t].kind != FJ_ARRAYS && f->t[t].kind != FJ_OBJECTS) return 0;
  for (size_t c = f->t[t].first; c != FJ_NONE; c = f->t[c].next) {
    int d = fj_depth(f, c) + 1;
    if (d > most) most = d;
  }
  return most;
}

/* Sets the widths of `t` and its columns, splitting rows into columns no
 * more than `levels` deep. */
static void fj_lay (struct fractured *f, size_t t, int levels) {
  struct fj_template *m = &f->t[t];
  m->split = false;
  if (m->kind == FJ_NUMBERS) {
    size_t width = m->before + m->after;
    m->width = width > m->longest ? width : m->longest;
    return;
  }
  if ((m->kind != FJ_ARRAYS && m->kind != FJ_OBJECTS) || levels <= 0 ||
      m->rows < 2 || m->count == 0) {
    m->width = m->longest;
    return;
  }
  m->split = true;
  size_t width = 2 + 2 * (m->count - 1) + (m->padded ? 2 : 0);
  bool object = m->kind == FJ_OBJECTS;
  for (size_t c = f->t[t].first; c != FJ_NONE; c = f->t[c].next) {
    fj_lay(f, c, levels - 1);
    width += f->t[c].width;
    if (object) width += f->nodes[f->t[c].key_node].key_width + 2;
  }
  f->t[t].inner = width;
  f->t[t].width = width > f->t[t].longest ? width : f->t[t].longest;
}

/* What follows a cell: nothing, a comma, or a space where a comma would
 * be. */
enum fj_sep { FJ_END, FJ_COMMA, FJ_BLANK };

static int fj_put_sep (struct fractured *f, enum fj_sep sep) {
  if (sep == FJ_COMMA) return PUT_LITERAL(f->out, ",");
  if (sep == FJ_BLANK) return PUT_LITERAL(f->out, " ");
  return 0;
}

/* `node`, or nothing when it is FJ_NONE, in the column `t`: `t`'s width
 * of characters, and `sep` where the column puts it. */
static int fj_cell (struct fractured *f, size_t node, size_t t,
                    enum fj_sep sep) {
  long long width = (long long)f->t[t].width;
  if (node == FJ_NONE) {
    return fj_spaces(f, width + (sep == FJ_END ? 0 : 1));
  }
  struct fj_node *n = &f->nodes[node];
  struct fj_template *m = &f->t[t];
  if (m->kind == FJ_NUMBERS && (n->kind == FJ_NUMBER || n->null)) {
    long long lead = n->kind == FJ_NUMBER
      ? (long long)m->before -
        (long long)fj_integer_length(f->text + n->at, n->len)
      : 0;
    if (fj_spaces(f, lead) < 0) return -1;
    if (fj_text(f, n->at, n->len) < 0) return -1;
    if (fj_spaces(f, width - lead - (long long)n->width) < 0) return -1;
    return fj_put_sep(f, sep);
  }
  if (!m->split || fj_column_of(n) != m->kind) {
    long long rest = width - (long long)n->width;
    if (fj_inline(f, node) < 0) return -1;
    if (fj_put_sep(f, sep) < 0) return -1;
    return fj_spaces(f, rest);
  }
  bool object = m->kind == FJ_OBJECTS;
  bool padded = m->padded;
  /* The last column this row holds a value in: a comma follows only a
   * value with another after it. */
  size_t last = 0;
  size_t position = 0;
  size_t hint = node + 1;
  for (size_t c = f->t[t].first; c != FJ_NONE; c = f->t[c].next) {
    position++;
    size_t child = object ? fj_member(f, node, c, hint)
                          : (position <= f->nodes[node].count ? 1 : FJ_NONE);
    if (child != FJ_NONE) {
      last = position;
      if (object) hint = f->nodes[child].next;
    }
  }
  if (fj_open(f, object, padded) < 0) return -1;
  size_t count = f->t[t].count;
  position = 0;
  hint = node + 1;
  size_t element = node + 1;
  for (size_t c = f->t[t].first; c != FJ_NONE; c = f->t[c].next) {
    position++;
    size_t child;
    if (object) {
      child = fj_member(f, node, c, hint);
      if (child != FJ_NONE) hint = f->nodes[child].next;
    } else {
      child = position <= f->nodes[node].count ? element : FJ_NONE;
      if (child != FJ_NONE) element = f->nodes[child].next;
    }
    enum fj_sep after = position == count ? FJ_END
                        : child != FJ_NONE && position < last ? FJ_COMMA
                                                              : FJ_BLANK;
    if (child == FJ_NONE) {
      long long blank = (long long)f->t[c].width + (after == FJ_END ? 0 : 1);
      if (object) {
        blank += (long long)f->nodes[f->t[c].key_node].key_width + 2;
      }
      if (fj_spaces(f, blank) < 0) return -1;
    } else {
      if (object && fj_key(f, child, 0) < 0) return -1;
      if (fj_cell(f, child, c, after) < 0) return -1;
    }
    if (position < count && PUT_LITERAL(f->out, " ") < 0) return -1;
  }
  if (fj_close(f, object, padded) < 0) return -1;
  if (fj_put_sep(f, sep) < 0) return -1;
  return fj_spaces(f, width - (long long)f->t[t].inner);
}

/* ---- layout */

/* What a line opens with before its value: a member's key, padded, and
 * `: `; or nothing. */
struct fj_prefix {
  size_t node;
  long long pad;
};

static const struct fj_prefix fj_no_prefix = {FJ_NONE, 0};

static long long fj_prefix_width (struct fractured *f, struct fj_prefix p) {
  if (p.node == FJ_NONE) return 0;
  return (long long)f->nodes[p.node].key_width + p.pad + 2;
}

static int fj_put_prefix (struct fractured *f, struct fj_prefix p) {
  if (p.node == FJ_NONE) return 0;
  return fj_key(f, p.node, p.pad);
}

/* The longest and shortest key of `node`, an object. */
static void fj_key_widths (struct fractured *f, size_t node, size_t *longest,
                           size_t *shortest) {
  *longest = 0;
  *shortest = SIZE_MAX;
  size_t child = node + 1;
  for (size_t i = 0; i < f->nodes[node].count; i++) {
    size_t w = f->nodes[child].key_width;
    if (w > *longest) *longest = w;
    if (w < *shortest) *shortest = w;
    child = f->nodes[child].next;
  }
}

static int fj_write (struct fractured *f, size_t node, int depth,
                     struct fj_prefix prefix, bool comma);

/* The template of `node`'s children as rows, in `*t`. */
static int fj_rows (struct fractured *f, size_t node, size_t *t) {
  f->tn = 0;
  *t = fj_new_template(f);
  if (*t == FJ_NONE) return -1;
  size_t child = node + 1;
  for (size_t i = 0; i < f->nodes[node].count; i++) {
    if (fj_add_row(f, *t, child) < 0) return -1;
    child = f->nodes[child].next;
  }
  return 0;
}

/* Writes `node`, an array, several elements to a line when that is how it
 * is written: 1 when written, 0 when not, -1 when it failed. */
static int fj_compact (struct fractured *f, size_t node, int depth,
                       struct fj_prefix prefix, bool comma) {
  struct fj_node *n = &f->nodes[node];
  size_t count = n->count;
  if (n->kind != FJ_ARRAY || count < FJ_COMPACT_ITEMS ||
      n->complexity > FJ_COMPACT_COMPLEXITY) {
    return 0;
  }
  long long space = fj_room(f, depth + 1);
  /* An element longer than a line is not lined up with the rest. */
  bool aligned = true;
  size_t total = 0;
  size_t child = node + 1;
  for (size_t i = 0; i < count; i++) {
    total += f->nodes[child].width;
    if ((long long)f->nodes[child].width > space) aligned = false;
    child = f->nodes[child].next;
  }
  size_t t = FJ_NONE;
  if (aligned) {
    if (fj_rows(f, node, &t) < 0) return -1;
    enum fj_column kind = f->t[t].kind;
    aligned = kind != FJ_UNKNOWN && kind != FJ_MIXED;
  }
  double average;
  if (aligned) {
    fj_lay(f, t, FJ_COMPACT_COMPLEXITY);
    average = (double)f->t[t].width;
  } else {
    average = (double)total / (double)count;
  }
  if (aligned && (average + 1) * (double)FJ_COMPACT_ITEMS > (double)space) {
    /* Too wide lined up: packed as they are instead. */
    aligned = false;
    average = (double)total / (double)count;
  }
  if ((average + 1) * (double)FJ_COMPACT_ITEMS > (double)space) return 0;
  if (fj_line(f, depth) < 0) return -1;
  if (fj_put_prefix(f, prefix) < 0) return -1;
  if (PUT_LITERAL(f->out, "[") < 0) return -1;
  long long used = 0;
  child = node + 1;
  for (size_t i = 0; i < count; i++) {
    bool last = i + 1 == count;
    long long size =
      (long long)(aligned ? f->t[t].width : f->nodes[child].width) +
      (last ? 0 : 1);
    if (used == 0 || used + 1 + size > space) {
      if (fj_line(f, depth + 1) < 0) return -1;
      used = 0;
    } else {
      if (PUT_LITERAL(f->out, " ") < 0) return -1;
      used++;
    }
    if (aligned) {
      if (fj_cell(f, child, t, last ? FJ_END : FJ_COMMA) < 0) return -1;
    } else {
      if (fj_inline(f, child) < 0) return -1;
      if (!last && PUT_LITERAL(f->out, ",") < 0) return -1;
    }
    used += size;
    child = f->nodes[child].next;
  }
  if (fj_line(f, depth) < 0) return -1;
  if (PUT_LITERAL(f->out, "]") < 0) return -1;
  if (comma && PUT_LITERAL(f->out, ",") < 0) return -1;
  return 1;
}

/* Writes `node` as a table, one member to a line in columns, when that
 * is how it is written: 1 when written, 0 when not, -1 when it
 * failed. */
static int fj_table (struct fractured *f, size_t node, int depth,
                     struct fj_prefix prefix, bool comma) {
  struct fj_node *n = &f->nodes[node];
  size_t count = n->count;
  bool object = n->kind == FJ_OBJECT;
  if (count < 2 || n->complexity > FJ_ROW_COMPLEXITY + 1) return 0;
  size_t longest = 0;
  size_t shortest = 0;
  if (object) fj_key_widths(f, node, &longest, &shortest);
  long long space = fj_room(f, depth + 1) - (object ? (long long)longest + 2 : 0) - 1;
  /* A row is no narrower in the table than on its own. */
  size_t child = node + 1;
  for (size_t i = 0; i < count; i++) {
    if ((long long)f->nodes[child].width > space) return 0;
    child = f->nodes[child].next;
  }
  size_t t;
  if (fj_rows(f, node, &t) < 0) return -1;
  if (f->t[t].kind != FJ_ARRAYS && f->t[t].kind != FJ_OBJECTS) return 0;
  for (size_t c = f->t[t].first; c != FJ_NONE; c = f->t[c].next) {
    /* Rows that hold an array or an object in a field where another
     * holds a scalar are not alike enough to line up. */
    if (f->t[c].kind == FJ_MIXED && f->t[c].nests) return 0;
  }
  int levels = fj_depth(f, t);
  for (;;) {
    if (levels <= 0) return 0;
    fj_lay(f, t, levels);
    if ((long long)f->t[t].width <= space && f->t[t].split) break;
    levels--;
  }
  if (fj_line(f, depth) < 0) return -1;
  if (fj_put_prefix(f, prefix) < 0) return -1;
  if (fj_open(f, object, false) < 0) return -1;
  child = node + 1;
  for (size_t i = 0; i < count; i++) {
    if (fj_line(f, depth + 1) < 0) return -1;
    if (object) {
      long long pad = (long long)(longest - f->nodes[child].key_width);
      if (fj_key(f, child, pad) < 0) return -1;
    }
    if (fj_cell(f, child, t, i + 1 < count ? FJ_COMMA : FJ_END) < 0) {
      return -1;
    }
    child = f->nodes[child].next;
  }
  if (fj_line(f, depth) < 0) return -1;
  if (fj_close(f, object, false) < 0) return -1;
  if (comma && PUT_LITERAL(f->out, ",") < 0) return -1;
  return 1;
}

static int fj_write (struct fractured *f, size_t node, int depth,
                     struct fj_prefix prefix, bool comma) {
  struct fj_node *n = &f->nodes[node];
  if (n->count == 0 ||
      (n->complexity <= FJ_INLINE_COMPLEXITY &&
       fj_prefix_width(f, prefix) + (long long)n->width + (comma ? 1 : 0) <=
         fj_room(f, depth))) {
    if (fj_line(f, depth) < 0) return -1;
    if (fj_put_prefix(f, prefix) < 0) return -1;
    if (fj_inline(f, node) < 0) return -1;
    return comma ? PUT_LITERAL(f->out, ",") : 0;
  }
  int done = fj_compact(f, node, depth, prefix, comma);
  if (done == 0) done = fj_table(f, node, depth, prefix, comma);
  if (done != 0) return done < 0 ? -1 : 0;
  bool object = f->nodes[node].kind == FJ_OBJECT;
  size_t longest = 0;
  size_t shortest = 0;
  if (object) fj_key_widths(f, node, &longest, &shortest);
  bool align = object && longest - shortest <= FJ_NAME_PADDING;
  if (fj_line(f, depth) < 0) return -1;
  if (fj_put_prefix(f, prefix) < 0) return -1;
  if (fj_open(f, object, false) < 0) return -1;
  size_t count = f->nodes[node].count;
  size_t child = node + 1;
  for (size_t i = 0; i < count; i++) {
    struct fj_prefix p = fj_no_prefix;
    if (object) {
      p.node = child;
      p.pad = align ? (long long)(longest - f->nodes[child].key_width) : 0;
    }
    if (fj_write(f, child, depth + 1, p, i + 1 < count) < 0) return -1;
    child = f->nodes[child].next;
  }
  if (fj_line(f, depth) < 0) return -1;
  if (fj_close(f, object, false) < 0) return -1;
  return comma ? PUT_LITERAL(f->out, ",") : 0;
}

/* Lays out `e`'s text, compact JSON, as FracturedJson does, in lines of
 * `width` characters where its values allow, and puts the laid-out text
 * in `e` in its place. Pushes three guards. */
static int lay_fractured (struct encoding *e, long long width) {
  lua_State *L = e->L;
  struct encoding out;
  memset(&out, 0, sizeof out);
  out.L = L;
  out.guard = cosmic_guard_push(L, cosmic_free);
  struct fractured f;
  memset(&f, 0, sizeof f);
  f.out = &out;
  f.text = e->p;
  f.len = e->len;
  f.width = width;
  f.node_guard = cosmic_guard_push(L, cosmic_free);
  f.t_guard = cosmic_guard_push(L, cosmic_free);
  size_t at = 0;
  size_t root;
  int status = fj_read(&f, &at, 0, &root);
  if (status == 0 && at != f.len) status = fj_malformed(&f);
  if (status == 0) status = fj_write(&f, root, 0, fj_no_prefix, false);
  if (status == 0) fj_trim(&f);
  if (status < 0) {
    memcpy(e->failure, out.failure, sizeof e->failure);
    e->out_of_memory = out.out_of_memory;
    return -1;
  }
  /* The input is let go and the output kept, under `e`'s guard. */
  cosmic_guard_release(e->guard);
  e->p = out.p;
  e->len = out.len;
  e->cap = out.cap;
  e->guard->resource = out.p;
  out.guard->resource = NULL;
  return 0;
}

/* How a text is laid out: what `layout` names. */
static const char *const layouts[] = {"compact", "expanded", "fractured",
  NULL};

enum { LAYOUT_COMPACT, LAYOUT_EXPANDED, LAYOUT_FRACTURED };

/* The line width argument at `arg`: 120 when absent; raises when it is
 * less than 1. */
static long long checked_width (lua_State *L, int arg) {
  lua_Integer width = luaL_optinteger(L, arg, 120);
  luaL_argcheck(L, width >= 1, arg, "the width must be at least 1");
  return (long long)width;
}

/* Pushes the `null` stand-in, which stays where it is while `e` writes, and
 * notes the marks that tables are compared with. */
static void push_standins (struct encoding *e) {
  lua_State *L = e->L;
  luaL_getmetatable(L, ARRAY_TYPE);
  e->array_mark = lua_topointer(L, -1);
  luaL_getmetatable(L, HOLES_TYPE);
  e->holes_mark = lua_topointer(L, -1);
  lua_pop(L, 2);
  lua_getfield(L, LUA_REGISTRYINDEX, NULL_KEY);
  e->null_index = lua_gettop(L);
}

/* encode(value, layout?, max_depth?, ascii?, width?): `value` as JSON
 * text, and "", laid out as `layout` names, `fractured` in lines of
 * `width`. nil and a message when it holds something JSON cannot say. */
static int json_encode (lua_State *L) {
  luaL_checkany(L, 1);
  struct encoding e;
  memset(&e, 0, sizeof e);
  e.L = L;
  int layout = luaL_checkoption(L, 2, "compact", layouts);
  e.pretty = layout == LAYOUT_EXPANDED;
  e.max_depth = checked_depth(L, 3);
  e.ascii = lua_toboolean(L, 4);
  long long width = checked_width(L, 5);
  lua_settop(L, 5);
  push_standins(&e);
  e.guard = cosmic_guard_push(L, cosmic_free);
  if (put_value(&e, 1, 0) < 0 ||
      (layout == LAYOUT_FRACTURED && lay_fractured(&e, width) < 0)) {
    lua_pushnil(L);
    if (e.path.len == 0 || e.out_of_memory) {
      lua_pushstring(L, e.failure);
    } else {
      lua_pushfstring(L, "%s at ", e.failure);
      push_path(L, &e.path);
      lua_concat(L, 2);
    }
    return 2;
  }
  lua_pushlstring(L, e.p, e.len);
  return cosmic_succeeded(L);
}

/* The most bytes of compact text `print` shows a table as: a table
 * past it (a large one, or a few subtables each reached many times) is
 * shown by its address, so what a print shows is never much longer. */
#define SHOW_MAX_LEN (1024 * 1024)

/* show(value): `value` as `fractured` JSON text of at most SHOW_MAX_LEN
 * compact bytes, or nil where JSON cannot say it. */
static int json_show (lua_State *L) {
  struct encoding e;
  memset(&e, 0, sizeof e);
  e.L = L;
  e.max_depth = DEFAULT_DEPTH;
  e.max_len = SHOW_MAX_LEN;
  lua_settop(L, 1);
  push_standins(&e);
  e.guard = cosmic_guard_push(L, cosmic_free);
  if (put_value(&e, 1, 0) < 0 || e.len > SHOW_MAX_LEN || lay_fractured(&e, 120) < 0) {
    lua_pushnil(L);
    return 1;
  }
  lua_pushlstring(L, e.p, e.len);
  return 1;
}

/* Pushes the value at `index`, a table, as `fractured` JSON text, for
 * `print` to show, and returns true; pushes nothing and returns false
 * where it holds what JSON cannot say (a function, a cycle, mixed keys)
 * or is past SHOW_MAX_LEN. Running out of memory is raised, not shown
 * as the address. */
bool cosmic_json_show (lua_State *L, int index) {
  index = lua_absindex(L, index);
  lua_pushcfunction(L, json_show);
  lua_pushvalue(L, index);
  int status = lua_pcall(L, 1, 1, 0);
  if (status == LUA_ERRMEM) lua_error(L);
  if (status != LUA_OK || lua_type(L, -1) != LUA_TSTRING) {
    lua_pop(L, 1);
    return false;
  }
  return true;
}

/* ---- text to text ------------------------------------------------ */

/* Whether s[0..n) is a number as RFC 8259 writes one. */
static bool is_json_number (const char *s, size_t n) {
  size_t i = 0;
  if (i < n && s[i] == '-') i++;
  if (i < n && s[i] == '0') {
    i++;
  } else if (i < n && s[i] >= '1' && s[i] <= '9') {
    while (i < n && s[i] >= '0' && s[i] <= '9') i++;
  } else {
    return false;
  }
  if (i < n && s[i] == '.') {
    size_t start = ++i;
    while (i < n && s[i] >= '0' && s[i] <= '9') i++;
    if (i == start) return false;
  }
  if (i < n && (s[i] == 'e' || s[i] == 'E')) {
    i++;
    if (i < n && (s[i] == '+' || s[i] == '-')) i++;
    size_t start = i;
    while (i < n && s[i] >= '0' && s[i] <= '9') i++;
    if (i == start) return false;
  }
  return i == n;
}

/* A number read as its text, `s[0..n)`: as written when RFC 8259 writes
 * it so. JSON5's decimal forms differ from RFC 8259's only in a leading
 * `+`, a point with no digit before it (`.5`) or none after it (`5.`),
 * so they are written with the same digits, whatever the number's size:
 * `5.0`, `0.5`, a float still. Hexadecimal is written as the shortest text for the
 * integer it names. NaN and the infinities are refused: JSON has no
 * text for them. */
static int put_raw_number (struct encoding *e, const char *s, size_t n) {
  if (is_json_number(s, n)) return put(e, s, n);
  size_t start = e->len;
  size_t i = 0;
  int status = 0;
  if (i < n && s[i] == '+') {
    i++;
  } else if (i < n && s[i] == '-') {
    status = PUT_LITERAL(e, "-");
    i++;
  }
  if (status == 0 && i < n && s[i] == '.') status = PUT_LITERAL(e, "0");
  size_t point = i;
  while (point < n && s[point] != '.') point++;
  if (status == 0 && point < n &&
      (point + 1 == n || s[point + 1] == 'e' || s[point + 1] == 'E')) {
    status = put(e, s + i, point - i);
    if (status == 0) status = PUT_LITERAL(e, ".0");
    if (status == 0) status = put(e, s + point + 1, n - point - 1);
  } else if (status == 0) {
    status = put(e, s + i, n - i);
  }
  if (status < 0) return -1;
  if (is_json_number(e->p + start, e->len - start)) return 0;
  e->len = start;
  /* What is left is hexadecimal, or names NaN or an infinity. */
  bool negative = n > 0 && s[0] == '-';
  if (n > 0 && (s[0] == '-' || s[0] == '+')) {
    s++;
    n--;
  }
  if (n > 0 && (*s == 'n' || *s == 'N')) return refuse(e, "cannot format NaN");
  luaL_Buffer b;
  luaL_buffinit(e->L, &b);
  bool in_hex = n > 2 && s[0] == '0' && add_hex(&b, negative, s + 2, n - 2);
  luaL_pushresult(&b);
  if (in_hex) {
    size_t m;
    const char *t = lua_tolstring(e->L, -1, &m);
    status = put(e, t, m);
  } else {
    status = refuse(e, "cannot format an infinite number");
  }
  lua_pop(e->L, 1);
  return status;
}

/* The shortest digits that read back to `f`, laid out as ECMAScript's
 * Number.prototype.toString does: without an exponent from 1e-6 up to but
 * not including 1e21, and with one outside it. RFC 8785 makes that a
 * canonical number. A number that is not canonical is told from an integer
 * (1.0, not 1), keeps the sign of -0.0 and has no "+" in its exponent. `f`
 * is finite. */
static int put_float (struct encoding *e, double f) {
  if (f == 0 && e->canonical) return PUT_LITERAL(e, "0");
  /* Each copy below has one fixed length, which the compiler writes in
   * place of a call: what it copies past the digits is written over or
   * not used. */
  enum { MOST = COSMIC_SHORTEST_DIGITS };
  char digits[2 * MOST] = {0};
  int point;
  int count = cosmic_shortest_digits(f, digits, &point);
  if (make_room(e, SCALAR_ROOM) < 0) return -1;
  char *out = e->p + e->len;
  int used = 0;
  if (signbit(f)) out[used++] = '-';
  if (point >= count && point <= 21) {
    memcpy(out + used, digits, MOST);
    memset(out + used + count, '0', (size_t)(point - count));
    used += point;
    if (!e->canonical) {
      out[used++] = '.';
      out[used++] = '0';
    }
  } else if (point > 0 && point <= 21) {
    memcpy(out + used, digits, MOST);
    out[used + point] = '.';
    memcpy(out + used + point + 1, digits + point, MOST);
    used += count + 1;
  } else if (point > -6 && point <= 0) {
    memcpy(out + used, "0.00000", 7);
    used += 2 - point;
    memcpy(out + used, digits, MOST);
    used += count;
  } else {
    out[used++] = digits[0];
    if (count > 1) {
      out[used++] = '.';
      memcpy(out + used, digits + 1, MOST);
      used += count - 1;
    }
    out[used++] = 'e';
    if (point <= 0) {
      out[used++] = '-';
    } else if (e->canonical) {
      out[used++] = '+';
    }
    int exponent = abs(point - 1); /* 324 at the most */
    if (exponent >= 100) out[used++] = (char)('0' + exponent / 100);
    if (exponent >= 10) out[used++] = (char)('0' + exponent / 10 % 10);
    out[used++] = (char)('0' + exponent % 10);
  }
  e->len += (size_t)used;
  return 0;
}

/* What goes before an element of the innermost of the `depth` containers
 * open, `f`, or before a member of it. */
static int put_before (struct encoding *e, const struct frame *f, int depth) {
  if (f->count > 0 && PUT_LITERAL(e, ",") < 0) return -1;
  return put_break(e, depth);
}

/* Writes the value of `r`'s text, which [`read_text`] read: its members in
 * the text's order, its numbers as their text. */
static int put_reading (struct encoding *e, struct reading *r) {
  lua_State *L = e->L;
  struct reader *reader = r->reader;
  int depth = 0;
  struct frame *f = NULL;
  wuffs_jsontape__reader__begin(&reader->tokens, (uint32_t)r->max_depth, r->options | WUFFS_JSONTAPE__NUMBERS);
  wuffs_base__slice_u8 text = wuffs_base__make_slice_u8((uint8_t *)r->text, r->len);
  while (wuffs_jsontape__reader__done(&reader->tokens) == 0) {
    wuffs_base__status read = read_tape(&reader->tokens, text);
    if (!wuffs_base__status__is_ok(&read)) return refuse(e, "cannot format a text that changed");
    const uint64_t *word = reader->tokens.private_impl.f_f_tape;
    const uint64_t *end = word + wuffs_jsontape__reader__wrote(&reader->tokens);
    while (word < end) {
      const uint64_t first = *word;
      const unsigned kind = first & 15;
      int status = 0;
      if (kind == WUFFS_JSONTAPE__CLOSE) {
        if (f == NULL) luaL_error(L, "json: a close with nothing open");
        depth--;
        if (f->count > 0) status = put_break(e, depth);
        if (status == 0) status = f->object ? PUT_LITERAL(e, "}") : PUT_LITERAL(e, "]");
        f = depth > 0 ? &reader->frames[depth - 1] : NULL;
        word++;
      } else {
        bool key = kind == WUFFS_JSONTAPE__STRING && f != NULL && f->object && !f->keyed;
        if (f != NULL && (key || !f->object)) status = put_before(e, f, depth);
        if (status < 0) return -1;
        switch (kind) {
          case WUFFS_JSONTAPE__NULL:
          status = PUT_LITERAL(e, "null");
          word++;
          break;
          case WUFFS_JSONTAPE__FALSE:
          status = PUT_LITERAL(e, "false");
          word++;
          break;
          case WUFFS_JSONTAPE__TRUE:
          status = PUT_LITERAL(e, "true");
          word++;
          break;
          case WUFFS_JSONTAPE__ARRAY:
          case WUFFS_JSONTAPE__OBJECT:
          if (depth >= MAX_DEPTH) luaL_error(L, "json: more open than may be");
          f = &reader->frames[depth++];
          memset(f, 0, sizeof *f);
          f->object = kind == WUFFS_JSONTAPE__OBJECT;
          if ((f->object ? PUT_LITERAL(e, "{") : PUT_LITERAL(e, "[")) < 0) return -1;
          word++;
          continue;
          case WUFFS_JSONTAPE__STRING: {
            size_t at = (size_t)word[1], n = (size_t)(first >> 8);
            bool escaped = (first & WUFFS_JSONTAPE__ESCAPED) != 0;
            word += 2;
            if (escaped) {
              push_escaped(r, at, n);
              size_t m;
              const char *s = lua_tolstring(L, -1, &m);
              status = put_utf8_string(e, s, m);
              lua_pop(L, 1);
            } else {
              status = put_utf8_string(e, bytes_at(r, at, n), n);
            }
            if (!key) break;
            if (status == 0) status = e->pretty ? PUT_LITERAL(e, ": ") : PUT_LITERAL(e, ":");
            if (status < 0) return -1;
            f->key = at;
            f->key_len = n;
            f->key_escaped = escaped;
            f->keyed = true;
            continue;
          }
          case WUFFS_JSONTAPE__TEXT: {
            size_t n = (size_t)word[2];
            status = put_raw_number(e, bytes_at(r, (size_t)word[1], n), n);
            word += 3;
            if (status < 0) {
              struct refusal refused = {NULL, 0, depth};
              refusal_path(r, &refused, &e->path);
            }
            break;
          }
          default:
          luaL_error(L, "json: no such token");
        }
      }
      if (status < 0) return -1;
      if (f == NULL) continue;
      f->count++;
      f->keyed = false;
    }
  }
  return 0;
}

/* format(text, max_depth?, json5?, lone_surrogates?, hash_comments?,
 * duplicate_keys?, layout?, canonical?, width?): the value `text` holds,
 * read as `check` reads it, written again as RFC 8259 text, and "". Its
 * members keep the text's order, a key twice too, and its numbers their
 * text, in RFC 8259's form where JSON5 wrote another; laid out as
 * `encode` lays a value out by `layout` and `width`. With `canonical`, RFC 8785's form instead:
 * members sorted by their keys' UTF-16 code units, numbers as
 * ECMAScript writes the double each reads as, and no space. nil and a
 * message when the text does not read, or holds NaN or an infinity. */
static int json_format (lua_State *L) {
  struct reading r = reading_of(L, 2);
  r.text = luaL_checklstring(L, 1, &r.len);
  bool canonical = lua_toboolean(L, 8);
  int layout = canonical ? LAYOUT_COMPACT
                         : luaL_checkoption(L, 7, "compact", layouts);
  long long width = checked_width(L, 9);
  struct encoding e;
  memset(&e, 0, sizeof e);
  e.L = L;
  e.pretty = layout == LAYOUT_EXPANDED;
  e.canonical = canonical;
  e.max_depth = r.max_depth;
  lua_settop(L, 9);
  luaL_getmetatable(L, ARRAY_TYPE);
  r.array_index = lua_gettop(L);
  push_standins(&e);
  r.null_index = e.null_index;
  push_reader(&r);
  int reader = lua_gettop(L);
  if (!read_text(&r, canonical ? KEEP_ALL : KEEP_NONE)) {
    keep_reader(L, reader);
    return cosmic_refused_from_top(L);
  }
  int value = lua_gettop(L);
  e.guard = cosmic_guard_push(L, cosmic_free);
  /* The text written again is about as long as the text read, so its
   * room is made once rather than grown by doubling. A failed allocation
   * leaves the room to `grow`, which makes it or refuses for want of
   * memory. */
  e.p = cosmic_malloc(r.len + SCALAR_ROOM);
  if (e.p != NULL) {
    e.cap = r.len + SCALAR_ROOM;
    e.guard->resource = e.p;
  }
  int status = canonical ? put_value(&e, value, 0) : put_reading(&e, &r);
  keep_reader(L, reader);
  if (status < 0 ||
      (layout == LAYOUT_FRACTURED && lay_fractured(&e, width) < 0)) {
    lua_pushnil(L);
    if (e.path.len == 0 || e.out_of_memory) {
      lua_pushstring(L, e.failure);
    } else {
      lua_pushfstring(L, "%s at ", e.failure);
      push_path(L, &e.path);
      lua_concat(L, 2);
    }
    return 2;
  }
  lua_pushlstring(L, e.p, e.len);
  return cosmic_succeeded(L);
}

/* array(t?): marks `t` (a new table when absent) as a JSON array and
 * returns it; one that carries either array mark keeps its own. Raises
 * when `t` already has another metatable. */
static int json_array (lua_State *L) {
  if (lua_isnoneornil(L, 1)) {
    lua_settop(L, 0);
    lua_newtable(L);
  } else {
    luaL_checktype(L, 1, LUA_TTABLE);
    lua_settop(L, 1);
  }
  /* A table that carries either array mark keeps it. */
  if (array_mark(L, 1) != 0) return 1;
  luaL_argcheck(L, !lua_getmetatable(L, 1), 1,
                "the table already has another metatable");
  luaL_setmetatable(L, ARRAY_TYPE);
  return 1;
}

/* with_holes(t, holey): marks `t`, which has no metatable, as an array
 * that may have holes when `holey` is true and as an array otherwise,
 * and returns it. */
static int json_with_holes (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  int holey = lua_toboolean(L, 2);
  lua_settop(L, 1);
  luaL_setmetatable(L, holey ? HOLES_TYPE : ARRAY_TYPE);
  return 1;
}

/* Orders two integer keys, for qsort. */
static int compare_integers (const void *a, const void *b) {
  lua_Integer x = *(const lua_Integer *)a, y = *(const lua_Integer *)b;
  return (x > y) - (x < y);
}

/* The most keys listed with no allocation of room to sort them in. */
#define LISTED_ON_STACK 64

/* Pushes a new list of the keys of the table at `idx`, which holds `n`
 * keys and nothing else: its integer keys when `integers`, else its
 * string keys, either sorted (strings in byte order, as `encode` writes
 * an object's members). */
static void push_sorted_keys (lua_State *L, int idx, lua_Integer n,
                              int integers) {
  lua_createtable(L, n > INT_MAX ? INT_MAX : (int)n, 0);
  int out = lua_gettop(L);
  if (n == 0) return;
  if (integers) {
    lua_Integer *keys = lua_newuserdatauv(L, (size_t)n * sizeof *keys, 0);
    lua_Integer at = 0;
    lua_pushnil(L);
    while (lua_next(L, idx) != 0) {
      lua_pop(L, 1);
      if (lua_isinteger(L, -1) && at < n) keys[at++] = lua_tointeger(L, -1);
    }
    qsort(keys, (size_t)at, sizeof *keys, compare_integers);
    for (lua_Integer i = 0; i < at; i++) {
      lua_pushinteger(L, keys[i]);
      lua_rawseti(L, out, i + 1);
    }
    lua_pop(L, 1);
    return;
  }
  /* Each key is kept as it is met, so none is made again from its
   * bytes, and then set in its place by the sorted order: on the stack
   * for a few keys, else in a table. */
  int small = n <= LISTED_ON_STACK;
  struct sorted_key stacked[LISTED_ON_STACK];
  struct sorted_key *keys = stacked;
  int met = 0;
  if (small) {
    luaL_checkstack(L, LISTED_ON_STACK + 4, "JSON table scan");
  } else {
    keys = lua_newuserdatauv(L, 2 * (size_t)n * sizeof *keys, 0);
    lua_createtable(L, n > INT_MAX ? INT_MAX : (int)n, 0);
    met = lua_gettop(L);
  }
  lua_Integer at = 0;
  lua_pushnil(L);
  while (lua_next(L, idx) != 0) {
    lua_pop(L, 1);
    if (lua_type(L, -1) != LUA_TSTRING || at >= n) continue;
    struct sorted_key k;
    k.s = lua_tolstring(L, -1, &k.n);
    k.head = key_head(k.s, k.n);
    if (small) {
      /* The key stays below the copy that the next step takes. */
      lua_pushvalue(L, -1);
      k.at = 0;
      k.slot = lua_gettop(L) - 1;
      insert_key(keys, (size_t)at, k, false);
    } else {
      k.at = at + 1;
      k.slot = 0;
      lua_pushvalue(L, -1);
      lua_rawseti(L, met, k.at);
      keys[at] = k;
    }
    at++;
  }
  if (!small) keys = sort_keys(keys, keys + n, (size_t)at, false);
  for (lua_Integer i = 0; i < at; i++) {
    if (small) {
      lua_pushvalue(L, keys[i].slot);
    } else {
      lua_rawgeti(L, met, keys[i].at);
    }
    lua_rawseti(L, out, i + 1);
  }
  lua_settop(L, out);
}

/* classify(t, members, gaps): how the table `t` encodes, by the rules
 * put_table applies ("array", "object", "hole" or "mixed"), as
 * cosmic/json.tl's [`Json.layout`] documents it; a marked array is not
 * scanned. When `members` is true, also what a walk over it visits, the
 * keys and the extent, as [`Json.members`] documents them: a marked array
 * is then scanned, and `gaps` asks for its integer keys when it has a
 * gap. Like put_table, it reads the keys raw: a `__pairs` is not
 * walked. */
static int json_classify (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  int members = lua_toboolean(L, 2);
  int gaps = lua_toboolean(L, 3);
  lua_settop(L, 1);
  luaL_checkstack(L, 8, "JSON table scan");
  if (array_mark(L, 1) != 0) {
    lua_Integer count = 0, extent = 0;
    if (members) {
      lua_pushnil(L);
      while (lua_next(L, 1) != 0) {
        lua_pop(L, 1);
        if (!lua_isinteger(L, -1) || lua_tointeger(L, -1) < 1) goto mixed;
        lua_Integer k = lua_tointeger(L, -1);
        count++;
        if (k > extent) extent = k;
      }
    }
    lua_pushliteral(L, "array");
    if (!members) return 1;
    if (gaps && count != extent) {
      push_sorted_keys(L, 1, count, 1);
    } else {
      lua_createtable(L, 0, 0);
    }
    lua_pushinteger(L, extent);
    return 3;
  }
  lua_Integer strings = 0, numbers = 0, top = 0;
  lua_pushnil(L);
  while (lua_next(L, 1) != 0) {
    lua_pop(L, 1);
    if (lua_type(L, -1) == LUA_TSTRING) {
      strings++;
    } else if (lua_isinteger(L, -1) && lua_tointeger(L, -1) >= 1) {
      lua_Integer k = lua_tointeger(L, -1);
      numbers++;
      if (k > top) top = k;
    } else {
      goto mixed;
    }
  }
  if (strings > 0 && numbers > 0) goto mixed;
  /* `rawlen` is only some border, so as many keys as it says are the
   * integers 1 to it only when none lies past it. */
  if (numbers > 0 && (lua_Unsigned)numbers == lua_rawlen(L, 1) &&
      top == numbers) {
    lua_pushliteral(L, "array");
    if (!members) return 1;
    lua_createtable(L, 0, 0);
    lua_pushinteger(L, numbers);
    return 3;
  }
  if (numbers > 0) {
    lua_pushliteral(L, "hole");
  } else {
    lua_pushliteral(L, "object");
  }
  if (!members) return 1;
  push_sorted_keys(L, 1, numbers > 0 ? numbers : strings, numbers > 0);
  lua_pushinteger(L, 0);
  return 3;
  mixed:
  lua_settop(L, 1);
  lua_pushliteral(L, "mixed");
  if (!members) return 1;
  lua_createtable(L, 0, 0);
  lua_pushinteger(L, 0);
  return 3;
}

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
  int marked = array_mark(L, idx) != 0;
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
  /* same_kind_of's scan and array_mark, and a member of each side. */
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
static int json_same (lua_State *L) {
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

/* is_array(v): whether `v` is a table carrying either array mark. */
static int json_is_array (lua_State *L) {
  lua_pushboolean(L, lua_type(L, 1) == LUA_TTABLE && array_mark(L, 1) != 0);
  return 1;
}

/* holey(v): whether `v` is a table carrying the mark of an array that
 * may have holes, which `with_holes` sets. */
static int json_holey (lua_State *L) {
  lua_pushboolean(L, lua_type(L, 1) == LUA_TTABLE && array_mark(L, 1) == 2);
  return 1;
}

/* number(text): a big number whose text is `text`, which encode writes
 * as it is; nil and a message when `text` is not a JSON number
 * (RFC 8259: no `+`, no leading zero, digits around a point). */
static int json_number (lua_State *L) {
  size_t n;
  const char *s = luaL_checklstring(L, 1, &n);
  if (!is_json_number(s, n)) return cosmic_refused(L, "not a JSON number");
  push_big_number(L, s, n);
  lua_pushliteral(L, "");
  return 2;
}

/* as_number(v): `v` when it is a big number, else nil. */
static int json_as_number (lua_State *L) {
  if (luaL_testudata(L, 1, NUMBER_TYPE) == NULL) {
    lua_pushnil(L);
  } else {
    lua_settop(L, 1);
  }
  return 1;
}

/* compare_numbers(a, b): -1, 0 or 1 as `a` is below, equal to or above
 * `b`, each a Lua number or a big number; nil where one is anything else,
 * or NaN. */
static int json_compare_numbers (lua_State *L) {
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

/* The text of the big number at `idx`, on the stack. */
static int number_tostring (lua_State *L) {
  luaL_checkudata(L, 1, NUMBER_TYPE);
  lua_getiuservalue(L, 1, 1);
  return 1;
}

/* Two big numbers are equal when their texts are. */
static int number_eq (lua_State *L) {
  if (luaL_testudata(L, 1, NUMBER_TYPE) == NULL ||
      luaL_testudata(L, 2, NUMBER_TYPE) == NULL) {
    lua_pushboolean(L, 0);
    return 1;
  }
  lua_getiuservalue(L, 1, 1);
  lua_getiuservalue(L, 2, 1);
  lua_pushboolean(L, lua_rawequal(L, -1, -2));
  return 1;
}

static int null_tostring (lua_State *L) {
  lua_pushliteral(L, "null");
  return 1;
}

static const luaL_Reg module[] = {
  {"decode", json_decode},     {"decode_lines", json_decode_lines},
  {"encode", json_encode},
  {"check", json_check},       {"format", json_format},
  {"array", json_array},       {"is_array", json_is_array},
  {"holey", json_holey},
  {"with_holes", json_with_holes}, {"classify", json_classify},
  {"same", json_same},
  {"number", json_number},     {"as_number", json_as_number},
  {"compare_numbers", json_compare_numbers},
  {NULL, NULL},
};

int cosmic_open_json (lua_State *L) {
  luaL_newmetatable(L, ARRAY_TYPE);
  lua_pop(L, 1);

  luaL_newmetatable(L, HOLES_TYPE);
  lua_pop(L, 1);

  luaL_newmetatable(L, NUMBER_TYPE);
  lua_pushcfunction(L, number_tostring);
  lua_setfield(L, -2, "__tostring");
  lua_pushcfunction(L, number_eq);
  lua_setfield(L, -2, "__eq");
  lua_pushboolean(L, 0);
  lua_setfield(L, -2, "__metatable");
  lua_pop(L, 1);

  lua_newuserdatauv(L, 0, 0);
  luaL_newmetatable(L, NULL_TYPE);
  lua_pushcfunction(L, null_tostring);
  lua_setfield(L, -2, "__tostring");
  lua_pushboolean(L, 0);
  lua_setfield(L, -2, "__metatable");
  lua_setmetatable(L, -2);
  lua_pushvalue(L, -1);
  lua_setfield(L, LUA_REGISTRYINDEX, NULL_KEY);

  luaL_newlib(L, module);
  lua_insert(L, -2);
  lua_setfield(L, -2, "null");
  lua_pushinteger(L, DEFAULT_DEPTH);
  lua_setfield(L, -2, "default_depth");
  lua_pushinteger(L, MAX_DEPTH);
  lua_setfield(L, -2, "depth_limit");
  return 1;
}
