#include "xml.h"

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

/* Before expat.h, which reads XML_GE: the core sees expat through the
 * configuration it was built with. */
#include "expat_config.h"
#include "expat.h"
#include "bytes.h"
#include "escape.h"
#include "fail.h"
#include "lauxlib.h"
#include "memory.h"
#include "meta.h"
#include "simd_text.h"

#define PARSER_TYPE "cosmic.xml.parser"

/* The longest run of character data a parser holds when the caller names
 * no limit, in bytes. */
#define DEFAULT_MAX_TEXT ((lua_Integer)64 << 20)

/* What the names and attributes of all events may come to, in bytes: any
 * amount up to ALLOWED, and past it AMPLIFICATION for each byte of text
 * read so far. A namespace name declared once is in the name of every
 * element under it, and a DTD's default attributes are in every element of
 * their type, so without a limit events grow with the square of the text.
 * Both numbers are those expat holds an entity's expansion to; its own
 * count sees neither copy. */
#define ALLOWED ((uint64_t)8 << 20)
#define AMPLIFICATION 100

/* How many events may come, past which there may be no more of them than
 * bytes read. Markup written out never makes that many (`<b/>` is two
 * events), but an entity's is read again at each reference, and an event
 * takes some two hundred bytes however short its markup. */
#define ALLOWED_EVENTS ((uint64_t)1 << 16)

/* How many declared attributes expat may walk: any number up to
 * ALLOWED_STEPS, and past it AMPLIFICATION for each byte of text read. It
 * walks all that a DTD declares for an element at each start tag of it, also
 * those with no default value, which put nothing in an event. A step takes a
 * few nanoseconds. */
#define ALLOWED_STEPS ((uint64_t)64 << 20)

/* How many counts of declared attributes a parser keeps, a power of two. */
#define DECLARED_COUNTS 512

/* What an attribute counts for beside its name and value: near what its
 * place in the event's table takes. */
#define ATTRIBUTE_BYTES 32

/* The stack slot of the table a call to `feed` or `finish` fills: the
 * parser is 1 and the chunk 2. */
#define EVENTS 3

/* What an event is, in the order `kind_names` names them. */
enum kind { START, END, TEXT, COMMENT, INSTRUCTION };

static const char *const kind_names[] = {
  "start", "end", "text", "comment", "instruction",
};

/* One event as expat hands it over: pointers into expat's own memory,
 * good only until the handler that made it returns. */
struct event {
  enum kind kind;
  const XML_Char *name;
  const XML_Char **attributes;
  const char *text;
  size_t len;
};

/* A parser and what one call to it has collected. `parser` is NULL once
 * the parser is finished: by `finish`, a failure, a raise inside a
 * call, `__close` or `__gc`. `L` is set while a call is under way: a
 * finalizer must not re-enter the parser, nor free it under expat. The VM
 * runs finalizers only at a call Lua code makes (patch/lua/19-finalizers-
 * at-calls-gc.txt and 31-finalizers-at-c-calls-run-call.txt), never at a
 * C function's `lua_pcall`, so an append runs none; the guard holds should
 * that change.
 *
 * No Lua code runs while expat holds the C stack, and nothing raises
 * across it: each event is appended under `lua_pcall`, and a raise there
 * stops expat and is raised again once `XML_Parse` has returned. */
struct parser {
  XML_Parser parser;
  lua_State *L;
  /* How many events the call's table holds. */
  lua_Integer count;
  /* Names are reported without their namespace. */
  bool local_names;
  /* What `lua_pcall` returned for the last append; past LUA_OK, the
   * error it left is on the stack's top. */
  int status;
  /* Character data not yet appended: expat hands it over in pieces,
   * which become one `text` event when anything else comes, or the
   * input ends, so where a chunk ends never splits one. */
  char *text;
  size_t len, cap;
  /* The longest `text` may grow; past it the parse stops, refused,
   * naming where the run began: `line` and `column`, from 0. */
  size_t max_text;
  uint64_t line, column;
  bool too_long;
  /* What the names and attributes so far come to, in bytes, how many
   * events came in all, how many declared attributes expat walked, and
   * whether any passed its limit: see ALLOWED, ALLOWED_EVENTS and
   * ALLOWED_STEPS. */
  uint64_t named, events, steps;
  /* How many attributes the DTD declares, by a hash of their element's
   * local name: elements that share a count are each taken for both. */
  uint32_t declared[DECLARED_COUNTS];
  bool too_much;
  bool out_of_memory;
  /* `__close` came while a call was under way: the call releases the
   * parser as it returns. */
  bool closing;
};

