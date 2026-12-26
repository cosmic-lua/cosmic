/* The module store (store.h): the databases that `require` reads. */
#define _POSIX_C_SOURCE 200809L /* unsetenv */

#include "store.h"

#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "assertions.h"
#include "bigint.h"
#include "text.h"
#include "check.h"
#include "cipher.h"
#include "fail.h"
#include "fields.h"
#include "lauxlib.h"
#include "compress.h"
#include "coverage.h"
#include "crypto.h"
#include "csv.h"
#include "delta.h"
#include "dns.h"
#include "executable.h"
#include "hash.h"
#include "regex.h"
#include "scrypt.h"
#include "hpack.h"
#include "chunks.h"
#include "html.h"
#include "image.h"
#include "process.h"
#include "profile.h"
#include "protobuf.h"
#include "sign.h"
#include "tls.h"
#include "trust.h"
#include "socket.h"
#include "json.h"
#include "lexer.h"
#include "guard.h"
#include "memory.h"
#include "meta.h"
#include "portable.h"
#include "sqlite.h"
#include "startup.h"
#include "surface.h"
#include "tags.h"
#include "vector.h"
#include "xml.h"

#define STORE_LIST "cosmic.store.databases"
#define STORE_ARTIFACT "cosmic.store.artifact"
#ifndef COSMIC_TARGET_NAME
#error "build.zig must define COSMIC_TARGET_NAME"
#endif

/* A prepare or a step that fails for a reason other than "no such row"
 * means the artifact database itself cannot be trusted -- truncated,
 * corrupted, or not a database at all despite its validated range. There is
 * no caller to hand that to: the process exits. */
static _Noreturn void die_unreadable (sqlite3 *db) {
  fprintf(stderr, "cosmic: the attached database is unreadable: %s\n",
          sqlite3_errmsg(db));
  exit(2); /* exits: a database this broken has no well-formed result to
              return, honest or otherwise */
}

/* What this process has read of the binary's own modules, for a test
 * that started it (internal/build/test_worker.tl): each module, stub or
 * declaration it read by name, each other part of the database
 * ([`observe_part`]), and whether it read any of the first another
 * way -- a scan, a join, the program's bytes -- with what first did, so
 * that a key of the test could hold only what it read. Told to the test
 * as the process ends ([`cosmic_store_write_observed`]). Names are
 * kept once each, in the order first read; a name that does not fit
 * [`OBSERVED_NAME`] is told as a read of every module. */
#define OBSERVED_NAME 256
static struct {
  char (*names)[OBSERVED_NAME];
  size_t count, capacity;
  /* Why the process read every module, or "" while it has not. */
  char all[128];
  /* Set while the store reads a module by name itself, so its own
   * lookups are not told as reads of every module. */
  int by_name;
} observed;

bool cosmic_store_unfolded;

void cosmic_store_observe_all (const char *why) {
  if (observed.all[0] != '\0') return;
  snprintf(observed.all, sizeof observed.all, "%s", why[0] == '\0' ? "?" : why);
}

void cosmic_store_observe_file (void) {
  if (observed.by_name == 0) cosmic_store_observe_all("it opened the program's file");
}

static void observe (const char *name) {
  size_t length = strlen(name);
  /* No module is named "": a read by that name reads none. */
  if (length == 0) return;
  if (length >= OBSERVED_NAME || strchr(name, '\n') != NULL) {
    cosmic_store_observe_all("a module name too long to tell");
    return;
  }
  for (size_t i = 0; i < observed.count; i++) {
    if (strcmp(observed.names[i], name) == 0) return;
  }
  if (observed.count == observed.capacity) {
    size_t capacity = observed.capacity == 0 ? 64 : observed.capacity * 2;
    void *grown = realloc(observed.names, capacity * sizeof *observed.names);
    if (grown == NULL) {
      cosmic_store_observe_all("no memory to keep the modules read");
      return;
    }
    observed.names = grown;
    observed.capacity = capacity;
  }
  memcpy(observed.names[observed.count++], name, length + 1);
}

/* Tells a read of `what` named `name`: "table docs", "list modules", "meta
 * compiled_by". No module's name holds a space, so none is one of these. */
static void observe_part (const char *what, const char *name) {
  char part[OBSERVED_NAME];
  int length = snprintf(part, sizeof part, "%s %s", what, name);
  if (length < 0 || (size_t)length >= sizeof part) {
    cosmic_store_observe_all("a name of the program's too long to tell");
    return;
  }
  observe(part);
}

/* The binary's database's watch (`cosmic_sqlite_hold_to_queries_watched`, [`core/sqlite.c`]):
 * a column of a module's, stub's or declaration's contents read other than
 * by the store's own lookup of one name is a read of every module. The
 * names (`path`), what kind each is and its file are the list of them, told
 * as "list modules"; and any other table read is told whole, as "table
 * docs", inside a lookup by name too, which names only what it reads of the
 * modules, of what they import and of meta. internal/build/declared_key.tl's `program_parts`
 * digests each by the same name. A pragma other than one that reads the
 * schema or says whether the database changed (`data_version`), or
 * `dbstat`, reads every module's pages. */
static void watch_binary (const char *named, const char *column) {
  /* A query may name a table in any case, and SQLite gives a table it reads
   * no column of as the query spells it: told in lower case, as the parts
   * are named. */
  char table[OBSERVED_NAME];
  size_t length = strlen(named);
  if (length >= sizeof table) {
    cosmic_store_observe_all("a query read a table of a name too long to tell");
    return;
  }
  for (size_t i = 0; i <= length; i++)
    table[i] = named[i] >= 'A' && named[i] <= 'Z' ? (char)(named[i] - 'A' + 'a') : named[i];
  /* Of tables no name tells, inside a lookup by name too. */
  if (strcmp(table, "join") == 0) {
    cosmic_store_observe_all("a query joined tables by their columns' names");
    return;
  }
  bool contents = strcmp(table, "modules") == 0 || strcmp(table, "stubs") == 0 ||
                  strcmp(table, "decls") == 0;
  bool summed = strcmp(table, "dbstat") == 0;
  if (observed.by_name && (contents || summed || strcmp(table, "pragma") == 0 || strcmp(table, "meta") == 0 ||
                           strcmp(table, "imports") == 0 || strcmp(table, "decl_imports") == 0)) {
    return;
  }
  /* What sums or checks the database's pages reads every module. */
  if (summed || strcmp(table, "pragma") == 0) {
    if (!summed && (strcmp(column, "query_only") == 0 || strcmp(column, "data_version") == 0 ||
                    strncmp(column, "table_", 6) == 0 || strncmp(column, "index_", 6) == 0)) {
      return;
    }
  } else if (!contents) {
    observe_part("table", table);
    return;
  } else if (strcmp(column, "path") == 0 || strcmp(column, "kind") == 0 || strcmp(column, "file") == 0) {
    observe_part("list", table);
    return;
  }
  char why[128];
  snprintf(why, sizeof why, "a query read %s%c%s", table, contents ? '.' : ' ', column);
  cosmic_store_observe_all(why);
}

void cosmic_store_write_observed (int fd) {
  if (cosmic_store_unfolded)
    cosmic_store_observe_all("a process gathered its own processes' reads and took none into its own");
  /* After the header, which the file has from the process's start.
   * Written a line at a time with no allocation, since a child about to
   * exec may share its parent's memory. */
  bool ok = true;
  if (observed.all[0] != '\0') ok = dprintf(fd, "all %s\n", observed.all) >= 0;
  for (size_t i = 0; ok && i < observed.count; i++) {
    ok = dprintf(fd, "module %s\n", observed.names[i]) >= 0;
  }
  if (ok) (void)dprintf(fd, "end\n");
}

/* How many times an attached database's busy handler sleeps before it
 * gives up ([`store_wait`]): about a minute of them. */
#define STORE_WAIT_TRIES 1200

/* The busy handler of the databases [`store_attach`] opens, which have no
 * handle to keep a deadline in: it sleeps 1, 2, 4 ... up to 50 ms a try,
 * by the count of tries SQLite passes, so about a minute in all, and
 * stops at once for a signal the innermost guard caught, as a handle's
 * wait does. Any thread may call it: it keeps nothing. */
static int store_wait (void *context, int tries) {
  (void)context;
  if (tries >= STORE_WAIT_TRIES || cosmic_signal_caught()) return 0;
  long ms = tries < 6 ? 1L << tries : 50L;
  struct timespec ts = { 0, ms * 1000000L };
  nanosleep(&ts, NULL);
  return !cosmic_signal_caught();
}

/* Whether a prepare or a step failed for memory rather than for the
 * database: SQLite's own allocation refused. That is the process out of
 * memory, which raises like any allocation, not a database to die of. */
static bool out_of_memory (int rc) { return (rc & 0xff) == SQLITE_NOMEM; }

/* Where the raw `internal.cosmic.*` values live, and who may take one.
 *
 * Most of them are plain modules: `require("internal.cosmic.process")`
 * returns the C table, which the module's declaration
 * (internal/cosmic/process.d.tl) types, and `require` caches it like any
 * other. What keeps a project from requiring one is the build, not the
 * store: a project's program is checked (internal/build/project_refusals.tl) and
 * may not `require` anything under `internal.cosmic`, by a name it
 * computes, through `package`, `debug`, `_G` or `_ENV`, or in a chunk of
 * bytecode; a chunk that `load` builds with no environment has no
 * `require` at all, and the global `require` refuses one to a chunk that
 * `load` built with any (core/surface.c's `surface_require`). Calling the searcher by hand always
 * yielded the same table, so nothing is escalated: the process table's
 * `waitpid` can reap a child no handle of the caller's owns, which
 * [`cosmic.child`] never does, but that is a caller breaking its own
 * bookkeeping, and why the table is off the public surface, not a
 * privilege gained. A project module is no longer refused a raw table at
 * load time: containment is that static rule alone.
 *
 * The four values that steer the process itself are never plain, since
 * `require` would cache them process-wide for any caller: the store (to
 * attach a database, and so to change what `require` loads), the
 * coverage collector's hook, the instruction budget's, and the counting
 * `assert`. Each is handed straight to the loader of the wrappers
 * `raw_modules` lists, as the `extra` argument `require` passes it, and
 * only when that wrapper is loaded trusted. */
#define RAW_TABLE "cosmic.store.raw"

