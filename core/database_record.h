/*
 * A record of what SQLite writes to disk, for the test disk that loses
 * power (internal/build/disk_fixture.tl). The checked core's alone.
 */

#ifndef COSMIC_DATABASE_RECORD_H
#define COSMIC_DATABASE_RECORD_H

#include "lua.h"

/* Adds `record_databases` and `database_changes`
 * (internal/cosmic/testing.d.tl) to the table on top of the stack. */
void cosmic_add_database_record (lua_State *L);

#endif
