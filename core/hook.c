/* Lua's one hook slot, shared: see core/hook.h. */

#define _POSIX_C_SOURCE 200809L

#include "hook.h"

#include <pthread.h>
#include <signal.h>
#include <stddef.h>

#include "lstate.h"

/* What coverage and the budget want, for every thread: one process holds
 * one Lua state. */
static int want_lines;
static int want_budget;

/* Whether steps are being counted, those the count events so far stand
 * for, and how many each stands for. */
static bool counting;
static int64_t steps;
#define STEPS_AN_EVENT 1000

/* Set while the hook runs: a timer signal then leaves the arm alone. */
static volatile sig_atomic_t running;

/* The thread a sample is armed on, and the mask, count and count left it
 * had before, to give back when the sample is taken. */
static lua_State *volatile armed;
static int armed_mask;
static int armed_base;
static int armed_left;
/* Counts each [`cosmic_hook_set`]: an arm made before one gives back what
 * coverage and the budget want now, not what it saved. */
static unsigned generation;
static unsigned armed_generation;

static void dispatch (lua_State *L, lua_Debug *ar);

/* The instructions between two count events, or 0 where none is wanted. */
static int wanted_count (void) {
  return counting ? STEPS_AN_EVENT : want_budget;
}

/* The mask coverage, the budget and the count of steps want. */
static int wanted_mask (void) {
  return (want_lines ? LUA_MASKLINE : 0) | (wanted_count() > 0 ? LUA_MASKCOUNT : 0);
}

/* Sets `L`'s hook to `mask` and `base`, with `left` of the count to go
 * where it is above 0 (a countdown a sample interrupted). */
static void install (lua_State *L, int mask, int base, int left) {
  lua_sethook(L, mask ? dispatch : NULL, mask, base);
  if ((mask & LUA_MASKCOUNT) && left > 0 && left <= base) L->hookcount = left;
}

static void dispatch (lua_State *L, lua_Debug *ar) {
  running = 1;
  if (ar->event != LUA_HOOKCOUNT) {
    cosmic_coverage_line(L, ar);
    running = 0;
    return;
  }
  if (L == armed) {
    armed = NULL;
    if (armed_generation == generation) {
      install(L, armed_mask, armed_base, armed_left);
    } else {
      install(L, wanted_mask(), wanted_count(), 0);
    }
    /* Cleared first: a sample can raise (out of memory), and the
     * profiler must not stay silenced after. A tick that lands while it
     * runs arms the next instruction after the hook returns. */
    running = 0;
    cosmic_profile_sample(L);
    return;
  }
  if (L->basehookcount != wanted_count()) {
    /* An arm this thread inherited, or one a later arm on another thread
     * took over, or the count of a budget or of steps that ended: give it
     * what is wanted now. */
    install(L, wanted_mask(), wanted_count(), 0);
    running = 0;
    return;
  }
  running = 0;
  if (counting) {
    steps += STEPS_AN_EVENT;
    return;
  }
  /* Last: a spent budget raises. */
  cosmic_coverage_count(L);
}

/* Blocks the profiler's tick and its SIGTERM (core/profile.c), which each
 * arm the hook, and keeps the mask before in `was`. False where no profile
 * is taken, and nothing is blocked. */
static bool hold_arms (sigset_t *was) {
  int signal_number = cosmic_profile_signal();
  if (!signal_number) return false;
  sigset_t held;
  sigemptyset(&held);
  sigaddset(&held, signal_number);
  sigaddset(&held, SIGTERM);
  pthread_sigmask(SIG_BLOCK, &held, was);
  return true;
}

void cosmic_hook_set (lua_State *L, int lines, int budget) {
  sigset_t was;
  bool holding = hold_arms(&was);
  want_lines = lines;
  want_budget = budget > 0 ? budget : 0;
  generation++;
  if (armed == L) {
    /* Given back when the armed sample is taken. */
    armed_mask = wanted_mask();
    armed_base = wanted_count();
    armed_left = 0;
    armed_generation = generation;
    lua_sethook(L, dispatch, armed_mask | LUA_MASKCOUNT, 1);
  } else {
    install(L, wanted_mask(), wanted_count(), 0);
  }
  if (holding) pthread_sigmask(SIG_SETMASK, &was, NULL);
}

void cosmic_steps_start (lua_State *L) {
  counting = true;
  steps = 0;
  cosmic_hook_set(L, want_lines, 0);
}

int64_t cosmic_steps_stop (lua_State *L) {
  /* What `L` ran since its last event. Where a sample is armed, its count
   * is the one to be given back, or 0 for a count that starts anew. */
  sigset_t was;
  bool holding = hold_arms(&was);
  int left = armed == L ? armed_left : L->hookcount;
  if (left == 0) left = STEPS_AN_EVENT;
  if (holding) pthread_sigmask(SIG_SETMASK, &was, NULL);
  int64_t counted = steps + (STEPS_AN_EVENT - left);
  counting = false;
  cosmic_hook_set(L, want_lines, 0);
  return counted;
}

bool cosmic_steps_counting (void) {
  return counting;
}

bool cosmic_hook_arm (lua_State *L) {
  if (armed == L) return true;
  if (running) return false;
  armed_mask = L->hookmask;
  armed_base = L->basehookcount;
  armed_left = L->hookcount;
  armed_generation = generation;
  armed = L;
  lua_sethook(L, dispatch, armed_mask | LUA_MASKCOUNT, 1);
  return true;
}