static void *xml_malloc (size_t size) { return cosmic_malloc(size); }

static void *xml_realloc (void *block, size_t size) {
  return cosmic_realloc(block, size);
}

static void xml_free (void *block) { cosmic_free(block); }

static const XML_Memory_Handling_Suite memory = {xml_malloc, xml_realloc,
  xml_free};

static void release (struct parser *p) {
  if (p->parser != NULL) {
    XML_ParserFree(p->parser);
    p->parser = NULL;
  }
  cosmic_free(p->text);
  p->text = NULL;
  p->len = 0;
  p->cap = 0;
}

/* A name as Lua sees it. A parser asked for namespaces is given names
 * as expat writes them, `uri}local`, and reports them in Clark's
 * notation, `{uri}local`, or, asked for local names, as `local` alone;
 * an unqualified name has no `}`. */
static void push_name (lua_State *L, const XML_Char *name, bool local) {
  const XML_Char *brace = strrchr(name, '}');
  if (brace == NULL) {
    lua_pushstring(L, name);
  } else if (local) {
    lua_pushstring(L, brace + 1);
  } else {
    lua_pushfstring(L, "{%s", name);
  }
}

/* Appends the event at 2 to the table at 1, as the event `count` at 3,
 * its names without their namespace when 4 is true; run under
 * `lua_pcall`, so a raise stops at `deliver`. */
static int append_event (lua_State *L) {
  const struct event *ev = lua_touserdata(L, 2);
  lua_Integer index = lua_tointeger(L, 3);
  bool local_names = lua_toboolean(L, 4);
  lua_createtable(L, 0, 3);
  lua_pushstring(L, kind_names[ev->kind]);
  lua_setfield(L, -2, "kind");
  if (ev->name != NULL) {
    push_name(L, ev->name, local_names);
    lua_setfield(L, -2, "name");
  }
  if (ev->attributes != NULL) {
    lua_newtable(L);
    for (const XML_Char **a = ev->attributes; a[0] != NULL; a += 2) {
      push_name(L, a[0], local_names);
      lua_pushstring(L, a[1]);
      lua_rawset(L, -3);
    }
    lua_setfield(L, -2, "attributes");
  }
  if (ev->text != NULL) {
    lua_pushlstring(L, ev->text, ev->len);
    lua_setfield(L, -2, "text");
  }
  lua_rawseti(L, 1, index);
  return 0;
}

/* Whether a failure of this parser's own has stopped expat, which can
 * still call a handler after that. */
static bool stopped (const struct parser *p) {
  return p->status != LUA_OK || p->out_of_memory || p->too_long ||
         p->too_much;
}

/* Counts `bytes` of names and attributes, before anything copies them,
 * and stops expat once what the text repeats comes to more than the text
 * read allows. */
static void count_repeats (struct parser *p, uint64_t bytes) {
  p->named += bytes;
  if (p->named <= ALLOWED && p->events <= ALLOWED_EVENTS &&
      p->steps <= ALLOWED_STEPS) {
    return;
  }
  /* The text up to the end of the markup this event is of: a long tag's
   * own bytes count. */
  uint64_t read = (uint64_t)XML_GetCurrentByteIndex64(p->parser) +
                  XML_GetCurrentByteCount64(p->parser);
  if ((p->named > ALLOWED && p->named / AMPLIFICATION > read) ||
      (p->events > ALLOWED_EVENTS && p->events > read) ||
      (p->steps > ALLOWED_STEPS && p->steps / AMPLIFICATION > read)) {
    p->too_much = true;
    XML_StopParser(p->parser, XML_FALSE);
  }
}