/* Every raw value. `open` builds it, at its first use ([`raw_value`]); it is NULL
 * where other code registers it -- [`cosmic_store_install`] the store,
 * core/surface.c the collector (its raw name, [`internal.cosmic.debug`],
 * holds no debug library). `plain` says `require` returns it by its name. */
static const struct raw_value {
  const char *raw;
  lua_CFunction open;
  int plain;
} raw_values[] = {
  {"internal.cosmic.store", NULL, 0},
  {"internal.cosmic.debug", NULL, 0},
  {"internal.cosmic.sqlite", cosmic_open_sqlite, 1},
  {"internal.cosmic.hash", cosmic_open_hash, 1},
  {"internal.cosmic.regex", cosmic_open_regex, 1},
  {"internal.cosmic.cipher", cosmic_open_cipher, 1},
  {"internal.cosmic.html", cosmic_open_html, 1},
  {"internal.cosmic.vector", cosmic_open_vector, 1},
  {"internal.cosmic.process", cosmic_open_process, 1},
  {"internal.cosmic.errnos", cosmic_open_errnos, 1},
  {"internal.cosmic.compress", cosmic_open_compress, 1},
  {"internal.cosmic.x509", cosmic_open_x509, 1},
  {"internal.cosmic.socket", cosmic_open_socket, 1},
  {"internal.cosmic.json", cosmic_open_json, 1},
  {"internal.cosmic.xml", cosmic_open_xml, 1},
  {"internal.cosmic.tags", cosmic_open_tags, 1},
  {"internal.cosmic.protobuf", cosmic_open_protobuf, 1},
  {"internal.cosmic.sign", cosmic_open_sign, 1},
  {"internal.cosmic.tls", cosmic_open_tls, 1},
  {"internal.cosmic.bigint", cosmic_open_bigint, 1},
  {"internal.cosmic.text", cosmic_open_text, 1},
  {"internal.cosmic.csv", cosmic_open_csv, 1},
  {"internal.cosmic.chunks", cosmic_open_chunks, 1},
  {"internal.cosmic.fields", cosmic_open_fields, 1},
  {"internal.cosmic.image", cosmic_open_image, 1},
  {"internal.cosmic.delta", cosmic_open_delta, 1},
  {"internal.cosmic.dns", cosmic_open_dns, 1},
  {"internal.cosmic.scrypt", cosmic_open_scrypt, 1},
  {"internal.cosmic.hpack", cosmic_open_hpack, 1},
  {"internal.cosmic.lexer", cosmic_open_lexer, 1},
  {"internal.cosmic.steps", cosmic_open_steps, 1},
  {"internal.cosmic.budget", cosmic_open_budget, 0},
  {"internal.cosmic.assertions", cosmic_open_assertions, 0},
};
#define RAW_VALUE_COUNT (sizeof raw_values / sizeof *raw_values)

/* Every wrapper that is handed a raw value when loaded trusted, and the
 * raw value's name. Being listed here is also what reserves a name
 * outside `cosmic.*` and `internal.cosmic.*` for the binary's own tree ([`names_reserved`]), so
 * one entry is the whole grant: a project database can never shadow a
 * wrapper named here, and any `internal.build.*` name not named here stays
 * project first. [`internal.build.test_worker`] gets the store's to attach the
 * store its test is given, as a loader no test can replace.
 * [`internal.build.coverage_hits`] gets the collector's, to read the open window
 * in place, which [`cosmic.coverage`] does not offer. [`internal.build.assertions`]
 * gets the counting `assert`. [`cosmic.fuzz`] gets the instruction budget
 * alone, which shares the coverage collector's hook but none of its
 * collection. */
static const struct raw_module {
  const char *wrapper;
  const char *raw;
} raw_modules[] = {
  {"cosmic.store", "internal.cosmic.store"},
  {"internal.build.artifact", "internal.cosmic.store"},
  {"internal.build.test_worker", "internal.cosmic.store"},
  {"cosmic.coverage", "internal.cosmic.debug"},
  {"internal.build.coverage_hits", "internal.cosmic.debug"},
  {"cosmic.fuzz", "internal.cosmic.budget"},
  {"internal.build.assertions", "internal.cosmic.assertions"},
};
#define RAW_MODULE_COUNT (sizeof raw_modules / sizeof *raw_modules)

/* The harness modules that were wrappers of a raw value and still must not
 * be shadowed by a project's database: [`internal.build.digest`] computes the key
 * of a verdict and [`internal.build.confine`] confines each child a test starts. */
static const char *const reserved_build[] = {"internal.build.confine", "internal.build.digest"};

/* Whether `name` is a raw value `require` returns by its name. */
static int names_plain_raw (const char *name) {
  for (size_t v = 0; v < RAW_VALUE_COUNT; v++) {
    if (raw_values[v].plain && strcmp(name, raw_values[v].raw) == 0) {
      return 1;
    }
  }
  return 0;
}

/* True when `name` resolves from the binary's own database ahead of any
 * project's: everything under `cosmic.*` and `internal.cosmic.*`, and every wrapper in
 * `raw_modules`, which a project could otherwise shadow with a module of
 * its own that loads untrusted and without its raw value. */
static int names_reserved (const char *name) {
  if (strncmp(name, "cosmic.", 7) == 0 || strncmp(name, "internal.cosmic.", 16) == 0) {
    return 1;
  }
  for (size_t m = 0; m < sizeof reserved_build / sizeof *reserved_build; m++) {
    if (strcmp(name, reserved_build[m]) == 0) {
      return 1;
    }
  }
  for (size_t m = 0; m < RAW_MODULE_COUNT; m++) {
    if (strcmp(name, raw_modules[m].wrapper) == 0) {
      return 1;
    }
  }
  return 0;
}

/* True when `name` is a path the binary's own tree owns and the kind is
 * one a running program actually executes -- what earns a module the
 * raw value behind its wrapper, handed at the moment it is loaded. */
static int names_trusted_kind (const char *name, const char *kind) {
  int reserved = strncmp(name, "cosmic.", 7) == 0 ||
                strncmp(name, "internal.cosmic.", 16) == 0 ||
                strncmp(name, "internal.build.", 15) == 0;
  int runnable = kind != NULL &&
                (strcmp(kind, "module") == 0 || strcmp(kind, "main") == 0);
  return reserved && runnable;
}

/* The raw value called `name`: the registry's, or, at its first use, the
 * one its row of `raw_values` opens, which the registry then keeps. Opening
 * them all at the start was a fifth of a small program's instructions.
 * Pushes it and returns 1, or pushes nothing and returns 0. */
static int raw_value (lua_State *L, const char *name) {
  lua_getfield(L, LUA_REGISTRYINDEX, RAW_TABLE);
  if (lua_isnil(L, -1)) {
    lua_pop(L, 1);
    return 0;
  }
  if (lua_getfield(L, -1, name) == LUA_TNIL) {
    lua_pop(L, 1);
    lua_CFunction opener = NULL;
    for (size_t m = 0; m < RAW_VALUE_COUNT && opener == NULL; m++) {
      if (strcmp(name, raw_values[m].raw) == 0) opener = raw_values[m].open;
    }
    if (opener == NULL) {
      lua_pop(L, 1);
      return 0;
    }
    opener(L);
    lua_pushvalue(L, -1);
    lua_setfield(L, -3, name);
  }
  lua_remove(L, -2);
  return 1;
}

/* The raw value handed to the loader of `name`: the value of its row in
 * `raw_modules`. Pushes it and returns 1, or pushes nothing and returns 0
 * where no row of the wrapper has a value. */
static int wrapper_raw (lua_State *L, const char *name) {
  for (size_t m = 0; m < RAW_MODULE_COUNT; m++) {
    if (strcmp(name, raw_modules[m].wrapper) == 0 &&
        raw_value(L, raw_modules[m].raw)) {
      return 1;
    }
  }
  return 0;
}

/* A loader that returns its own upvalue, ignoring whatever it was
 * called with -- what a package.preload entry needs, since the preload
 * searcher calls it with a fixed "extra" of its own. */
static int return_upvalue (lua_State *L) {
  lua_pushvalue(L, lua_upvalueindex(1));
  return 1;
}

/* No more than the database would hold as one value, so a stream that
 * decodes to more fails before it is all in memory, as `inflate` in SQL
 * does ([`core/sqlite.c`]). */
static size_t inflate_limit (sqlite3 *db) {
  return (size_t)sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1);
}

/* Why the module `name`, whose row holds no bytecode at all, cannot be
 * loaded: a row with none is kept for its source alone, as a test's store
 * keeps a module the checker's walk reads that the test's closure does
 * not hold (internal/build/closure_store.tl). */
static void push_source_only (lua_State *L, const char *name) {
  lua_pushfstring(L, "module '%s' has no bytecode in this database: it is "
                     "kept for its source alone (most likely a module a "
                     "test's store keeps for the checker's walk, which the "
                     "test's closure does not hold), so it cannot be "
                     "loaded; require it from the test module to hold it",
                  name);
}

#define STATEMENT_TYPE "cosmic.store.statement"

static int finalize_statement (lua_State *L) {
  sqlite3_stmt **slot = (sqlite3_stmt **)luaL_checkudata(L, 1, STATEMENT_TYPE);
  sqlite3_finalize(*slot);
  *slot = NULL;
  return 0;
}

static const char by_name_query[] = "SELECT bytecode, kind FROM main.modules WHERE path = ?1";

/* Prepares the lookup of one module by name in `db`, with `by_name` set
 * over the prepare alone: nothing there can raise. */
static int prepare_by_name (sqlite3 *db, unsigned flags, sqlite3_stmt **stmt) {
  observed.by_name++;
  int rc = sqlite3_prepare_v3(db, by_name_query, -1, flags, stmt, NULL);
  observed.by_name--;
  return rc;
}

/* The lookup of one module by name in `db`, prepared at the first
 * `require` that searches `db` and kept for the rest of the state, in a
 * registry table keyed by the connection: a start that loads hundreds of
 * modules prepares it once per database, not once per module. Each kept
 * one is held by a userdata whose `__gc` finalizes it, so an allocation
 * that raises here leaks none. A connection the store searches is closed
 * only after its state ([`store_attach`] only adds, and core/main.c
 * closes the binary's after `lua_close`).
 *
 * `*owned` is set where the statement is this call's alone, prepared for
 * it and finalized by [`finish`]: where the kept one is already
 * finalized, as it is when a `__gc` that `lua_close` runs requires a
 * module. A statement kept for a database first searched then is never
 * finalized: its `__gc` is set after the state's last finalizers were
 * chosen, so core/main.c's `sqlite3_close_v2` leaves the connection to the
 * process's exit. No finalizer runs inside a load
 * (patch/lua/19-finalizers-at-calls-gc.txt), so a kept statement is never
 * in use when a load asks for it. NULL, with `*rc` set, when it fails to
 * prepare. */
