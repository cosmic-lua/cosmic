/* XML text as events, and what a writer of XML asks of a string. The loops over the bytes of a document are
 * core/xml.wuffs', whose compiler proves that they read and write inside what they are given. This file keeps the bytes
 * that a chunk leaves unread, the open elements and the namespaces in scope, and makes the events. */

#include "xml.h"

#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <strings.h>

#include "bytes.h"
#include "check.h"
#include "escape.h"
#include "fail.h"
#include "lauxlib.h"
#include "memory.h"
#include "meta.h"
#include "simd_text.h"
#include "xml_wuffs.h"

#define PARSER_TYPE "cosmic.xml.parser"

/* The longest run of character data a parser holds when the caller names
 * no limit, in bytes. */
#define DEFAULT_MAX_TEXT ((lua_Integer)64 << 20)

/* What the namespace names in the names of all events may come to, in
 * bytes: any amount up to ALLOWED, and past it AMPLIFICATION for each byte
 * of text read so far. A namespace name declared once is in the name of
 * every element under it, so without a limit events grow with the square
 * of the text. */
#define ALLOWED ((uint64_t)8 << 20)
#define AMPLIFICATION 100

/* How much of a chunk is read at a time, so that the parser's copy of it
 * is no larger, whatever the chunk's size. */
#define PIECE ((size_t)64 << 10)

/* The namespace the prefix `xml` is bound to, and the one `xmlns` is. */
#define XML_NAMESPACE "http://www.w3.org/XML/1998/namespace"
#define XMLNS_NAMESPACE "http://www.w3.org/2000/xmlns/"

/* The document's encoding is not known yet, or is UTF-8; the others are
 * core/xml.wuffs' own. */
#define UNKNOWN 0
#define UTF8 0x100

/* Bytes, or an array of one of the structures below, that grow on the C heap. */
struct store {
  void *data;
  size_t len, cap;
};

/* An open element: where its name stands in `names`, and how many
 * namespaces were bound outside it. */
struct element {
  size_t name, len, bound;
};

/* An attribute of the tag being read: its name in `text`, and its value
 * there too or, where a reference or a line end in it was read, in
 * `values`. */
struct attribute {
  size_t name, name_len;
  size_t value, value_len;
  bool written;
};

/* A prefix bound to a namespace: both in `names`, and the binding the
 * prefix had before, from 1, or 0. */
struct binding {
  size_t prefix, prefix_len;
  size_t uri, uri_len;
  size_t before;
};

/* A parser. Its user value is a table of the bindings in scope: the place
 * of each in `bindings`, from 1, by its prefix, "" for the default one.
 *
 * A call reads under `lua_pcall`, so that whatever stops it finishes the
 * parser. `busy` is set meanwhile: a finalizer must not re-enter the
 * parser, nor free it under the call. The VM runs finalizers only at a call
 * Lua code makes (patch/lua/19-finalizers-at-calls-gc.txt and
 * 31-finalizers-at-c-calls-run-call.txt), so none runs inside one; the guard
 * holds should that change. */
struct parser {
  wuffs_xml__scanner scanner;
  /* Names are reported with their namespace, or, where `local_names` is
   * set, are read as such and reported without it. */
  bool namespaces, local_names, eager;
  bool busy, finished, closing;
  /* The message a failed call left is the document's, or memory's, and
   * not one to raise. */
  bool refused;
  /* The encoding, whether a byte order mark said it, and in one that is
   * converted, the bytes not converted yet. */
  uint32_t encoding;
  bool marked;
  struct store raw;
  /* The document from the first byte not passed yet, in UTF-8. The
   * first `checked` bytes are characters XML can hold; what follows them
   * is the beginning of one, or, where `bad` is set, is none. The first
   * `located` bytes are in the scanner's line and column. */
  struct store text;
  size_t checked, located;
  bool bad;
  /* How much of the document came before `text`. */
  uint64_t passed;
  /* How much of `text` was read before without finding the end of the token
   * it begins with. */
  size_t stalled;
  /* The root element began, a document type came, and the text is in a
   * CDATA section. */
  bool rooted, typed, section;
  /* Character data that is not an event yet, since more of its run may
   * follow, how many bytes of the document it was read from and how many
   * that may be, and where it began. */
  struct store run;
  size_t run_read, max_text;
  uint64_t line, column;
  /* Open elements, the namespaces bound in them, and the names of both. */
  struct store elements, bindings, names;
  /* The tag being read: where it begins, its name and its attributes. */
  size_t tag, tag_name, tag_name_len;
  struct store attributes, values;
  /* What a name with its namespace is put together in. */
  struct store name;
  /* What the namespaces in names came to so far. */
  uint64_t repeated;
  /* How many events the call's table holds. */
  lua_Integer count;
};

/* The stack of the call that reads, [`read_chunk`]: the parser, the chunk
 * (nil at the end of the text), the table it fills and the bindings. */
#define CHUNK 2
#define EVENTS 3
#define SCOPE 4

static void discard (struct store *s) {
  cosmic_free(s->data);
  *s = (struct store){NULL, 0, 0};
}

static void release (struct parser *p) {
  p->finished = true;
  discard(&p->raw);
  discard(&p->text);
  discard(&p->run);
  discard(&p->elements);
  discard(&p->bindings);
  discard(&p->names);
  discard(&p->attributes);
  discard(&p->values);
  discard(&p->name);
}

/* The byte at `offset` of `s`, which may be NULL where `s` holds none. */
static char *at (const struct store *s, size_t offset) {
  return s->data == NULL ? NULL : (char *)s->data + offset;
}

