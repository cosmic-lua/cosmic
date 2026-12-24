/* O_CLOEXEC is POSIX.1-2008, which <fcntl.h> declares only when asked. */
#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE

#include "csv.h"

#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include "bytes.h"
#include "check.h"
#include "errnos.h"
#include "fail.h"
#include "lauxlib.h"
#include "retry.h"
#include "sqlite.h"

/* The scanner. cosmic/csv.tl's module comment says what CSV is here. */

/* What a step of the scanner found. */
enum step {
  STEP_END,     /* the end of the text, where a record would begin */
  STEP_BLANK,   /* a blank line, passed */
  STEP_RECORD,  /* a record begins */
  STEP_FIELD,   /* a field, and another follows it in the record */
  STEP_LAST,    /* a field, the last of its record */
  STEP_FAULT,   /* text that is not CSV: the scan's `fault`, and its place */
  STEP_MORE     /* the bytes held end before the step can tell */
};

enum fault { FAULT_UNCLOSED, FAULT_STRAY, FAULT_AFTER, FAULT_WIDTH, FAULT_NUL };

struct scan {
  const char *text;
  size_t size;
  size_t at;          /* the next byte to read */
  size_t line_start;  /* where the line that holds `at` begins */
  int64_t line;       /* that line's number, from 1 */
  char delimiter;
  bool more;          /* bytes not held yet follow `text` */
  enum fault fault;
  int64_t fault_line, fault_column;
  size_t fields, width;  /* FAULT_WIDTH's: the record's and the header's */
};

/* A field as the text holds it, without its quotes. Where `doubled`, it
 * holds quotes written as two. */
struct field {
  const char *start;
  size_t size;
  bool doubled;
};

/* Puts `s` at the start of `text`, past a UTF-8 byte order mark. */
static void scan_start (struct scan *s, const char *text, size_t size, char delimiter, bool more) {
  memset(s, 0, sizeof *s);
  s->text = text;
  s->size = size;
  s->delimiter = delimiter;
  s->more = more;
  s->line = 1;
  if (size >= 3 && memcmp(text, "\xEF\xBB\xBF", 3) == 0) s->at = 3;
  s->line_start = s->at;
}

static enum step refuse (struct scan *s, enum fault why, int64_t line, size_t column) {
  s->fault = why;
  s->fault_line = line;
  s->fault_column = (int64_t)column;
  return STEP_FAULT;
}

/* The fault of a record of `fields` fields under a header of `width`. */
static enum step refuse_width (struct scan *s, int64_t line, size_t fields, size_t width) {
  s->fields = fields;
  s->width = width;
  return refuse(s, FAULT_WIDTH, line, 1);
}

/* Passes the line end whose newline is at `newline`. */
static void end_line (struct scan *s, size_t newline) {
  s->at = newline + 1;
  s->line++;
  s->line_start = s->at;
}

/* The first quote, newline or delimiter in s[0..n), or `n` where none is. */
static size_t find_special (const char *s, size_t n, char delimiter) {
  unsigned char d = (unsigned char)delimiter;
  size_t i = 0;
  for (; n - i >= 32; i += 32) {
    cosmic_bytes32 x;
    memcpy(&x, s + i, sizeof x);
    cosmic_bytes32 hit = (cosmic_bytes32)(x == d) | (cosmic_bytes32)(x == '"') | (cosmic_bytes32)(x == '\n');
    /* A hit is a byte of ones, so its word's lowest bit set is in it:
     * every target cosmic ships is little-endian. */
    uint64_t words[4];
    memcpy(words, &hit, sizeof words);
    for (size_t w = 0; w < 4; w++)
      if (words[w] != 0) return i + w * 8 + (size_t)__builtin_ctzll(words[w]) / 8;
  }
  for (; i < n; i++)
    if (s[i] == delimiter || s[i] == '"' || s[i] == '\n') return i;
  return n;
}

/* Reads what is where a record would begin: STEP_END, STEP_BLANK,
 * STEP_RECORD or STEP_MORE. */
static enum step begin_record (struct scan *s) {
  if (s->at == s->size) return s->more ? STEP_MORE : STEP_END;
  size_t newline = s->at;
  if (s->text[newline] == '\r') {
    newline++;
    if (newline == s->size) return s->more ? STEP_MORE : STEP_RECORD;
  }
  if (s->text[newline] != '\n') return STEP_RECORD;
  end_line(s, newline);
  return STEP_BLANK;
}

