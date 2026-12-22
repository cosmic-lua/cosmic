#include "html.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "bytes.h"
#include "chars.h"
#include "lauxlib.h"

#define SAFE_HTML_TYPE "cosmic.html.SafeHtml"
#define SAFE_ATTR_TYPE "cosmic.html.SafeAttr"
#define SAFE_URL_TYPE "cosmic.html.SafeUrl"
#define SAFE_URL_PART_TYPE "cosmic.html.SafeUrlPart"
#define SAFE_RESOURCE_URL_TYPE "cosmic.html.SafeResourceUrl"
#define SAFE_JSON_TYPE "cosmic.html.SafeJson"
#define SAFE_SELECTOR_TYPE "cosmic.html.SafeSelector"
#define SAFE_TRIGGER_TYPE "cosmic.html.SafeTrigger"

/* Every type of safe value, for what is asked of them all. */
static const char *const safe_types[] = {
  SAFE_HTML_TYPE, SAFE_ATTR_TYPE, SAFE_URL_TYPE, SAFE_URL_PART_TYPE,
  SAFE_RESOURCE_URL_TYPE, SAFE_JSON_TYPE, SAFE_SELECTOR_TYPE, SAFE_TRIGGER_TYPE,
};

/* A safe value is a userdata with no memory of its own whose one user
 * value is the string: the string is Lua's, so `raw` hands it back
 * without a copy, `concat` appends it as it is, and the collector owns
 * it with nothing for a finalizer to release. The metatable has a name
 * and nothing else, so no operator reaches the string: a leak is a call
 * to `raw`. */

/* Pops the string on top of the stack into a new safe value of
 * `type_name` and leaves that on top. */
static void wrap (lua_State *L, const char *type_name) {
  lua_newuserdatauv(L, 0, 1);
  lua_insert(L, -2);
  lua_setiuservalue(L, -2, 1);
  luaL_setmetatable(L, type_name);
}

/* Pushes the string of the safe value at `index`, which must be one of
 * `type_name`. */
static void push_string_of (lua_State *L, int index, const char *type_name) {
  luaL_checkudata(L, index, type_name);
  lua_getiuservalue(L, index, 1);
}

static const char *text_entity (unsigned char c) {
  switch (c) {
    case '&': return "&amp;";
    case '<': return "&lt;";
    case '>': return "&gt;";
    case '"': return "&quot;";
    case '\'': return "&#39;";
    default: return NULL;
  }
}

/* Whether `escape_attr` writes `c` as a reference: the five `escape`
 * makes entities, the backtick, and the C0 controls and DEL.
 *
 * In a double-quoted attribute value (HTML, "Attribute value
 * (double-quoted) state") only `"` ends the value and only `&` opens a
 * character reference; NUL is a parse error read as U+FFFD. The
 * single-quoted state is the same with `'`. So `&`, `"` and `'` are what
 * keep the value inside its quotes, in either. `<` and `>` end nothing
 * there and are escaped so the text is also safe where a reader takes it
 * for markup, and the backtick because old Internet Explorer took it for
 * a quote. A control is a reference so the value reads back as it was:
 * the input stream turns a literal CR into LF, and a literal NUL is a
 * parse error, while `&#13;` and `&#0;` are read as a reference is
 * (`&#0;` as U+FFFD, as the literal would be). */
static bool attr_escaped (unsigned char c) {
  return text_entity(c) != NULL || c == '`' || c < 0x20 || c == 0x7f;
}

/* Whether any of the 32 bytes in `x` is one `escape` writes as an entity,
 * or, with `attr`, one [`attr_escaped`] names. */
static bool any_escaped (cosmic_bytes32 x, bool attr) {
  cosmic_bytes32 hit = (cosmic_bytes32)(x == '&') | (cosmic_bytes32)(x == '<') |
                       (cosmic_bytes32)(x == '>') | (cosmic_bytes32)(x == '"') |
                       (cosmic_bytes32)(x == '\'');
  if (attr) hit |= (cosmic_bytes32)(x == '`') | (cosmic_bytes32)(x < 0x20) | (cosmic_bytes32)(x == 0x7f);
  return __builtin_reduce_or(hit) != 0;
}

/* The place of the first byte of s[0..n) that `escape` writes as an
 * entity, or with `attr` that [`attr_escaped`] names, or `n` where none
 * is. Plain text is passed 32 bytes a step, as cosmic_find_byte
 * (core/bytes.h) passes it; the step that holds one is read a byte at a
 * time. */
