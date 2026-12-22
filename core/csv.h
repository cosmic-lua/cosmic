/* CSV text cut into records: one scanner, behind [`cosmic.csv`]'s readers
 * and behind the SQLite table its `load` copies from. */

#ifndef COSMIC_CSV_H
#define COSMIC_CSV_H

#include <stddef.h>

#include "lua.h"
#include "sqlite3.h"

/* Registers the virtual table module `csv` on db, which
 * doc/guides/sql.md describes, apart from `held=`, which is
 * [`cosmic.csv`]'s own. Returns SQLite's status. */
int cosmic_csv_module (sqlite3 *db);

/* Holds a copy of the `size` bytes at `text`, none of them a NUL, for a
 * `csv` table of `db` made with `held=name` to read. A NULL `text` lets go
 * of the one held as `name`, which does not fail: do it once the table is
 * dropped, since SQLite may make a table anew from its arguments after any
 * schema change. Returns SQLite's status: SQLITE_MISUSE for a name of over
 * 50 bytes. */
int cosmic_csv_hold (sqlite3 *db, const char *name, const char *text, size_t size);

/* Opens the table that backs [`cosmic.csv`], registered under the raw
 * [`internal.cosmic.csv`] name. */
int cosmic_open_csv (lua_State *L);

#endif
