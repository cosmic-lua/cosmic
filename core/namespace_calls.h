/*
 * The raw calls a sandbox's own setup makes -- mount, umount2,
 * pivot_root, unshare, setns, chroot -- as members of [`internal.cosmic.testing`], so a test
 * can ask whether a program inside a sandbox is refused them; and a
 * listen and a connect at an abstract unix name, so a test can play a
 * host service there and ask whether such a program reaches it;
 * a read of an extended attribute and a watch, by path;
 * and the making of a System V object. Every core
 * carries them, unlike the rest of that table (core/testing.h).
 */

#ifndef COSMIC_NAMESPACE_CALLS_H
#define COSMIC_NAMESPACE_CALLS_H

#include "lua.h"

/* Sets the calls as fields of the table on top of the stack. */
void cosmic_add_namespace_calls (lua_State *L);

#endif