static sqlite3_stmt *by_name_statement (lua_State *L, sqlite3 *db, int *rc, bool *owned) {
  *owned = false;
  if (lua_getfield(L, LUA_REGISTRYINDEX, COSMIC_STORE_STATEMENTS) != LUA_TTABLE) {
    lua_pop(L, 1);
    lua_newtable(L);
    lua_pushvalue(L, -1);
    lua_setfield(L, LUA_REGISTRYINDEX, COSMIC_STORE_STATEMENTS);
  }
  if (lua_rawgetp(L, -1, db) == LUA_TUSERDATA) {
    sqlite3_stmt *kept = *(sqlite3_stmt **)lua_touserdata(L, -1);
    lua_pop(L, 2);
    if (kept != NULL) return kept;
    sqlite3_stmt *stmt = NULL;
    *rc = prepare_by_name(db, 0, &stmt);
    if (*rc != SQLITE_OK) {
      sqlite3_finalize(stmt);
      return NULL;
    }
    *owned = true;
    return stmt;
  }
  lua_pop(L, 1);
  sqlite3_stmt **slot = (sqlite3_stmt **)lua_newuserdatauv(L, sizeof *slot, 0);
  *slot = NULL;
  cosmic_metatable(L, STATEMENT_TYPE, finalize_statement, NULL, NULL);
  luaL_setmetatable(L, STATEMENT_TYPE);
  *rc = prepare_by_name(db, SQLITE_PREPARE_PERSISTENT, slot);
  if (*rc != SQLITE_OK) {
    sqlite3_finalize(*slot);
    *slot = NULL;
    lua_pop(L, 2);
    return NULL;
  }
  sqlite3_stmt *stmt = *slot;
  lua_rawsetp(L, -2, db);
  lua_pop(L, 1);
  return stmt;
}

/* Ends one use of a statement of [`by_name_statement`]'s: one of the
 * call's own is finalized; a kept one is reset, which ends its read
 * transaction, and lets go of the name it was bound to, a borrowed
 * pointer. */
static void finish (sqlite3_stmt *stmt, bool owned) {
  if (owned) {
    sqlite3_finalize(stmt);
    return;
  }
  sqlite3_reset(stmt);
  sqlite3_clear_bindings(stmt);
}

/* Reads one module's bytecode out of one database, inflating what a build
 * stored deflated. Returns 1
 * with the chunk on the stack, 0 when that database does not hold it, and
 * -1 with a message on the stack when the read itself failed.
 *
 * `is_binary` says whether `db` is the one attached to the running
 * executable, as opposed to a project's own build database. `*trusted`
 * is set to whether this load earns the raw store: compiled into the
 * binary's own tree, under `cosmic.*`, `internal.cosmic.*` or `internal.build.*`, kind "module" or
 * "main". */
static int load_from (lua_State *L, sqlite3 *db, const char *name,
                      int is_binary, int *trusted) {
  int rc = SQLITE_OK;
  bool owned = false;
  sqlite3_stmt *stmt = by_name_statement(L, db, &rc, &owned);
  if (stmt == NULL) {
    if (out_of_memory(rc)) {
      lua_pushliteral(L, "not enough memory");
      return -1;
    }
    die_unreadable(db);
  }
  sqlite3_bind_text(stmt, 1, name, -1, SQLITE_STATIC);

  /* A step can prepare the statement again, past a change of schema. */
  observed.by_name++;
  rc = sqlite3_step(stmt);
  observed.by_name--;
  if (is_binary) observe(name);
  if (rc == SQLITE_DONE) {
    finish(stmt, owned);
    return 0;
  }
  if (rc != SQLITE_ROW) {
    finish(stmt, owned);
    if (out_of_memory(rc)) {
      lua_pushliteral(L, "not enough memory");
      return -1;
    }
    die_unreadable(db);
  }

  /* The blob first, then its length: the length describes the value the
   * blob call converted. A NULL pointer with a length is SQLite out of
   * memory, never bytes to load. */
  const void *bytes = sqlite3_column_blob(stmt, 0);
  int len = sqlite3_column_bytes(stmt, 0);
  if (bytes == NULL && len > 0) {
    finish(stmt, owned);
    lua_pushliteral(L, "not enough memory");
    return -1;
  }
  /* No bytecode at all is a module kept for its source alone, as a test's
   * store keeps one the checker's walk reads that the test's closure does
   * not hold (internal/build/closure_store.tl): no chunk to inflate, so
   * say that, not that a deflate stream is truncated. */
  if (len == 0) {
    finish(stmt, owned);
    push_source_only(L, name);
    return -1;
  }
  const char *kind = (const char *)sqlite3_column_text(stmt, 1);
  *trusted = is_binary && names_trusted_kind(name, kind);
  char chunk[256];
  snprintf(chunk, sizeof chunk, "@%s", name);
  /* A chunk the build stored as it is ([`internal.build.writer`]) is loaded from the
   * row itself: `luaL_loadbufferx` runs protected and so returns, never
   * raises, and the statement is finished after it. */
  if (cosmic_stored_chunk(bytes, (size_t)len)) {
    int stored = luaL_loadbufferx(L, bytes, (size_t)len, chunk, "b");
    finish(stmt, owned);
    return stored == LUA_OK ? 1 : -1;
  }
  /* One a build stored deflated is inflated into
   * a block of its own, so the statement is finished before anything can
   * fail; the block is freed right after `luaL_loadbufferx`, which
   * returns with it in hand. */
  unsigned char *code = NULL;
  size_t code_len = 0;
  const char *why = cosmic_inflate_raw(
    bytes, (size_t)len, inflate_limit(db), &code, &code_len);
  finish(stmt, owned);
  if (why != NULL) {
    /* Memory running out is told as every other path of this function
     * tells it, not as the module's fault. */
    if (strcmp(why, "not enough memory") == 0) {
      lua_pushliteral(L, "not enough memory");
    }
    else {
      lua_pushfstring(L, "bad bytecode of module '%s': %s", name, why);
    }
    return -1;
  }
  int loaded = luaL_loadbufferx(L, (const char *)code, code_len, chunk, "b");
  cosmic_free(code);
  if (loaded != LUA_OK) {
    return -1;
  }
  return 1;
}

static sqlite3 *database_at (lua_State *L, int list, lua_Integer index) {
  lua_geti(L, list, index);
  sqlite3 *db = lua_touserdata(L, -1);
  lua_pop(L, 1);
  return db;
}

/* The binary's own database, the last of the list at `list`, or NULL
 * when there is none. */
static sqlite3 *binary_database (lua_State *L, int list) {
  lua_Integer count = (lua_Integer)lua_rawlen(L, list);
  return count > 0 ? database_at(L, list, count) : NULL;
}

/* Closes the span of a module's load (its token, the userdata's value),
 * as the loader returns or raises: a to-be-closed slot of
 * [`profiled_loader`]'s, so an error unwinds through it after its
 * handler ran, and its traceback is the one an unprofiled run gets. */
static int close_load_span (lua_State *L) {
  int64_t *token = (int64_t *)luaL_checkudata(L, 1, "cosmic.store.load_span");
  (void)cosmic_profile_span_close(*token);
  *token = 0;
  return 0;
}

/* The loader of a module a profiled process loads: its chunk (upvalue
 * 1) called with the arguments `require` gives it, inside the profile's
 * span `[require:<name>]` (upvalue 2), so the spans of the modules it
 * requires stand in it. The span opens here, as the chunk runs, not as
 * the searcher reads it: a caller that asks the searcher and drops its
 * loader (Store.closure's lookups, a test worker's gate) opens none. */
static int profiled_loader (lua_State *L) {
  int given = lua_gettop(L);
  /* A program's own module is given its words, however many: a copy of
   * them, the chunk, and what stands under them here. */
  luaL_checkstack(L, given + LUA_MINSTACK, "too many arguments to load a module with");
  int64_t *token = (int64_t *)lua_newuserdatauv(L, sizeof *token, 0);
  *token = 0;
  cosmic_metatable(L, "cosmic.store.load_span", NULL, close_load_span, NULL);
  luaL_setmetatable(L, "cosmic.store.load_span");
  lua_toclose(L, given + 1);
  *token = cosmic_profile_span_open("require:", lua_tostring(L, lua_upvalueindex(2)));
  lua_pushvalue(L, lua_upvalueindex(1));
  for (int i = 1; i <= given; i++) lua_pushvalue(L, i);
  lua_call(L, given, LUA_MULTRET);
  return lua_gettop(L) - (given + 1);
}

/* The one searcher. Its upvalue is the list of databases, in the order
 * they are searched: index `count` is always the one attached to the
 * running binary, because [`store_attach`] only ever prepends. A reserved
 * name ([`names_reserved`]: under `cosmic.*` or `internal.cosmic.*`, or a wrapper in
 * `raw_modules`) resolves there first and a project's own database
 * second, so a database that smuggles in a module of that name can never
 * shadow the binary's own -- everything else stays project first, which
 * is how a project overrides nothing it does not own.
 *
 * The raw `internal.cosmic.*` values are never rows in any database:
 * core C builds and registers them directly (see `raw_values`). A plain
 * one ([`names_plain_raw`]) is returned by its name ahead of every
 * database, so none can shadow it. Loading one of `raw_modules`'
 * wrappers from a trusted position instead hands the matching raw value
 * straight to that one chunk, as the `extra` argument `require` always
 * passes its loader. */
