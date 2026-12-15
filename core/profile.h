/*
 * The sampling profiler, for measuring cosmic itself. With
 * COSMIC_PROFILE set to a directory, every cosmic process (and every
 * child it starts, which inherits the variable) writes a profile of its
 * own there as it exits (a child whose environment is given anew gets
 * the variables back from its parent's start, core/coverage.c): `<dir>/<pid>.prof`, or `<pid>-<8 hex digits>.prof` where
 * that is taken, as after an exec or in a sandbox, where each process is
 * pid 2 of a pid namespace of its own. The directory is made where it is
 * missing. Unset, it costs one getenv as the process starts.
 *
 * A timer drives the samples: COSMIC_PROFILE_HZ a second (997 when
 * unset, and at most the kernel's tick rate for CPU time) of the
 * process's CPU time, or of wall time with
 * COSMIC_PROFILE_CLOCK=wall, which counts waits too. Each tick the
 * signal handler notes the C function the running thread stands in, if
 * any, and arms a hook at that thread's next instruction (core/hook.c),
 * which records the stack. So time in C (a SQLite step, a sort, a
 * search) is seen, charged to that C function under the Lua line that
 * called it.
 *
 * The file is lines of text, each led by a word:
 *
 *   cosmic-profile 1
 *   process <pid> parent <ppid> clock <cpu|wall> hz <n>
 *   command <the command line, joined by spaces>
 *   total wall_ns <n> cpu_ns <n> sampled_us <n> dropped_us <n> other_us <n> peak_rss_kb <n>
 *   span <names> <count> <wall_ns> <cpu_ns> <heap_kb>
 *   sample <frames> <line> <us>
 *
 * A span is a named stretch a program marks ([`Clock.span`],
 * [`Clock.phase`]; the `profile_span_open` call): its line totals the
 * spans of one path, the names of the spans it stood in and its own, each
 * `[name]`, joined by `;`. Its CPU time is the thread's, and `heap_kb`
 * the most the Lua heap held as one of them closed: its objects and the
 * buffers and external strings the collector's count leaves out
 * (cosmic_surface_allocated; no collection runs first, so it counts
 * garbage too; 0 for one that closed only as the
 * process exited). A module the process loads from the store is a span
 * `[require:<module>]` while its chunk runs (a load that raises closes
 * its span too), so the modules it requires stand in it. `peak_rss_kb` is the
 * resident set's peak over the whole process.
 *
 * A sample's frames run from the outermost, joined by `;`, the spans open
 * when it was taken first: a Lua
 * function as `name@source:linedefined`, a C function as `name@[C]`
 * (named `module.field` or `type:method` by where the loaded modules and
 * the registry's metatables hold it). Its line is the innermost Lua line,
 * `source:line`, and its weight is the microseconds on the profile's
 * clock its ticks measured: each tick measures the time since the one
 * before, since a CPU timer fires on the kernel's own tick (every 4 ms on
 * many Linux kernels) whatever rate it is asked for. `dropped_us` is time
 * the tables had no room for; `other_us`, time on a thread that runs no
 * Lua.
 *
 * What it does not see:
 * - Time before the Lua state opens, or after the process starts to
 *   exit. The totals cover the whole process from its start.
 * - Which coroutine resumed the one a sample stands in. A sample holds
 *   the frames of its own coroutine alone.
 * - Lua a thread runs without a resume (a coroutine's close handlers):
 *   its time goes to the thread that resumes next.
 * - A tick that lands as a coroutine yields: that coroutine's budget
 *   countdown (core/coverage.c) starts again in full when it next runs.
 * - A process a signal kills leaves its file empty.
 * - The totals of the spans a fork's child found open: its samples stand
 *   under them, and its parent writes their totals.
 */

#ifndef COSMIC_PROFILE_H
#define COSMIC_PROFILE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#include "lua.h"