/* Room for `more` bytes past the end of `s`; ends the call where there is
 * no memory for them. */
static char *room (lua_State *L, struct parser *p, struct store *s, size_t more) {
  if (more > s->cap - s->len) {
    size_t cap = s->cap < 256 ? 256 : s->cap;
    while (cap - s->len < more && cap <= SIZE_MAX / 2) cap *= 2;
    void *grown = cap - s->len < more ? NULL : cosmic_realloc(s->data, cap);
    if (grown == NULL) {
      p->refused = true;
      lua_pushliteral(L, "xml: out of memory");
      lua_error(L);
    }
    s->data = grown;
    s->cap = cap;
  }
  return at(s, s->len);
}

/* Adds the `n` bytes at `from`, which are not in `s`, to it. Returns where they begin. */
static size_t add (lua_State *L, struct parser *p, struct store *s, const void *from, size_t n) {
  size_t at = s->len;
  char *to = room(L, p, s, n);
  if (n > 0) memcpy(to, from, n);
  s->len += n;
  return at;
}

static struct element *element_at (const struct parser *p, size_t i) {
  return (struct element *)p->elements.data + i;
}

static struct attribute *attribute_at (const struct parser *p, size_t i) {
  return (struct attribute *)p->attributes.data + i;
}

static struct binding *binding_at (const struct parser *p, size_t i) {
  return (struct binding *)p->bindings.data + i;
}

static size_t depth (const struct parser *p) { return p->elements.len / sizeof(struct element); }

static size_t bound (const struct parser *p) { return p->bindings.len / sizeof(struct binding); }

static size_t attribute_count (const struct parser *p) { return p->attributes.len / sizeof(struct attribute); }

static wuffs_base__slice_u8 slice (const char *s, size_t len) {
  return wuffs_base__make_slice_u8((uint8_t *)s, len);
}

PARSER_CALL wuffs_base__status scan_next (wuffs_xml__scanner *scanner, wuffs_base__slice_u8 text) {
  return wuffs_xml__scanner__next(scanner, text);
}

PARSER_CALL void scan_pass (wuffs_xml__scanner *scanner, wuffs_base__slice_u8 text) {
  wuffs_xml__scanner__pass(scanner, text);
}

PARSER_CALL wuffs_base__status scan_unescape (wuffs_xml__scanner *scanner, wuffs_base__slice_u8 to,
                                              wuffs_base__slice_u8 from, bool value, bool references) {
  return wuffs_xml__scanner__unescape(scanner, to, from, value, references);
}

PARSER_CALL wuffs_base__status scan_convert (wuffs_xml__scanner *scanner, wuffs_base__slice_u8 to,
                                             wuffs_base__slice_u8 from, uint32_t encoding) {
  return wuffs_xml__scanner__convert(scanner, to, from, encoding);
}

/* Counts the lines and columns of `text` up to `offset`. */
static void locate (struct parser *p, size_t offset) {
  if (offset > p->located) {
    scan_pass(&p->scanner, slice(at(&p->text, p->located), offset - p->located));
    p->located = offset;
  }
}

/* Ends the call: the document is refused at `line` and `column`, from 0. */
static _Noreturn void refuse_there (lua_State *L, struct parser *p, uint64_t line, uint64_t column) {
  p->refused = true;
  lua_pushfstring(L, "xml: line %I, column %I: %s", (lua_Integer)line + 1, (lua_Integer)column + 1,
                  lua_tostring(L, -1));
  lua_error(L);
  __builtin_unreachable();
}

/* Ends the call: the document is refused at `offset` of `text`. */
static _Noreturn void refuse (lua_State *L, struct parser *p, size_t offset, const char *why) {
  locate(p, offset);
  lua_pushstring(L, why);
  refuse_there(L, p, wuffs_xml__scanner__line(&p->scanner), wuffs_xml__scanner__column(&p->scanner));
}

#define INVALID "not well-formed (invalid token)"

/* Ends the call: core/xml.wuffs refused the document at `offset` with `status`. */
static _Noreturn void refuse_as (lua_State *L, struct parser *p, size_t offset, wuffs_base__status status) {
  /* The message is `xml: ` and the status' own words. */
  refuse(L, p, offset, wuffs_base__status__message(&status) + sizeof "xml: " - 1);
}

/* Writes the `len` bytes at `from`, a token's text at `offset` of the
 * document, to the end of `to` as what they stand for. */
static size_t unescape (lua_State *L, struct parser *p, struct store *to, size_t offset, size_t len, bool value,
                        bool references) {
  char *into = room(L, p, to, len + 4);
  wuffs_base__status status = scan_unescape(&p->scanner, slice(into, len + 4), slice(at(&p->text, offset), len),
                                            value, references);
  if (!wuffs_base__status__is_ok(&status)) {
    refuse_as(L, p, offset + (size_t)wuffs_xml__scanner__read(&p->scanner), status);
  }
  size_t written = (size_t)wuffs_xml__scanner__written(&p->scanner);
  to->len += written;
  return written;
}

/* Pushes a new event of `kind`. */
static void push_event (lua_State *L, const char *kind) {
  lua_createtable(L, 0, 3);
  lua_pushstring(L, kind);
  lua_setfield(L, -2, "kind");
}

/* Appends the event on top to the call's table. */
static void add_event (lua_State *L, struct parser *p) { lua_rawseti(L, EVENTS, ++p->count); }

