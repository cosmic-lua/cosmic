/* The signals this process watches: the guards of SIGHUP, SIGINT and
 * SIGTERM for child supervision, a signal's disposition, and the watches
 * that count a signal. */

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#define _XOPEN_SOURCE 700

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <string.h>
#include <unistd.h>

#include "fail.h"
#include "lauxlib.h"
#include "process.h"
#include "profile.h"
#include "syscalls.h"

/* How many signal guards are open (`guard_child_signals`), which a
 * fork refuses while any is. */
static int child_guard_depth;
/* How many signal watches are open (`watch_signal`), of every signal:
 * the first opens the watches' wake pipe, the last closes it, and a fork
 * refuses while any is. */
static int watches_open;


bool cosmic_signals_held (void) {
  return child_guard_depth > 0 || watches_open > 0;
}

/* The signals the guards have caught, as one stamp: how many, times
 * SIGNAL_STAMP_UNIT, plus the number of the last. One word, so a reader
 * sees a count with the signal that goes with it, and the handler moves
 * it without a lock. It is never reset: a guard asks whether it moved
 * since the stamp that guard last read. It wraps only past 2^57
 * signals. */
static _Atomic long long child_signal_stamp;
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2,
               "a signal handler may move only a lock-free atomic");
_Static_assert(SIGHUP < SIGNAL_STAMP_UNIT && SIGINT < SIGNAL_STAMP_UNIT &&
                   SIGTERM < SIGNAL_STAMP_UNIT,
               "a stamp holds the last signal's number below its unit");
/* The wake pipe's write end while a guard is open, and -1 otherwise:
 * the handler writes a byte there for a task of cosmic.poll that
 * waits on the read end. */
static volatile sig_atomic_t child_signal_wake = -1;
static int child_signal_read_end = -1;
/* Whether a SIGHUP has been counted since a guard last opened: a
 * terminal's one hangup can reach a process twice (from the kernel, and
 * again from its shell), and a holder that ends work harder at a second
 * signal must not take the repeat for one. Each open clears it, with the
 * guarded signals blocked, so a guard opened after a hangup sees the
 * next. */
static volatile sig_atomic_t child_hangup_counted;
/* `child_guard_depth`, above, counts the open guards: the first installs
 * the handler, and the last restores what the first found. */
/* The stamp the innermost guard last read, which [`cosmic_signal_caught`]
 * asks after. */
static long long child_signal_read_to;
/* Whether the innermost guard only passes its signals on, so that they end
 * no wait. Each SIGHUP counts then: it asks a server to reload, and a
 * second one asks again. */
static volatile sig_atomic_t child_guard_passes;
/* The signals a guard holds, and for each what the first guard found
 * and whether it caught it: one this process ignored stays ignored, as a
 * shell's `&`, `nohup` or `trap '' INT` asked. */
static const int guarded_signals[] = { SIGHUP, SIGINT, SIGTERM };
#define GUARDED_COUNT ((int)(sizeof guarded_signals / sizeof guarded_signals[0]))
static struct sigaction previous_guarded[GUARDED_COUNT];
static bool guarded_caught[GUARDED_COUNT];
/* How many of each were caught, never reset: two between two reads of the
 * stamp show only the last there. */
static _Atomic long long guarded_counts[GUARDED_COUNT];

/* The last signal delivered wins: a SIGTERM after a Ctrl-C a supervised
   child handled must not be lost to the earlier one. Two pending
   together arrive in the kernel's order, not the sender's. A full pipe
   is readable already, so the byte it refuses is not missed. Only the
   first SIGHUP since the innermost guard opened is counted
   (`child_hangup_counted`). */
