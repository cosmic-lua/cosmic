/* What the files of `cosmic.json` share: the marks of a table, the limits,
 * and the JSON text being written. */

#ifndef COSMIC_JSON_TEXT_H
#define COSMIC_JSON_TEXT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

#include "guard.h"
#include "json_path.h"
#include "lua.h"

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

/* The array mark the table at `idx` carries: 1 for the array mark, 2 for
 * that of an array that may have holes, 0 for neither. */
int cosmic_json_array_mark (lua_State *L, int idx);

/* The JSON text being written. */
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
static inline int cosmic_json_refuse (struct encoding *e, const char *why) {
  snprintf(e->failure, sizeof e->failure, "%s", why);
  return -1;
}

/* Records that there was no memory for the text, and returns -1. */
static inline int cosmic_json_refuse_memory (struct encoding *e) {
  e->out_of_memory = 1;
  return cosmic_json_refuse(e, "out of memory");
}

/* The text's room made larger, for `n` bytes more. */
int cosmic_json_grow (struct encoding *e, size_t n);

/* Sees to it that `n` bytes, 1 or more, may be written at `e->p + e->len`. */
static inline int make_room (struct encoding *e, size_t n) {
  return n <= e->cap - e->len ? 0 : cosmic_json_grow(e, n);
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

/* Lays out `e`'s text, compact JSON, as FracturedJson does, in lines of
 * `width` characters where its values allow, and puts the laid-out text
 * in `e` in its place. Pushes three guards. */
int cosmic_json_lay_fractured (struct encoding *e, long long width);

/* `same` and `compare_numbers` of the table that json.c opens. */
int cosmic_json_same (lua_State *L);
int cosmic_json_compare_numbers (lua_State *L);

#endif