static size_t first_escaped (const char *s, size_t n, bool attr) {
  const unsigned char *p = (const unsigned char *)s;
  size_t i = 0;
  while (n - i >= 32) {
    cosmic_bytes32 x;
    memcpy(&x, p + i, sizeof x);
    if (any_escaped(x, attr)) break;
    i += 32;
  }
  for (; i < n; i++) {
    if (attr ? attr_escaped(p[i]) : text_entity(p[i]) != NULL) return i;
  }
  return n;
}

/* Pushes the string at the absolute `index` escaped as `escape` does: the
 * five characters that can end or open markup in text or in a quoted
 * attribute value. Nothing else changes, so any byte of UTF-8 passes
 * through as it came. A string with none of them is its own escape. */
static void push_text_escaped (lua_State *L, int index) {
  size_t len;
  const char *s = lua_tolstring(L, index, &len);
  size_t i = first_escaped(s, len, false);
  if (i == len) {
    lua_pushvalue(L, index);
    return;
  }
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  size_t kept = 0;
  while (i < len) {
    luaL_addlstring(&b, s + kept, i - kept);
    luaL_addstring(&b, text_entity((unsigned char)s[i]));
    kept = i + 1;
    i = kept + first_escaped(s + kept, len - kept, false);
  }
  luaL_addlstring(&b, s + kept, len - kept);
  luaL_pushresult(&b);
}

/* `escape`: see [`push_text_escaped`]. */
static int html_escape (lua_State *L) {
  luaL_checkstring(L, 1);
  push_text_escaped(L, 1);
  wrap(L, SAFE_HTML_TYPE);
  return 1;
}

