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

#endif