/* Reads a field that begins with a quote. */
static enum step quoted_field (struct scan *s, struct field *f) {
  size_t opened = s->at, close = opened + 1;
  f->start = s->text + close;
  f->doubled = false;
  for (;;) {
    const char *quote = cosmic_find_byte(s->text + close, '"', s->size - close);
    if (quote == NULL) {
      if (s->more) return STEP_MORE;
      return refuse(s, FAULT_UNCLOSED, s->line, opened - s->line_start + 1);
    }
    close = (size_t)(quote - s->text);
    if (close + 1 == s->size || s->text[close + 1] != '"') break;
    f->doubled = true;
    close += 2;
  }
  f->size = (size_t)(s->text + close - f->start);
  for (const char *at = f->start, *end = s->text + close;
       (at = cosmic_find_byte(at, '\n', (size_t)(end - at))) != NULL; at++)
    end_line(s, (size_t)(at - s->text));
  size_t after = s->at = close + 1;
  if (after == s->size) return s->more ? STEP_MORE : STEP_LAST;
  if (s->text[after] == s->delimiter) {
    s->at++;
    return STEP_FIELD;
  }
  if (s->text[after] == '\r') {
    if (after + 1 == s->size && s->more) return STEP_MORE;
    if (after + 1 < s->size && s->text[after + 1] == '\n') after++;
  }
  if (s->text[after] != '\n') return refuse(s, FAULT_AFTER, s->line, s->at - s->line_start + 1);
  end_line(s, after);
  return STEP_LAST;
}

/* Reads the next field of a record into `f`: STEP_FIELD, STEP_LAST,
 * STEP_FAULT or STEP_MORE, which leaves the scan part way, for its caller
 * to put back. `f` points into the scan's text. */
static enum step next_field (struct scan *s, struct field *f) {
  if (s->at < s->size && s->text[s->at] == '"') return quoted_field(s, f);
  f->start = s->text + s->at;
  f->doubled = false;
  f->size = find_special(f->start, s->size - s->at, s->delimiter);
  size_t stop = s->at + f->size;
  if (stop == s->size) {
    if (s->more) return STEP_MORE;
    s->at = stop;
    return STEP_LAST;
  }
  if (s->text[stop] == '"') return refuse(s, FAULT_STRAY, s->line, stop - s->line_start + 1);
  if (s->text[stop] == '\n') {
    if (f->size > 0 && f->start[f->size - 1] == '\r') f->size--;
    end_line(s, stop);
    return STEP_LAST;
  }
  s->at = stop + 1;
  return STEP_FIELD;
}

/* Writes the value of `f`, each doubled quote as one, to `out`, which has
 * room for f->size bytes. Returns the value's size. */
static size_t field_value (const struct field *f, char *out) {
  const char *at = f->start, *end = at + f->size;
  char *put = out;
  const char *quote;
  while ((quote = cosmic_find_byte(at, '"', (size_t)(end - at))) != NULL) {
    size_t run = (size_t)(quote + 1 - at);
    memcpy(put, at, run);
    put += run;
    at = quote + 2;
  }
  memcpy(put, at, (size_t)(end - at));
  return (size_t)(put - out) + (size_t)(end - at);
}

/* What [`cosmic.csv`]'s readers call. */

static void push_field (lua_State *L, const struct field *f) {
  if (!f->doubled) {
    lua_pushlstring(L, f->start, f->size);
    return;
  }
  luaL_Buffer b;
  char *out = luaL_buffinitsize(L, &b, f->size);
  luaL_pushresultsize(&b, field_value(f, out));
}

static char check_delimiter (lua_State *L, int arg) {
  size_t size = 0;
  const char *delimiter = luaL_checklstring(L, arg, &size);
  luaL_argcheck(L, size == 1, arg, "one byte expected");
  return delimiter[0];
}

/* Starts a scan of argument 1 by the delimiter in argument 2. */
static void check_scan (lua_State *L, struct scan *s) {
  size_t size = 0;
  /* A number is not read as its digits. */
  luaL_checktype(L, 1, LUA_TSTRING);
  const char *text = lua_tolstring(L, 1, &size);
  scan_start(s, text, size, check_delimiter(L, 2), false);
}

/* Returns nil, the fault's name in internal/cosmic/csv.d.tl, its line and
 * column, and the record's fields where it is "width". */
static int refused (lua_State *L, const struct scan *s) {
  static const char *const names[] = {
    [FAULT_UNCLOSED] = "unclosed", [FAULT_STRAY] = "stray", [FAULT_AFTER] = "after", [FAULT_WIDTH] = "width",
    [FAULT_NUL] = "nul",  /* only the virtual table refuses one */
  };
  lua_pushnil(L);
  lua_pushstring(L, names[s->fault]);
  lua_pushinteger(L, s->fault_line);
  lua_pushinteger(L, s->fault_column);
  lua_pushinteger(L, s->fault == FAULT_WIDTH ? (lua_Integer)s->fields : 0);
  return 5;
}

/* The most fields of a record kept on the stack until its table is made,
 * at its size. A wider record's table grows past them. */