static void add_text (lua_State *L, struct parser *p, const char *kind, const char *text, size_t len) {
  push_event(L, kind);
  lua_pushlstring(L, text, len);
  lua_setfield(L, -2, "text");
  add_event(L, p);
}

/* Appends the character data held back, if any, as one event. */
static void flush_run (lua_State *L, struct parser *p) {
  if (p->run.len == 0) return;
  add_text(L, p, "text", p->run.data, p->run.len);
  p->run.len = 0;
  p->run_read = 0;
}

/* Refuses the run of character data that `len` more bytes at `from` would
 * make too long. It is measured as the document writes it, so that a
 * reference still open counts. */
static void measure_run (lua_State *L, struct parser *p, size_t from, size_t len) {
  if (p->run_read == 0) {
    locate(p, from);
    p->line = wuffs_xml__scanner__line(&p->scanner);
    p->column = wuffs_xml__scanner__column(&p->scanner);
  }
  if (len <= p->max_text - p->run_read) return;
  lua_pushfstring(L, "a run of text is longer than %I bytes", (lua_Integer)p->max_text);
  refuse_there(L, p, p->line, p->column);
}

/* Reads the character data at `from`, `len` bytes of the token next found. */
static void on_text (lua_State *L, struct parser *p, size_t from, size_t len, bool cdata) {
  measure_run(L, p, from, len);
  p->run_read += len;
  if (wuffs_xml__scanner__plain(&p->scanner)) {
    add(L, p, &p->run, at(&p->text, from), len);
  } else {
    unescape(L, p, &p->run, from, len, false, !cdata);
  }
}

/* The binding of the prefix of `len` bytes at `prefix`, from 1; 0 where it has none. */
static size_t binding_of (lua_State *L, const char *prefix, size_t len) {
  lua_pushlstring(L, prefix, len);
  lua_rawget(L, SCOPE);
  size_t found = (size_t)lua_tointeger(L, -1);
  lua_pop(L, 1);
  return found;
}

/* Binds a prefix to a namespace in the element being opened, whose
 * bindings are those past the first `outside`. False where it bound the
 * prefix already. */
static bool bind (lua_State *L, struct parser *p, const char *prefix, size_t prefix_len, const char *uri,
                  size_t uri_len, size_t outside) {
  struct binding made = {0, prefix_len, 0, uri_len, binding_of(L, prefix, prefix_len)};
  if (made.before > outside) return false;
  made.prefix = add(L, p, &p->names, prefix, prefix_len);
  made.uri = add(L, p, &p->names, uri, uri_len);
  add(L, p, &p->bindings, &made, sizeof made);
  lua_pushlstring(L, prefix, prefix_len);
  lua_pushinteger(L, (lua_Integer)bound(p));
  lua_rawset(L, SCOPE);
  return true;
}

/* Takes back the bindings past the first `outside`. */
static void unbind (lua_State *L, struct parser *p, size_t outside) {
  while (bound(p) > outside) {
    const struct binding *last = binding_at(p, bound(p) - 1);
    lua_pushlstring(L, at(&p->names, last->prefix), last->prefix_len);
    if (last->before == 0) lua_pushnil(L);
    else lua_pushinteger(L, (lua_Integer)last->before);
    lua_rawset(L, SCOPE);
    p->bindings.len -= sizeof *last;
  }
}

/* Pushes the name of `len` bytes at `name` as an event holds it: as it is
 * written; in Clark's notation, `{uri}local`, where the parser was asked for
 * namespaces; or `local` alone. `clark` asks for the second of these in a
 * parser of local names. An attribute with no prefix is in no namespace.
 * `offset` is where the name stands in the document. */
static void push_name (lua_State *L, struct parser *p, const char *name, size_t len, size_t offset, bool attribute,
                       bool clark) {
  if (!p->namespaces) {
    lua_pushlstring(L, name, len);
    return;
  }
  size_t prefix = 0, rest = 0;
  if (cosmic_find_byte(name, ':', len) != NULL) {
    wuffs_base__status status = wuffs_xml__scanner__qualify(&p->scanner, slice(name, len));
    if (!wuffs_base__status__is_ok(&status)) refuse_as(L, p, offset, status);
    prefix = (size_t)wuffs_xml__scanner__written(&p->scanner);
    rest = prefix + 1;
  }
  size_t found = attribute && prefix == 0 ? 0 : binding_of(L, name, prefix);
  if (found == 0 && prefix > 0) refuse(L, p, p->tag, "unbound prefix");
  if (found == 0 || (p->local_names && !clark) || binding_at(p, found - 1)->uri_len == 0) {
    lua_pushlstring(L, name + rest, len - rest);
    return;
  }
  const struct binding *in = binding_at(p, found - 1);
  p->repeated += in->uri_len;
  if (p->repeated > ALLOWED && p->repeated / AMPLIFICATION > p->passed + p->tag) {
    refuse(L, p, p->tag, "what namespace names repeat comes to too much for the text read");
  }
  p->name.len = 0;
  room(L, p, &p->name, in->uri_len + len - rest + 2);
  add(L, p, &p->name, "{", 1);
  add(L, p, &p->name, at(&p->names, in->uri), in->uri_len);
  add(L, p, &p->name, "}", 1);
  add(L, p, &p->name, name + rest, len - rest);
  lua_pushlstring(L, p->name.data, p->name.len);
}

static const char *value_of (const struct parser *p, const struct attribute *a) {
  return at(a->written ? &p->values : &p->text, a->value);
}