static int store_searcher (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  int list = lua_upvalueindex(1);
  lua_Integer count = (lua_Integer)lua_rawlen(L, list);
  int reserved = names_reserved(name);

  if (names_plain_raw(name) && raw_value(L, name)) {
    /* The value itself, as a module's: `require` caches it under its name. */
    lua_pushcclosure(L, return_upvalue, 1);
    lua_pushstring(L, name);
    return 2;
  }
  for (lua_Integer step = 0; step < count; step++) {
    lua_Integer i = reserved ? count - step : step + 1;
    sqlite3 *db = database_at(L, list, i);
    if (db == NULL) {
      continue;
    }
    int trusted = 0;
    int found = load_from(L, db, name, i == count, &trusted);
    if (found == 1) {
      /* A profiled process's load is a span of its profile. */
      if (cosmic_profile_taking()) {
        lua_pushstring(L, name);
        lua_pushcclosure(L, profiled_loader, 2);
      }
      if (trusted && wrapper_raw(L, name)) {
        return 2;
      }
      lua_pushstring(L, name);
      return 2;
    }
    if (found < 0) {
      return lua_error(L);
    }
  }

  lua_pushfstring(L, "\n\tno module '%s' in the store", name);
  if (cosmic_surface_push_removed_library(L, name)) {
    /* cosmic.removed's words, as a refused compile of the same name says them. */
    lua_pushliteral(L, "\n\t");
    lua_insert(L, -2);
    lua_concat(L, 3);
  }
  return 1;
}

/* What the loader left as the module at argument 1's value, as `require` keeps
 * it: what it returned (on top), else what it put in package.loaded itself,
 * else true. */
static int program_loaded (lua_State *L, int status, lua_KContext context) {
  (void)status;
  (void)context;
  if (!lua_isnil(L, -1)) {
    lua_pushvalue(L, -1);
    lua_setfield(L, 3, lua_tostring(L, 1));
  } else if (lua_getfield(L, 3, lua_tostring(L, 1)) == LUA_TNIL) {
    lua_pushboolean(L, 1);
    lua_pushvalue(L, -1);
    lua_setfield(L, 3, lua_tostring(L, 1));
  }
  lua_pushboolean(L, 1);
  lua_insert(L, -2);
  return 2;
}

int cosmic_store_run (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  luaL_checktype(L, 2, LUA_TTABLE);
  lua_settop(L, 2);
  lua_getfield(L, LUA_REGISTRYINDEX, LUA_LOADED_TABLE);
  lua_getfield(L, 3, name);
  bool loaded = lua_toboolean(L, -1);
  lua_pop(L, 1);
  if (!loaded) {
    lua_getfield(L, 3, "package");
    lua_getfield(L, -1, "searchers");
    for (lua_Integer i = 1; lua_geti(L, 5, i) != LUA_TNIL; i++) {
      lua_pushvalue(L, 1);
      lua_call(L, 1, 2);
      if (lua_isfunction(L, -2)) break;
      lua_pop(L, 2);
    }
    if (lua_isfunction(L, -2) && lua_type(L, -1) == LUA_TSTRING) {
      lua_pop(L, 1);
      lua_Unsigned count = lua_rawlen(L, 2);
      if (count >= INT_MAX || !lua_checkstack(L, (int)count + 1))
        return luaL_error(L, "too many words to run a program with");
      for (int i = 1; i <= (int)count; i++) lua_rawgeti(L, 2, i);
      lua_callk(L, (int)count, 1, 0, program_loaded);
      return program_loaded(L, LUA_OK, 0);
    }
  }
  lua_pushboolean(L, 0);
  return 1;
}

static void release_database (void *db) { sqlite3_close_v2(db); }

/* Whether [`store_alone`] has set the attached databases aside: nothing is
 * attached until it puts them back, so its restore never grows the list. */
static int set_aside;

/* What a statement on a store connection may do: read. Every connection
 * the store searches is handed out as a borrowed handle
 * ([`store_databases`]), and a read-only open still leaves a connection
 * its own writable temp schema -- where a `CREATE TEMP TABLE modules`
 * would stand in front of the rows `require` loads -- and ATTACH.
 * Anything but a query is refused when it is prepared
 * (`cosmic_sqlite_hold_to_queries`). FTS5, which the catalog lookup uses,
 * asks for data_version on its own, a PRAGMA that reads.
 *
 * Opens another database and searches it ahead of every other, which is
 * what a project's own build database needs. The connection is held by a
 * guard until the list holds it: the message a failure copies out and the
 * list's growth both allocate, and an allocation can raise past the
 * close. SQLite hands back a connection even when it fails to open one,
 * and that one must be closed too. */
static int store_attach (lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  int list = lua_upvalueindex(1);
  if (set_aside) {
    return luaL_error(L, "a database cannot be attached while the others are set aside");
  }
  struct cosmic_guard *guard = cosmic_guard_push(L, release_database);
  sqlite3 *db = NULL;
  /* Through the default VFS, as every connection [`cosmic.sqlite`] opens
   * is. No SQLITE_OPEN_URI, as there: `path` is a filename, so a `file:`
   * URI's `vfs=` never picks another VFS. */
  int rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, NULL);
  guard->resource = db;
  /* A build of the tree may be writing the database as this process reads
   * it: wait for its lock, as a handle does, rather than die of it. */
  if (rc == SQLITE_OK) {
    rc = sqlite3_busy_handler(db, store_wait, NULL);
  }
  if (rc == SQLITE_OK) {
    rc = cosmic_sqlite_hold_to_queries(db, NULL);
  }
  if (rc == SQLITE_OK) {
    rc = cosmic_sqlite_functions(db);
  }
  if (rc != SQLITE_OK) {
    lua_pushboolean(L, 0);
    lua_pushstring(L, db == NULL ? sqlite3_errstr(rc) : sqlite3_errmsg(db));
    return 2;
  }

  /* The one new slot is made first; every move after it is into a slot
   * that exists, which allocates nothing. */
  lua_Integer count = (lua_Integer)lua_rawlen(L, list);
  lua_pushlightuserdata(L, db);
  lua_seti(L, list, count + 1);
  for (lua_Integer i = count; i >= 1; i--) {
    lua_geti(L, list, i);
    lua_seti(L, list, i + 1);
  }
  lua_pushlightuserdata(L, db);
  lua_seti(L, list, 1);
  guard->resource = NULL;

  return cosmic_done(L);
}

static void release_statement (void *stmt) { sqlite3_finalize(stmt); }

static void release_block (void *block) { cosmic_free(block); }

/* Pushes the one column `sql` yields for `key` in `db` and returns 1,
 * or pushes nothing and returns 0 when it yields no row. The statement is
 * held by a guard while the value is copied out: the copy allocates,
 * and an allocation can raise past the finalize. */
static int lookup (lua_State *L, sqlite3 *db, const char *sql,
                   const char *key) {
  struct cosmic_guard *guard = cosmic_guard_push(L, release_statement);
  int slot = lua_gettop(L);
  sqlite3_stmt *stmt = NULL;
  /* Every lookup is of one row by its key: none is a read of every module. */
  observed.by_name++;
  int rc = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
  guard->resource = stmt;
  if (rc != SQLITE_OK) {
    observed.by_name--;
    if (out_of_memory(rc)) return luaL_error(L, "not enough memory");
    die_unreadable(db);
  }
  sqlite3_bind_text(stmt, 1, key, -1, SQLITE_STATIC);
  rc = sqlite3_step(stmt);
  observed.by_name--;
  if (rc != SQLITE_ROW && rc != SQLITE_DONE) {
    if (out_of_memory(rc)) return luaL_error(L, "not enough memory");
    die_unreadable(db);
  }
  int found = rc == SQLITE_ROW;
  if (found) {
    /* The blob first, then its length; a NULL pointer with a length is
     * SQLite out of memory. */
    const void *value = sqlite3_column_blob(stmt, 0);
    int len = sqlite3_column_bytes(stmt, 0);
    if (value == NULL && len > 0) {
      return luaL_error(L, "not enough memory");
    }
    lua_pushlstring(L, value, (size_t)len);
  }
  /* Finalized now, and the emptied slot taken out from under the value. */
  lua_closeslot(L, slot);
  lua_remove(L, slot);
  return found;
}

/* Replaces the raw deflate stream on top of the stack, read from `db`,
 * with what it decodes to. Returns NULL, or why not with the stream left in
 * place. */
static const char *inflate_top (lua_State *L, sqlite3 *db) {
  int at = lua_gettop(L);
  size_t len;
  const char *stream = lua_tolstring(L, at, &len);
  struct cosmic_guard *guard = cosmic_guard_push(L, release_block);
  int slot = lua_gettop(L);
  unsigned char *text = NULL;
  size_t text_len = 0;
  const char *why = cosmic_inflate_raw(stream, len, inflate_limit(db), &text,
                                       &text_len);
  if (why != NULL) {
    lua_closeslot(L, slot);
    lua_remove(L, slot);
    return why;
  }
  guard->resource = text;
  lua_pushlstring(L, (const char *)text, text_len);
  lua_closeslot(L, slot);
  lua_remove(L, slot);
  lua_replace(L, at);
  return NULL;
}

/* One module's compiled bytes, for a caller that must load a chunk in
 * an environment of its own -- which is how the compiler runs
 * without the names the surface removed. A build stores it as it is
 * ([`internal.build.writer`]); what one stored deflated is inflated here. */
static int store_bytecode (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  int list = lua_upvalueindex(1);
  lua_Integer count = (lua_Integer)lua_rawlen(L, list);

  static const char *query =
    "SELECT bytecode FROM main.modules WHERE path = ?1";
  for (lua_Integer i = 1; i <= count; i++) {
    sqlite3 *db = database_at(L, list, i);
    if (db != NULL && i == count) observe(name);
    if (db != NULL && lookup(L, db, query, name)) {
      size_t stored_len;
      const char *stored = lua_tolstring(L, -1, &stored_len);
      if (stored_len == 0) {
        lua_pushnil(L);
        push_source_only(L, name);
        return 2;
      }
      if (cosmic_stored_chunk(stored, stored_len)) return cosmic_succeeded(L);
      const char *why = inflate_top(L, db);
      if (why != NULL) {
        lua_pushfstring(L, "the bytecode of '%s': %s", name, why);
        return cosmic_refused_from_top(L);
      }
      return cosmic_succeeded(L);
    }
  }
  lua_pushfstring(L, "no module '%s' in the store", name);
  return cosmic_refused_from_top(L);
}

/* One module's Teal source, or a declaration's, from the database
 * attached to the running binary and no other: what a checker building
 * some other tree needs in order to type a `require` of this one's
 * modules. Only the binary's rows count, so a project's own database
 * can never stand in for the standard library's types. The build stores
 * both deflated ([`internal.build.writer`]), so each is inflated here. */
