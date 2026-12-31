/* The syscall table's calls that need no more of a system than its clocks,
 * environment, streams and random bytes, and the deadlines of a wait.
 * Apart from core/syscalls.c and core/spawn.c, so that a core for a system
 * with no processes, users or terminals can have these and leave those
 * files out. */

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#define _XOPEN_SOURCE 700

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>
#if !defined(__wasi__)
#include <signal.h>
#include <sys/wait.h>
#endif

#include "check.h"
#include "coverage.h"
#include "crypto.h"
#include "environment.h"
#include "errnos.h"
#include "fail.h"
#include "lauxlib.h"
#include "retry.h"
#include "testing.h"
#include "process.h"
#include "profile.h"
#include "rand.h"
#include "syscalls.h"
#include "wait.h"

const char *cosmic_path (lua_State *L, int index) {
  size_t length;
  const char *value = luaL_checklstring(L, index, &length);
  if (memchr(value, '\0', length) != NULL) return NULL;
  return value;
}

/* Overwrites in place the value of each entry of the environment that
 * names `name`. Linux's /proc/<pid>/environ and macOS's KERN_PROCARGS2
 * read the environment a process started with from its memory, which
 * unsetenv and setenv leave as it was: a secret unset or replaced is
 * read there until its bytes are written over (D077: any same-user
 * program that no sandbox holds reads KERN_PROCARGS2). */
static void scrub_env (const char *name, size_t length) {
  for (char **at = COSMIC_ENVIRON; at != NULL && *at != NULL; at++) {
    if (strncmp(*at, name, length) == 0 && (*at)[length] == '=') {
      volatile char *value = *at + length + 1;
      while (*value != '\0') *value++ = '\0';
    }
  }
}

/* The generator whose four state words are the array at 1. */
static struct cosmic_rand rand_state (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  struct cosmic_rand generator;
  for (int word = 0; word < 4; word++) {
    if (lua_rawgeti(L, 1, word + 1) != LUA_TNUMBER || !lua_isinteger(L, -1))
      luaL_argerror(L, 1, "the state is not four integers");
    generator.s[word] = (uint64_t)lua_tointeger(L, -1);
    lua_pop(L, 1);
  }
  return generator;
}

/* Writes `generator` back to the array at 1. [`rand_state`] read its four
 * slots, so they exist and storing cannot allocate. */
static void keep_rand_state (lua_State *L, const struct cosmic_rand *generator) {
  for (int word = 0; word < 4; word++) {
    lua_pushinteger(L, (lua_Integer)generator->s[word]);
    lua_rawseti(L, 1, word + 1);
  }
}

COSMIC_SYSCALL(getenv, 1) {
  const char *name = luaL_checkstring(L, 1);
  const char *value = getenv(name);
  if (value == NULL) {
    lua_pushnil(L);
  } else {
    lua_pushstring(L, value);
  }
  return 1;
}

/* setenv and unsetenv copy what they are given, so the value Lua owns
 * may be collected after. A name that is empty, or holds "=" or a NUL,
 * names no variable: EINVAL, before anything is changed. The old value's
 * bytes are written over first ([`scrub_env`]): after, libc may have
 * freed a string it made. A setenv that then fails (ENOMEM) leaves the
 * variable set to "". A getenv pointer held across the call reads "". */
