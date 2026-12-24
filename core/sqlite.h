/*
 * SQLite at the Lua boundary. Values keep their type across it: a blob
 * comes back a blob and text comes back text, a parameter is bound by
 * its Lua type or as the Value that names one, and a handle that has been
 * closed fails the same way from every method.
 */

#ifndef COSMIC_SQLITE_H
#define COSMIC_SQLITE_H

#include <stdbool.h>
#include <sys/stat.h>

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
 * (`generate_series`, `regexp`, `decimal`, `uuid`, `base64`, `base85`,
 * ...). Forwards SQLite's status: SQLITE_OK, or the first failure. */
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
 * table asks here within a long one, and so does a function that takes long.
 * `db` is a `sqlite3 *`, untyped so that this is itself such a callback. */
bool cosmic_sqlite_stopped (void *db);

/* SQLite's locks are POSIX record locks: a close of any descriptor of a file
 * ends every one this process holds on it, and another process may then
 * write under a transaction. So a file of the program's is closed through
 * [`cosmic_close_file`]. The four below are in the vendored library
 * (patch/sqlite/). */

/* Whether a connection of this process holds a lock on the file `st`
 * describes, a database or a WAL database's -shm file; with NULL, whether
 * any database file is open at all, which costs no call to the system. */
int cosmic_unix_holds (const struct stat *st);

/* Takes `fd` where its file is held, and closes it once the locks have
 * ended: 1; 0 where it takes nothing; -1 for one it has taken already. */
int cosmic_unix_keep_fd (int fd, int again);

/* A descriptor of the held file `st` describes that was kept with `again`,
 * the caller's now, or -1. */
int cosmic_unix_take_fd (const struct stat *st);

/* Forgets the locks held: a copy of a process has none of them. */
void cosmic_unix_disown (void);

/* Closes `fd`, or leaves the close to SQLite until the locks this process
 * holds on its file have ended. */
int cosmic_close_file (int fd);

/* Told of each call that may leave a second descriptor on an open file of
 * the program's, here or in another process: they share its offset, so
 * [`cosmic_close_file`] keeps no file opened before for another read. */
void cosmic_files_shared (void);

/* Told in a copy of a process (fork): a descriptor kept before then shares
 * its offset with the process's own, so the copy is given none of them by
 * [`cosmic_unix_take_fd`]. */
void cosmic_unix_copied (void);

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