static int store_source (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  sqlite3 *db = binary_database(L, lua_upvalueindex(1));
  if (db != NULL) observe(name);
  static const char *queries[] = {
    "SELECT source FROM main.decls WHERE path = ?1",
    "SELECT source FROM main.modules WHERE path = ?1",
  };
  for (size_t i = 0; db != NULL && i < sizeof queries / sizeof *queries; i++) {
    if (lookup(L, db, queries[i], name)) {
      /* A deflated source is never zero bytes, so an empty one is a row
       * the store carries without its text (a pure test store). */
      if (lua_rawlen(L, -1) == 0) {
        lua_pop(L, 1);
        lua_pushfstring(L, "the source of '%s' is withheld: the store carries "
                        "the module without its source; a test that reads it "
                        "declares `Test.policy { store_text = true }`", name);
        return cosmic_refused_from_top(L);
      }
      const char *why = inflate_top(L, db);
      if (why != NULL) {
        lua_pushfstring(L, "the source of '%s' in the binary: %s", name, why);
        return cosmic_refused_from_top(L);
      }
      return cosmic_succeeded(L);
    }
  }
  lua_pushfstring(L, "no module '%s' in the binary", name);
  return cosmic_refused_from_top(L);
}

/* Pushes one database's meta value and returns 1, or pushes nothing and
 * returns 0 when that key has no row. */
static int database_meta (lua_State *L, sqlite3 *db, const char *key) {
  observe_part("meta", key);
  return lookup(L, db, "SELECT value FROM main.meta WHERE key = ?1", key);
}

static void big_endian_32 (unsigned char *out, uint32_t value) {
  out[0] = (unsigned char)(value >> 24);
  out[1] = (unsigned char)(value >> 16);
  out[2] = (unsigned char)(value >> 8);
  out[3] = (unsigned char)value;
}

static void big_endian_64 (unsigned char *out, uint64_t value) {
  for (unsigned i = 0; i < 8; i++)
    out[i] = (unsigned char)(value >> (56 - 8 * i));
}

static void push_hex (lua_State *L, const unsigned char *bytes, size_t length) {
  luaL_Buffer buffer;
  /* One more than the text for cosmic_hex's NUL, which the result leaves out. */
  char *text = luaL_buffinitsize(L, &buffer, length * 2 + 1);
  cosmic_hex(text, bytes, length);
  luaL_pushresultsize(&buffer, length * 2);
}

/* Portable runtime-v2 is an unambiguous, domain-separated encoding of the
 * validated physical core and the host-independent runtime basis:
 *
 *   "cosmic-runtime-v2" NUL, target:u32be, configuration:u32be,
 *   exact-raw-core-sha256[32], basis-length:u64be, basis bytes.
 */
static int push_portable_runtime (lua_State *L,
                                  const struct cosmic_artifact *artifact,
                                  int list) {
  sqlite3 *binary = binary_database(L, list);
  if (binary == NULL || !database_meta(L, binary, "runtime_basis")) {
    lua_pushnil(L);
    return 1;
  }
  size_t basis_length = 0;
  const char *basis = lua_tolstring(L, -1, &basis_length);
  static const char domain[] = "cosmic-runtime-v2";
  size_t fixed = sizeof domain + 4 + 4 + COSMIC_PORTABLE_SHA256_LENGTH + 8;
  if (basis == NULL || basis_length == 0 || basis_length > SIZE_MAX - fixed) {
    lua_pop(L, 1);
    lua_pushnil(L);
    return 1;
  }
  size_t encoded_length = fixed + basis_length;
  unsigned char *encoded = cosmic_malloc(encoded_length);
  if (encoded == NULL) return luaL_error(L, "runtime identity: out of memory");
  size_t at = 0;
  memcpy(encoded + at, domain, sizeof domain);
  at += sizeof domain;
  big_endian_32(encoded + at, artifact->portable.selected.target_id);
  at += 4;
  big_endian_32(encoded + at,
                artifact->portable.selected.configuration_id);
  at += 4;
  memcpy(encoded + at, artifact->portable.selected.sha256,
         COSMIC_PORTABLE_SHA256_LENGTH);
  at += COSMIC_PORTABLE_SHA256_LENGTH;
  big_endian_64(encoded + at, (uint64_t)basis_length);
  at += 8;
  memcpy(encoded + at, basis, basis_length);

  unsigned char digest[COSMIC_DIGEST_MAX];
  size_t digest_length = 0;
  int status = cosmic_digest("sha256", encoded, encoded_length, digest,
                             &digest_length);
  cosmic_free(encoded);
  lua_pop(L, 1);
  if (status != 0 || digest_length != COSMIC_PORTABLE_SHA256_LENGTH) {
    lua_pushnil(L);
    return 1;
  }
  push_hex(L, digest, digest_length);
  return 1;
}

static int push_binary_meta (lua_State *L, int list, const char *key) {
  sqlite3 *binary = binary_database(L, list);
  if (binary != NULL && database_meta(L, binary, key)) return 1;
  lua_pushnil(L);
  return 1;
}

/* One entry of metadata. Runtime values come only from the validated artifact
 * context and its own final database, never from a project database searched
 * ahead of it, and so does `ca_roots_default`, the roots its requests trust by
 * default (cosmic/http/init.tl's [`Http.default_roots`]), which a database
 * searched first must not widen, and `commit_stamp`, the commit the program was
 * built from (cosmic/store.tl's [`Store.stamp`]), which one searched first must
 * not name. Other build metadata keeps ordinary database search order. */
static int store_meta (lua_State *L) {
  const char *key = luaL_checkstring(L, 1);
  int list = lua_upvalueindex(1);
  lua_Integer count = (lua_Integer)lua_rawlen(L, list);
  /* Two stamps stand for every module's rows, and a key of the rest of
   * the program leaves them out (internal/build/stamp.tl). */
  if (strcmp(key, "stamp_of") == 0 || strcmp(key, "stamp_extras") == 0)
    cosmic_store_observe_all("it read the program's stamp");

  lua_getfield(L, LUA_REGISTRYINDEX, STORE_ARTIFACT);
  struct cosmic_artifact *artifact = lua_touserdata(L, -1);
  lua_pop(L, 1);
  if (strcmp(key, "runtime_context") == 0) {
    if (artifact != NULL && artifact->fd >= 0 && artifact->split)
      lua_pushliteral(L, "database-v1");
    else if (artifact != NULL && artifact->fd >= 0 && artifact->host)
      lua_pushliteral(L, "host-v1");
    else if (artifact != NULL && artifact->fd >= 0)
      lua_pushliteral(L, "portable-v1");
    else
      lua_pushnil(L);
    return 1;
  }
  if (strcmp(key, "ca_roots_default") == 0 || strcmp(key, "commit_stamp") == 0)
    return push_binary_meta(L, list, key);
  if (strcmp(key, "host") == 0 || strcmp(key, "host_image") == 0 ||
      strcmp(key, "runtime") == 0 || strcmp(key, "runtime_basis") == 0 ||
      strcmp(key, "artifact") == 0) {
    if (artifact == NULL || artifact->fd < 0) {
      lua_pushnil(L);
      return 1;
    }
    if (strcmp(key, "host") == 0) {
      lua_pushliteral(L, COSMIC_TARGET_NAME);
      return 1;
    }
    if ((strcmp(key, "host_image") == 0 || strcmp(key, "runtime") == 0) &&
        !cosmic_artifact_core_matches(artifact)) {
      lua_pushnil(L);
      return 1;
    }
    if (strcmp(key, "host_image") == 0) {
      push_hex(L, artifact->portable.selected.sha256,
               COSMIC_PORTABLE_SHA256_LENGTH);
      return 1;
    }
    if (strcmp(key, "runtime") == 0)
      return push_portable_runtime(L, artifact, list);
    if (strcmp(key, "runtime_basis") == 0)
      return push_binary_meta(L, list, "runtime_basis");
    lua_pushstring(L, artifact->logical_path);
    return 1;
  }

  for (lua_Integer i = 1; i <= count; i++) {
    sqlite3 *db = database_at(L, list, i);
    if (db != NULL && database_meta(L, db, key)) return 1;
  }
  lua_pushnil(L);
  return 1;
}

/* Calls the function at 1 with the arguments after it, searching only the
 * binary's own database, as a process that attached none would; then
 * puts every other back where it was, whether the call returned or
 * raised, and raises what it raised. What it returns is dropped: kept,
 * enough results would leave no free slot to put the list back with.
 * The list is only ever written in slots it already has -- nothing can
 * be attached meanwhile -- so putting them back allocates nothing. */
static int store_alone (lua_State *L) {
  luaL_checktype(L, 1, LUA_TFUNCTION);
  if (set_aside) {
    return luaL_error(L, "the attached databases are already set aside");
  }
  int list = lua_upvalueindex(1);
  int args = lua_gettop(L) - 1;
  lua_Integer count = (lua_Integer)lua_rawlen(L, list);
  if (count > INT_MAX) {
    return luaL_error(L, "too many databases attached");
  }
  lua_createtable(L, (int)count, 0);
  for (lua_Integer i = 1; i <= count; i++) {
    lua_geti(L, list, i);
    lua_seti(L, -2, i);
  }
  lua_rotate(L, 1, 1); /* the saved list below the function */
  if (count > 1) {
    lua_geti(L, list, count);
    lua_seti(L, list, 1);
    for (lua_Integer i = count; i > 1; i--) {
      lua_pushnil(L);
      lua_seti(L, list, i);
    }
  }
  set_aside = 1;
  int status = lua_pcall(L, args, 0, 0);
  set_aside = 0;
  for (lua_Integer i = 1; i <= count; i++) {
    lua_geti(L, 1, i);
    lua_seti(L, list, i);
  }
  if (status != LUA_OK) {
    return lua_error(L);
  }
  return 0;
}

/* Every database `require` searches, in search order, each as a
 * borrowed [`cosmic.sqlite`] handle: what a verb that reads the shipped
 * tables -- `cosmic docs` over `docs` and `uses` -- queries, without a
 * path to any of them, since the binary's own is inside the binary.
 * The handles read only -- `cosmic_sqlite_hold_to_queries` refuses anything but a query on
 * the store's connections, a temp table and ATTACH included; `close` on
 * one is a no-op, and the store keeps the connections for as long as
 * the process runs. */