/* What the name and attributes of `ev` count for. */
static uint64_t named_bytes (const struct event *ev) {
  uint64_t bytes = ev->name != NULL ? strlen(ev->name) : 0;
  if (ev->attributes != NULL) {
    for (const XML_Char **a = ev->attributes; a[0] != NULL; a += 2) {
      bytes += strlen(a[0]) + strlen(a[1]) + ATTRIBUTE_BYTES;
    }
  }
  return bytes;
}

/* Appends `ev` to the call's table. After a failure nothing more is
 * appended, and expat is told to stop. */
static void deliver (struct parser *p, const struct event *ev) {
  if (stopped(p)) return;
  p->events++;
  count_repeats(p, named_bytes(ev));
  if (p->too_much) return;
  lua_State *L = p->L;
  /* None of these pushes allocates. */
  lua_pushcfunction(L, append_event);
  lua_pushvalue(L, EVENTS);
  lua_pushlightuserdata(L, (void *)ev);
  lua_pushinteger(L, p->count + 1);
  lua_pushboolean(L, p->local_names);
  p->status = lua_pcall(L, 4, 0, 0);
  if (p->status == LUA_OK) {
    p->count++;
  } else {
    XML_StopParser(p->parser, XML_FALSE);
  }
}

/* Appends the character data held back, if any, as one `text` event. */
static void flush_text (struct parser *p) {
  if (p->len == 0) return;
  struct event ev = {TEXT, NULL, NULL, p->text, p->len};
  deliver(p, &ev);
  p->len = 0;
}

/* The count of the attributes declared for the element `name`, spelled as
 * a DTD does (`prefix:local`) or as an event is (`namespace}local`). */
static uint32_t *declared_for (struct parser *p, const XML_Char *name) {
  const XML_Char *brace = strrchr(name, '}');
  if (brace != NULL) name = brace + 1;
  const XML_Char *colon = strrchr(name, ':');
  if (colon != NULL) name = colon + 1;
  uint32_t hash = 2166136261u;
  for (; *name != '\0'; name++) hash = (hash ^ (unsigned char)*name) * 16777619u;
  return &p->declared[hash % DECLARED_COUNTS];
}

static void on_attribute_declared (void *data, const XML_Char *element,
                                   const XML_Char *name, const XML_Char *type,
                                   const XML_Char *value, int required) {
  struct parser *p = data;
  (void)name;
  (void)type;
  (void)value;
  (void)required;
  uint32_t *declared = declared_for(p, element);
  if (*declared < UINT32_MAX) ++*declared;
}

static void on_start (void *data, const XML_Char *name,
                      const XML_Char **attributes) {
  struct parser *p = data;
  flush_text(p);
  p->steps += *declared_for(p, name);
  struct event ev = {START, name, attributes, NULL, 0};
  deliver(p, &ev);
}

/* Expat binds a namespace, and copies its name, for each element that
 * declares it, also where a DTD's default attribute does and no event tells
 * of it. */
static void on_namespace (void *data, const XML_Char *prefix,
                          const XML_Char *uri) {
  struct parser *p = data;
  (void)prefix;
  if (!stopped(p) && uri != NULL) count_repeats(p, strlen(uri) + ATTRIBUTE_BYTES);
}

static void on_end (void *data, const XML_Char *name) {
  struct parser *p = data;
  flush_text(p);
  struct event ev = {END, name, NULL, NULL, 0};
  deliver(p, &ev);
}

