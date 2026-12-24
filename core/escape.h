/* A string with some of its bytes written as character references, for
 * core/html.c and core/xml.c: each kind of text gives a table of its
 * references and a vector test for the bytes that have one.
 *
 * The answer's size is counted first and the answer written once. In the
 * 32 bytes a vector step holds, a block with nothing to escape is copied
 * whole, and any other goes a byte at a time through the table with no
 * branch on the byte, since what text escapes comes too irregularly for a
 * branch to be foreseen. Markup with nine references in 40 bytes runs at
 * about 1 GB/s so; adding each run and each reference to a luaL_Buffer in
 * turn runs at a sixth of that. */

#ifndef COSMIC_ESCAPE_H
#define COSMIC_ESCAPE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "bytes.h"
#include "check.h"
#include "lauxlib.h"

/* What a byte is written as: the reference `&` and `rest`, which is `extra`
 * bytes longer than the byte, or, where all is 0, the byte itself. `first`
 * is `&` XORed with the byte, so the byte XORed into an entry begins either
 * form. */
struct cosmic_reference {
  uint8_t first;
  char rest[6];
  uint8_t extra;
};

/* The entry that writes the byte `c` as `&` and `text`, at most 6 bytes. */
#define COSMIC_REFERENCE(c, text) [c] = { (uint8_t)('&' ^ (c)), text, sizeof(text) - 1 }

/* An entry is read and written as one word, whose low byte is its first. */
_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "a reference is read as a little-endian word");

/* Whether any byte of a block may have a reference in the table given with
 * it. One it misses is written as it is. */
typedef bool cosmic_escape_test (cosmic_bytes32 x);

/* How many bytes the references of `table` add to the `n` bytes at `p`. */
static inline size_t cosmic_escape_extra (const struct cosmic_reference table[256], const unsigned char *p, size_t n) {
  size_t extra = 0;
  for (size_t i = 0; i < n; i++) extra += table[p[i]].extra;
  return extra;
}

/* Writes the `n` bytes at `p` to `out` as `table` has them, and returns
 * where they end. Up to 7 bytes past that are written too. */
static inline char *cosmic_escape_bytes (const struct cosmic_reference table[256], const unsigned char *p, size_t n,
                                         char *out) {
  for (size_t i = 0; i < n; i++) {
    uint64_t word;
    memcpy(&word, &table[p[i]], sizeof word);
    word ^= p[i];
    memcpy(out, &word, sizeof word);
    out += 1 + (word >> 56);
  }
  return out;
}

/* Pushes the string at the absolute `index` with each byte `table` has a
 * reference for written as it. A string with none is its own escape. */
static inline void cosmic_push_escaped (lua_State *L, int index, const struct cosmic_reference table[256],
                                        cosmic_escape_test *any) {
  size_t len;
  const unsigned char *p = (const unsigned char *)lua_tolstring(L, index, &len);
  uint64_t extra = 0;
  size_t i = 0;
  for (; len - i >= sizeof(cosmic_bytes32); i += sizeof(cosmic_bytes32)) {
    cosmic_bytes32 x;
    memcpy(&x, p + i, sizeof x);
    if (any(x)) extra += cosmic_escape_extra(table, p + i, sizeof x);
  }
  extra += cosmic_escape_extra(table, p + i, len - i);
  if (extra == 0) {
    lua_pushvalue(L, index);
    return;
  }
  /* A byte adds 5 at most, so no string in memory is long enough for the
   * 64 bits of this sum to wrap. */
  luaL_Buffer b;
  char *start = luaL_buffinitsize(L, &b, cosmic_size(len + extra + sizeof table[0] - 1));
  char *out = start;
  for (i = 0; len - i >= sizeof(cosmic_bytes32); i += sizeof(cosmic_bytes32)) {
    cosmic_bytes32 x;
    memcpy(&x, p + i, sizeof x);
    if (any(x)) {
      out = cosmic_escape_bytes(table, p + i, sizeof x, out);
    } else {
      memcpy(out, &x, sizeof x);
      out += sizeof x;
    }
  }
  out = cosmic_escape_bytes(table, p + i, len - i, out);
  luaL_pushresultsize(&b, (size_t)(out - start));
}

#endif