/* Whether the attribute declares a namespace, `xmlns` or `xmlns:prefix`. */
static bool declares (const struct parser *p, const struct attribute *a) {
  const char *name = at(&p->text, a->name);
  return a->name_len >= 5 && memcmp(name, "xmlns", 5) == 0 && (a->name_len == 5 || name[5] == ':');
}

static bool equals (const char *s, size_t len, const char *word) {
  return len == strlen(word) && memcmp(s, word, len) == 0;
}

/* Binds what the attribute `a` declares. */
static void declare (lua_State *L, struct parser *p, const struct attribute *a, size_t outside) {
  const char *name = at(&p->text, a->name), *uri = value_of(p, a);
  size_t prefix = 0;
  if (a->name_len > 5) {
    wuffs_base__status status = wuffs_xml__scanner__qualify(&p->scanner, slice(name, a->name_len));
    if (!wuffs_base__status__is_ok(&status)) refuse_as(L, p, a->name, status);
    prefix = 6;
  }
  const char *bare = name + (prefix > 0 ? prefix : a->name_len);
  size_t bare_len = prefix > 0 ? a->name_len - prefix : 0;
  bool is_xml = equals(bare, bare_len, "xml");
  if (equals(bare, bare_len, "xmlns") || is_xml != equals(uri, a->value_len, XML_NAMESPACE) ||
      equals(uri, a->value_len, XMLNS_NAMESPACE)) {
    refuse(L, p, a->name, "a prefix or namespace that is reserved");
  }
  if (a->value_len == 0 && prefix > 0) refuse(L, p, a->name, "a prefix bound to no namespace");
  /* Clark's notation could not be read back. */
  if (cosmic_find_byte(uri, '}', a->value_len) != NULL) refuse(L, p, a->name, "a namespace name holds `}`");
  if (!bind(L, p, bare, bare_len, uri, a->value_len, outside)) refuse(L, p, a->name, "duplicate attribute");
}

/* Refuses a tag two of whose attributes are one, in a parser of local names, where the names an event holds do not
 * tell: `a:x` and `b:x` are both `x`. */
static void refuse_repeated (lua_State *L, struct parser *p) {
  lua_newtable(L);
  for (size_t i = 0; i < attribute_count(p); i++) {
    const struct attribute a = *attribute_at(p, i);
    if (declares(p, &a)) continue;
    push_name(L, p, at(&p->text, a.name), a.name_len, a.name, true, true);
    lua_pushvalue(L, -1);
    if (lua_rawget(L, -3) != LUA_TNIL) refuse(L, p, a.name, "duplicate attribute");
    lua_pop(L, 1);
    lua_pushboolean(L, 1);
    lua_rawset(L, -3);
  }
  lua_pop(L, 1);
}

/* Pushes the table of the tag's attributes. */
static void push_attributes (lua_State *L, struct parser *p) {
  bool repeated = false;
  lua_newtable(L);
  for (size_t i = 0; i < attribute_count(p); i++) {
    const struct attribute a = *attribute_at(p, i);
    if (p->namespaces && declares(p, &a)) continue;
    push_name(L, p, at(&p->text, a.name), a.name_len, a.name, true, false);
    lua_pushvalue(L, -1);
    if (lua_rawget(L, -3) != LUA_TNIL) {
      if (!p->local_names) refuse(L, p, a.name, "duplicate attribute");
      repeated = true;
    }
    lua_pop(L, 1);
    lua_pushlstring(L, value_of(p, &a), a.value_len);
    lua_rawset(L, -3);
  }
  if (repeated) refuse_repeated(L, p);
}

static void on_end (lua_State *L, struct parser *p, size_t name, size_t len) {
  flush_run(L, p);
  const struct element *open = depth(p) > 0 ? element_at(p, depth(p) - 1) : NULL;
  if (open == NULL) refuse(L, p, name, p->rooted ? "junk after document element" : INVALID);
  if (open->len != len || memcmp(at(&p->names, open->name), at(&p->text, name), len) != 0) {
    refuse(L, p, name, "mismatched tag");
  }
  push_event(L, "end");
  push_name(L, p, at(&p->text, name), len, name, false, false);
  lua_setfield(L, -2, "name");
  add_event(L, p);
  unbind(L, p, open->bound);
  p->names.len = open->name;
  p->elements.len -= sizeof *open;
}

/* The tag being read is whole. */
static void on_start (lua_State *L, struct parser *p, bool closed) {
  flush_run(L, p);
  if (depth(p) == 0 && p->rooted) refuse(L, p, p->tag, "junk after document element");
  p->rooted = true;
  struct element made = {0, p->tag_name_len, bound(p)};
  made.name = add(L, p, &p->names, at(&p->text, p->tag_name), p->tag_name_len);
  add(L, p, &p->elements, &made, sizeof made);
  for (size_t i = 0; p->namespaces && i < attribute_count(p); i++) {
    const struct attribute a = *attribute_at(p, i);
    if (declares(p, &a)) declare(L, p, &a, made.bound);
  }
  push_event(L, "start");
  push_name(L, p, at(&p->text, p->tag_name), p->tag_name_len, p->tag_name, false, false);
  lua_setfield(L, -2, "name");
  push_attributes(L, p);
  lua_setfield(L, -2, "attributes");
  add_event(L, p);
  if (closed) on_end(L, p, p->tag_name, p->tag_name_len);
}