static int store_databases (lua_State *L) {
  int list = lua_upvalueindex(1);
  lua_Integer count = (lua_Integer)lua_rawlen(L, list);
  /* A handle's metatable is made as the raw module opens. */
  if (raw_value(L, "internal.cosmic.sqlite")) lua_pop(L, 1);
  lua_createtable(L, count > INT_MAX ? 0 : (int)count, 0);
  for (lua_Integer i = 1; i <= count; i++) {
    sqlite3 *db = database_at(L, list, i);
    if (db == NULL) {
      continue;
    }
    cosmic_sqlite_push_borrowed(L, db);
    lua_seti(L, -2, i);
  }
  return 1;
}

/* Why a zone query failed, as nil and a message: `db`'s own error, or a
 * raise when it failed for memory. */
static int zones_failed (lua_State *L, sqlite3 *db, int rc) {
  if (out_of_memory(rc)) {
    return luaL_error(L, "not enough memory");
  }
  lua_pushfstring(L, "the binary's zones: %s", sqlite3_errmsg(db));
  return cosmic_refused_from_top(L);
}

/* The names the binary's own `imports` table records the module `name`
 * requiring, as a list, sorted: none for a name it holds no row of. Nil
 * and why when the query failed: what walks the binary's module graph a
 * name at a time, where a handle ([`store_databases`]) would read every
 * module's rows. */
static int store_requires (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  sqlite3 *db = binary_database(L, lua_upvalueindex(1));
  if (db == NULL) return cosmic_refused(L, "the running binary has no database");
  /* What a module requires follows from its source: a read of it. */
  observe(name);
  struct cosmic_guard *guard = cosmic_guard_push(L, release_statement);
  sqlite3_stmt *stmt = NULL;
  observed.by_name++;
  int rc = sqlite3_prepare_v2(
      db, "SELECT requires FROM main.imports WHERE path = ?1 ORDER BY requires",
      -1, &stmt, NULL);
  observed.by_name--;
  guard->resource = stmt;
  if (rc != SQLITE_OK) {
    if (out_of_memory(rc)) return luaL_error(L, "not enough memory");
    die_unreadable(db);
  }
  sqlite3_bind_text(stmt, 1, name, -1, SQLITE_STATIC);
  lua_newtable(L);
  lua_Integer n = 0;
  while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
    const char *required = (const char *)sqlite3_column_text(stmt, 0);
    if (required == NULL) {
      /* A NULL of a column declared NOT NULL is SQLite out of memory;
       * of any other, a row with nothing to name. */
      if (sqlite3_errcode(db) == SQLITE_NOMEM) {
        return luaL_error(L, "not enough memory");
      }
      continue;
    }
    lua_pushstring(L, required);
    lua_seti(L, -2, ++n);
  }
  if (rc != SQLITE_DONE) {
    if (out_of_memory(rc)) return luaL_error(L, "not enough memory");
    die_unreadable(db);
  }
  return cosmic_succeeded(L);
}

/* One time zone's TZif file, by IANA name, from the binary's own
 * database and no other: data the runtime's identity keys, read here
 * rather than through a handle, which would read every module's rows too. Nil and why when there is no such zone or
 * the query failed. */
static int store_zoneinfo (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  sqlite3 *db = binary_database(L, lua_upvalueindex(1));
  if (db == NULL) return cosmic_refused(L, "the running binary has no database");
  struct cosmic_guard *guard = cosmic_guard_push(L, release_statement);
  sqlite3_stmt *stmt = NULL;
  int rc = sqlite3_prepare_v2(db, "SELECT data FROM main.zoneinfo WHERE name = ?1",
                              -1, &stmt, NULL);
  guard->resource = stmt;
  if (rc == SQLITE_OK) {
    sqlite3_bind_text(stmt, 1, name, -1, SQLITE_STATIC);
    rc = sqlite3_step(stmt);
  }
  if (rc == SQLITE_DONE) {
    lua_pushfstring(L, "the binary carries no zone %s", name);
    return cosmic_refused_from_top(L);
  }
  if (rc != SQLITE_ROW) {
    return zones_failed(L, db, rc);
  }
  const void *data = sqlite3_column_blob(stmt, 0);
  int len = sqlite3_column_bytes(stmt, 0);
  if (data == NULL && len > 0) {
    return luaL_error(L, "not enough memory");
  }
  lua_pushlstring(L, data, (size_t)len);
  return cosmic_succeeded(L);
}

/* Every time zone name the binary's own database carries, as a set, or
 * nil and why when the query failed: as [`store_zoneinfo`], no handle. */
static int store_zone_names (lua_State *L) {
  sqlite3 *db = binary_database(L, lua_upvalueindex(1));
  if (db == NULL) return cosmic_refused(L, "the running binary has no database");
  struct cosmic_guard *guard = cosmic_guard_push(L, release_statement);
  sqlite3_stmt *stmt = NULL;
  int rc = sqlite3_prepare_v2(db, "SELECT name FROM main.zoneinfo", -1, &stmt,
                              NULL);
  guard->resource = stmt;
  if (rc != SQLITE_OK) {
    return zones_failed(L, db, rc);
  }
  lua_newtable(L);
  while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
    const char *zone = (const char *)sqlite3_column_text(stmt, 0);
    if (zone == NULL) {
      if (sqlite3_errcode(db) == SQLITE_NOMEM) {
        return luaL_error(L, "not enough memory");
      }
      continue;
    }
    lua_pushboolean(L, 1);
    lua_setfield(L, -2, zone);
  }
  if (rc != SQLITE_DONE) {
    lua_pop(L, 1);
    return zones_failed(L, db, rc);
  }
  return cosmic_succeeded(L);
}

/* Private capability handed only to the trusted internal.build.artifact and
 * cosmic.store chunks. */
static int store_trusted_prefix (lua_State *L) {
  const struct cosmic_artifact *artifact =
      lua_touserdata(L, lua_upvalueindex(1));
  if (artifact == NULL || artifact->fd < 0)
    return cosmic_refused(L, "no retained portable artifact");
#if defined(__wasi__)
  /* The program is a database alone, which any core like this one runs. */
  if (artifact->split) {
    lua_pushliteral(L, "");
    return cosmic_succeeded(L);
  }
#endif
  if (artifact->host)
    return cosmic_refused(L, "a host program or a core run against a database "
                             "carries only its own core, not the portable prefix "
                             "a portable program is made from: build with --host "
                             "for a program of this host, or with a portable cosmic "
                             "(a release, or bin/cosmic in cosmic's checkout) for "
                             "one that runs on every system");
  uint64_t length = artifact->portable.prefix_length;
  if (length > (uint64_t)SIZE_MAX)
    return cosmic_refused(L, "retained portable prefix is too large");
  /* Startup binds the executing cached core to its manifest identity. Prefix
   * reuse has a stronger requirement: every stored range (core or decoder
   * stub, raw or compressed) will be copied into a future artifact, so verify
   * each against its stored digest before exposing any prefix bytes. This
   * stays lazy so an otherwise valid warm cached core can run commands that
   * do not reuse a corrupt artifact prefix. */
  for (uint32_t i = 0; i < artifact->portable.entry_count; i++) {
    const struct cosmic_portable_entry *entry = &artifact->portable.entries[i];
    if (!cosmic_sha256_range_matches(artifact->fd, entry->offset,
                                     entry->stored_length,
                                     entry->stored_sha256)) {
      lua_pushfstring(L, "retained portable range %d digest differs from manifest",
                      (int)i + 1);
      return cosmic_refused_from_top(L);
    }
  }
  luaL_Buffer buffer;
  char *bytes = luaL_buffinitsize(L, &buffer, (size_t)length);
  if (!cosmic_artifact_read(artifact, bytes, (size_t)length, 0)) {
    luaL_pushresultsize(&buffer, 0);
    lua_pop(L, 1);
    return cosmic_refused(L, "retained portable prefix cannot be read");
  }
  luaL_pushresultsize(&buffer, (size_t)length);
  return cosmic_succeeded(L);
}

/* Reads the raw core a portable start is running into `into`, which holds
 * `entry->length` bytes: startup has already put it on disk and checked it,
 * and the artifact holds only its compressed range, which this does not
 * decode. The file is the running executable, reopened as
 * [`Proc.relaunch`] does, and must be a regular file of the manifest's
 * length. False when it cannot be read whole. */
static bool read_running_core (const struct cosmic_portable_entry *entry,
                               char *into) {
  int fd = cosmic_executable_fd();
  if (fd < 0) return false;
  struct stat st;
  bool read = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
              st.st_size >= 0 && (uint64_t)st.st_size == entry->length &&
              cosmic_read_at(fd, into, (size_t)entry->length, 0);
  close(fd);
  return read;
}

/* Private capability handed only to the trusted internal.build.artifact and
 * cosmic.store chunks (cosmic.store's `host_program`): the
 * running core's exact bytes, checked against its manifest digest, and the
 * identity a host program made from them declares. A raw entry's bytes are
 * its range of the artifact; a compressed one is read from the cached core
 * the start is running, and hashed again, since the file may have changed
 * since startup hashed it. */
static int store_trusted_core (lua_State *L) {
  struct cosmic_artifact *artifact =
      lua_touserdata(L, lua_upvalueindex(1));
  if (artifact == NULL || artifact->fd < 0)
    return cosmic_refused(L, "no retained artifact to take a core from");
  const struct cosmic_portable_entry *entry = &artifact->portable.selected;
  if (entry->length > (uint64_t)SIZE_MAX) return cosmic_refused(L, "running core is too large");
  if (!cosmic_artifact_core_matches(artifact))
    return cosmic_refused(L, "running core's digest differs from its manifest");
  bool stored_raw = entry->codec == COSMIC_PORTABLE_CODEC_RAW;
  lua_createtable(L, 0, 4);
  luaL_Buffer buffer;
  char *bytes = luaL_buffinitsize(L, &buffer, (size_t)entry->length);
  if (stored_raw ? !cosmic_artifact_read(artifact, bytes, (size_t)entry->length,
                                         entry->offset)
                 : !read_running_core(entry, bytes)) {
    luaL_pushresultsize(&buffer, 0);
    lua_pop(L, 2);
    return cosmic_refused(L, "running core cannot be read");
  }
  if (!stored_raw) {
    unsigned char digest[COSMIC_DIGEST_MAX];
    size_t digest_length = 0;
    if (cosmic_digest("sha256", bytes, (size_t)entry->length, digest,
                      &digest_length) != 0 ||
        digest_length != COSMIC_PORTABLE_SHA256_LENGTH ||
        memcmp(digest, entry->sha256, COSMIC_PORTABLE_SHA256_LENGTH) != 0) {
      luaL_pushresultsize(&buffer, 0);
      lua_pop(L, 2);
      return cosmic_refused(L, "running core's digest differs from its manifest");
    }
  }
  luaL_pushresultsize(&buffer, (size_t)entry->length);
  lua_setfield(L, -2, "bytes");
  lua_pushinteger(L, (lua_Integer)entry->target_id);
  lua_setfield(L, -2, "target_id");
  lua_pushinteger(L, (lua_Integer)entry->configuration_id);
  lua_setfield(L, -2, "configuration_id");
  lua_pushlstring(L, (const char *)entry->sha256, COSMIC_PORTABLE_SHA256_LENGTH);
  lua_setfield(L, -2, "digest");
  return cosmic_succeeded(L);
}