#define STACKED 64

/* Pushes the list of the fields of the record that begins where `s` is,
 * or nothing for STEP_FAULT. */
static enum step push_record (lua_State *L, struct scan *s) {
  struct field f = { NULL, 0, false };
  enum step step;
  int base = lua_gettop(L) + 1, count = 0;
  lua_pushnil(L);
  do {
    step = next_field(s, &f);
    if (step == STEP_FAULT) break;
    push_field(L, &f);
    count++;
  } while (step == STEP_FIELD && count < STACKED);
  lua_createtable(L, count, 0);
  lua_replace(L, base);
  for (int i = count; i > 0; i--) lua_rawseti(L, base, i);
  for (lua_Integer i = count + 1; step == STEP_FIELD; i++) {
    step = next_field(s, &f);
    if (step == STEP_FAULT) break;
    push_field(L, &f);
    lua_rawseti(L, base, i);
  }
  if (step == STEP_FAULT) lua_settop(L, base - 1);
  return step;
}

/* `records(text, delimiter, most)`: at most `most` records of `text`, blank
 * lines left out, each a list of its fields, and the line each began on;
 * or what [`refused`] returns. */
static int csv_records (lua_State *L) {
  struct scan s;
  check_scan(L, &s);
  lua_Integer most = luaL_optinteger(L, 3, LUA_MAXINTEGER);
  lua_settop(L, 3);
  luaL_checkstack(L, STACKED + 8, NULL);
  lua_newtable(L);
  lua_newtable(L);
  for (lua_Integer count = 1; count <= most;) {
    enum step step = begin_record(&s);
    if (step == STEP_END) break;
    if (step == STEP_BLANK) continue;
    lua_pushinteger(L, s.line);
    lua_rawseti(L, 5, count);
    if (push_record(L, &s) == STEP_FAULT) return refused(L, &s);
    lua_rawseti(L, 4, count++);
  }
  return 2;
}

/* Appends a row of argument 3's one key and the empty field, at `line`. */
static void add_empty_row (lua_State *L, int64_t line, lua_Integer count) {
  lua_createtable(L, 0, 1);
  lua_rawgeti(L, 3, 1);
  lua_pushliteral(L, "");
  lua_rawset(L, -3);
  lua_rawseti(L, 4, count);
  lua_pushinteger(L, line);
  lua_rawseti(L, 5, count);
}

/* `rows(text, delimiter, keys)`: each record of `text` after its first as a
 * table from `keys`, one for each field of the first, to its field, and the
 * line each began on; or what [`refused`] returns, for a record of
 * another width too. Under one key a blank line before a later record is a
 * row of one empty field. */
static int csv_rows (lua_State *L) {
  struct scan s;
  check_scan(L, &s);
  luaL_checktype(L, 3, LUA_TTABLE);
  lua_settop(L, 3);
  size_t width = cosmic_size(lua_rawlen(L, 3));
  lua_newtable(L);
  lua_newtable(L);
  bool header = true;
  lua_Integer count = 0;
  int64_t blanks = 0;  /* the blank lines just passed that may be rows */
  for (;;) {
    int64_t line = s.line;
    enum step step = begin_record(&s);
    if (step == STEP_END) break;
    if (step == STEP_BLANK) {
      if (!header && width == 1) blanks++;
      continue;
    }
    for (; blanks > 0; blanks--) add_empty_row(L, line - blanks, ++count);
    if (!header) lua_createtable(L, 0, (int)(width < INT32_MAX ? width : INT32_MAX));
    size_t fields = 0;
    do {
      struct field f = { NULL, 0, false };
      step = next_field(&s, &f);
      if (step == STEP_FAULT) return refused(L, &s);
      if (++fields <= width && !header) {
        lua_rawgeti(L, 3, (lua_Integer)fields);
        push_field(L, &f);
        lua_rawset(L, -3);
      }
    } while (step == STEP_FIELD);
    if (header) {
      luaL_argcheck(L, fields == width, 3, "a key for each field of the header expected");
      header = false;
      continue;
    }
    if (fields != width) {
      refuse_width(&s, line, fields, width);
      return refused(L, &s);
    }
    lua_rawseti(L, 4, ++count);
    lua_pushinteger(L, line);
    lua_rawseti(L, 5, count);
  }
  return 2;
}

/* The bytes `field` takes as written: `size`, or where a reader would take
 * it for something else, those in quotes with each quote doubled. */
static uint64_t written_size (const char *field, size_t size, char delimiter, bool quote_empty) {
  bool plain = find_special(field, size, delimiter) == size && cosmic_find_byte(field, '\r', size) == NULL &&
               !(size >= 3 && memcmp(field, "\xEF\xBB\xBF", 3) == 0) && !(quote_empty && size == 0);
  if (plain) return size;
  uint64_t written = (uint64_t)size + 2;
  for (const char *at = field, *end = field + size;
       (at = cosmic_find_byte(at, '"', (size_t)(end - at))) != NULL; at++)
    written++;
  return written;
}

