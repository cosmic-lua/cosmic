/*
 * Lua's one hook slot, shared. A thread has one hook function, one event
 * mask and one instruction count, and three parts of the core want them:
 * coverage counts lines (core/coverage.c), the instruction budget and the
 * count of steps count instructions (core/coverage.c), and the profiler
 * takes a sample at the instruction after its timer fires (core/profile.c). Each asks here for
 * what it wants, and the one hook this installs gives each event to the
 * part it is for, so none turns another off.
 */

#ifndef COSMIC_HOOK_H
#define COSMIC_HOOK_H

#include <stdbool.h>
#include <stdint.h>
#include "lua.h"

/* Sets what coverage and the budget want of the calling thread `L`, and
 * of the threads it makes from now on, which inherit its hook: lines
 * while `lines` is set, and a count event every `budget` instructions
 * while it is above 0. Neither clears a sample the profiler armed. */
void cosmic_hook_set (lua_State *L, int lines, int budget);

/* Starts a count, from 0, of the VM instructions `L` runs, and of those the
 * threads it makes from now on run. The budget and the count want the one
 * count event, so no budget may be armed before [`cosmic_steps_stop`]. */
void cosmic_steps_start (lua_State *L);

/* Ends the count `L` started and returns it: exact for `L`, and short of
 * up to 1,000 instructions for each thread it made and each time coverage
 * starts or stops meanwhile. A thread made outside any count or budget has
 * no count event, and is not counted. */
int64_t cosmic_steps_stop (lua_State *L);

/* Whether a count is running. */
bool cosmic_steps_counting (void);

/* Arms a count event at `L`'s next instruction, for the profiler, and
 * keeps what `L` had to give back after it. Safe in a signal handler: it
 * does nothing while the hook runs, or while [`cosmic_hook_set`] changes
 * it, and the caller's ticks wait for the next arm. True where a sample
 * is armed, by this call or an earlier one; false where it did nothing. */
bool cosmic_hook_arm (lua_State *L);

/* What each part does with its events, defined where the part is. */
void cosmic_coverage_line (lua_State *L, lua_Debug *ar);
void cosmic_coverage_count (lua_State *L);
void cosmic_profile_sample (lua_State *L);
/* The signal the profiler's timer sends, or 0 while none runs: blocked,
 * with SIGTERM, which the profiler catches while its timer runs, while
 * [`cosmic_hook_set`] changes a thread's hook. */
int cosmic_profile_signal (void);

#endif