/* Private capability handed only to the trusted cosmic.store chunk
 * ([`Store.own_database`]): the bytes of the database the running artifact
 * (portable or host) carries, read from the retained descriptor, so a
 * program can make a host program of itself. Unlike the core and prefix
 * accessors it checks no digest: the manifest names none for the database,
 * the file's own covers every byte of the file, and [`Store.host_program`]
 * refuses bytes with no SQLite header. A check would add no trust, since
 * whoever can swap the database can swap the digest beside it. It would find
 * damage, at the cost of reading the whole file: `cosmic pack` with no file
 * does that. A bare core started on a database
 * (`split`) has no database behind its descriptor and gives none. */
static int store_trusted_database (lua_State *L) {
  const struct cosmic_artifact *artifact =
      lua_touserdata(L, lua_upvalueindex(1));
  if (artifact == NULL || artifact->fd < 0 || artifact->split)
    return cosmic_refused(L, "no retained artifact to take a database from");
  cosmic_store_observe_all("the program's database read whole");
  uint64_t length = artifact->portable.database_length;
  if (length == 0 || length > (uint64_t)SIZE_MAX)
    return cosmic_refused(L, "the retained artifact's database is empty or too large");
  luaL_Buffer buffer;
  char *bytes = luaL_buffinitsize(L, &buffer, (size_t)length);
  if (!cosmic_artifact_read(artifact, bytes, (size_t)length,
                            artifact->portable.database_offset)) {
    luaL_pushresultsize(&buffer, 0);
    lua_pop(L, 1);
    return cosmic_refused(L, "the retained artifact's database cannot be read");
  }
  luaL_pushresultsize(&buffer, (size_t)length);
  return cosmic_succeeded(L);
}

/* Whether the stat tables at `before` and `after` (as cosmic_push_stat
 * pushes them, which names each system's timespec fields alike) show the
 * same size, modification and change times, to the nanosecond. */
static bool unchanged_since (lua_State *L, int before, int after) {
  static const char *const fields[] = {"size", "mtime", "mtime_ns", "ctime", "ctime_ns"};
  before = lua_absindex(L, before);
  after = lua_absindex(L, after);
  bool same = true;
  for (size_t i = 0; same && i < sizeof fields / sizeof fields[0]; i++) {
    lua_getfield(L, before, fields[i]);
    lua_getfield(L, after, fields[i]);
    same = lua_rawequal(L, -1, -2) && !lua_isnil(L, -1);
    lua_pop(L, 2);
  }
  return same;
}

/* Private capability handed only to the trusted internal.build.artifact and
 * cosmic.store chunks: the whole file the running program was started
 * from, read from the retained descriptor -- `size`, `mode`, `dev`, `ino`, `mtime`,
 * `mtime_ns`, `ctime` and `ctime_ns` from an fstat of it, its `bytes`
 * where `bytes` (argument 1) is true, and its SHA-256 as lowercase hex,
 * `sha256`, where argument 2 is true. Nil and why where no portable descriptor is
 * retained (a split start or a native start), which a caller meets by
 * reading the path it has. */
static int store_trusted_file (lua_State *L) {
  const struct cosmic_artifact *artifact = lua_touserdata(L, lua_upvalueindex(1));
  bool want_bytes = lua_toboolean(L, 1);
  struct stat st;
  if (artifact == NULL || artifact->fd < 0 || artifact->split || fstat(artifact->fd, &st) != 0 ||
      !S_ISREG(st.st_mode)) {
    return cosmic_refused(L, "no retained artifact to read the file of");
  }
  if (st.st_size < 0 || (uint64_t)st.st_size > (uint64_t)SIZE_MAX)
    return cosmic_refused(L, "the retained artifact is too large");
  /* As `stat` shows the file, from the descriptor itself, so a file
   * renamed over the program's path since startup is not what is
   * described. */
  cosmic_push_stat(L, &st);
  if (want_bytes) {
    cosmic_store_observe_all("the program's file read whole");
    luaL_Buffer buffer;
    char *bytes = luaL_buffinitsize(L, &buffer, (size_t)st.st_size);
    if (!cosmic_read_at(artifact->fd, bytes, (size_t)st.st_size, 0)) {
      luaL_pushresultsize(&buffer, 0);
      lua_pop(L, 2);
      return cosmic_refused(L, "the retained artifact cannot be read");
    }
    luaL_pushresultsize(&buffer, (size_t)st.st_size);
    lua_setfield(L, -2, "bytes");
  }
  if (lua_toboolean(L, 2)) {
    /* Hashed from the descriptor in pieces, so the digest of a large
     * program costs no copy of it in memory. */
    cosmic_store_observe_all("the program's file hashed whole");
    unsigned char digest[COSMIC_SHA256_LENGTH];
    char hex[2 * COSMIC_SHA256_LENGTH + 1];
    if (!cosmic_sha256_range(artifact->fd, 0, (uint64_t)st.st_size, digest)) {
      lua_pop(L, 1);
      return cosmic_refused(L, "the retained artifact cannot be hashed");
    }
    /* A file written while it was hashed may hash to a mix of old and
     * new bytes: it is no digest of the file this describes. */
    struct stat after;
    bool unchanged = false;
    if (fstat(artifact->fd, &after) == 0) {
      cosmic_push_stat(L, &after);
      unchanged = unchanged_since(L, -2, -1);
      lua_pop(L, 1);
    }
    if (!unchanged) {
      lua_pop(L, 1);
      return cosmic_refused(L, "the retained artifact changed while it was hashed");
    }
    cosmic_hex(hex, digest, COSMIC_SHA256_LENGTH);
    lua_pushstring(L, hex);
    lua_setfield(L, -2, "sha256");
  }
  return cosmic_succeeded(L);
}

/* What this process has read of the binary's own modules so far
 * ([`observed`]): the names it read by name, in the order first read,
 * and why it read every module, "" where it has not. */
static int store_observed (lua_State *L) {
  lua_createtable(L, (int)observed.count, 0);
  for (size_t i = 0; i < observed.count; i++) {
    lua_pushstring(L, observed.names[i]);
    lua_rawseti(L, -2, (lua_Integer)i + 1);
  }
  lua_pushstring(L, observed.all);
  return 2;
}

/* Calls `fn` (argument 2) as a read of the binary's modules `names` (a
 * list, argument 1) alone, and returns what it returns: the queries it
 * makes of their contents are told as reads of those modules by name,
 * not of every module ([`observed`]). For the binary's own code that
 * reads a module's rows through a handle by its name, or a digest of
 * rows whose outcome no module's contents change (the stamps' check,
 * cosmic/store.tl's [`Store.stamped`]), or an open of the program's file
 * only to name or copy it (internal/build/artifact.tl's
 * `copied`), with `names` empty. An error in `fn` is
 * raised again. */
static int store_observed_as (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  luaL_checktype(L, 2, LUA_TFUNCTION);
  lua_Integer count = (lua_Integer)lua_rawlen(L, 1);
  for (lua_Integer i = 1; i <= count; i++) {
    lua_rawgeti(L, 1, i);
    if (lua_type(L, -1) != LUA_TSTRING) return luaL_error(L, "observed_as: name %d is no string", (int)i);
    const char *name = lua_tostring(L, -1);
    observe(name);
    lua_pop(L, 1);
  }
  lua_settop(L, 2);
  observed.by_name++;
  int status = lua_pcall(L, 0, LUA_MULTRET, 0);
  observed.by_name--;
  if (status != LUA_OK) return lua_error(L);
  return lua_gettop(L) - 1;
}

/* Tells that this process read the modules `names` (a list, argument 1)
 * by name: for a read through a value that stands for them, as a stamp of
 * their rows does. It only adds to what is told. */
static int store_observe (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_Integer count = (lua_Integer)lua_rawlen(L, 1);
  for (lua_Integer i = 1; i <= count; i++) {
    lua_rawgeti(L, 1, i);
    if (lua_type(L, -1) != LUA_TSTRING) return luaL_error(L, "observe: name %d is no string", (int)i);
    observe(lua_tostring(L, -1));
    lua_pop(L, 1);
  }
  return 0;
}

/* Tells that this process read every module of its program, for `why`
 * (argument 1): for a read through a value that stands for all of them,
 * as a stamp of their rows does. It only adds to what is told. */
static int store_observe_all (lua_State *L) {
  cosmic_store_observe_all(luaL_checkstring(L, 1));
  return 0;
}

/* Takes into this process's own account what the processes it started
 * read, as it gathered their reports (internal/build/test_worker.tl):
 * each of `names` (a list, argument 1) read by name, and `all` (argument
 * 2), why one read every module, or "". Nothing where no test gathers
 * what this process reads: `cosmic test` folds each of its workers', which
 * is most of the program's modules thousands of times. */
static int store_fold_observed (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  const char *all = luaL_checkstring(L, 2);
  if (!cosmic_coverage_gathered()) return 0;
  lua_Integer count = (lua_Integer)lua_rawlen(L, 1);
  for (lua_Integer i = 1; i <= count; i++) {
    lua_rawgeti(L, 1, i);
    if (lua_type(L, -1) != LUA_TSTRING) return luaL_error(L, "fold_observed: name %d is no string", (int)i);
    const char *name = lua_tostring(L, -1);
    observe(name);
    lua_pop(L, 1);
  }
  if (all[0] != '\0') cosmic_store_observe_all(all);
  cosmic_store_unfolded = false;
  return 0;
}

