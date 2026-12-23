/*
 * The module store. `require` reads a database and nothing else: a `.tl`
 * on disk is input to the build, never to the runtime.
 *
 * More than one database can be in play. A project's own build database
 * is searched ahead of the one carried by the portable artifact, which is how the
 * tool builds and runs a tree other than its own.
 */

#ifndef COSMIC_STORE_H
#define COSMIC_STORE_H

#include <stdbool.h>

#include <sys/stat.h>

#include "lua.h"
#include "sqlite3.h"

struct cosmic_artifact;

/* Installs the searcher, with `binary` as the last database searched.
 * `binary` may be NULL, which leaves the list empty until something is
 * opened. The raw [`internal.cosmic.store`] value goes in the registry,
 * never in package.preload: only a caller the searcher itself trusts
 * ever gets it back. */
void cosmic_store_install (lua_State *L, sqlite3 *binary,
                           const struct cosmic_artifact *artifact);

/* Registers the value on top of the stack (popped) as the raw module a
 * trusted caller's `require(name)` resolves to. core/surface.c's
 * coverage collector is the one outside caller; store.c's own
 * `raw_modules` table names every raw module there is. */
void cosmic_store_set_raw (lua_State *L, const char *name);

/* Opens and registers every raw module core C builds on its own: each
 * `raw_modules` entry in store.c with an `open` function. */
void cosmic_store_open_raw (lua_State *L);

/* Puts every registered raw value into package.preload under its own
 * name, unconditionally. Boot mode is the only caller: before any
 * artifact database is opened, the whole tree is trusted source, and the
 * bridge's own searcher does not go through the trust-gated store
 * searcher at all. A shipped binary never calls this. */
void cosmic_store_preload_raw (lua_State *L);

/* Copies one entry of the meta table into `out`, NUL-terminated. Returns
 * false when the entry is missing, cannot be read, or does not fit in
 * `size` bytes; `out` is then an empty string. */
bool cosmic_store_meta (lua_State *L, const char *key, char *out, size_t size);

/* The databases `require` searches, in search order: how many there
 * are, and the connection at 1-based `index` (NULL past the end). The
 * last one is always the binary's own. */
int cosmic_store_count (lua_State *L);
sqlite3 *cosmic_store_database (lua_State *L, int index);
/* For the checked core's instruments alone: the registry field of the
 * table that holds, keyed by each database a `require` has searched, as
 * a light userdata, a full userdata whose block is the
 * `sqlite3_stmt *` of the lookup by name the store keeps for every
 * `require` (core/store.c's `by_name_statement`); NULL once finalized. */
#define COSMIC_STORE_STATEMENTS "cosmic.store.statements"

/* The validated portable artifact this process was started from, or NULL
 * for a native start. It stays owned by the entry. */
const struct cosmic_artifact *cosmic_store_artifact (lua_State *L);

/* Whether `fd` is a descriptor the runtime itself keeps open: the
 * artifact's, or one of a store database's files (the database, its
 * write-ahead log or its shared memory), found by the file the descriptor
 * names, so a descriptor the program opened itself on one of those files
 * is taken for the store's too, if it opened it read-only as the store
 * does (a shared-memory file, which SQLite opens for writing, excepted). For a caller that must tell the
 * descriptors a program opened from the runtime's own. */
bool cosmic_store_holds_descriptor (lua_State *L, int fd);

/* Writes to `fd`, after a `loads` line already there, the modules of the
 * binary's own database this process read, one `module <name>` line
 * each, and an `all <why>` line where it read every module's contents
 * another way, then an `end` line: what a key of a test that started it could hold in place
 * of every module (internal/build/test_worker.tl). Called by
 * core/coverage.c's report, which knows where the test gathers them. */
void cosmic_store_write_observed (int fd);

/* Tells, from now on, that this process read every module of its own
 * program, for `why`, unless it already does for another reason: as one
 * that opens the program's file does (core/syscalls_fs.c). */
void cosmic_store_observe_all (const char *why);

/* Gives the module named at 1 the elements of the table at 2 as its `...`, in
 * place of the name `require` hands a module: the next `require` of it calls
 * its loader with them. Nothing changes for a module already loaded, one no
 * database holds, or one handed a raw value (`raw_modules`), which is what
 * its `...` holds. Returns nothing. */
int cosmic_store_give_words (lua_State *L);

/* Tells that this process opened its program's own file, as a read of every
 * module, but in a read told as one of named modules (the raw store's
 * `observed_as`). */
void cosmic_store_observe_file (void);

/* Set while this process gathers the reports of what the processes it
 * starts read and has not taken them into its own (the store's
 * `fold_observed`): what it tells then is a read of every module. */
extern bool cosmic_store_unfolded;

/* With `begin`, tells that this process reads module `name` by name, and
 * that the queries of its database's contents until the call without
 * `begin` are that read, not a read of every module. */
void cosmic_store_observe (const char *name, bool begin);

/* Pushes the table `stat` answers for `st`: size, mode, the times and
 * their nanoseconds, ino, dev, nlink, uid, gid and kind (core/syscalls_fs.c). */
void cosmic_push_stat (lua_State *L, const struct stat *st);

#endif