static void on_attribute (lua_State *L, struct parser *p, size_t from, size_t len) {
  struct attribute made = {0, 0, from, len, false};
  made.name = (size_t)wuffs_xml__scanner__name_start(&p->scanner);
  made.name_len = (size_t)wuffs_xml__scanner__name_end(&p->scanner) - made.name;
  if (!wuffs_xml__scanner__plain(&p->scanner)) {
    made.written = true;
    made.value = p->values.len;
    made.value_len = unescape(L, p, &p->values, from, len, true, true);
  }
  add(L, p, &p->attributes, &made, sizeof made);
}

/* A comment, or an instruction whose target is given, `target_len` bytes at
 * `target`. */
static void on_note (lua_State *L, struct parser *p, size_t from, size_t len, size_t target, size_t target_len) {
  flush_run(L, p);
  const char *text = at(&p->text, from);
  if (!wuffs_xml__scanner__plain(&p->scanner)) {
    p->values.len = 0;
    len = unescape(L, p, &p->values, from, len, false, false);
    text = p->values.data;
  }
  push_event(L, target_len > 0 ? "instruction" : "comment");
  if (target_len > 0) {
    lua_pushlstring(L, at(&p->text, target), target_len);
    lua_setfield(L, -2, "name");
  }
  lua_pushlstring(L, text, len);
  lua_setfield(L, -2, "text");
  add_event(L, p);
}

/* Whether `s`, which is UTF-8, holds U+FFFE or U+FFFF, which XML cannot
 * carry. They are EF BF BE and EF BF BF, and two bytes follow each EF. */
static bool holds_noncharacter (const char *s, size_t len) {
  const char *end = s + len;
  const char *found = cosmic_find_byte(s, 0xef, len);
  while (found != NULL) {
    if ((unsigned char)found[1] == 0xbf && (unsigned char)found[2] >= 0xbe) return true;
    found = cosmic_find_byte(found + 3, 0xef, (size_t)(end - (found + 3)));
  }
  return false;
}

/* Finds how much more of `text` is characters, from `checked` on. */
static void check_text (struct parser *p) {
  const char *s = at(&p->text, p->checked);
  size_t n = p->text.len - p->checked;
  if (n == 0) return;
  /* A chunk may end inside a character: all but that is checked at once. */
  size_t whole = n;
  while (whole > 0 && n - whole < 3 && ((unsigned char)s[whole - 1] & 0xc0) == 0x80) whole--;
  if (whole > 0 && (unsigned char)s[whole - 1] >= 0xc0) whole--;
  if (!cosmic_utf8_valid((const unsigned char *)s, whole) || holds_noncharacter(s, whole)) whole = 0;
  wuffs_xml__scanner__check(&p->scanner, slice(s + whole, n - whole));
  p->checked += whole + (size_t)wuffs_xml__scanner__written(&p->scanner);
  p->bad = p->checked < p->text.len && !wuffs_xml__scanner__cut(&p->scanner);
}

/* Adds the bytes of `raw` to `text`, in UTF-8. */
static void convert (lua_State *L, struct parser *p) {
  size_t n = p->raw.len;
  size_t space = n * 2 + 4;
  char *into = room(L, p, &p->text, space);
  wuffs_base__status status = scan_convert(&p->scanner, slice(into, space), slice(p->raw.data, n), p->encoding);
  size_t used = (size_t)wuffs_xml__scanner__read(&p->scanner);
  p->text.len += (size_t)wuffs_xml__scanner__written(&p->scanner);
  if (n > used) memmove(p->raw.data, at(&p->raw, used), n - used);
  p->raw.len = n - used;
  check_text(p);
  if (!wuffs_base__status__is_ok(&status)) p->bad = true;
}

/* Tells UTF-16 from the encodings that hold ASCII by the first bytes, as
 * XML 1.0 appendix F does, and drops a byte order mark. False where more
 * bytes must come first. */
static bool find_encoding (struct parser *p, bool final) {
  static const struct {
    const char *bytes;
    unsigned char len, mark;
    uint32_t encoding;
  } starts[] = {
    {"\xef\xbb\xbf", 3, 3, UTF8},
    {"\xff\xfe", 2, 2, WUFFS_XML__UTF16_LE},
    {"\xfe\xff", 2, 2, WUFFS_XML__UTF16_BE},
    {"<\0", 2, 0, WUFFS_XML__UTF16_LE},
    {"\0<", 2, 0, WUFFS_XML__UTF16_BE},
  };
  for (size_t i = 0; i < sizeof starts / sizeof *starts; i++) {
    size_t len = starts[i].len;
    size_t come = p->raw.len < len ? p->raw.len : len;
    if (come > 0 && memcmp(p->raw.data, starts[i].bytes, come) != 0) continue;
    if (come < len && !final) return false;
    if (come < len) continue;
    p->encoding = starts[i].encoding;
    p->marked = starts[i].mark > 0;
    p->raw.len -= starts[i].mark;
    memmove(p->raw.data, at(&p->raw, starts[i].mark), p->raw.len);
    return true;
  }
  p->encoding = UTF8;
  return true;
}

/* Adds the bytes of a chunk to `text`. */
static void take (lua_State *L, struct parser *p, const char *s, size_t len, bool final) {
  if (p->encoding == UTF8) {
    add(L, p, &p->text, s, len);
    check_text(p);
    return;
  }
  add(L, p, &p->raw, s, len);
  if (p->encoding == UNKNOWN && !find_encoding(p, final)) return;
  if (p->encoding != UTF8) {
    convert(L, p);
    return;
  }
  add(L, p, &p->text, p->raw.data, p->raw.len);
  p->raw.len = 0;
  check_text(p);
}

