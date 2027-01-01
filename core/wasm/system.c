/* What stands in the wasm core for the files it leaves out: core/syscalls.c,
 * core/spawn.c, core/socket.c, core/profile.c and the sandbox. WASI has no
 * processes, users, terminals or signals, and its first preview no sockets.
 * A call that is absent is in its table all the same, and fails with ENOSYS. */

#include "compat.h"

#include <fcntl.h>
#include <poll.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/random.h>
#include <sys/stat.h>

#include "check.h"
#include "crypto.h"
#include "fail.h"
#include "hook.h"
#include "lauxlib.h"
#include "leases.h"
#include "namespace_calls.h"
#include "process.h"
#include "profile.h"
#include "startup.h"
#include "surface.h"
#include "socket.h"
#include "sqlite3.h"
#include "testing.h"
#include "wait.h"

_Atomic pid_t cosmic_own_pid;

/* A call that can fail says that the system has none. */
static int absent (lua_State *L) { return cosmic_fail(L, ENOSYS); }

/* As [`absent`], for a call that cosmic goes on without: a test that fails is
 * said to have failed for it only where it says so itself. */
int cosmic_wasm_without (lua_State *L) {
  cosmic_absent(L, true);
  lua_pushnil(L);
  lua_pushstring(L, cosmic_errno_describe(ENOSYS, NULL));
  lua_pushinteger(L, ENOSYS);
  return 3;
}

/* The calls and constants of core/syscalls.h and core/process.h: a call no
 * file of this core defines is a weak reference to nothing. */