/* Writes `field` to `out` in the `written` bytes [`written_size`] gave. */
static char *write_field (char *out, const char *field, size_t size, uint64_t written) {
  if (written == size) {
    memcpy(out, field, size);
    return out + size;
  }
  const char *at = field, *end = field + size, *quote;
  *out++ = '"';
  while ((quote = cosmic_find_byte(at, '"', (size_t)(end - at))) != NULL) {
    size_t run = (size_t)(quote + 1 - at);
    memcpy(out, at, run);
    out += run;
    *out++ = '"';
    at = quote + 1;
  }
  memcpy(out, at, (size_t)(end - at));
  out += end - at;
  *out++ = '"';
  return out;
}

/* `encode_field(field, delimiter, quote_empty)`: `field` as text. */
static int csv_encode_field (lua_State *L) {
  size_t size = 0;
  const char *field = luaL_checklstring(L, 1, &size);
  uint64_t written = written_size(field, size, check_delimiter(L, 2), lua_toboolean(L, 3));
  if (written == size) {
    lua_pushvalue(L, 1);
    return 1;
  }
  luaL_Buffer b;
  write_field(luaL_buffinitsize(L, &b, cosmic_size(written)), field, size, written);
  luaL_pushresultsize(&b, (size_t)written);
  return 1;
}

/* `encode(records, delimiter, line_end)`: the records as text, or nil and
 * why. The lists are read raw, twice: once for the text's size, and once to
 * write it. No Lua code runs between the two, so both read the same. */
static int csv_encode (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  char delimiter = check_delimiter(L, 2);
  size_t end_size = 0;
  /* One string may be a field many times over, so the text may be larger
   * than memory is. */
  uint64_t total = 0;
  const char *line_end = luaL_checklstring(L, 3, &end_size);
  lua_settop(L, 3);
  for (lua_Integer i = 1; lua_rawgeti(L, 1, i) != LUA_TNIL; i++) {
    if (!lua_istable(L, 4)) {
      lua_pushfstring(L, "record %I is a %s, not a list of fields", i, luaL_typename(L, 4));
      return cosmic_refused_from_top(L);
    }
    lua_Integer count = (lua_Integer)lua_rawlen(L, 4);
    if (count == 0) {
      lua_pushfstring(L, "record %I has no fields, which CSV cannot hold", i);
      return cosmic_refused_from_top(L);
    }
    for (lua_Integer k = 1; k <= count; k++) {
      if (lua_rawgeti(L, 4, k) != LUA_TSTRING) {
        lua_pushfstring(L, "record %I, field %I is a %s, not a string", i, k, luaL_typename(L, 5));
        return cosmic_refused_from_top(L);
      }
      size_t size = 0;
      const char *field = lua_tolstring(L, 5, &size);
      total += written_size(field, size, delimiter, count == 1) + (k > 1);
      lua_pop(L, 1);
    }
    total += end_size;
    lua_pop(L, 1);
  }
  lua_settop(L, 3);
  luaL_Buffer b;
  char *out = luaL_buffinitsize(L, &b, cosmic_size(total));
  int top = lua_gettop(L);
  for (lua_Integer i = 1; lua_rawgeti(L, 1, i) != LUA_TNIL; i++) {
    lua_Integer count = (lua_Integer)lua_rawlen(L, -1);
    for (lua_Integer k = 1; k <= count; k++) {
      lua_rawgeti(L, top + 1, k);
      size_t size = 0;
      const char *field = lua_tolstring(L, -1, &size);
      if (k > 1) *out++ = delimiter;
      out = write_field(out, field, size, written_size(field, size, delimiter, count == 1));
      lua_pop(L, 1);
    }
    memcpy(out, line_end, end_size);
    out += end_size;
    lua_pop(L, 1);
  }
  lua_settop(L, top);
  luaL_pushresultsize(&b, (size_t)total);
  return 1;
}

static const luaL_Reg module[] = {
  {"encode", csv_encode},
  {"encode_field", csv_encode_field},
  {"records", csv_records},
  {"rows", csv_rows},
  {NULL, NULL},
};

int cosmic_open_csv (lua_State *L) {
  luaL_newlib(L, module);
  return 1;
}

/* The virtual table. A cursor reads a file through a window that holds at
 * least the record it is on, so a file is never held whole. */

/* The window's first size, doubled while a record does not fit it. */
#define WINDOW 65536

/* The most bytes of the name a connection holds a text under, its NUL one. */
#define HELD_KEY 64