/* The XML declaration is whole, its attributes read: `version`, then
 * `encoding`, then `standalone`, the last two where they are there. The
 * text from `end` on is in the encoding it names. */
static void on_declared (lua_State *L, struct parser *p, size_t end) {
  static const char *const names[] = {"version", "encoding", "standalone"};
  size_t next = 0;
  for (size_t i = 0; i < attribute_count(p); i++) {
    const struct attribute *a = attribute_at(p, i);
    const char *value = value_of(p, a);
    size_t len = a->value_len;
    while (next < 3 && !equals(at(&p->text, a->name), a->name_len, names[next])) {
      if (next == 0) next = 3;
      else next++;
    }
    /* No value it may have holds a reference or a line end. */
    bool good = next < 3 && !a->written;
    if (next == 0) {
      good = good && len > 2 && memcmp(value, "1.", 2) == 0;
      for (size_t k = 2; good && k < len; k++) good = value[k] >= '0' && value[k] <= '9';
    } else if (next == 2) {
      good = good && (equals(value, len, "yes") || equals(value, len, "no"));
    }
    if (!good) refuse(L, p, a->name, "XML declaration not well-formed");
    if (next == 1) {
      bool wide = p->encoding == WUFFS_XML__UTF16_LE || p->encoding == WUFFS_XML__UTF16_BE;
      uint32_t named = UNKNOWN;
      if (len == 5 && strncasecmp(value, "utf-8", len) == 0) named = UTF8;
      else if (len == 6 && strncasecmp(value, "utf-16", len) == 0) named = WUFFS_XML__UTF16_LE;
      else if (len == 8 && strncasecmp(value, "us-ascii", len) == 0) named = WUFFS_XML__ASCII;
      else if (len == 10 && strncasecmp(value, "iso-8859-1", len) == 0) named = WUFFS_XML__LATIN1;
      if (named == UNKNOWN) refuse(L, p, a->value, "unknown encoding");
      if (wide != (named == WUFFS_XML__UTF16_LE) || (p->marked && !wide && named != UTF8)) {
        refuse(L, p, a->value, "encoding specified in XML declaration is incorrect");
      }
      if (named == WUFFS_XML__ASCII || named == WUFFS_XML__LATIN1) {
        /* What was taken for UTF-8 past the declaration is not. */
        add(L, p, &p->raw, at(&p->text, end), p->text.len - end);
        p->text.len = end;
        p->checked = end;
        p->encoding = named;
      }
    }
    next++;
  }
  if (next == 0) refuse(L, p, end, "XML declaration not well-formed");
  if (p->raw.len > 0) convert(L, p);
}

/* Refuses text outside the root element that is not white space. */
static void refuse_outside (lua_State *L, struct parser *p, size_t from, size_t len) {
  for (size_t i = 0; i < len; i++) {
    if (strchr(" \t\r\n", *at(&p->text, from + i)) == NULL) {
      refuse(L, p, from + i, p->rooted ? "junk after document element" : INVALID);
    }
  }
}

/* Reads the tokens that `text` holds whole. Returns where the next begins. */
static size_t read_tokens (lua_State *L, struct parser *p) {
  wuffs_xml__scanner *scanner = &p->scanner;
  wuffs_xml__scanner__restart(scanner);
  size_t begin = 0;
  for (;;) {
    wuffs_base__status status = scan_next(scanner, slice(p->text.data, p->checked));
    size_t end = (size_t)wuffs_xml__scanner__at(scanner);
    if (status.repr == wuffs_xml__error__more) {
      /* A reference that has not ended is character data too, and has no
       * place outside the root element. */
      if (begin < p->checked && *at(&p->text, begin) == '&') {
        if (depth(p) > 0) measure_run(L, p, begin, p->checked - begin);
        else refuse_outside(L, p, begin, 1);
      }
      return begin;
    }
    if (!wuffs_base__status__is_ok(&status)) refuse_as(L, p, end, status);
    size_t from = (size_t)wuffs_xml__scanner__start(scanner);
    size_t len = (size_t)wuffs_xml__scanner__end(scanner) - from;
    size_t name = (size_t)wuffs_xml__scanner__name_start(scanner);
    size_t name_len = (size_t)wuffs_xml__scanner__name_end(scanner) - name;
    switch (wuffs_xml__scanner__kind(scanner)) {
      case WUFFS_XML__DECLARATION:
      if (p->passed + begin > 0) refuse(L, p, begin, "XML declaration not at the start of the document");
      __attribute__((fallthrough));
      case WUFFS_XML__START:
      p->tag = begin;
      p->tag_name = name;
      p->tag_name_len = name_len;
      p->attributes.len = 0;
      p->values.len = 0;
      continue;
      case WUFFS_XML__ATTRIBUTE:
      on_attribute(L, p, from, len);
      continue;
      case WUFFS_XML__OPEN:
      case WUFFS_XML__CLOSED:
      on_start(L, p, wuffs_xml__scanner__kind(scanner) == WUFFS_XML__CLOSED);
      break;
      case WUFFS_XML__END:
      p->tag = begin;
      on_end(L, p, name, name_len);
      break;
      case WUFFS_XML__TEXT:
      case WUFFS_XML__CDATA:
      if (depth(p) > 0) on_text(L, p, from, len, wuffs_xml__scanner__kind(scanner) == WUFFS_XML__CDATA);
      else refuse_outside(L, p, from, len);
      break;
      case WUFFS_XML__SECTION:
      if (depth(p) == 0) refuse(L, p, begin, p->rooted ? "junk after document element" : INVALID);
      p->section = true;
      break;
      case WUFFS_XML__SECTION_END:
      p->section = false;
      break;
      case WUFFS_XML__COMMENT:
      on_note(L, p, from, len, 0, 0);
      break;
      case WUFFS_XML__INSTRUCTION:
      if (p->namespaces && cosmic_find_byte(at(&p->text, name), ':', name_len) != NULL) {
        refuse(L, p, name, INVALID);
      }
      on_note(L, p, from, len, name, name_len);
      break;
      case WUFFS_XML__DOCTYPE:
      if (p->rooted || p->typed) refuse(L, p, begin, INVALID);
      if (p->namespaces && cosmic_find_byte(at(&p->text, name), ':', name_len) != NULL) {
        status = wuffs_xml__scanner__qualify(scanner, slice(at(&p->text, name), name_len));
        if (!wuffs_base__status__is_ok(&status)) refuse_as(L, p, name, status);
      }
      p->typed = true;
      break;
      case WUFFS_XML__DECLARED:
      on_declared(L, p, end);
      break;
    }
    begin = end;
  }
}

