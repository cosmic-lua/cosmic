/*
 * Test instruments, as [`internal.cosmic.testing`]. The checked core
 * carries them (core/testing_checked.c): a failing allocator, which is
 * how a test reaches the paths a Lua call takes when an allocation
 * fails, and the counted C heap (core/memory.h) that draws from the
 * same count; a count of the statements left open on the store's
 * databases and of the HTTP transfers alive; and the fault points of
 * core/fault.h. Every other core carries core/testing.c, which reports
 * its configuration's name and registers the same instruments as
 * stand-ins that raise, so the table internal/cosmic/testing.d.tl
 * declares is every core's and no shipped core has an allocator a
 * program can make fail. The raw calls a sandbox's setup makes
 * (core/namespace_calls.h), and a call that runs a function while a
 * second thread lives, are the parts every core carries for real.
 */

#ifndef COSMIC_TESTING_H
#define COSMIC_TESTING_H

#include "lua.h"

/* Pushes the module table. */
int cosmic_open_testing (lua_State *L);

/* Adds `with_thread` to the table on top of the stack: every core's, as
 * the namespace calls are, so a test of what a second thread refuses
 * (core/fork_test.tl's `fork`) runs on any core. Defined in core/spawn.c,
 * beside the fork that counts threads. */
void cosmic_add_test_thread (lua_State *L);

/* Adds `start_memory` and `process_seen` to the table on top of the
 * stack: every core's, so a test of how the environment's secrets are
 * scrubbed, or of what a held process sees of another, runs on any core.
 * Defined in core/syscalls.c, beside the scrub. */
void cosmic_add_start_memory (lua_State *L);

/* Adds `hold_waits`, `release_waits` and `has_child` to the table on top
 * of the stack: every core's, as cosmic.clock.testing, a module for any
 * program's tests, stands on them. Defined in core/syscalls.c. */
void cosmic_add_held_waits (lua_State *L);

#endif
