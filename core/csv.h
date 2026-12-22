/* CSV text cut into records: one scanner, behind [`cosmic.csv`]'s readers
 * and behind the SQLite table its `load` copies from. */

#ifndef COSMIC_CSV_H
#define COSMIC_CSV_H

#include "lua.h"
#include "sqlite3.h"

/* Registers the virtual table module `csv` on db, which
 * doc/guides/sql.md describes. Returns SQLite's status. */
int cosmic_csv_module (sqlite3 *db);

/* Opens the table that backs [`cosmic.csv`], registered under the raw
 * [`internal.cosmic.csv`] name. */
int cosmic_open_csv (lua_State *L);

#endif