static void catch_child_cancel (int number) {
  int saved = errno;
  if (number == SIGHUP && !child_guard_passes) {
    if (child_hangup_counted) {
      errno = saved;
      return;
    }
    child_hangup_counted = 1;
  }
  /* Before the stamp, so that who sees that move finds it counted. */
  for (int i = 0; i < GUARDED_COUNT; i++)
    if (guarded_signals[i] == number) atomic_fetch_add(&guarded_counts[i], 1);
  long long seen = atomic_load(&child_signal_stamp);
  long long next;
  do {
    next = (seen / SIGNAL_STAMP_UNIT + 1) * SIGNAL_STAMP_UNIT + number;
  } while (!atomic_compare_exchange_weak(&child_signal_stamp, &seen, next));
  int wake = child_signal_wake;
  if (wake >= 0) {
    ssize_t wrote = write(wake, "", 1);
    (void)wrote;
  }
  errno = saved;
}

bool cosmic_signal_caught (void) {
  return child_guard_depth > 0 && !child_guard_passes &&
         atomic_load(&child_signal_stamp) != child_signal_read_to;
}

static void child_signal_set (sigset_t *set) {
  sigemptyset(set);
  for (int i = 0; i < GUARDED_COUNT; i++) sigaddset(set, guarded_signals[i]);
}

/* The wake pipe, both ends close-on-exec and non-blocking, so the
 * handler never blocks on a full one: 0, or the errno that refused it.
 * One thread and no fork between these calls, so setting CLOEXEC after
 * the fact cannot leak an end into a child. */
static int open_wake_pipe (int ends[2]) {
  if (pipe(ends) != 0) return errno;
  for (int i = 0; i < 2; i++) {
    int flags = fcntl(ends[i], F_GETFL);
    if (flags < 0 || fcntl(ends[i], F_SETFD, FD_CLOEXEC) != 0 ||
        fcntl(ends[i], F_SETFL, flags | O_NONBLOCK) != 0) {
      int number = errno;
      close(ends[0]);
      close(ends[1]);
      return number;
    }
  }
  return 0;
}

/* The first guard's opening, with the guarded signals blocked: the wake pipe,
 * then the handler for each signal this process does not ignore. 0, or
 * the errno that refused it, with nothing left changed. */
static int install_child_guard (void) {
  int ends[2];
  int failure = open_wake_pipe(ends);
  if (failure != 0) return failure;
  struct sigaction action;
  memset(&action, 0, sizeof action);
  action.sa_handler = catch_child_cancel;
  child_signal_set(&action.sa_mask);
  for (int i = 0; failure == 0 && i < GUARDED_COUNT; i++) {
    if (sigaction(guarded_signals[i], NULL, &previous_guarded[i]) != 0) failure = errno;
    else guarded_caught[i] = previous_guarded[i].sa_handler != SIG_IGN;
  }
  if (failure == 0) {
    child_signal_wake = ends[1];
    int set = 0;
    for (; set < GUARDED_COUNT; set++) {
      if (guarded_caught[set] && sigaction(guarded_signals[set], &action, NULL) != 0) {
        failure = errno;
        break;
      }
    }
    /* Those set before the one refused go back as they were found. */
    for (int i = 0; failure != 0 && i < set; i++)
      if (guarded_caught[i]) sigaction(guarded_signals[i], &previous_guarded[i], NULL);
  }
  if (failure != 0) {
    child_signal_wake = -1;
    close(ends[0]);
    close(ends[1]);
    return failure;
  }
  child_signal_read_end = ends[0];
  return 0;
}

/* The last guard's closing, with the guarded signals blocked: the dispositions
 * the first found, and the wake pipe closed. 0, or the errno of the
 * first disposition that could not be restored. */
static int uninstall_child_guard (void) {
  int first = 0;
  for (int i = 0; i < GUARDED_COUNT; i++) {
    if (guarded_caught[i] && sigaction(guarded_signals[i], &previous_guarded[i], NULL) != 0 &&
        first == 0)
      first = errno;
  }
  int wake = child_signal_wake;
  child_signal_wake = -1;
  close(wake);
  close(child_signal_read_end);
  child_signal_read_end = -1;
  return first;
}