/* A text a connection holds for its tables: one reference is the
 * connection's, and one each table's that reads it. */
struct held_text {
  size_t references;
  size_t size;
  char bytes[];
};

struct csv_table {
  sqlite3_vtab base;
  sqlite3 *db;
  char *path;  /* the file to read, or NULL to read `text` */
  char *text;  /* the table's own, unless `held` is what holds it */
  size_t size;
  struct held_text *held;
  char delimiter;
  size_t width;  /* the header's fields, and the table's columns */
};

/* What reads a table's records: its text, or its file through a window. */
struct source {
  struct scan scan;
  sqlite3 *db;
  int fd;  /* -1 where no file is open */
  char *window;
  size_t room;
};

struct csv_cursor {
  sqlite3_vtab_cursor base;
  struct source source;
  bool begun;  /* the header has been read */
  bool ended;
  /* The row is the first of `blanks` blank lines before the record held
   * in `fields`, or that record where `blanks` is 0. */
  int64_t blanks;
  int64_t line;         /* the row's line */
  int64_t record_line;  /* the held record's */
  struct field fields[];
};

static void source_close (struct source *in) {
  if (in->fd >= 0) cosmic_close_file(in->fd);
  in->fd = -1;
  sqlite3_free(in->window);
  in->window = NULL;
  in->room = 0;
}

/* Fails a call with `*message` made from `format`. */
__attribute__((format(printf, 2, 3)))
static int fail (char **message, const char *format, ...) {
  va_list args;
  va_start(args, format);
  sqlite3_free(*message);
  *message = sqlite3_vmprintf(format, args);
  va_end(args);
  return *message == NULL ? SQLITE_NOMEM : SQLITE_ERROR;
}

/* Fails a call with the scan's fault, in the words of cosmic/csv.tl's
 * `refused`. */
static int fail_scan (char **message, const struct scan *s) {
  static const char *const words[] = {
    [FAULT_UNCLOSED] = "unclosed quote opened",
    [FAULT_STRAY] = "a quote inside an unquoted field",
    [FAULT_AFTER] = "after a closing quote, expected the delimiter or the end of the line",
    [FAULT_WIDTH] = "the record has",
    [FAULT_NUL] = "the record holds a NUL byte",
  };
  char counts[80] = "";
  if (s->fault == FAULT_WIDTH)
    snprintf(counts, sizeof counts, " %zu field%s, the header %zu", s->fields, s->fields == 1 ? "" : "s", s->width);
  return fail(message, "%s%s at line %lld, column %lld", words[s->fault], counts, (long long)s->fault_line,
              (long long)s->fault_column);
}

/* Moves the window's unread bytes to its start and reads after them until
 * it is full or the file ends. A window they already fill is doubled, so
 * reading a long record again from its start costs no more than twice
 * what reading it once does. */
static int source_fill (struct source *in, char **message) {
  struct scan *s = &in->scan;
  size_t held = s->size - s->at;
  if (in->window != NULL) memmove(in->window, s->text + s->at, held);
  if (in->window == NULL || held == in->room) {
    size_t room = in->window == NULL ? WINDOW : in->room * 2;
    char *grown = sqlite3_realloc64(in->window, room);
    if (grown == NULL) return SQLITE_NOMEM;
    in->window = grown;
    in->room = room;
  }
  s->text = in->window;
  s->at = s->line_start = 0;
  while (held < in->room) {
    ssize_t got;
    COSMIC_RETRY(got, read(in->fd, in->window + held, in->room - held));
    if (got < 0) return fail(message, "cannot read the file: %s", cosmic_errno_describe(errno, NULL));
    if (got == 0) {
      s->more = false;
      break;
    }
    held += (size_t)got;
  }
  s->size = held;
  return SQLITE_OK;
}

/* The blank lines, or the fields of a record, read between looks at the
 * call's time limit. */
#define STEPS_A_LOOK 65536

/* Puts `in`, closed, at the start of what `table` reads. */
static int source_open (struct source *in, const struct csv_table *table, char **message) {
  in->db = table->db;
  if (table->path == NULL) {
    scan_start(&in->scan, table->text, table->size, table->delimiter, false);
    return SQLITE_OK;
  }
  if (sqlite3_limit(in->db, SQLITE_LIMIT_ATTACHED, -1) == 0)
    return fail(message, "a connection that may attach no database opens no file: its \"attached\" limit is 0");
  COSMIC_RETRY(in->fd, open(table->path, O_RDONLY | O_CLOEXEC));
  if (in->fd < 0)
    return fail(message, "cannot open the file: %s", cosmic_errno_describe(errno, NULL));
  scan_start(&in->scan, "", 0, table->delimiter, true);
  int rc = source_fill(in, message);
  if (rc != SQLITE_OK) return rc;
  scan_start(&in->scan, in->scan.text, in->scan.size, table->delimiter, in->scan.more);
  return SQLITE_OK;
}

