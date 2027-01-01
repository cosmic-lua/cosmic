/*
 * The VFS that encrypts a SQLite database: every page, the write-ahead log and
 * the rollback journal reach the disk sealed under the key of the connection.
 * With no key, each of them gets a checksum instead, which every read checks.
 */

#ifndef COSMIC_SEALED_VFS_H
#define COSMIC_SEALED_VFS_H

#include <stdbool.h>
#include <stdint.h>

#include "sqlite3.h"

/* A key's bytes. */
#define COSMIC_SEAL_KEY 32

/* The VFS of one key, over the one that SQLite opens by when it is made. */
struct cosmic_sealer;

/* What a file is, where an open refused it. */
enum cosmic_sealed_refusal {
  COSMIC_SEALED_FINE,
  COSMIC_SEALED_OTHER_KEY,
  COSMIC_SEALED_PLAIN,
  /* No database, or a damaged one. */
  COSMIC_SEALED_UNKNOWN,
};

/* A sealer of `key`, of COSMIC_SEAL_KEY bytes, or of checksums where that is
 * NULL, registered with SQLite: under `name`, ahead of every
 * other, or where that is NULL under a name of its own. NULL where there is
 * no memory. Its maker holds it until cosmic_sealer_release, and each file
 * open through it holds it too; the last to let go wipes the key. */
struct cosmic_sealer *cosmic_sealer_new (const uint8_t *key, const char *name);
void cosmic_sealer_release (void *sealer);

/* The name that SQLite knows it by. */
const char *cosmic_sealer_name (const struct cosmic_sealer *sealer);

/* Why the last open of a database through it failed. */
enum cosmic_sealed_refusal cosmic_sealer_refusal (const struct cosmic_sealer *sealer);

/* Has the pages that `db`, main, gets from now on keep room for what the seal
 * of `sealer` adds, or none where that is NULL; a database that has pages
 * keeps them as they are, and only a copy by VACUUM takes this up. */
int cosmic_sealed_room (sqlite3 *db, const struct cosmic_sealer *sealer);

/* Has every open of a sealed database that is not by a sealer fail with
 * SQLITE_NOTADB, an ATTACH too, through SQLite's own VFS: SQLite would take
 * the journal or the log that a crash left beside it for an empty one, and
 * remove it. */
void cosmic_sealed_watch (void);

/* The same for a file that another VFS has opened, with `flags`: SQLITE_OK,
 * or why it is to be closed. */
int cosmic_sealed_look (sqlite3_file *file, int flags);

#endif