COSMIC_SYSCALL(guard_child_signals, 1) {
  int passes = lua_toboolean(L, 1);
  sigset_t blocked, previous_mask;
  child_signal_set(&blocked);
  if (sigprocmask(SIG_BLOCK, &blocked, &previous_mask) != 0)
    return cosmic_fail(L, errno);
  int failure = child_guard_depth == 0 ? install_child_guard() : 0;
  long long outer_read_to = child_signal_read_to;
  sig_atomic_t outer_passes = child_guard_passes;
  if (failure == 0) {
    child_guard_passes = passes;
    child_guard_depth++;
    child_signal_read_to = atomic_load(&child_signal_stamp);
    child_hangup_counted = 0;
  }
  if (sigprocmask(SIG_SETMASK, &previous_mask, NULL) != 0 && failure == 0) {
    failure = errno;
    child_guard_depth--;
    child_signal_read_to = outer_read_to;
    child_guard_passes = outer_passes;
    if (child_guard_depth == 0) uninstall_child_guard();
  }
  if (failure != 0) return cosmic_fail(L, failure);
  lua_pushinteger(L, child_signal_read_to);
  return 1;
}

COSMIC_SYSCALL(unguard_child_signals, 2) {
  lua_Integer read_to = luaL_checkinteger(L, 1);
  int passes = lua_toboolean(L, 2);
  sigset_t blocked, previous_mask;
  child_signal_set(&blocked);
  if (sigprocmask(SIG_BLOCK, &blocked, &previous_mask) != 0)
    return cosmic_fail(L, errno);
  long long stamp = atomic_load(&child_signal_stamp);
  int first = 0;
  if (child_guard_depth > 0) {
    child_guard_depth--;
    child_guard_passes = child_guard_depth > 0 && passes;
    if (child_guard_depth == 0) first = uninstall_child_guard();
    else child_signal_read_to = read_to;
  }
  if (sigprocmask(SIG_SETMASK, &previous_mask, NULL) != 0 && first == 0)
    first = errno;
  if (first != 0) return cosmic_fail(L, first);
  lua_pushinteger(L, stamp);
  return 1;
}

/* The signals `disposition` sets: those a program may want to ignore or
 * take back, none of which the core keeps a handler of its own for but
 * through a guard (SIGHUP, SIGINT, SIGTERM), which it refuses to change while one
 * is open. SIGPIPE is `ignore_sigpipe`'s, which a child's start reads. */
static bool settable_signal (int number) {
  return number == SIGHUP || number == SIGINT || number == SIGQUIT ||
         number == SIGTERM || number == SIGUSR1 || number == SIGUSR2;
}

COSMIC_SYSCALL(disposition, 2) {
  lua_Integer signal_value = luaL_checkinteger(L, 1);
  int to = -1; /* -1 asks only; 0 the default; 1 ignore */
  if (!lua_isnoneornil(L, 2)) {
    const char *name = luaL_checkstring(L, 2);
    if (strcmp(name, "default") == 0) to = 0;
    else if (strcmp(name, "ignore") == 0) to = 1;
    else return luaL_argerror(L, 2, "is neither \"default\" nor \"ignore\"");
  }
  if (signal_value < 1 || signal_value > INT_MAX || !settable_signal((int)signal_value))
    return cosmic_fail(L, EINVAL);
  int number = (int)signal_value;
  struct sigaction previous;
  if (sigaction(number, NULL, &previous) != 0) return cosmic_fail(L, errno);
  /* The profiler's SIGTERM handler stands in for the default. */
  bool profiler = number == SIGTERM && cosmic_profile_holds_term(previous.sa_handler);
  const char *was = previous.sa_handler == SIG_DFL || profiler ? "default"
                  : previous.sa_handler == SIG_IGN ? "ignore" : "caught";
  if (to >= 0) {
    /* A handler is the core's (a guard's), whose own close restores what
     * it found: replacing it would leave that close restoring over this. */
    if ((number == SIGHUP || number == SIGINT || number == SIGTERM) && child_guard_depth > 0)
      return cosmic_fail(L, EBUSY);
    if (previous.sa_handler != SIG_DFL && previous.sa_handler != SIG_IGN && !profiler)
      return cosmic_fail(L, EBUSY);
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_handler = to == 1 ? SIG_IGN : SIG_DFL;
    sigemptyset(&action.sa_mask);
    if (sigaction(number, &action, NULL) != 0) return cosmic_fail(L, errno);
  }
  lua_pushstring(L, was);
  return 1;
}