/* Opens the profile's file when COSMIC_PROFILE names a directory, first
 * thing as the process starts: before a sandbox layer holds it, so a
 * sandboxed process writes its profile too. Where COSMIC_PROFILE_FD names
 * a descriptor instead -- a pipe it was handed, open for writing, which
 * it closes on exec -- it is a relay: the process and each fork of it
 * write their profiles there in chunks, each one
 * write of PIPE_BUF bytes at most that no other writer cuts (core/profile.c's
 * `relay_chunks`). One that names no such descriptor of its own -- a
 * child started with the relay closed, as [`Child.start`] closes what it
 * is not given, unless spawn hands it on ([`cosmic_profile_relay`]) -- is
 * as none, and COSMIC_PROFILE decides. A test runner
 * hands one to each sandboxed worker ([`internal.build.test_worker`]), whose root a
 * profile directory would put a host directory in. */
void cosmic_profile_prepare (int argc, char **argv);

/* Starts the timer, sampling `L` and the coroutines it runs, where
 * [`cosmic_profile_prepare`] opened a file. */
void cosmic_profile_install (lua_State *L);

/* Lets go of `L` before it closes: from here no tick reads it, and its
 * time is counted as time off the state. Without it a tick that lands as
 * lua_close frees the state, or after, reads freed memory (a profiled
 * process that ended by returning from main was killed by signal 11). */
void cosmic_profile_release (lua_State *L);

/* The `NAME=value` entries of the profile's variables, for a child this
 * process starts to profile itself into the same directory (made
 * absolute), or on the same relay where spawn hands it on: how many, 0
 * where no profile is taken. Built once, as the
 * profile is prepared; never freed. */
size_t cosmic_profile_entries (char *const **entries);

/* The relay this process writes its profile to (COSMIC_PROFILE_FD), or
 * -1 where the profile goes to a directory or none is taken. spawn hands
 * it on at the same number to an unheld child that runs this core and
 * names no profile directory of its own (core/spawn.c). The child's
 * COSMIC_PROFILE_FD ([`cosmic_profile_entries`]) names it by number,
 * device and inode, so a child that finds another file there takes no
 * relay. */
int cosmic_profile_relay (void);

/* Called on both sides of a fork that goes on running Lua, with what
 * fork answered: in the child (`pid` 0) it starts a profile of its own,
 * a new file in the same directory (or its own chunks to the relay),
 * and the timer, which a fork does not keep. Nothing in the parent, or where no profile is taken. */
void cosmic_profile_forked (pid_t pid);

/* Whether this process takes a profile, with its tables made: spans are
 * kept from then on. */
bool cosmic_profile_taking (void);

/* Opens a span named `prefix` then `name` (`[require:cosmic.json]`) and
 * answers its token, or 0 where none is taken: no profile, or 32 spans
 * open. [`Clock.span`] is the same span from Lua. */
int64_t cosmic_profile_span_open (const char *prefix, const char *name);

/* Closes the span `token` names, with every span opened in it and left
 * open; false where it is not open. */
bool cosmic_profile_span_close (int64_t token);

/* Whether `fd` is the file this process writes its profile to, the same
 * file still (its device and inode) and not another opened at its number: a
 * descriptor the runtime keeps itself, which a restriction
 * (core/sandbox_rules.c) does not ask its caller to name. */
bool cosmic_profile_holds_descriptor (int fd);

/* Writes the profile, once, in the process that took it; nothing where
 * none is taken. atexit calls it; a path that leaves by _exit or exec
 * (core/syscalls.c) calls it first. It stops the timer. A SIGTERM the
 * profiler caught and left to it ends the process once it is written. */
void cosmic_profile_report (void);

/* Whether `handler` is the profiler's own SIGTERM handler, which stands in
 * for the default while the timer runs: [`sys.disposition`] answers
 * "default" for it, and replaces it. */
bool cosmic_profile_holds_term (void (*handler) (int));

#endif