/* Reads the next record: its fields' number into `*count`, the first
 * `room` of them into `fields`, its line into `*line`, and into `*blanks`
 * the blank lines just before it. `*count` is 0 at the end. SQLite asks its
 * progress handler nothing until this returns, so a long read asks: at each
 * STEPS_A_LOOK and each fill of the window. One long field in memory is read
 * with no look, at the speed of a byte scan. */
static int source_record (struct source *in, struct field *fields, size_t room, size_t *count, int64_t *line,
                          int64_t *blanks, char **message) {
  struct scan *s = &in->scan;
  *blanks = 0;
  for (;;) {
    struct scan before = *s;
    size_t found = 0;
    enum step step = begin_record(s);
    if (step == STEP_BLANK) {
      if (++*blanks % STEPS_A_LOOK == 0 && cosmic_sqlite_stopped(in->db)) return SQLITE_INTERRUPT;
      continue;
    }
    if (step == STEP_RECORD) {
      do {
        struct field f = { NULL, 0, false };
        step = next_field(s, &f);
        if (found < room) fields[found] = f;
        if (++found % STEPS_A_LOOK == 0 && cosmic_sqlite_stopped(in->db)) return SQLITE_INTERRUPT;
      } while (step == STEP_FIELD);
    }
    if (step == STEP_FAULT) return fail_scan(message, s);
    if (step == STEP_MORE) {
      *s = before;
      if (cosmic_sqlite_stopped(in->db)) return SQLITE_INTERRUPT;
      int rc = source_fill(in, message);
      if (rc != SQLITE_OK) return rc;
      continue;
    }
    /* SQL's text functions end a text at a NUL. */
    if (found > 0 && memchr(before.text + before.at, 0, s->at - before.at) != NULL) {
      refuse(s, FAULT_NUL, before.line, 1);
      return fail_scan(message, s);
    }
    *count = found;
    *line = before.line;
    return SQLITE_OK;
  }
}

static const char *skip_blanks (const char *at) {
  return at + strspn(at, " \t\r\n");
}

/* The value of the table argument `argument` where its name is `name`, its
 * quotes removed, as a string to free. NULL where the name is another, and
 * where `*rc` is set: memory is short, or the value does not end at its closing quote. */
static char *argument_value (const char *argument, const char *name, char **message, int *rc) {
  size_t length = strlen(name);
  const char *at = skip_blanks(argument);
  if (sqlite3_strnicmp(at, name, (int)length) != 0) return NULL;
  at = skip_blanks(at + length);
  if (*at != '=') return NULL;
  at = skip_blanks(at + 1);
  char *value = sqlite3_mprintf("%s", at);
  if (value == NULL) {
    *rc = SQLITE_NOMEM;
    return NULL;
  }
  char quote = *at;
  if (quote != '\'' && quote != '"') {
    size_t size = strlen(value);
    while (size > 0 && strchr(" \t\r\n", value[size - 1]) != NULL) size--;
    value[size] = '\0';
    return value;
  }
  char *put = value;
  bool closed = false;
  for (at++; *at != '\0'; at++) {
    closed = *at == quote && *++at != quote;
    if (closed) break;
    *put++ = *at;
  }
  *put = '\0';
  if (!closed || *skip_blanks(at) != '\0') {
    sqlite3_free(value);
    *rc = fail(message, "%s= takes one quoted value", name);
    return NULL;
  }
  return value;
}

static void release_held (void *context) {
  struct held_text *held = context;
  if (--held->references == 0) sqlite3_free(held);
}

/* The name a connection holds the text `name` under, in `key`; false where
 * `name` is too long to be one. Nothing is allocated, so that letting go
 * of a text cannot fail. */
static bool held_key (char key[HELD_KEY], const char *name) {
  int size = snprintf(key, HELD_KEY, "cosmic.csv.%s", name);
  return size >= 0 && size < HELD_KEY;
}

int cosmic_csv_hold (sqlite3 *db, const char *name, const char *text, size_t size) {
  char key[HELD_KEY];
  if (!held_key(key, name)) return SQLITE_MISUSE;
  if (text == NULL) return sqlite3_set_clientdata(db, key, NULL, NULL);
  struct held_text *held = sqlite3_malloc64(sizeof *held + size);
  if (held == NULL) return SQLITE_NOMEM;
  held->references = 1;
  held->size = size;
  memcpy(held->bytes, text, size);
  /* Where it fails it has released `held`. */
  return sqlite3_set_clientdata(db, key, held, release_held);
}