/* The paths of the files the runtime holds open for the store, as a list:
 * each database the store searches, then its write-ahead log and its
 * shared-memory file, which SQLite opens beside it. These are the files
 * [`cosmic_store_holds_descriptor`] recognises, and no other: not the
 * artifact's descriptor, and no database kept in memory or as a
 * temporary file, which names none. */
static int store_paths (lua_State *L) {
  static const char *const suffixes[] = { "", "-wal", "-shm" };
  lua_newtable(L);
  lua_Integer next = 1;
  for (int index = 1; index <= cosmic_store_count(L); index++) {
    sqlite3 *db = cosmic_store_database(L, index);
    const char *name = db == NULL ? NULL : sqlite3_db_filename(db, "main");
    if (name == NULL || name[0] == '\0') continue;
    for (size_t part = 0; part < sizeof suffixes / sizeof suffixes[0]; part++) {
      lua_pushfstring(L, "%s%s", name, suffixes[part]);
      lua_rawseti(L, -2, next++);
    }
  }
  return 1;
}

static int open_store_module (lua_State *L,
                              const struct cosmic_artifact *artifact) {
  lua_getfield(L, LUA_REGISTRYINDEX, STORE_LIST);
  lua_newtable(L);
  lua_pushvalue(L, -2);
  lua_pushcclosure(L, store_attach, 1);
  lua_setfield(L, -2, "attach");
  lua_pushvalue(L, -2);
  lua_pushcclosure(L, store_bytecode, 1);
  lua_setfield(L, -2, "bytecode");
  lua_pushvalue(L, -2);
  lua_pushcclosure(L, store_meta, 1);
  lua_setfield(L, -2, "meta");
  lua_pushvalue(L, -2);
  lua_pushcclosure(L, store_source, 1);
  lua_setfield(L, -2, "source");
  lua_pushvalue(L, -2);
  lua_pushcclosure(L, store_databases, 1);
  lua_setfield(L, -2, "databases");
  lua_pushvalue(L, -2);
  lua_pushcclosure(L, store_alone, 1);
  lua_setfield(L, -2, "alone");
  lua_pushvalue(L, -2);
  lua_pushcclosure(L, store_requires, 1);
  lua_setfield(L, -2, "requires");
  lua_pushvalue(L, -2);
  lua_pushcclosure(L, store_zoneinfo, 1);
  lua_setfield(L, -2, "zoneinfo");
  lua_pushvalue(L, -2);
  lua_pushcclosure(L, store_zone_names, 1);
  lua_setfield(L, -2, "zone_names");
  lua_pushcfunction(L, store_paths);
  lua_setfield(L, -2, "paths");
  lua_pushcfunction(L, store_observed);
  lua_setfield(L, -2, "observed");
  lua_pushcfunction(L, store_observed_as);
  lua_setfield(L, -2, "observed_as");
  lua_pushcfunction(L, store_fold_observed);
  lua_setfield(L, -2, "fold_observed");
  lua_pushcfunction(L, store_observe_all);
  lua_setfield(L, -2, "observe_all");
  lua_pushcfunction(L, store_observe);
  lua_setfield(L, -2, "observe");
  lua_pushlightuserdata(L, (void *)artifact);
  lua_pushcclosure(L, store_trusted_prefix, 1);
  lua_setfield(L, -2, "trusted_prefix");
  lua_pushlightuserdata(L, (void *)artifact);
  lua_pushcclosure(L, store_trusted_core, 1);
  lua_setfield(L, -2, "trusted_core");
  lua_pushlightuserdata(L, (void *)artifact);
  lua_pushcclosure(L, store_trusted_database, 1);
  lua_setfield(L, -2, "trusted_database");
  lua_pushlightuserdata(L, (void *)artifact);
  lua_pushcclosure(L, store_trusted_file, 1);
  lua_setfield(L, -2, "trusted_file");
  lua_remove(L, -2);
  return 1;
}

int cosmic_store_count (lua_State *L) {
  lua_getfield(L, LUA_REGISTRYINDEX, STORE_LIST);
  int count = (int)lua_rawlen(L, -1);
  lua_pop(L, 1);
  return count;
}

const struct cosmic_artifact *cosmic_store_artifact (lua_State *L) {
  lua_getfield(L, LUA_REGISTRYINDEX, STORE_ARTIFACT);
  const struct cosmic_artifact *artifact = lua_touserdata(L, -1);
  lua_pop(L, 1);
  if (artifact == NULL || artifact->fd < 0) return NULL;
  return artifact;
}

bool cosmic_store_holds_descriptor (lua_State *L, int fd) {
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
  if (artifact != NULL && fd == artifact->fd) return true;
  struct stat held;
  int mode = fcntl(fd, F_GETFL);
  if (mode < 0 || fstat(fd, &held) != 0) return false;
  /* The store opens its databases SQLITE_OPEN_READONLY, so a descriptor on
   * the database or its log that can write is the program's own, and must
   * not pass as the runtime's: a write through it would change what the
   * store reads. A shared-memory file (-shm) is the exception: SQLite
   * opens it for writing whatever the database's mode, and it holds
   * locks, not content. */
  static const struct {
    const char *suffix;
    bool read_only;
  } parts[] = { { "", true }, { "-wal", true }, { "-shm", false } };
  bool reads_only = (mode & O_ACCMODE) == O_RDONLY;
  for (int index = 1; index <= cosmic_store_count(L); index++) {
    sqlite3 *db = cosmic_store_database(L, index);
    const char *name = db == NULL ? NULL : sqlite3_db_filename(db, "main");
    if (name == NULL || name[0] == '\0') continue;
    for (size_t part = 0; part < sizeof parts / sizeof parts[0]; part++) {
      if (parts[part].read_only && !reads_only) continue;
      char path[PATH_MAX];
      struct stat file;
      if (snprintf(path, sizeof path, "%s%s", name, parts[part].suffix) >= (int)sizeof path)
        continue;
      if (stat(path, &file) == 0 && file.st_dev == held.st_dev && file.st_ino == held.st_ino)
        return true;
    }
  }
  return false;
}

void cosmic_argfd (lua_State *L, int arg, lua_Integer fd) {
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
  if (artifact != NULL && fd == (lua_Integer)artifact->fd)
    luaL_argerror(L, arg, "is this program's retained artifact descriptor, "
                          "through which every module it carries could be "
                          "read");
}

int cosmic_checkfd (lua_State *L, int arg) {
  int fd = cosmic_checkint(L, arg);
  cosmic_argfd(L, arg, fd);
  return fd;
}

sqlite3 *cosmic_store_database (lua_State *L, int index) {
  lua_getfield(L, LUA_REGISTRYINDEX, STORE_LIST);
  sqlite3 *db = database_at(L, -1, index);
  lua_pop(L, 1);
  return db;
}

void cosmic_store_install (lua_State *L, sqlite3 *binary,
                           const struct cosmic_artifact *artifact) {
  lua_newtable(L);
  if (binary != NULL) {
    cosmic_sqlite_hold_to_queries_watched(binary, watch_binary);
    /* Without them a query of the binary's rows fails with "no such
     * function", which is all a failure here costs. */
    (void)cosmic_sqlite_functions(binary);
    lua_pushlightuserdata(L, binary);
    lua_seti(L, -2, 1);
  }
  lua_pushvalue(L, -1);
  lua_setfield(L, LUA_REGISTRYINDEX, STORE_LIST);
  if (artifact == NULL) lua_pushnil(L);
  else lua_pushlightuserdata(L, (void *)artifact);
  lua_setfield(L, LUA_REGISTRYINDEX, STORE_ARTIFACT);

  /* package.searchers keeps the preload searcher and gains ours; the
   * two that read the filesystem go away with package.path. */
  lua_getglobal(L, "package");
  lua_getfield(L, -1, "searchers");
  lua_pushvalue(L, -3);
  lua_pushcclosure(L, store_searcher, 1);
  lua_seti(L, -2, 2);
  for (lua_Integer i = (lua_Integer)lua_rawlen(L, -1); i > 2; i--) {
    lua_pushnil(L);
    lua_seti(L, -2, i);
  }
  lua_pop(L, 2);

  /* The raw module never goes in package.preload -- that would be a
   * second door, open to anything that can `require`. It goes in the
   * registry instead, where only a trusted caller through the searcher
   * above can reach it. */
  open_store_module(L, artifact);
  cosmic_store_set_raw(L, "internal.cosmic.store");
}

void cosmic_store_set_raw (lua_State *L, const char *name) {
  lua_getfield(L, LUA_REGISTRYINDEX, RAW_TABLE);
  if (lua_isnil(L, -1)) {
    lua_pop(L, 1);
    lua_newtable(L);
    lua_pushvalue(L, -1);
    lua_setfield(L, LUA_REGISTRYINDEX, RAW_TABLE);
  }
  lua_insert(L, -2);
  lua_setfield(L, -2, name);
  lua_pop(L, 1);
}

void cosmic_store_preload_raw (lua_State *L) {
  lua_getfield(L, LUA_REGISTRYINDEX, LUA_PRELOAD_TABLE);
  for (size_t m = 0; m < RAW_VALUE_COUNT; m++) {
    if (!raw_value(L, raw_values[m].raw)) {
      continue; /* nothing registered under this name, and nothing opens it */
    }
    /* package.preload's own searcher calls its entry with its own fixed
     * "extra" (":preload:"), not caller-supplied data, so the raw value
     * has to be a closed-over constant. */
    lua_pushcclosure(L, return_upvalue, 1);
    lua_setfield(L, -2, raw_values[m].raw);
  }
  lua_pop(L, 1);
}

bool cosmic_store_meta (lua_State *L, const char *key, char *out, size_t size) {
  if (size == 0) {
    return false;
  }
  out[0] = '\0';
  lua_getfield(L, LUA_REGISTRYINDEX, STORE_LIST);
  lua_pushcclosure(L, store_meta, 1);
  lua_pushstring(L, key);
  if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
    lua_pop(L, 1);
    return false;
  }
  /* Copied while the value is still on the stack: once popped, nothing
   * keeps its string alive. */
  size_t length = 0;
  const char *value = lua_tolstring(L, -1, &length);
  int fits = value != NULL && length < size;
  if (fits) {
    memcpy(out, value, length + 1);
  }
  lua_pop(L, 1);
  return fits;
}