COSMIC_SYSCALL(child_signal_read, 1) {
  luaL_checktype(L, 1, LUA_TBOOLEAN);
  long long stamp = atomic_load(&child_signal_stamp);
  if (lua_toboolean(L, 1)) child_signal_read_to = stamp;
  lua_pushinteger(L, stamp);
  return 1;
}

COSMIC_SYSCALL(child_signal_count, 1) {
  lua_Integer number = luaL_checkinteger(L, 1);
  long long count = -1;
  for (int i = 0; i < GUARDED_COUNT; i++)
    if (guarded_signals[i] == number) count = atomic_load(&guarded_counts[i]);
  lua_pushinteger(L, count);
  return 1;
}

COSMIC_SYSCALL(child_signal_fd, 0) {
  lua_pushinteger(L, child_signal_read_end);
  return 1;
}

COSMIC_SYSCALL(child_signal_caught, 0) {
  lua_pushboolean(L, cosmic_signal_caught());
  return 1;
}

/* The signals a watch of cosmic.signal counts ([`Signal.watch`]): ones
 * that end nothing, so a caught one only moves its count and wakes the
 * watch's pipe, and the call it lands in goes on (SA_RESTART). */
static const int watched_signals[] = { SIGWINCH, SIGUSR1, SIGUSR2 };
#define WATCHED_COUNT ((int)(sizeof watched_signals / sizeof watched_signals[0]))
/* How many of each signal were caught while a watch was open. Never
 * reset: a watch counts from what it read as it opened. */
static _Atomic long long watched_caught[WATCHED_COUNT];
/* The open watches of each signal, the first of which installs its
 * handler and the last restores what the first found. */
static int watched_open[WATCHED_COUNT];
static struct sigaction previous_watched[WATCHED_COUNT];
static volatile sig_atomic_t watch_wake = -1;
static int watch_read_end = -1;

/* `number`'s place in `watched_signals`, or -1. */
static int watched_index (int number) {
  for (int i = 0; i < WATCHED_COUNT; i++)
    if (watched_signals[i] == number) return i;
  return -1;
}

static void catch_watched (int number) {
  int saved = errno;
  int i = watched_index(number);
  if (i >= 0) atomic_fetch_add(&watched_caught[i], 1);
  int wake = watch_wake;
  if (wake >= 0) {
    ssize_t wrote = write(wake, "", 1);
    (void)wrote;
  }
  errno = saved;
}

/* `number`, blocked: the mask to restore in `previous`. */
static int block_one (int number, sigset_t *previous) {
  sigset_t blocked;
  sigemptyset(&blocked);
  sigaddset(&blocked, number);
  return sigprocmask(SIG_BLOCK, &blocked, previous) != 0 ? errno : 0;
}

/* The watch's opening with its signal blocked: the pipe for the first
 * watch of any signal, the handler for the first of this one. 0, or the
 * errno that refused it, with nothing left changed. */
