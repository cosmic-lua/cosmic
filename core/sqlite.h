/*
 * SQLite at the Lua boundary. Values keep their type across it: a blob
 * comes back a blob and text comes back text, a parameter is bound by
 * an explicit call rather than guessed from a Lua value, and a handle
 * that has been closed fails the same way from every method.
 */

#ifndef COSMIC_SQLITE_H
#define COSMIC_SQLITE_H

#include <stdbool.h>

#include "lua.h"
#include "sqlite3.h"

/* Opens the table that backs the [`cosmic.sqlite`] wrapper, registered
 * under the raw [`internal.cosmic.sqlite`] name. */
int cosmic_open_sqlite (lua_State *L);

/* Pushes a handle over a connection something else owns: the store's
 * own databases, which Teal may read but never closes -- `close` on
 * such a handle is a no-op, and collection does not close it either.
 * [`cosmic_open_sqlite`] must have run on this state already, so the
 * handle's metatable exists. */
void cosmic_sqlite_push_borrowed (lua_State *L, sqlite3 *db);

/* Readies `db` as every handle this module opens is, so a connection
 * opened elsewhere (the store's) accepts the same queries under the same
 * rules: turns PRAGMA trusted_schema off, so the views and triggers a
 * database file holds may call only what SQLite marks innocuous, turns
 * SQLite's defensive mode on, so no SQL it runs can write the schema or a
 * shadow table directly, and registers `sha256`, `digest`, `hmac`, `deflate`, `inflate` and the
 * functions of the SQLite extensions the core is built with
 * (`generate_series`, `regexp`, `decimal`, `uuid`, `sha1`, `sha3`,
 * `base64`, `base85`, `compress`, ...). Forwards SQLite's status:
 * SQLITE_OK, or the first failure. */
int cosmic_sqlite_functions (sqlite3 *db);

/* Holds `db` to queries, through SQLite's authorizer: a SELECT, the
 * functions it calls, a recursive CTE, and the PRAGMAs that read (the
 * table, index and foreign-key lists and checks, and settings read
 * without a value) are prepared, and anything else is refused as it is
 * prepared, with the first refused action written to the int `denied`
 * points at when it is not NULL. VACUUM and VACUUM INTO are refused
 * through the ATTACH each runs. The writes an R*Tree prepares of its own
 * shadow tables as it connects are let through, for a connection that is
 * read-only or sets `query_only` to refuse as they run. The store's
 * connections are held so, and a handle's `reads_only`. Forwards
 * SQLite's status. */
int cosmic_sqlite_hold_to_queries (sqlite3 *db, int *denied);

/* As [`cosmic_sqlite_hold_to_queries`], and `watch` is told of every
 * column a statement prepared on `db` reads (SQLite's authorizer asks
 * for each, as the statement is prepared): the table and the column. The
 * store's watch over the binary's own database (core/store.c). */
int cosmic_sqlite_hold_to_queries_watched (sqlite3 *db,
                                           void (*watch)(const char *table, const char *column));

/* Whether the call running on `db`, whose handle has been given a time
 * limit, is past it or a guard caught a signal, which the call then fails for with
 * SQLITE_INTERRUPT. SQLite asks between a statement's steps; a virtual
 * table asks here within a long one. */
bool cosmic_sqlite_stopped (sqlite3 *db);

/* Whether any of an SQL function's arguments is NULL, for which the
 * functions of this module and of vector.h return NULL. */
static inline bool cosmic_any_null (int argc, sqlite3_value **argv) {
  for (int i = 0; i < argc; i++) {
    if (sqlite3_value_type(argv[i]) == SQLITE_NULL) {
      return true;
    }
  }
  return false;
}

#endif