static void on_text (void *data, const XML_Char *s, int len) {
  struct parser *p = data;
  if (stopped(p) || len <= 0) return;
  size_t n = (size_t)len;
  if (p->len == 0) {
    p->line = XML_GetCurrentLineNumber64(p->parser);
    p->column = XML_GetCurrentColumnNumber64(p->parser);
  }
  if (n > p->max_text - p->len) {
    p->too_long = true;
    XML_StopParser(p->parser, XML_FALSE);
    return;
  }
  if (n > p->cap - p->len) {
    size_t cap = p->cap < 256 ? 256 : p->cap;
    while (cap - p->len < n) {
      if (cap > SIZE_MAX / 2) cap = SIZE_MAX;
      else cap *= 2;
    }
    char *grown = cosmic_realloc(p->text, cap);
    if (grown == NULL) {
      p->out_of_memory = true;
      XML_StopParser(p->parser, XML_FALSE);
      return;
    }
    p->text = grown;
    p->cap = cap;
  }
  memcpy(p->text + p->len, s, n);
  p->len += n;
}

static void on_comment (void *data, const XML_Char *text) {
  struct parser *p = data;
  flush_text(p);
  struct event ev = {COMMENT, NULL, NULL, text, strlen(text)};
  deliver(p, &ev);
}

static void on_instruction (void *data, const XML_Char *target,
                            const XML_Char *text) {
  struct parser *p = data;
  flush_text(p);
  struct event ev = {INSTRUCTION, target, NULL, text, strlen(text)};
  deliver(p, &ev);
}

/* `parser(namespaces, eager, max_text, local_names)`: a parser, or nil
 * and why. Local names read namespaces as `namespaces` does, so an
 * undeclared prefix is refused the same way. */
static int xml_parser (lua_State *L) {
  bool namespaces = lua_toboolean(L, 1);
  bool eager = lua_toboolean(L, 2);
  lua_Integer max_text = luaL_optinteger(L, 3, DEFAULT_MAX_TEXT);
  if (max_text < 1) luaL_error(L, "xml: max_text must be at least 1");
  bool local_names = lua_toboolean(L, 4);
  struct parser *p = lua_newuserdatauv(L, sizeof *p, 0);
  memset(p, 0, sizeof *p);
  luaL_setmetatable(L, PARSER_TYPE);
  static const XML_Char separator[] = {'}', '\0'};
  p->parser = XML_ParserCreate_MM(NULL, &memory,
                                  namespaces || local_names ? separator
                                                            : NULL);
  if (p->parser == NULL) {
    lua_pushnil(L);
    lua_pushliteral(L, "xml: out of memory");
    return 2;
  }
  p->max_text = (size_t)max_text;
  p->local_names = local_names;
  XML_SetUserData(p->parser, p);
  /* Reparse deferral puts off reading a token a chunk left open again
   * until the text it holds has doubled; an eager parser reads it at
   * every chunk, at quadratic cost for a large token in small chunks. */
  if (eager) XML_SetReparseDeferralEnabled(p->parser, XML_FALSE);
  XML_SetElementHandler(p->parser, on_start, on_end);
  XML_SetStartNamespaceDeclHandler(p->parser, on_namespace);
  XML_SetAttlistDeclHandler(p->parser, on_attribute_declared);
  XML_SetCharacterDataHandler(p->parser, on_text);
  XML_SetCommentHandler(p->parser, on_comment);
  XML_SetProcessingInstructionHandler(p->parser, on_instruction);
  return cosmic_succeeded(L);
}

static struct parser *check_open (lua_State *L) {
  struct parser *p = luaL_checkudata(L, 1, PARSER_TYPE);
  if (p->L != NULL) luaL_error(L, "xml: the parser is in use");
  if (p->parser == NULL || p->closing) {
    luaL_error(L, "xml: the parser is finished");
  }
  return p;
}

/* How much of a chunk expat is handed at once: it copies what it is
 * handed whole into its own buffer, so a piece bounds that copy. */
#define PIECE ((size_t)16 << 20)

/* Hands `len` bytes at `s` to expat, the last of the input when `final`,
 * in pieces of at most PIECE bytes. False when it refused them, a raise
 * was caught, or memory ran out. */
static bool parse (struct parser *p, const char *s, size_t len, bool final) {
  do {
    size_t n = len < PIECE ? len : PIECE;
    len -= n;
    if (XML_Parse64(p->parser, s, n, final && len == 0) !=
        XML_STATUS_OK) {
      return false;
    }
    s += n;
  } while (len > 0);
  return !stopped(p);
}