static int open_watch (int i) {
  int ends[2] = { -1, -1 };
  if (watches_open == 0) {
    int failure = open_wake_pipe(ends);
    if (failure != 0) return failure;
  }
  int failure = 0;
  if (watched_open[i] == 0) {
    struct sigaction found;
    if (sigaction(watched_signals[i], NULL, &found) != 0) {
      failure = errno;
    } else if (found.sa_handler != SIG_DFL && found.sa_handler != SIG_IGN &&
               found.sa_handler != catch_watched) {
      /* A handler not a watch's is someone else's, whose restore this
       * would undo. A watch's own is one a failed restore left: what
       * that restore did not put back stays the disposition to put. */
      failure = EBUSY;
    } else if (found.sa_handler != catch_watched) {
      /* (Where it is the watch's own, `previous_watched` still holds
       * what the first watch found, and nothing is installed.) */
      struct sigaction action;
      memset(&action, 0, sizeof action);
      action.sa_handler = catch_watched;
      action.sa_flags = SA_RESTART;
      sigemptyset(&action.sa_mask);
      if (sigaction(watched_signals[i], &action, NULL) != 0) failure = errno;
      else previous_watched[i] = found;
    }
  }
  if (failure != 0) {
    if (ends[0] >= 0) {
      close(ends[0]);
      close(ends[1]);
    }
    return failure;
  }
  if (watches_open == 0) {
    watch_read_end = ends[0];
    watch_wake = ends[1];
  }
  watched_open[i]++;
  watches_open++;
  return 0;
}

/* The watch's closing with its signal blocked: the disposition the first
 * watch of this signal found, for its last, and the pipe closed after
 * the last of any. 0, or the errno of a disposition not restored. */
static int close_watch (int i) {
  int failure = 0;
  watched_open[i]--;
  if (watched_open[i] == 0 && sigaction(watched_signals[i], &previous_watched[i], NULL) != 0)
    failure = errno;
  watches_open--;
  if (watches_open == 0) {
    int wake = watch_wake;
    watch_wake = -1;
    close(wake);
    close(watch_read_end);
    watch_read_end = -1;
  }
  return failure;
}

COSMIC_SYSCALL(watch_signal, 1) {
  lua_Integer value = luaL_checkinteger(L, 1);
  int i = value >= 1 && value <= INT_MAX ? watched_index((int)value) : -1;
  if (i < 0) return cosmic_fail(L, EINVAL);
  sigset_t previous_mask;
  int failure = block_one(watched_signals[i], &previous_mask);
  if (failure != 0) return cosmic_fail(L, failure);
  failure = open_watch(i);
  long long count = atomic_load(&watched_caught[i]);
  if (sigprocmask(SIG_SETMASK, &previous_mask, NULL) != 0 && failure == 0) {
    failure = errno;
    close_watch(i);
  }
  if (failure != 0) return cosmic_fail(L, failure);
  lua_pushinteger(L, (lua_Integer)count);
  return 1;
}

COSMIC_SYSCALL(unwatch_signal, 1) {
  lua_Integer value = luaL_checkinteger(L, 1);
  int i = value >= 1 && value <= INT_MAX ? watched_index((int)value) : -1;
  if (i < 0) return cosmic_fail(L, EINVAL);
  if (watched_open[i] == 0) return cosmic_fail(L, EINVAL);
  sigset_t previous_mask;
  int failure = block_one(watched_signals[i], &previous_mask);
  if (failure != 0) return cosmic_fail(L, failure);
  failure = close_watch(i);
  long long count = atomic_load(&watched_caught[i]);
  if (sigprocmask(SIG_SETMASK, &previous_mask, NULL) != 0 && failure == 0) failure = errno;
  if (failure != 0) return cosmic_fail(L, failure);
  lua_pushinteger(L, (lua_Integer)count);
  return 1;
}

COSMIC_SYSCALL(watched_signal_count, 1) {
  lua_Integer value = luaL_checkinteger(L, 1);
  int i = value >= 1 && value <= INT_MAX ? watched_index((int)value) : -1;
  if (i < 0) return luaL_argerror(L, 1, "is not a signal a watch counts");
  lua_pushinteger(L, (lua_Integer)atomic_load(&watched_caught[i]));
  return 1;
}

COSMIC_SYSCALL(watch_signal_fd, 0) {
  lua_pushinteger(L, watch_read_end);
  return 1;
}
