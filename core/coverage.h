/*
 * The native line-coverage collector: hit accounting done in C, behind
 * a trust gate (see core/store.c, core/surface.c). A Lua line hook that
 * calls back into Lua per line -- debug.getinfo included -- costs one Lua
 * call and one table/string build per line executed; this does the same
 * accounting with native hit bitsets instead, materializing Lua tables
 * only when read.
 */

#ifndef COSMIC_COVERAGE_H
#define COSMIC_COVERAGE_H

#include <stdbool.h>
#include <sys/types.h>

#include "lua.h"

/* Install once on the main thread, before running any Lua code. The collector
 * reserves Lua's extraspace for its state-lifetime pointer; new coroutines
 * inherit that pointer. The userdata itself stays rooted in the registry.
 *
 * Pushes the collector's table onto the stack. Its members, and what
 * each returns, are internal/cosmic/debug.d.tl's, which
 * core/declarations_test.tl holds to what this registers. A C
 * function's lines are how a test is seen to reach it, in a core built
 * with COSMIC_NATIVE_COVERAGE. Registered as the raw value behind
 * [`internal.cosmic.debug`] (core/surface.c), the same trust-gated handoff
 * [`cosmic.store`] and [`cosmic.sqlite`] get through core/store.c's
 * `store_searcher`. */
void cosmic_coverage_install (lua_State *L);

/* Pushes the instruction budget's table, declared by
 * internal/cosmic/budget.d.tl. The budget shares the one hook with
 * collection, and neither disturbs the other. It is the raw value
 * behind [`cosmic.fuzz`] (core/store.c), and nothing else's. */
int cosmic_open_budget (lua_State *L);

/* Pushes the table of the raw [`internal.cosmic.steps`]: the count of the
 * instructions and bytes one call takes, over the same hook. It only
 * reports, so `require` returns it by its name (core/store.c). */
int cosmic_open_steps (lua_State *L);

/* The most bytes of the path of a file a process tells its reads in. */
#define COSMIC_LOADS_PATH 4096

/* The file made for a process about to start to tell its reads in. */
struct cosmic_told {
  /* Given: the number the process is handed a descriptor of the file at,
   * where its sandbox may keep it from the path, or -1 for none. */
  int at;
  /* Answered: the descriptor to hand it there, the caller's to close, or
   * -1; and the file's path, or "" for none. Where the start then fails,
   * no process tells its reads there and the caller removes the file. */
  int fd;
  char path[COSMIC_LOADS_PATH];
};

/* `envp`, or, once processes this one starts are to report their C to a
 * test (`children`) or this process takes a profile (core/profile.h), a
 * new array of the same entries plus the names that tell them where:
 * free it, not its entries, when it differs from `envp`.
 * Built before a child starts, since the child, on this process's memory
 * on Linux, may not allocate. It makes the file the process tells its
 * reads of the program in, so one array is for one start. */
char **cosmic_coverage_environment (char **envp, struct cosmic_told *told);

/* Tells the test that started this process, where one did, a line of what
 * it read of its program: `what`, and `name` after it where it is not
 * NULL. Written to memory the test's file is mapped at, so what was told
 * stands however the process ends. */
void cosmic_coverage_tell (const char *what, const char *name);

/* Tells that this process starts processes whose reads it is to take into
 * its own account: until it ends, or becomes another program, what it told
 * is not all it has to tell. */
void cosmic_coverage_gathers (void);

/* After a report made for an `execve` that then failed: this process goes
 * on, and has more to tell if it gathers its processes' reads. */
void cosmic_coverage_went_on (void);

/* Whether a test gathers what this process reads of its program, in a
 * report of its own or, as a worker's, with its processes'. */
bool cosmic_coverage_gathered (void);

/* Whether `envp`, as a program gave it, names the variable of the test's
 * directory empty: it takes what the process reads into its own account
 * itself (cosmic_store_observe_all, the raw store's `fold_observed`). */
bool cosmic_coverage_vouched (char **envp);

/* Around a fork whose child runs on as this program: the first makes the
 * file the child tells its reads in, while a failure can still be told by
 * this process; the second, in both after it, given what `fork` answered,
 * has the child take it, or drops it where there is no child. */
void cosmic_coverage_before_fork (void);
void cosmic_coverage_forked (pid_t pid);

/* In a process a test started, arranges for it to report the C it runs
 * ([`cosmic_coverage_report`]) and hides how from everything after. Called
 * first thing, before startup can fail, so a process that ends in its
 * own startup -- a refused portable launch -- still reports; install
 * calls it too, and a second call does nothing. */
void cosmic_coverage_prepare (void);

/* In a process a test started, writes the C it has run to the test's
 * directory, and tells that what it read is all told; does nothing in any
 * other. Runs at exit, and before `_exit` and `execve`, which end this
 * image without it. */
void cosmic_coverage_report (void);

#endif
