/* The JSON Pointer that says where in a value a failure is. */

#include "json_path.h"

#include <stdio.h>
#include <string.h>

#include "lauxlib.h"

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
void cosmic_json_prepend_index (struct path *p, size_t i) {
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
void cosmic_json_prepend_key (struct path *p, const char *s, size_t n) {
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
void cosmic_json_push_path (lua_State *L, const struct path *p) {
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