/* Reads what `text` holds, and drops what was read. */
static void read_text (lua_State *L, struct parser *p) {
  size_t used = read_tokens(L, p);
  if (p->bad) refuse(L, p, p->checked, INVALID);
  if (used > 0) {
    locate(p, used);
    p->text.len -= used;
    memmove(p->text.data, at(&p->text, used), p->text.len);
    p->checked -= used;
    p->located -= used;
    p->passed += used;
  }
  p->stalled = p->text.len;
}

/* The text has ended: refuses one that is not a whole document. */
static void read_end (lua_State *L, struct parser *p) {
  read_text(L, p);
  if (p->raw.len > 0 || p->checked < p->text.len) refuse(L, p, p->checked, "partial character");
  if (p->section) refuse(L, p, p->text.len, "unclosed CDATA section");
  if (p->text.len > 0) {
    const char *rest = p->text.data;
    if (*rest == '<' || *rest == '&') refuse(L, p, 0, "unclosed token");
    if (depth(p) == 0) refuse_outside(L, p, 0, p->text.len);
  }
  if (depth(p) > 0 || !p->rooted) refuse(L, p, p->text.len, "no element found");
}

/* `read_chunk(parser, chunk)`: the events `chunk` completes, or, where it
 * is nil, those the end of the text does; see CHUNK. Run under
 * `lua_pcall`. */
static int read_chunk (lua_State *L) {
  struct parser *p = lua_touserdata(L, 1);
  bool final = lua_isnil(L, CHUNK);
  lua_newtable(L);
  lua_getiuservalue(L, 1, 1);
  p->count = 0;
  if (p->namespaces && bound(p) == 0) bind(L, p, "xml", 3, XML_NAMESPACE, sizeof XML_NAMESPACE - 1, 0);
  if (final) {
    take(L, p, "", 0, true);
    read_end(L, p);
  } else {
    size_t len;
    const char *s = lua_tolstring(L, CHUNK, &len);
    while (len > 0) {
      size_t n = len < PIECE ? len : PIECE;
      take(L, p, s, n, false);
      s += n;
      len -= n;
      /* A token that a chunk leaves open is read again only once the text
       * it holds has doubled, so that a large one in small chunks costs
       * linear time; an eager parser reads it at every chunk. */
      if (p->bad || p->text.len / 2 >= p->stalled || (p->eager && len == 0)) read_text(L, p);
    }
  }
  lua_pushvalue(L, EVENTS);
  return 1;
}

/* `parser(namespaces, eager, max_text, local_names)`: a parser. Local
 * names read namespaces as `namespaces` does, so an undeclared prefix is
 * refused the same way. */
static int xml_parser (lua_State *L) {
  lua_Integer max_text = luaL_optinteger(L, 3, DEFAULT_MAX_TEXT);
  if (max_text < 1) luaL_error(L, "xml: max_text must be at least 1");
  /* An option that is absent is nil, and not the parser. */
  lua_settop(L, 4);
  struct parser *p = lua_newuserdatauv(L, sizeof *p, 1);
  memset(p, 0, sizeof *p);
  luaL_setmetatable(L, PARSER_TYPE);
  wuffs_base__status status = wuffs_xml__scanner__initialize(&p->scanner, sizeof p->scanner, WUFFS_VERSION, 0);
  if (!wuffs_base__status__is_ok(&status)) luaL_error(L, "%s", wuffs_base__status__message(&status));
  p->local_names = lua_toboolean(L, 4);
  p->namespaces = lua_toboolean(L, 1) || p->local_names;
  p->eager = lua_toboolean(L, 2);
  p->max_text = cosmic_size((uint64_t)max_text);
  lua_newtable(L);
  lua_setiuservalue(L, -2, 1);
  return cosmic_succeeded(L);
}

/* Runs [`read_chunk`] with the parser and the chunk on the stack: its table
 * and "", or nil and why. Any failure finishes the parser, and one that is
 * neither the document's nor memory's is raised again. */
static int run (lua_State *L, bool last) {
  struct parser *p = luaL_checkudata(L, 1, PARSER_TYPE);
  if (p->busy) luaL_error(L, "xml: the parser is in use");
  if (p->finished) luaL_error(L, "xml: the parser is finished");
  p->busy = true;
  lua_pushcfunction(L, read_chunk);
  lua_insert(L, 1);
  lua_pushvalue(L, 2);
  lua_insert(L, 1);
  int status = lua_pcall(L, 2, 1, 0);
  p->busy = false;
  if (status != LUA_OK || last || p->closing) release(p);
  if (status == LUA_OK) return cosmic_succeeded(L);
  if (!p->refused) lua_error(L);
  return cosmic_refused_from_top(L);
}