/* What a call that collected events into the table at EVENTS returns:
 * the table and "", or nil and why. Any failure finishes the parser; a
 * raise caught inside the call is raised again. */
static int answer (lua_State *L, struct parser *p, bool parsed) {
  p->L = NULL;
  if (p->status != LUA_OK) {
    release(p);
    return lua_error(L);
  }
  if (p->out_of_memory) {
    release(p);
    lua_pushnil(L);
    lua_pushliteral(L, "xml: out of memory");
    return 2;
  }
  if (p->too_long) {
    lua_Integer limit = (lua_Integer)p->max_text;
    release(p);
    lua_pushnil(L);
    lua_pushfstring(L, "xml: line %I, column %I: a run of text is longer "
                    "than %I bytes", (lua_Integer)p->line,
                    (lua_Integer)p->column + 1, limit);
    return 2;
  }
  if (!parsed) {
    bool too_much = p->too_much;
    enum XML_Error code = XML_GetErrorCode(p->parser);
    uint64_t line = XML_GetCurrentLineNumber64(p->parser);
    uint64_t column = XML_GetCurrentColumnNumber64(p->parser);
    /* Released before the message is made, which can raise: expat's
     * error strings are its own constants, not the parser's. */
    release(p);
    lua_pushnil(L);
    if (code == XML_ERROR_NO_MEMORY) {
      lua_pushliteral(L, "xml: out of memory");
    } else if (too_much) {
      lua_pushfstring(L, "xml: line %I, column %I: what entities, namespace "
                      "names or declared attributes repeat comes to too much "
                      "for the text read", (lua_Integer)line,
                      (lua_Integer)column + 1);
    } else {
      lua_pushfstring(L, "xml: line %I, column %I: %s", (lua_Integer)line,
                      (lua_Integer)column + 1, XML_ErrorString(code));
    }
    return 2;
  }
  if (p->closing) release(p);
  lua_pushvalue(L, EVENTS);
  return cosmic_succeeded(L);
}

/* Starts a call that collects events: the table at EVENTS, empty. */
static void begin (lua_State *L, struct parser *p) {
  lua_settop(L, EVENTS - 1);
  lua_newtable(L);
  p->L = L;
  p->count = 0;
  p->status = LUA_OK;
}

/* `feed(parser, chunk)`: the events `chunk` completes. */
static int parser_feed (lua_State *L) {
  struct parser *p = check_open(L);
  size_t len;
  const char *s = luaL_checklstring(L, 2, &len);
  begin(L, p);
  bool parsed = parse(p, s, len, false);
  return answer(L, p, parsed);
}

/* `finish(parser)`: the input has ended; the events it completes, and
 * the parser is finished. */
static int parser_finish (lua_State *L) {
  struct parser *p = check_open(L);
  begin(L, p);
  bool parsed = parse(p, "", 0, true);
  if (parsed) {
    flush_text(p);
    parsed = p->status == LUA_OK;
  }
  int results = answer(L, p, parsed);
  release(p);
  return results;
}

/* `__close` and `__gc`: the parser is finished and its memory freed, at
 * once or, during a call (a finalizer that closes it), as the call
 * returns. `__gc` never comes during a call, which holds the parser on
 * its stack. */
static int parser_close (lua_State *L) {
  struct parser *p = luaL_checkudata(L, 1, PARSER_TYPE);
  if (p->L != NULL) {
    p->closing = true;
  } else {
    release(p);
  }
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
  /* The two are EF BF BE and EF BF BF, and `s` is UTF-8 here, so two bytes
   * follow each EF. */
  const char *end = s + len;
  const char *at = carried ? cosmic_find_byte(s, 0xef, len) : NULL;
  while (carried && at != NULL) {
    carried = !((unsigned char)at[1] == 0xbf && (unsigned char)at[2] >= 0xbe);
    at = cosmic_find_byte(at + 3, 0xef, (size_t)(end - (at + 3)));
  }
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