COSMIC_SYSCALL(setenv, 2) {
  size_t length;
  const char *name = luaL_checklstring(L, 1, &length);
  if (length == 0 || memchr(name, '=', length) != NULL || strlen(name) != length)
    return cosmic_fail_effect(L, EINVAL);
  if (lua_isnoneornil(L, 2)) {
    scrub_env(name, length);
    if (unsetenv(name) != 0) return cosmic_fail_effect(L, errno);
    return cosmic_ok(L);
  }
  size_t value_length;
  const char *value = luaL_checklstring(L, 2, &value_length);
  if (strlen(value) != value_length) return cosmic_fail_effect(L, EINVAL);
  scrub_env(name, length);
  if (setenv(name, value, 1) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(unsetenv, 1) {
  const char *name = cosmic_path(L, 1);
  if (name == NULL) return cosmic_fail_effect(L, EINVAL);
  if (unsetenv(name) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(environ, 0) {
  lua_newtable(L);
  char **at = COSMIC_ENVIRON;
  for (; at != NULL && *at != NULL; at++) {
    const char *entry = *at;
    const char *split = entry;
    while (*split != '\0' && *split != '=') {
      split++;
    }
    if (*split != '=') {
      continue;
    }
    lua_pushlstring(L, entry, (size_t)(split - entry));
    lua_pushstring(L, split + 1);
    lua_settable(L, -3);
  }
  return 1;
}

COSMIC_SYSCALL(exit, 1) {
  int status = cosmic_optint(L, 1, 0);
  cosmic_coverage_report(); /* _exit runs no atexit handler */
  cosmic_profile_report();
  _exit(status); /* exits: the process boundary has no caller to return to */
}

/* The process's id, asked of the kernel once: Poll asks it at each
 * wait, to leave a parent's epoll set alone in a forked child. `fork`
 * (core/spawn.c), the one fork after which Lua runs, forgets it in the
 * child; the core's raw clones exec or exit without running Lua. */
COSMIC_SYSCALL(getpid, 0) {
  pid_t pid = atomic_load(&cosmic_own_pid);
  if (pid == 0) {
    pid = getpid();
    atomic_store(&cosmic_own_pid, pid);
  }
  lua_pushinteger(L, (lua_Integer)pid);
  return 1;
}

COSMIC_SYSCALL(clock_gettime, 1) {
  int which = cosmic_checkint(L, 1);
  struct timespec now;
  if (clock_gettime((clockid_t)which, &now) != 0) {
    return cosmic_fail(L, errno);
  }
  lua_pushinteger(L, (lua_Integer)now.tv_sec * 1000000000 +
                         (lua_Integer)now.tv_nsec);
  return 1;
}

static int slept (lua_State *L, int status, lua_KContext context) {
  (void)status;
  (void)context;
  return cosmic_ok(L);
}

COSMIC_SYSCALL(nanosleep, 1) {
  lua_Integer nanoseconds = luaL_checkinteger(L, 1);
  if (nanoseconds < 0) {
    return luaL_argerror(L, 1, "the duration is negative");
  }
  if (cosmic_wait_parks(L, NULL, 0, nanoseconds)) return lua_yieldk(L, 0, 0, slept);
  struct timespec want = {
    .tv_sec = (time_t)(nanoseconds / 1000000000),
    .tv_nsec = (long)(nanoseconds % 1000000000),
  };
  struct timespec left;
  while (nanosleep(&want, &left) != 0) {
    if (errno != EINTR) {
      return cosmic_fail_effect(L, errno);
    }
    want = left;
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(errno_name, 1) {
  const char *name = NULL;
  (void)cosmic_errno_describe(cosmic_checkint(L, 1), &name);
  if (name == NULL) {
    lua_pushnil(L);
  } else {
    lua_pushstring(L, name);
  }
  return 1;
}

COSMIC_SYSCALL(errno_message, 1) {
  lua_pushstring(L, cosmic_errno_describe(cosmic_checkint(L, 1), NULL));
  return 1;
}

COSMIC_SYSCALL(isatty, 1) {
  int fd = cosmic_checkfd(L, 1);
  lua_pushboolean(L, isatty(fd) == 1);
  return 1;
}

COSMIC_SYSCALL(entropy, 1) {
  lua_Integer count = luaL_checkinteger(L, 1);
  luaL_argcheck(L, count >= 0 && count <= COSMIC_ENTROPY_MAX, 1,
                "the count is negative or past 1 MiB");
  luaL_Buffer buffer;
  char *out = luaL_buffinitsize(L, &buffer, (size_t)count);
  int number = cosmic_entropy(out, (size_t)count);
  if (number != 0) {
    luaL_pushresultsize(&buffer, 0);
    lua_pop(L, 1);
    return cosmic_fail(L, number);
  }
  luaL_pushresultsize(&buffer, (size_t)count);
  return 1;
}

COSMIC_SYSCALL(rand_seed, 1) {
  struct cosmic_rand generator = cosmic_rand_seed((uint64_t)luaL_checkinteger(L, 1));
  lua_createtable(L, 4, 0);
  for (int word = 0; word < 4; word++) {
    lua_pushinteger(L, (lua_Integer)generator.s[word]);
    lua_rawseti(L, -2, word + 1);
  }
  return 1;
}

COSMIC_SYSCALL(rand_bits, 1) {
  struct cosmic_rand generator = rand_state(L);
  uint64_t bits = cosmic_rand_bits(&generator);
  keep_rand_state(L, &generator);
  lua_pushinteger(L, (lua_Integer)bits);
  return 1;
}

COSMIC_SYSCALL(rand_draw, 5) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_Integer kind = luaL_checkinteger(L, 2);
  luaL_argcheck(L, kind >= COSMIC_RAND_FLOAT && kind <= COSMIC_RAND_GAMMA, 2, "the kind is not 0, 1 or 2");
  lua_Integer count = luaL_checkinteger(L, 3);
  luaL_argcheck(L, count >= 0 && count <= COSMIC_RAND_BULK_MAX, 3,
                "the count is negative or past 1048576");
  double first = (double)luaL_checknumber(L, 4), second = (double)luaL_checknumber(L, 5);
  if (kind == COSMIC_RAND_NORMAL) {
    luaL_argcheck(L, isfinite(first) && isfinite(second) && second >= 0.0, 4,
                  "a normal's mean and stddev must be finite, stddev not negative");
  } else if (kind == COSMIC_RAND_GAMMA) {
    luaL_argcheck(L, isfinite(first) && isfinite(second) && first > 0.0 && second > 0.0, 4,
                  "a gamma's shape and scale must be finite and positive");
  }
  struct cosmic_rand generator = rand_state(L);
  /* The table is made at its size before the first draw, so storing a
   * value cannot allocate or raise with the generator half advanced. */
  lua_createtable(L, (int)count, 0);
  for (lua_Integer i = 1; i <= count; i++) {
    lua_pushnumber(L, cosmic_rand_next(&generator, (enum cosmic_rand_kind)kind, first, second));
    lua_rawseti(L, -2, i);
  }
  keep_rand_state(L, &generator);
  return 1;
}

COSMIC_SYSCALL(fd_flags, 1) {
  int fd = cosmic_checkfd(L, 1);
  int flags = fcntl(fd, F_GETFD);
  if (flags < 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, flags);
  return 1;
}

COSMIC_SYSCALL(set_nonblocking, 2) {
  int fd = cosmic_checkfd(L, 1);
  int on = lua_toboolean(L, 2);
  int flags = fcntl(fd, F_GETFL);
  if (flags < 0) return cosmic_fail_effect(L, errno);
  flags = on ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK);
  if (fcntl(fd, F_SETFL, flags) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(uname, 0) {
  struct utsname info;
  if (uname(&info) != 0) {
    return cosmic_fail(L, errno);
  }
  lua_createtable(L, 0, 4);
  lua_pushstring(L, info.sysname);
  lua_setfield(L, -2, "sysname");
  lua_pushstring(L, info.release);
  lua_setfield(L, -2, "release");
  lua_pushstring(L, info.version);
  lua_setfield(L, -2, "version");
  lua_pushstring(L, info.machine);
  lua_setfield(L, -2, "machine");
  return 1;
}

/* What an errno is called and says, apart from the calls that give one:
 * [`cosmic.failure`] reads both, and most modules require it, so with these
 * in the table of every system call no decoder could be shown to reach none. */
int cosmic_open_errnos (lua_State *L) {
  static const luaL_Reg module[] = {
    {"name", cosmic_sys_errno_name},
    {"message", cosmic_sys_errno_message},
    {NULL, NULL},
  };
  luaL_newlib(L, module);
  return 1;
}

/* Milliseconds on the monotonic clock. */
static int64_t cosmic_now_ms (void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

int64_t cosmic_deadline_ms (int64_t timeout) {
  if (timeout < 0) return -1;
  int64_t now = cosmic_now_ms();
  /* A timeout of 0 is a deadline already come. Any other is put one
   * millisecond on: now is counted down, so up to a millisecond of the
   * current one has gone, and a deadline of `now + timeout` would pass
   * before `timeout` had. */
  int64_t extra = timeout > 0;
  if (timeout > INT64_MAX - now - extra) return INT64_MAX;
  return now + extra + timeout;
}

int cosmic_wait_slice (int64_t deadline) {
  if (deadline < 0) return COSMIC_WAIT_SLICE_MS;
  int64_t remaining = deadline - cosmic_now_ms();
  if (remaining <= 0) return 0;
  return remaining < COSMIC_WAIT_SLICE_MS ? (int)remaining : COSMIC_WAIT_SLICE_MS;
}

int cosmic_paused (int64_t deadline, int64_t *pause) {
  if (cosmic_signal_caught()) return EINTR;
  int most = cosmic_wait_slice(deadline);
  if (most == 0) return ETIMEDOUT;
  int64_t ms = *pause < most ? *pause : most;
  *pause = *pause * 2 < COSMIC_WAIT_SLICE_MS ? *pause * 2 : COSMIC_WAIT_SLICE_MS;
  struct timespec ts = { (time_t)(ms / 1000), (long)(ms % 1000) * 1000000L };
  nanosleep(&ts, NULL);
  return cosmic_signal_caught() ? EINTR : 0;
}

/* Whether this process has a child it has not reaped, asked without
 * reaping any, nor reading a /proc that a sandbox may hide. */
static int has_child (lua_State *L) {
#if defined(__wasi__)
  lua_pushboolean(L, cosmic_wasm_has_child());
#else
  siginfo_t info;
  int answer;
  COSMIC_RETRY(answer, waitid(P_ALL, 0, &info, WEXITED | WNOHANG | WNOWAIT));
  lua_pushboolean(L, answer == 0 || errno != ECHILD);
#endif
  return 1;
}

/* What a hold stands in for, in the order of its arguments. */
static const struct {
  const char *module, *name;
} waits[] = {
  {"cosmic.sys", "clock_gettime"}, {"cosmic.sys", "nanosleep"},           {"cosmic.sys", "poll"},
  {"cosmic.sys", "epoll_wait"},
};
#define WAITS ((int)(sizeof waits / sizeof *waits))

/* The registry key of the list of functions a hold took out. */
static const char held_waits = 0;

/* Pushes the loaded module that has the `i`th wait; raises where it is not loaded. */
static void push_waits_module (lua_State *L, int i) {
  luaL_getsubtable(L, LUA_REGISTRYINDEX, LUA_LOADED_TABLE);
  if (lua_getfield(L, -1, waits[i].module) != LUA_TTABLE) luaL_error(L, "hold_waits: %s is not loaded", waits[i].module);
  lua_remove(L, -2);
}

/* Puts the functions given in the tables of the modules that have them, in
 * place of their own. The callers read those tables at each call, so a
 * program that never holds the clock pays nothing for this. */
static int hold_waits (lua_State *L) {
  for (int i = 0; i < WAITS; i++) luaL_checktype(L, i + 1, LUA_TFUNCTION);
  lua_settop(L, WAITS);
  if (lua_rawgetp(L, LUA_REGISTRYINDEX, &held_waits) != LUA_TNIL) return luaL_error(L, "hold_waits: held already");
  lua_createtable(L, WAITS, 0);
  int own = lua_gettop(L);
  for (int i = 0; i < WAITS; i++) {
    push_waits_module(L, i);
    lua_getfield(L, -1, waits[i].name);
    lua_rawseti(L, own, i + 1);
    lua_pop(L, 1);
  }
  lua_rawsetp(L, LUA_REGISTRYINDEX, &held_waits);
  for (int i = 0; i < WAITS; i++) {
    push_waits_module(L, i);
    lua_pushvalue(L, i + 1);
    lua_setfield(L, -2, waits[i].name);
    lua_pop(L, 1);
  }
  return 0;
}

/* Puts back what [`hold_waits`] took out; nothing where none is held. */
static int release_waits (lua_State *L) {
  lua_settop(L, 0);
  if (lua_rawgetp(L, LUA_REGISTRYINDEX, &held_waits) != LUA_TTABLE) return 0;
  for (int i = 0; i < WAITS; i++) {
    push_waits_module(L, i);
    lua_rawgeti(L, 1, i + 1);
    lua_setfield(L, -2, waits[i].name);
    lua_pop(L, 1);
  }
  lua_pushnil(L);
  lua_rawsetp(L, LUA_REGISTRYINDEX, &held_waits);
  return 0;
}

/* Puts the function given in the place of [`cosmic.sys`]'s own of that name,
 * and returns the one that was there: a test's stand-in for any one call. */
static int swap_call (lua_State *L) {
  luaL_checkstring(L, 1);
  luaL_checktype(L, 2, LUA_TFUNCTION);
  lua_settop(L, 2);
  push_waits_module(L, 0);
  lua_pushvalue(L, 1);
  if (lua_gettable(L, 3) != LUA_TFUNCTION) return luaL_error(L, "swap_call: cosmic.sys has no call %s", lua_tostring(L, 1));
  lua_insert(L, 1);
  lua_insert(L, 2);
  lua_settable(L, 2);
  lua_settop(L, 1);
  return 1;
}

#if defined(__wasi__)
/* The last call of a table that failed with ENOSYS, "" for none. */
static char absent_named[48];
static bool absent_spared;

void cosmic_absent (lua_State *L, bool spared) {
  /* A call cosmic goes on without hides none that it does not. */
  if (spared && absent_named[0] != 0 && !absent_spared) return;
  absent_spared = spared;
  lua_Debug call;
  bool named = lua_getstack(L, 0, &call) && lua_getinfo(L, "n", &call) && call.name != NULL;
  snprintf(absent_named, sizeof absent_named, "%s", named ? call.name : "a call");
}
#endif

/* The last call that failed as the system has none, forgotten once read, and
 * whether cosmic goes on without it. */
static int absent_call (lua_State *L) {
#if defined(__wasi__)
  if (absent_named[0] == 0) lua_pushnil(L);
  else lua_pushstring(L, absent_named);
  lua_pushboolean(L, absent_spared);
  absent_named[0] = 0;
#else
  lua_pushnil(L);
  lua_pushboolean(L, 0);
#endif
  return 2;
}

void cosmic_add_held_waits (lua_State *L) {
  lua_pushcfunction(L, absent_call);
  lua_setfield(L, -2, "absent_call");
  lua_pushcfunction(L, has_child);
  lua_setfield(L, -2, "has_child");
  lua_pushcfunction(L, swap_call);
  lua_setfield(L, -2, "swap_call");
  lua_pushcfunction(L, hold_waits);
  lua_setfield(L, -2, "hold_waits");
  lua_pushcfunction(L, release_waits);
  lua_setfield(L, -2, "release_waits");
}
