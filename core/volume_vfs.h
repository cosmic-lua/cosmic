/*
 * The VFS that keeps SQLite's databases in the files of a mounted volume
 * ([`cosmic.volume`]): what [`cosmic.sys`] does for the file calls of Teal, for
 * those that SQLite makes in C.
 */

#ifndef COSMIC_VOLUME_VFS_H
#define COSMIC_VOLUME_VFS_H

#include "lua.h"

/* files(calls?): from now on SQLite opens, by default, through the
 * functions of the table `calls` what they say is in a volume, and
 * through the system what is not. Nil takes them away; a database that is
 * open by them stays so. */
int cosmic_volume_vfs_files (lua_State *L);

/* beside_lock(path, key, level): whether the lock `key`, which a server of
 * a disk takes for one of its sessions, gets SQLite's lock `level` on the
 * file `path` beside a volume's database, or goes down to it, as a
 * database opened in this process does. Level 0 lets go of the file, and
 * -1 says whether another lock holds RESERVED or more. A file that cannot
 * be opened gets no lock. */
int cosmic_volume_beside_lock (lua_State *L);

#endif