/* `feed(parser, chunk)`: the events `chunk` completes. */
static int parser_feed (lua_State *L) {
  luaL_checkstring(L, 2);
  lua_settop(L, 2);
  return run(L, false);
}

/* `finish(parser)`: the input has ended; the events it completes, and
 * the parser is finished. */
static int parser_finish (lua_State *L) {
  lua_settop(L, 1);
  lua_pushnil(L);
  return run(L, true);
}

/* `__close` and `__gc`: the parser is finished and its memory freed, at
 * once or, during a call (a finalizer that closes it), as the call
 * returns. `__gc` never comes during a call, which holds the parser on
 * its stack. */
static int parser_close (lua_State *L) {
  struct parser *p = luaL_checkudata(L, 1, PARSER_TYPE);
  if (p->busy) p->closing = true;
  else release(p);
  return 0;
}

static const luaL_Reg parser_methods[] = {
  {"feed", parser_feed},
  {"finish", parser_finish},
  {NULL, NULL},
};

/* What `escape_text` writes as references: `&` and `<`, `>` so that no
 * `]]>` is left, and a carriage return, which a reader would otherwise
 * fold into a line feed. */
#define TEXT_REFERENCES \
  COSMIC_REFERENCE('&', "amp;"), COSMIC_REFERENCE('<', "lt;"), \
  COSMIC_REFERENCE('>', "gt;"), COSMIC_REFERENCE('\r', "#13;")

static const struct cosmic_reference text_references[256] = { TEXT_REFERENCES };

/* What `escape_attribute` writes as references: those of text, the `"`
 * that ends the value, and tab and line feed, which a reader would
 * otherwise read as spaces. */
static const struct cosmic_reference attribute_references[256] = {
  TEXT_REFERENCES,
  COSMIC_REFERENCE('"', "quot;"), COSMIC_REFERENCE('\t', "#9;"), COSMIC_REFERENCE('\n', "#10;"),
};

/* Whether any of the 32 bytes in `x` is one `text_references` names. */
static inline bool any_text_reference (cosmic_bytes32 x) {
  cosmic_bytes32 hit = (cosmic_bytes32)(x == '&') | (cosmic_bytes32)(x == '<') |
                       (cosmic_bytes32)(x == '>') | (cosmic_bytes32)(x == '\r');
  return __builtin_reduce_or(hit) != 0;
}

/* Whether any of the 32 bytes in `x` is one `attribute_references`
 * names. */
static inline bool any_attribute_reference (cosmic_bytes32 x) {
  cosmic_bytes32 hit = (cosmic_bytes32)(x == '"') | (cosmic_bytes32)(x == '\t') | (cosmic_bytes32)(x == '\n');
  return __builtin_reduce_or(hit) != 0 || any_text_reference(x);
}

/* `escape_text(s)`: `s` as character data; see `text_references`. */
static int xml_escape_text (lua_State *L) {
  luaL_checkstring(L, 1);
  cosmic_push_escaped(L, 1, text_references, any_text_reference);
  return 1;
}

/* `escape_attribute(s)`: `s` as an attribute's value in double quotes; see
 * `attribute_references`. */
static int xml_escape_attribute (lua_State *L) {
  luaL_checkstring(L, 1);
  cosmic_push_escaped(L, 1, attribute_references, any_attribute_reference);
  return 1;
}

/* Whether XML 1.0 can carry the character `c` begins: any but a C0 control
 * other than tab, line feed and carriage return. */
static bool carried_byte (unsigned char c) {
  return c >= 0x20 || c == '\t' || c == '\n' || c == '\r';
}

/* `carried(s)`: whether `s` is UTF-8 that XML 1.0 can carry: every byte
 * one [`carried_byte`] passes, and neither U+FFFE nor U+FFFF in it. */
static int xml_carried (lua_State *L) {
  size_t len;
  const char *s = luaL_checklstring(L, 1, &len);
  const unsigned char *p = (const unsigned char *)s;
  bool carried = cosmic_utf8_valid(p, len);
  size_t i = 0;
  for (; carried && len - i >= sizeof(cosmic_bytes32); i += sizeof(cosmic_bytes32)) {
    cosmic_bytes32 x;
    memcpy(&x, p + i, sizeof x);
    cosmic_bytes32 bad = (cosmic_bytes32)(x < 0x20) & (cosmic_bytes32)(x != '\t') & (cosmic_bytes32)(x != '\n') &
                         (cosmic_bytes32)(x != '\r');
    carried = __builtin_reduce_or(bad) == 0;
  }
  for (; carried && i < len; i++) carried = carried_byte(p[i]);
  carried = carried && !holds_noncharacter(s, len);
  lua_pushboolean(L, carried);
  return 1;
}

static const luaL_Reg module[] = {
  {"carried", xml_carried},
  {"escape_attribute", xml_escape_attribute},
  {"escape_text", xml_escape_text},
  {"parser", xml_parser},
  {NULL, NULL},
};

int cosmic_open_xml (lua_State *L) {
  cosmic_metatable(L, PARSER_TYPE, parser_close, parser_close, parser_methods);
  luaL_newlib(L, module);
  return 1;
}