/* Has `table` read the text its connection holds as `name`, which it frees. */
static int take_held (struct csv_table *table, char *name, char **message) {
  char key[HELD_KEY];
  struct held_text *held = held_key(key, name) ? sqlite3_get_clientdata(table->db, key) : NULL;
  int rc = held == NULL ? fail(message, "no text is held as '%s'", name) : SQLITE_OK;
  sqlite3_free(name);
  if (held == NULL) return rc;
  held->references++;
  table->held = held;
  table->text = held->bytes;
  table->size = held->size;
  return SQLITE_OK;
}

static int csv_disconnect (sqlite3_vtab *base) {
  struct csv_table *table = (struct csv_table *)base;
  sqlite3_free(table->path);
  if (table->held != NULL) release_held(table->held);
  else sqlite3_free(table->text);
  sqlite3_free(table);
  return SQLITE_OK;
}

/* Reads the arguments after the module's, database's and table's names. */
static int read_arguments (struct csv_table *table, int argc, const char *const *argv, char **message) {
  table->delimiter = ',';
  for (int i = 3; i < argc; i++) {
    int rc = SQLITE_OK;
    char *delimiter = NULL, *held = NULL;
    char **into = NULL;
    char *value = argument_value(argv[i], "filename", message, &rc);
    if (value != NULL) {
      into = &table->path;
    } else if (rc == SQLITE_OK && (value = argument_value(argv[i], "data", message, &rc)) != NULL) {
      into = &table->text;
    } else if (rc == SQLITE_OK && (value = argument_value(argv[i], "delimiter", message, &rc)) != NULL) {
      into = &delimiter;
    } else if (rc == SQLITE_OK && (value = argument_value(argv[i], "held", message, &rc)) != NULL) {
      into = &held;
    }
    if (rc != SQLITE_OK) return rc;
    if (into == NULL)
      return fail(message, "'%s' is not filename=, data= or delimiter=", argv[i]);
    if (*into != NULL || (into == &held && table->text != NULL)) {
      sqlite3_free(value);
      return fail(message, "'%s' is given twice", argv[i]);
    }
    *into = value;
    if (held != NULL && (rc = take_held(table, held, message)) != SQLITE_OK) return rc;
    if (into == &table->text) table->size = strlen(value);
    if (delimiter != NULL) {
      bool one = strlen(delimiter) == 1 && strchr("\"\r\n", delimiter[0]) == NULL;
      table->delimiter = delimiter[0];
      sqlite3_free(delimiter);
      if (!one) return fail(message, "the delimiter is one byte, and not a quote or a line break");
    }
  }
  if ((table->path == NULL) == (table->text == NULL))
    return fail(message, "give filename= or data=, one of them");
  return SQLITE_OK;
}

/* Declares a column for each field of the header. */
static int declare (sqlite3 *db, struct csv_table *table, char **message) {
  struct source in = { .fd = -1 };
  int64_t line, blanks;
  int rc = source_open(&in, table, message);
  if (rc == SQLITE_OK) rc = source_record(&in, NULL, 0, &table->width, &line, &blanks, message);
  source_close(&in);
  if (rc != SQLITE_OK) return rc;
  if (table->width == 0) return fail(message, "the CSV holds no header");
  int most = sqlite3_limit(db, SQLITE_LIMIT_COLUMN, -1);
  if (table->width > (size_t)most)
    return fail(message, "the header has %llu fields, and a table at most %d columns",
                (unsigned long long)table->width, most);
  sqlite3_str *schema = sqlite3_str_new(db);
  for (size_t i = 0; i < table->width; i++)
    sqlite3_str_appendf(schema, "%s c%d TEXT", i == 0 ? "CREATE TABLE x(" : ",", (int)i);
  sqlite3_str_appendall(schema, ")");
  char *sql = sqlite3_str_finish(schema);
  if (sql == NULL) return SQLITE_NOMEM;
  rc = sqlite3_declare_vtab(db, sql);
  sqlite3_free(sql);
  return rc;
}

static int csv_connect (sqlite3 *db, void *context, int argc, const char *const *argv, sqlite3_vtab **made,
                        char **message) {
  (void)context;
  /* A database file's own schema would choose which file of the program's
   * user a query reads; only the connection's statements make a temp one. */
  if (sqlite3_stricmp(argv[1], "temp") != 0)
    return fail(message, "a csv table must be in the temp schema");
  struct csv_table *table = sqlite3_malloc64(sizeof *table);
  if (table == NULL) return SQLITE_NOMEM;
  memset(table, 0, sizeof *table);
  table->db = db;
  int rc = read_arguments(table, argc, argv, message);
  if (rc == SQLITE_OK) rc = declare(db, table, message);
  if (rc != SQLITE_OK) {
    csv_disconnect(&table->base);
    return rc;
  }
  /* No view or trigger of a database file reads one either. */
  sqlite3_vtab_config(db, SQLITE_VTAB_DIRECTONLY);
  *made = &table->base;
  return SQLITE_OK;
}