static bool is_ascii_alphanumeric (unsigned char c) {
  return (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') ||
         (c >= 'a' && c <= 'z');
}

/* Pushes the string at the absolute `index` escaped as `escape_attr` does:
 * each byte [`attr_escaped`] names as a
 * reference, `&amp;`, `&quot;`, `&#39;`, `&lt;` and `&gt;` for the five
 * `escape` writes and a decimal one (`&#96;`, `&#9;`) for the rest. Every
 * other byte passes: a space, `/`, `:`, `=` and `?` mean nothing in a
 * quoted value, so a URL reads as it is. The value a browser reads back
 * is the string, byte for byte.
 *
 * It is for quoted values only. In an unquoted one a space or a `>` ends
 * the value, and an empty result leaves no value, so the next attribute
 * is read as its value. [`cosmic.template`] refuses a slot there.
 *
 * A byte of 0x80 or more passes through. A reference per byte would be
 * wrong: the bytes of one UTF-8 character are not code points, and
 * `&#195;&#169;` reads as two Latin-1 characters, not the "e acute" the
 * two bytes make. And no byte of 0x80 or more is a delimiter in any
 * attribute syntax. The cost is the page's encoding: the markup is
 * UTF-8, as a template's is. Bytes that are not UTF-8 pass as they are,
 * and a browser reads each as U+FFFD. `+`, `-` and `~` pass too, so a
 * page read as UTF-7 or HZ could find a `<` in them, as it could in
 * `escape`'s text: a page here is UTF-8, and the HTML standard forbids
 * UTF-7 to a browser. */
static void push_attr_escaped (lua_State *L, int index) {
  size_t len;
  const char *s = lua_tolstring(L, index, &len);
  size_t first = first_escaped(s, len, true);
  if (first == len) {
    lua_pushvalue(L, index);
    return;
  }
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  size_t kept = 0;
  for (size_t i = first; i < len; i = kept + first_escaped(s + kept, len - kept, true)) {
    unsigned char c = (unsigned char)s[i];
    luaL_addlstring(&b, s + kept, i - kept);
    const char *entity = text_entity(c);
    if (entity != NULL) {
      luaL_addstring(&b, entity);
    } else {
      /* "&#" and up to three digits and ";": the longest, "&#127;",
       * is six bytes. */
      char *at = luaL_prepbuffsize(&b, 8);
      char digits[3];
      int count = 0;
      for (unsigned v = c; v > 0; v /= 10) {
        digits[count++] = (char)('0' + v % 10);
      }
      size_t n = 0;
      at[n++] = '&';
      at[n++] = '#';
      if (count == 0) {
        at[n++] = '0';
      }
      while (count > 0) {
        at[n++] = digits[--count];
      }
      at[n++] = ';';
      luaL_addsize(&b, n);
    }
    kept = i + 1;
  }
  luaL_addlstring(&b, s + kept, len - kept);
  luaL_pushresult(&b);
}

/* `escape_attr`: see [`push_attr_escaped`]. */
static int html_escape_attr (lua_State *L) {
  luaL_checkstring(L, 1);
  push_attr_escaped(L, 1);
  wrap(L, SAFE_ATTR_TYPE);
  return 1;
}

static bool is_ascii_alpha (unsigned char c) {
  return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
}

static bool is_slash (unsigned char c) {
  return c == '/' || c == '\\';
}

/* Whether the `len` bytes at `s` are `word`, a lower-case string, in any
 * case. ASCII only: a byte of 0x80 or more never folds to a letter. */
static bool equals_ignoring_case (const char *s, size_t len,
                                  const char *word) {
  if (strlen(word) != len) {
    return false;
  }
  for (size_t i = 0; i < len; i++) {
    unsigned char c = (unsigned char)s[i];
    if (c >= 'A' && c <= 'Z') {
      c = (unsigned char)(c - 'A' + 'a');
    }
    if (c != (unsigned char)word[i]) {
      return false;
    }
  }
  return true;
}

/* Whether `href` lets the `len` bytes at `s` through, with `schemes`
 * (lower case, ended by NULL) the schemes it allows. Browsers drop
 * leading and trailing C0 controls and spaces, and every tab, newline and
 * carriage return, before they read a scheme, so a text with a control
 * byte, a DEL, or a space at either end is refused rather than read as
 * the browser would. What is left is read as a browser reads it:
 *
 * - a colon before the first `/`, `?` or `#` makes what precedes it the
 *   scheme, which must be a letter and then letters, digits, `+`, `-` or
 *   `.`, and be one of `schemes` in any case. A colon there after
 *   anything else is refused, not read as a relative path as a browser
 *   would read `%6Aavascript:` or `1a:`: another reader of the URL may
 *   take it for a scheme;
 * - with no scheme, the text is a relative reference, refused only when
 *   it begins with two of `/` and `\`, which a browser reads as a host
 *   (`//h`, `\\h`, `/\h`, `\/h`). */
static bool url_allowed (const char *s, size_t len,
                         const char *const *schemes) {
  if (len > 0 && (s[0] == ' ' || s[len - 1] == ' ')) {
    return false;
  }
  for (size_t i = 0; i < len; i++) {
    unsigned char c = (unsigned char)s[i];
    if (c < 0x20 || c == 0x7f) {
      return false;
    }
  }
  size_t colon = 0;
  while (colon < len && s[colon] != ':' && s[colon] != '/' &&
         s[colon] != '?' && s[colon] != '#') {
    colon++;
  }
  if (colon < len && s[colon] == ':') {
    if (!is_ascii_alpha((unsigned char)s[0])) {
      return false;
    }
    for (size_t i = 1; i < colon; i++) {
      unsigned char c = (unsigned char)s[i];
      if (!is_ascii_alphanumeric(c) && c != '+' && c != '-' && c != '.') {
        return false;
      }
    }
    for (; *schemes != NULL; schemes++) {
      if (equals_ignoring_case(s, colon, *schemes)) {
        return true;
      }
    }
    return false;
  }
  return !(len >= 2 && is_slash((unsigned char)s[0]) &&
           is_slash((unsigned char)s[1]));
}

/* The schemes `href` allows, and the none that `local_href` does. */
static const char *const web_schemes[] = { "http", "https", "mailto", NULL };
static const char *const no_schemes[] = { NULL };

/* Pushes the string at the absolute `index` when [`url_allowed`] with
 * `schemes`, else `about:invalid`. The text is not attribute-escaped: a
 * SafeUrl is a URL, and the page escapes it where it puts it in an
 * attribute. */
static void push_allowed_url (lua_State *L, int index,
                              const char *const *schemes) {
  size_t len;
  const char *s = lua_tolstring(L, index, &len);
  if (url_allowed(s, len, schemes)) {
    lua_pushvalue(L, index);
  } else {
    lua_pushliteral(L, "about:invalid");
  }
}

/* `href`: a whole URL from data, http, https or mailto or relative. */
static int html_href (lua_State *L) {
  luaL_checkstring(L, 1);
  push_allowed_url(L, 1, web_schemes);
  wrap(L, SAFE_URL_TYPE);
  return 1;
}

/* `local_href`: a relative reference only, so no scheme at all. */
static int html_local_href (lua_State *L) {
  luaL_checkstring(L, 1);
  push_allowed_url(L, 1, no_schemes);
  wrap(L, SAFE_URL_TYPE);
  return 1;
}

static int html_trust_url (lua_State *L) {
  luaL_checktype(L, 1, LUA_TSTRING);
  lua_settop(L, 1);
  wrap(L, SAFE_URL_TYPE);
  return 1;
}

static int html_raw_url (lua_State *L) {
  push_string_of(L, 1, SAFE_URL_TYPE);
  return 1;
}

/* `trust_resource_url`: a URL the page loads and runs or styles itself
 * by (a script's src, a stylesheet's href). Only this door makes one, and
 * it checks nothing: no allowlist can say a resource is the program's. */
static int html_trust_resource_url (lua_State *L) {
  luaL_checktype(L, 1, LUA_TSTRING);
  lua_settop(L, 1);
  wrap(L, SAFE_RESOURCE_URL_TYPE);
  return 1;
}

static int html_raw_resource_url (lua_State *L) {
  push_string_of(L, 1, SAFE_RESOURCE_URL_TYPE);
  return 1;
}

/* `trust` and `trust_attr`: the string is taken as already safe. The
 * only door that does not escape, kept apart in name so a review can
 * find every use. */
static int html_trust (lua_State *L) {
  luaL_checktype(L, 1, LUA_TSTRING);
  lua_settop(L, 1);
  wrap(L, SAFE_HTML_TYPE);
  return 1;
}

static int html_trust_attr (lua_State *L) {
  luaL_checktype(L, 1, LUA_TSTRING);
  lua_settop(L, 1);
  wrap(L, SAFE_ATTR_TYPE);
  return 1;
}

/* `raw` and `raw_attr`: the string of a SafeHtml, or of a SafeAttr,
 * the only way back to one. Each refuses the other's type. */
static int html_raw (lua_State *L) {
  push_string_of(L, 1, SAFE_HTML_TYPE);
  return 1;
}

static int html_raw_attr (lua_State *L) {
  push_string_of(L, 1, SAFE_ATTR_TYPE);
  return 1;
}

/* The length of the sequence at `index`, which raises, naming `what`, for
 * a table that is no sequence. A sequence has the keys 1 to its length
 * and no others; `#` of a table with a hole may name either border, so
 * one is refused. */
static lua_Unsigned check_sequence (lua_State *L, int index,
                                    const char *what) {
  luaL_checktype(L, index, LUA_TTABLE);
  lua_Unsigned count = lua_rawlen(L, index);
  lua_Unsigned keys = 0;
  lua_pushnil(L);
  while (lua_next(L, index) != 0) {
    lua_pop(L, 1);
    if (!lua_isinteger(L, -1) || lua_tointeger(L, -1) < 1 ||
        (lua_Unsigned)lua_tointeger(L, -1) > count) {
      luaL_error(L, "html: %s is not a sequence", what);
      return 0;
    }
    keys++;
  }
  if (keys != count) {
    luaL_error(L, "html: %s is not a sequence", what);
    return 0;
  }
  return count;
}

/* `concat`: the strings of a sequence of SafeHtml, one after another, in
 * one buffer. A table that is no sequence raises, as does an element
 * that is not a SafeHtml (a SafeAttr is not one), naming its place.
 * Elements are read raw: a `__index` or
 * `__len` of the list is not consulted. */
static int html_concat (lua_State *L) {
  lua_Unsigned count = check_sequence(L, 1, "parts");
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  for (lua_Unsigned i = 1; i <= count; i++) {
    lua_rawgeti(L, 1, (lua_Integer)i);
    if (luaL_testudata(L, -1, SAFE_HTML_TYPE) == NULL) {
      return luaL_error(L, "html: element %I is not a SafeHtml",
                        (lua_Integer)i);
    }
    lua_getiuservalue(L, -1, 1);
    lua_remove(L, -2);
    luaL_addvalue(&b);
  }
  luaL_pushresult(&b);
  wrap(L, SAFE_HTML_TYPE);
  return 1;
}

/* Pushes the string at the absolute `index` with every byte but the
 * unreserved ones (`A-Z a-z 0-9 - . _ ~`) written as `%` and two
 * uppercase hex digits, as [`Url.escape`] writes them. A string with none
 * is its own escape. With `dot_rule`, a string that is exactly `.` or
 * `..` is written `%252E` or `%252E%252E`: a browser takes a path
 * segment of `.`, `..` or their `%2e` spellings for a dot segment, so no
 * spelling of the dots can stand for the value, and the percent sign
 * itself is escaped to make a segment that names no one. */
static void push_url_escaped (lua_State *L, int index, bool dot_rule) {
  size_t len;
  const char *s = lua_tolstring(L, index, &len);
  if (dot_rule && len > 0 && len <= 2 && s[len - 1] == '.' &&
      (len == 1 || s[0] == '.')) {
    lua_pushstring(L, len == 1 ? "%252E" : "%252E%252E");
    return;
  }
  bool plain = true;
  for (size_t i = 0; plain && i < len; i++) {
    plain = cosmic_uri_plain((unsigned char)s[i], false);
  }
  if (plain) {
    lua_pushvalue(L, index);
    return;
  }
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  size_t kept = 0;
  for (size_t i = 0; i < len; i++) {
    unsigned char c = (unsigned char)s[i];
    if (cosmic_uri_plain(c, false)) {
      continue;
    }
    luaL_addlstring(&b, s + kept, i - kept);
    char escape[3];
    cosmic_percent_escape(c, escape);
    luaL_addlstring(&b, escape, sizeof escape);
    kept = i + 1;
  }
  luaL_addlstring(&b, s + kept, len - kept);
  luaL_pushresult(&b);
}

/* Leaves argument 1, a string or a number, as a string in slot 1. */
static void check_text (lua_State *L) {
  int kind = lua_type(L, 1);
  if (kind != LUA_TSTRING && kind != LUA_TNUMBER) {
    luaL_typeerror(L, 1, "string or number");
  }
  lua_settop(L, 1);
  lua_tolstring(L, 1, NULL);
}

/* `url_part`: one piece of a URL (a path segment, a query name or value,
 * a fragment) from data; see [`push_url_escaped`]. */
static int html_url_part (lua_State *L) {
  check_text(L);
  push_url_escaped(L, 1, true);
  wrap(L, SAFE_URL_PART_TYPE);
  return 1;
}

/* `url_query`: `name=value` pairs joined by `&`, in order, each name and
 * value escaped as a part but for the dot rule, which is about path
 * segments. For a pair that is not two strings it returns `nil` and why. */
static int html_url_query (lua_State *L) {
  lua_Unsigned count = check_sequence(L, 1, "pairs");
  for (lua_Unsigned i = 1; i <= count; i++) {
    lua_rawgeti(L, 1, (lua_Integer)i);
    bool pair = lua_type(L, -1) == LUA_TTABLE && lua_rawlen(L, -1) == 2;
    if (pair) {
      lua_rawgeti(L, -1, 1);
      lua_rawgeti(L, -2, 2);
      pair = lua_type(L, -2) == LUA_TSTRING && lua_type(L, -1) == LUA_TSTRING;
      lua_pop(L, 2);
    }
    if (!pair) {
      lua_pushnil(L);
      lua_pushfstring(L, "html: pair %I is not two strings", (lua_Integer)i);
      return 2;
    }
    lua_pop(L, 1);
  }
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  for (lua_Unsigned i = 1; i <= count; i++) {
    for (int half = 1; half <= 2; half++) {
      if (half == 2) {
        luaL_addchar(&b, '=');
      } else if (i > 1) {
        luaL_addchar(&b, '&');
      }
      lua_rawgeti(L, 1, (lua_Integer)i);
      lua_rawgeti(L, -1, half);
      push_url_escaped(L, lua_gettop(L), false);
      lua_remove(L, -3);
      lua_remove(L, -2);
      luaL_addvalue(&b);
    }
  }
  luaL_pushresult(&b);
  wrap(L, SAFE_URL_PART_TYPE);
  return 1;
}

static int html_raw_url_part (lua_State *L) {
  push_string_of(L, 1, SAFE_URL_PART_TYPE);
  return 1;
}

static bool is_ascii_digit (unsigned char c) {
  return c >= '0' && c <= '9';
}

/* Adds `\` and the code point `c` in lowercase hex and a space, as CSS
 * reads a character it must escape. */
static void add_css_escape (luaL_Buffer *b, uint32_t c) {
  static const char hex[] = "0123456789abcdef";
  luaL_addchar(b, '\\');
  bool started = false;
  for (int shift = 20; shift >= 0; shift -= 4) {
    unsigned digit = (c >> shift) & 15;
    if (digit != 0 || started || shift == 0) {
      luaL_addchar(b, hex[digit]);
      started = true;
    }
  }
  luaL_addchar(b, ' ');
}

/* The length of the UTF-8 of a space that JavaScript's `trim` takes off
 * (a Zs character or U+FEFF; U+180E, a Zs character in old engines, too)
 * or of a line or paragraph separator, at byte `i` of the `len` bytes at
 * `s`, with its code point in `*cp`; 0 where there is none. htmx trims
 * each piece of a selector it splits (querySelectorAllExt, hx-sync,
 * hx-select-oob): such a character at the end of a slot would be taken
 * off, and the selector would name a shorter identifier. */
static size_t css_js_space (const char *s, size_t len, size_t i, uint32_t *cp) {
  const unsigned char *u = (const unsigned char *)s + i;
  size_t left = len - i;
  if (left >= 2 && u[0] == 0xc2 && u[1] == 0xa0) {
    *cp = 0xa0;
    return 2;
  }
  if (left < 3) return 0;
  uint32_t c = ((uint32_t)(u[0] & 0x0f) << 12) | ((uint32_t)(u[1] & 0x3f) << 6) | (u[2] & 0x3f);
  if ((u[0] & 0xf0) != 0xe0 || (u[1] & 0xc0) != 0x80 || (u[2] & 0xc0) != 0x80) return 0;
  bool space = c == 0x1680 || c == 0x180e || (c >= 0x2000 && c <= 0x200a) || c == 0x2028 ||
               c == 0x2029 || c == 0x202f || c == 0x205f || c == 0x3000 || c == 0xfeff;
  if (!space) return 0;
  *cp = c;
  return 3;
}

/* Whether `escape_css_attr` keeps byte `i` of the `len` bytes at `s` as
 * it is: a byte of 0x80 or more, `_`, a `-` that is not the whole
 * string, and a letter or digit but for a digit that leads the
 * identifier (first, or after a leading `-`). */
static bool css_kept (const char *s, size_t len, size_t i) {
  unsigned char c = (unsigned char)s[i];
  bool leads_identifier = i == 0 || (i == 1 && s[0] == '-');
  return c >= 0x80 || c == '_' || (c == '-' && len > 1) ||
         (is_ascii_alphanumeric(c) && !(is_ascii_digit(c) && leads_identifier));
}

/* Pushes `CSS.escape` of the string at the absolute `index`, so the result goes in a
 * quoted attribute as it is. What [`css_kept`] names passes but for a
 * space [`css_js_space`] names, which is a hex escape; NUL is U+FFFD,
 * and every other ASCII byte is a hex escape. Where `CSS.escape`
 * writes a backslash and the character (`\-`, `\ `, `\.`) this writes
 * the hex form, which a CSS parser reads as the same character and which
 * needs no rule for where the character stands. The escape ends in a
 * space, so a literal space after the slot is a second space and stays a
 * combinator. htmx cuts a selector at `,` and `:` without reading its
 * strings or escapes. This writes both bytes in hex, and cosmic.template
 * refuses a slot whose own string or identifier has either before it,
 * unless a later `#` or `.` begins an identifier. htmx trims each piece,
 * which may take the escape's own space off at the end of a piece; CSS
 * reads an escape that ends the text as whole.
 * The slot may be mid-identifier, where escaping a leading digit does no
 * harm, or inside a quoted CSS string, where an escape is read by the same
 * rule and no quote, backslash or newline is left to end the string.
 *
 * The result holds only letters, digits, `-`, `_`, `\`, spaces and bytes
 * of 0x80 or more, none of which [`attr_escaped`] names, so it is its own
 * `escape_attr` and needs no attribute escaping of its own. */
static void push_css_escaped (lua_State *L, int index) {
  size_t len;
  const char *s = lua_tolstring(L, index, &len);
  bool plain = true;
  for (size_t i = 0; plain && i < len; i++) {
    uint32_t cp;
    plain = css_kept(s, len, i) && css_js_space(s, len, i, &cp) == 0;
  }
  if (plain) {
    lua_pushvalue(L, index);
    return;
  }
  luaL_Buffer b;
  luaL_buffinit(L, &b);
  for (size_t i = 0; i < len; i++) {
    unsigned char c = (unsigned char)s[i];
    uint32_t cp;
    size_t spaced = css_js_space(s, len, i, &cp);
    if (spaced > 0) {
      add_css_escape(&b, cp);
      i += spaced - 1;
    } else if (css_kept(s, len, i)) {
      luaL_addchar(&b, (char)c);
    } else if (c == 0) {
      luaL_addstring(&b, "\xef\xbf\xbd");
    } else {
      add_css_escape(&b, c);
    }
  }
  luaL_pushresult(&b);
}

/* `escape_css_attr`: see [`push_css_escaped`]. */
static int html_escape_css_attr (lua_State *L) {
  check_text(L);
  push_css_escaped(L, 1);
  wrap(L, SAFE_ATTR_TYPE);
  return 1;
}

/* `trust_selector`: the string is taken as a selector the program wrote. */
static int html_trust_selector (lua_State *L) {
  luaL_checktype(L, 1, LUA_TSTRING);
  lua_settop(L, 1);
  wrap(L, SAFE_SELECTOR_TYPE);
  return 1;
}

static int html_raw_selector (lua_State *L) {
  push_string_of(L, 1, SAFE_SELECTOR_TYPE);
  return 1;
}

/* `trust_trigger` is the one door that takes text as an htmx trigger
 * unchecked: [`Htmx.trigger`] writes the text it gives it, and cosmic.html
 * does not offer it. */
static int html_trust_trigger (lua_State *L) {
  luaL_checktype(L, 1, LUA_TSTRING);
  lua_settop(L, 1);
  wrap(L, SAFE_TRIGGER_TYPE);
  return 1;
}

static int html_raw_trigger (lua_State *L) {
  push_string_of(L, 1, SAFE_TRIGGER_TYPE);
  return 1;
}

/* `trust_json` is the one door that takes text as JSON unchecked. The
 * module's wrapper checks the text before it calls it and does not offer
 * it. */
static int html_trust_json (lua_State *L) {
  luaL_checktype(L, 1, LUA_TSTRING);
  lua_settop(L, 1);
  wrap(L, SAFE_JSON_TYPE);
  return 1;
}

static int html_raw_json (lua_State *L) {
  push_string_of(L, 1, SAFE_JSON_TYPE);
  return 1;
}

/* `filled`: what a template's `{{if}}` and `{{with}}` hold of. nil,
 * false, "", a safe value whose string is "" and a table with no key are
 * not filled; anything else is, 0 among them. A table's metamethods are
 * not asked. */
static int html_filled (lua_State *L) {
  luaL_checkany(L, 1);
  int type = lua_type(L, 1);
  bool filled = true;
  if (type == LUA_TNIL) {
    filled = false;
  } else if (type == LUA_TBOOLEAN) {
    filled = lua_toboolean(L, 1);
  } else if (type == LUA_TSTRING) {
    filled = lua_rawlen(L, 1) > 0;
  } else if (type == LUA_TTABLE) {
    lua_pushnil(L);
    filled = lua_next(L, 1) != 0;
  } else if (type == LUA_TUSERDATA) {
    /* A safe value of this module is empty when its string is. */
    for (size_t i = 0; i < sizeof safe_types / sizeof *safe_types; i++) {
      if (luaL_testudata(L, 1, safe_types[i]) != NULL) {
        lua_getiuservalue(L, 1, 1);
        filled = lua_rawlen(L, -1) > 0;
        break;
      }
    }
  }
  lua_pushboolean(L, filled);
  return 1;
}

/* The `slot_` functions: what a template writes for a value, as a plain
 * string, one for each place a slot may stand (cosmic.template.slots).
 * Each is an escaper above, or the way back from a safe value and then the
 * escaping its text still needs, with no safe value made between. The
 * escaping is chosen here, by the value's type, so one that is neither
 * text nor the place's own safe value raises. */

/* Pushes the number argument 1 is as `tostring` writes it; false, with
 * nothing pushed, where it is no number. */
static bool push_number_text (lua_State *L) {
  if (lua_type(L, 1) != LUA_TNUMBER) return false;
  /* No byte of a number's text is one HTML reads as markup. */
  luaL_tolstring(L, 1, NULL);
  return true;
}

/* Element content: text, escaped, or a SafeHtml as it is. */
static int html_slot_text (lua_State *L) {
  if (lua_type(L, 1) == LUA_TSTRING) {
    push_text_escaped(L, 1);
  } else if (!push_number_text(L)) {
    push_string_of(L, 1, SAFE_HTML_TYPE);
  }
  return 1;
}

/* Text where no markup may stand: `<title>`, `<textarea>`, `<svg>`. */
static int html_slot_plain (lua_State *L) {
  if (lua_type(L, 1) == LUA_TSTRING) {
    push_text_escaped(L, 1);
  } else if (!push_number_text(L)) {
    return luaL_typeerror(L, 1, "string or number");
  }
  return 1;
}

/* A quoted attribute value: text, escaped, or a SafeAttr as it is. */
static int html_slot_attr (lua_State *L) {
  if (lua_type(L, 1) == LUA_TSTRING) {
    push_attr_escaped(L, 1);
  } else if (!push_number_text(L)) {
    push_string_of(L, 1, SAFE_ATTR_TYPE);
  }
  return 1;
}

/* A whole URL: a string that [`url_allowed`] with `schemes` lets through,
 * or a SafeUrl; then escaped for the attribute. */
static int slot_whole_url (lua_State *L, const char *const *schemes) {
  if (lua_type(L, 1) == LUA_TSTRING) {
    push_allowed_url(L, 1, schemes);
  } else {
    push_string_of(L, 1, SAFE_URL_TYPE);
  }
  push_attr_escaped(L, lua_gettop(L));
  return 1;
}

static int html_slot_url (lua_State *L) {
  return slot_whole_url(L, web_schemes);
}

static int html_slot_local_url (lua_State *L) {
  return slot_whole_url(L, no_schemes);
}

/* A piece of a URL: text, percent-escaped by the rule of `url_part`, or a
 * SafeUrlPart, whose `&` between pairs is then an entity. */
static int html_slot_url_part (lua_State *L) {
  if (lua_type(L, 1) == LUA_TUSERDATA) {
    push_string_of(L, 1, SAFE_URL_PART_TYPE);
    push_text_escaped(L, lua_gettop(L));
  } else {
    check_text(L);
    /* It leaves only unreserved bytes and `%`, which need no escaping. */
    push_url_escaped(L, 1, true);
  }
  return 1;
}

/* An identifier, or part of a CSS string, in a selector. */
static int html_slot_css (lua_State *L) {
  check_text(L);
  push_css_escaped(L, 1);
  return 1;
}

/* The slots that are the whole of an attribute's value and take one safe
 * type alone: its text, escaped for the attribute. */
static int slot_whole (lua_State *L, const char *type_name) {
  push_string_of(L, 1, type_name);
  push_attr_escaped(L, lua_gettop(L));
  return 1;
}

/* JSON text holds no control byte but white space, so `escape` is enough
 * for either quote, and leaves it as short as it can be. */
static int html_slot_json (lua_State *L) {
  push_string_of(L, 1, SAFE_JSON_TYPE);
  push_text_escaped(L, lua_gettop(L));
  return 1;
}

static int html_slot_resource_url (lua_State *L) {
  return slot_whole(L, SAFE_RESOURCE_URL_TYPE);
}

static int html_slot_selector (lua_State *L) {
  return slot_whole(L, SAFE_SELECTOR_TYPE);
}

static int html_slot_trigger (lua_State *L) {
  return slot_whole(L, SAFE_TRIGGER_TYPE);
}

static const luaL_Reg module[] = {
  {"escape", html_escape},
  {"escape_attr", html_escape_attr},
  {"trust", html_trust},
  {"trust_attr", html_trust_attr},
  {"raw", html_raw},
  {"raw_attr", html_raw_attr},
  {"href", html_href},
  {"trust_url", html_trust_url},
  {"raw_url", html_raw_url},
  {"trust_resource_url", html_trust_resource_url},
  {"raw_resource_url", html_raw_resource_url},
  {"concat", html_concat},
  {"url_part", html_url_part},
  {"url_query", html_url_query},
  {"raw_url_part", html_raw_url_part},
  {"local_href", html_local_href},
  {"escape_css_attr", html_escape_css_attr},
  {"trust_json", html_trust_json},
  {"raw_json", html_raw_json},
  {"trust_selector", html_trust_selector},
  {"raw_selector", html_raw_selector},
  {"trust_trigger", html_trust_trigger},
  {"raw_trigger", html_raw_trigger},
  {"filled", html_filled},
  {"slot_text", html_slot_text},
  {"slot_plain", html_slot_plain},
  {"slot_attr", html_slot_attr},
  {"slot_url", html_slot_url},
  {"slot_local_url", html_slot_local_url},
  {"slot_url_part", html_slot_url_part},
  {"slot_css", html_slot_css},
  {"slot_json", html_slot_json},
  {"slot_resource_url", html_slot_resource_url},
  {"slot_selector", html_slot_selector},
  {"slot_trigger", html_slot_trigger},
  {NULL, NULL},
};

int cosmic_open_html (lua_State *L) {
  /* `__metatable` is false so no program can read the metatable to add
   * an operator or a `__tostring` to every safe value. */
  for (size_t i = 0; i < sizeof safe_types / sizeof *safe_types; i++) {
    luaL_newmetatable(L, safe_types[i]);
    lua_pushboolean(L, 0);
    lua_setfield(L, -2, "__metatable");
    lua_pop(L, 1);
  }
  luaL_newlib(L, module);
  return 1;
}