#undef COSMIC_SYSCALL
#undef COSMIC_CONSTANT
#define COSMIC_CONSTANT(name) lua_pushinteger(L, (lua_Integer)(name)); lua_setfield(L, -2, #name);
#define COSMIC_SYSCALL(name, arity)                                   \
  {                                                                   \
    extern int cosmic_sys_##name (lua_State *) __attribute__((weak)); \
    if (cosmic_sys_##name != NULL) lua_pushcfunction(L, cosmic_sys_##name); \
    else lua_pushcfunction(L, absent);                                \
    lua_setfield(L, -2, #name);                                       \
  }

int cosmic_open_process (lua_State *L) {
  lua_newtable(L);
#include "namespace_calls.h"
#include "process.h"
  return 1;
}

int cosmic_open_syscalls (lua_State *L) {
  lua_newtable(L);
#include "syscalls.h"
  return 1;
}

/* Linux's bound on a socket file's name, where WASI has no address of one. */
#undef SOCKET_NAME_MAX
#define SOCKET_NAME_MAX 107

int cosmic_open_socket (lua_State *L) {
  lua_newtable(L);
#include "socket.h"
  return 1;
}

/* poll(2) watches a run's descriptors, that of a guard's signals too. */
int cosmic_sys_epoll_create (lua_State *L) { return cosmic_wasm_without(L); }
int cosmic_sys_epoll_closed (lua_State *L) { lua_newtable(L); return 1; }
int cosmic_sys_epoll_end (lua_State *L) { lua_pushboolean(L, 0); return 1; }

/* A guard holds SIGHUP, SIGINT and SIGTERM as core/spawn.c's does. While one is open the host has the file of this
 * program's signals open (core/wasm/process.c): it hands them on there and ends the program by none of them. In a
 * host with no processes none comes, and a wait names a descriptor that is never ready, which no file has. */
static int guards, signals = -1;
static long long signals_read_to;
/* Whether the innermost guard only passes its signals on. */
static bool signals_pass;
static int watches[65];
static bool watched (void) {
  for (int number = 1; number <= 64; number++) if (watches[number] > 0) return true;
  return false;
}
bool cosmic_wasm_signal_watched (int number) { return number > 0 && number <= 64 && watches[number] > 0; }
int cosmic_sys_child_signal_fd (lua_State *L) {
  lua_pushinteger(L, guards == 0 ? -1 : signals >= 0 ? signals : COSMIC_NEVER_READY);
  return 1;
}
int cosmic_sys_guard_child_signals (lua_State *L) {
  if (guards++ == 0) signals = cosmic_wasm_signals();
  signals_read_to = cosmic_wasm_signal_stamp();
  signals_pass = lua_toboolean(L, 1);
  lua_pushinteger(L, signals_read_to);
  return 1;
}
int cosmic_sys_unguard_child_signals (lua_State *L) {
  long long read_to = luaL_checkinteger(L, 1), stamp = cosmic_wasm_signal_stamp();
  if (guards > 0 && --guards == 0) {
    if (signals >= 0) close(signals);
    signals = -1;
  } else {
    signals_read_to = read_to;
    signals_pass = lua_toboolean(L, 2);
  }
  lua_pushinteger(L, stamp);
  return 1;
}
int cosmic_sys_child_signal_read (lua_State *L) {
  long long stamp = cosmic_wasm_signal_stamp();
  if (lua_toboolean(L, 1)) signals_read_to = stamp;
  lua_pushinteger(L, stamp);
  return 1;
}
/* The host tells the number of all and the last one. */
int cosmic_sys_child_signal_count (lua_State *L) { lua_pushinteger(L, -1); return 1; }
int cosmic_sys_child_signal_caught (lua_State *L) {
  lua_pushboolean(L, guards > 0 && !signals_pass && cosmic_wasm_signal_stamp() != signals_read_to);
  return 1;
}

/* A watch opens, and counts none: no other signal comes. */
int cosmic_sys_watch_signal_fd (lua_State *L) { lua_pushinteger(L, watched() ? COSMIC_NEVER_READY : -1); return 1; }
static int watch_by (lua_State *L, int change) {
  lua_Integer number = luaL_checkinteger(L, 1);
  if (number < 1 || number > 64 || watches[number] + change < 0) return cosmic_fail(L, EINVAL);
  watches[number] += change;
  lua_pushinteger(L, 0);
  return 1;
}
int cosmic_sys_watch_signal (lua_State *L) { return watch_by(L, 1); }
int cosmic_sys_unwatch_signal (lua_State *L) { return watch_by(L, -1); }
int cosmic_sys_watched_signal_count (lua_State *L) { lua_pushinteger(L, 0); return 1; }

/* The core is no file: the program alone is (core/wasm/process.c). */
int cosmic_sys_core_path (lua_State *L) { return cosmic_wasm_without(L); }

int cosmic_sys_getuid (lua_State *L) { lua_pushinteger(L, (lua_Integer)getuid()); return 1; }
int cosmic_sys_geteuid (lua_State *L) { lua_pushinteger(L, (lua_Integer)geteuid()); return 1; }
int cosmic_sys_getgid (lua_State *L) { lua_pushinteger(L, (lua_Integer)getgid()); return 1; }
int cosmic_sys_getegid (lua_State *L) { lua_pushinteger(L, (lua_Integer)getegid()); return 1; }
int cosmic_sys_profile_span_open (lua_State *L) { lua_pushinteger(L, 0); return 1; }
int cosmic_sys_profile_span_close (lua_State *L) { lua_pushboolean(L, 0); return 1; }
int cosmic_sys_memory_available (lua_State *L) { return cosmic_wasm_without(L); }
int cosmic_sys_getrlimit (lua_State *L) { return cosmic_wasm_without(L); }
int cosmic_sys_getgroups (lua_State *L) { return cosmic_wasm_without(L); }
int cosmic_sys_landlock_abi (lua_State *L) { return cosmic_wasm_without(L); }
int cosmic_sys_winsize (lua_State *L) { (void)cosmic_checkfd(L, 1); return cosmic_wasm_without(L); }
int cosmic_sys_flock_kind (lua_State *L) { (void)cosmic_checkfd(L, 1); lua_pushliteral(L, "apart"); return 1; }
int cosmic_wasm_without_effect (lua_State *L) {
  int answers = cosmic_wasm_without(L);
  lua_pushboolean(L, 0);
  lua_replace(L, -1 - answers);
  return answers;
}
int cosmic_sys_sandbox_platform (lua_State *L) { return cosmic_wasm_without_effect(L); }
mode_t cosmic_wasm_umask = 022;
int cosmic_sys_umask (lua_State *L) {
  mode_t next = (mode_t)(cosmic_checkint(L, 1) & 0777);
  lua_pushinteger(L, cosmic_wasm_umask);
  cosmic_wasm_umask = next;
  return 1;
}
/* The core is built for the features each host has. */
int cosmic_sys_cpu_features (lua_State *L) { lua_newtable(L); return 1; }
int cosmic_sys_cpu_count (lua_State *L) { lua_pushinteger(L, 1); return 1; }

/* The stand-ins below do what each does where a process has no such thing:
 * no signal comes while a program computes, no profile is ever taken. */
bool cosmic_signal_caught (void) { return false; }
void cosmic_fd_closed (int fd) { (void)fd; }
/* The host names the core it runs (core/wasm/process.c), or names none. */
bool cosmic_artifact_core_matches (struct cosmic_artifact *artifact) { return artifact->core_checked == 1; }

int cosmic_profile_signal (void) { return 0; }
void cosmic_profile_sample (lua_State *L) { (void)L; }
void cosmic_profile_install (lua_State *L) { (void)L; }
void cosmic_profile_release (lua_State *L) { (void)L; }
bool cosmic_profile_taking (void) { return false; }
int64_t cosmic_profile_span_open (const char *prefix, const char *name) { (void)prefix; (void)name; return 0; }
bool cosmic_profile_span_close (int64_t token) { (void)token; return true; }
void cosmic_profile_report (void) {}

/* Only a test of the core uses these. */
void cosmic_add_test_thread (lua_State *L) { (void)L; }
void cosmic_add_namespace_calls (lua_State *L) { (void)L; }
void cosmic_add_start_memory (lua_State *L) { (void)L; }

pid_t waitpid (pid_t pid, int *status, int options) {
  (void)pid;
  (void)status;
  (void)options;
  errno = ECHILD;
  return -1;
}

/* SQLite's fcntl. A child process has the same files, so the host keeps the
 * locks. The numbers are the ones SQLite makes up where WASI's headers have
 * none. */
enum { SQLITE_GETLK = 12, SQLITE_SETLK = 13, SQLITE_SETLKW = 14 };
int cosmic_wasm_locked_fd = -1;
int cosmic_wasm_fcntl (int fd, int operation, ...);
int cosmic_wasm_fcntl (int fd, int operation, ...) {
  va_list rest;
  va_start(rest, operation);
  int result = 0;
  if (operation == SQLITE_GETLK || operation == SQLITE_SETLK || operation == SQLITE_SETLKW) {
    struct flock *lock = va_arg(rest, struct flock *);
    char kind = operation == SQLITE_GETLK ? 'q' : lock->l_type == F_UNLCK ? 'u' : lock->l_type == F_RDLCK ? 'r' : 'w';
    result = cosmic_wasm_lock(fd, kind, 0, lock->l_start, lock->l_len);
    cosmic_wasm_locked_fd = fd;
    if (kind == 'q' && (result == 0 || errno == EAGAIN)) {
      if (result == 0) lock->l_type = F_UNLCK;
      result = 0;
    }
  } else result = fcntl(fd, operation, va_arg(rest, int));
  va_end(rest);
  return result;
}

int flock (int fd, int operation) {
  return cosmic_wasm_lock(fd, operation & LOCK_UN ? 'u' : operation & LOCK_EX ? 'w' : 'r', 1, 0, 0);
}

/* libc's temporary names, which wasi-libc leaves out: six random letters in
 * place of the X's, and another six where the name is taken. */
static int temporary (char *name, int flags, bool directory) {
  size_t length = strlen(name);
  if (length < 6) {
    errno = EINVAL;
    return -1;
  }
  for (int tries = 0; tries < 100; tries++) {
    unsigned char random[6];
    int failure = cosmic_entropy(random, sizeof random);
    if (failure != 0) {
      errno = failure;
      return -1;
    }
    for (size_t i = 0; i < sizeof random; i++) name[length - 6 + i] = (char)('a' + random[i] % 26);
    int made = directory ? mkdir(name, 0700) : open(name, O_RDWR | O_CREAT | O_EXCL | flags, 0600);
    if (made >= 0 || errno != EEXIST) return made;
  }
  return -1;
}

int mkostemp (char *name, int flags) { return temporary(name, flags, false); }
int mkstemp (char *name) { return temporary(name, 0, false); }
char *mkdtemp (char *name) { return temporary(name, 0, true) == 0 ? name : NULL; }