/* Apart from xConnect, so that the module's name is not itself a table. */
static int csv_create (sqlite3 *db, void *context, int argc, const char *const *argv, sqlite3_vtab **made,
                       char **message) {
  return csv_connect(db, context, argc, argv, made, message);
}

static int csv_best_index (sqlite3_vtab *base, sqlite3_index_info *info) {
  (void)base;
  info->estimatedCost = 1000000;
  return SQLITE_OK;
}

static int csv_open (sqlite3_vtab *base, sqlite3_vtab_cursor **made) {
  struct csv_table *table = (struct csv_table *)base;
  size_t size = sizeof(struct csv_cursor) + table->width * sizeof(struct field);
  struct csv_cursor *cursor = sqlite3_malloc64(size);
  if (cursor == NULL) return SQLITE_NOMEM;
  memset(cursor, 0, size);
  cursor->source.fd = -1;
  *made = &cursor->base;
  return SQLITE_OK;
}

static int csv_close (sqlite3_vtab_cursor *base) {
  struct csv_cursor *cursor = (struct csv_cursor *)base;
  source_close(&cursor->source);
  sqlite3_free(cursor);
  return SQLITE_OK;
}

static int csv_next (sqlite3_vtab_cursor *base) {
  struct csv_cursor *cursor = (struct csv_cursor *)base;
  size_t width = ((struct csv_table *)base->pVtab)->width, count = 0;
  char **message = &base->pVtab->zErrMsg;
  if (cursor->blanks > 0) {
    cursor->blanks--;
    cursor->line = cursor->blanks > 0 ? cursor->line + 1 : cursor->record_line;
    return SQLITE_OK;
  }
  int rc = source_record(&cursor->source, cursor->fields, width, &count, &cursor->record_line, &cursor->blanks,
                         message);
  if (rc != SQLITE_OK) return rc;
  cursor->ended = count == 0;
  if (cursor->ended) return SQLITE_OK;
  if (count != width) {
    refuse_width(&cursor->source.scan, cursor->record_line, count, width);
    return fail_scan(message, &cursor->source.scan);
  }
  /* A blank line is a row only under a header of one field. */
  if (!cursor->begun || width > 1) cursor->blanks = 0;
  cursor->begun = true;
  cursor->line = cursor->record_line - cursor->blanks;
  return SQLITE_OK;
}

static int csv_filter (sqlite3_vtab_cursor *base, int number, const char *text, int argc, sqlite3_value **argv) {
  (void)number;
  (void)text;
  (void)argc;
  (void)argv;
  struct csv_cursor *cursor = (struct csv_cursor *)base;
  source_close(&cursor->source);
  cursor->begun = cursor->ended = false;
  cursor->blanks = 0;
  int rc = source_open(&cursor->source, (struct csv_table *)base->pVtab, &base->pVtab->zErrMsg);
  return rc == SQLITE_OK ? csv_next(base) : rc;
}

static int csv_eof (sqlite3_vtab_cursor *base) {
  return ((struct csv_cursor *)base)->ended;
}

static int csv_column (sqlite3_vtab_cursor *base, sqlite3_context *ctx, int index) {
  struct csv_cursor *cursor = (struct csv_cursor *)base;
  const struct field *f = &cursor->fields[index];
  if (cursor->blanks > 0) {
    sqlite3_result_text(ctx, "", 0, SQLITE_STATIC);
  } else if (!f->doubled) {
    sqlite3_result_text64(ctx, f->start, f->size, SQLITE_TRANSIENT, SQLITE_UTF8);
  } else {
    char *value = sqlite3_malloc64(f->size);
    if (value == NULL) return SQLITE_NOMEM;
    sqlite3_result_text64(ctx, value, field_value(f, value), sqlite3_free, SQLITE_UTF8);
  }
  return SQLITE_OK;
}

static int csv_rowid (sqlite3_vtab_cursor *base, sqlite3_int64 *rowid) {
  *rowid = ((struct csv_cursor *)base)->line;
  return SQLITE_OK;
}

static const sqlite3_module csv_module = {
  .xCreate = csv_create,
  .xConnect = csv_connect,
  .xBestIndex = csv_best_index,
  .xDisconnect = csv_disconnect,
  .xDestroy = csv_disconnect,
  .xOpen = csv_open,
  .xClose = csv_close,
  .xFilter = csv_filter,
  .xNext = csv_next,
  .xEof = csv_eof,
  .xColumn = csv_column,
  .xRowid = csv_rowid,
};

int cosmic_csv_module (sqlite3 *db) {
  return sqlite3_create_module(db, "csv", &csv_module, NULL);
}
