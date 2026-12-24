/* What stands in the wasm core for the files it leaves out: core/syscalls.c,
 * core/spawn.c, core/socket.c, core/tls.c, core/profile.c, core/vector.c and
 * the sandbox. WASI has no processes, users, terminals or signals, and its
 * first preview no sockets. A call that is absent is in its table all the
 * same, and raises by its own name. */

#include "compat.h"

#include <fcntl.h>
#include <poll.h>
#include <stdarg.h>
#include <stdatomic.h>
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
#include "namespace_calls.h"
#include "process.h"
#include "profile.h"
#include "startup.h"
#include "surface.h"
#include "socket.h"
#include "sqlite3.h"
#include "testing.h"
#include "tls.h"
#include "vector.h"

_Atomic pid_t cosmic_own_pid;

static int absent (lua_State *L) {
  return luaL_error(L, "%s: a wasm program has no such system call", lua_tostring(L, lua_upvalueindex(1)));
}

static void push_absent (lua_State *L, const char *name) {
  lua_pushstring(L, name);
  lua_pushcclosure(L, absent, 1);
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
    else push_absent(L, #name);                                       \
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

/* poll(2) watches a run's descriptors, and no signal ends a wait. */
int cosmic_sys_epoll_create (lua_State *L) { return cosmic_fail(L, ENOSYS); }
int cosmic_sys_epoll_closed (lua_State *L) { lua_newtable(L); return 1; }
int cosmic_sys_epoll_end (lua_State *L) { lua_pushboolean(L, 0); return 1; }
int cosmic_sys_child_signal_fd (lua_State *L) { lua_pushinteger(L, -1); return 1; }
int cosmic_sys_watch_signal_fd (lua_State *L) { lua_pushinteger(L, -1); return 1; }
/* No signal comes, so a guard or a watch opens, and never counts one. */
static int none (lua_State *L) { lua_pushinteger(L, 0); return 1; }
int cosmic_sys_guard_child_signals (lua_State *L) { return none(L); }
int cosmic_sys_unguard_child_signals (lua_State *L) { return none(L); }
int cosmic_sys_child_signal_read (lua_State *L) { return none(L); }
int cosmic_sys_watch_signal (lua_State *L) { return none(L); }
int cosmic_sys_unwatch_signal (lua_State *L) { return none(L); }
int cosmic_sys_watched_signal_count (lua_State *L) { return none(L); }
int cosmic_sys_child_signal_caught (lua_State *L) { lua_pushboolean(L, 0); return 1; }

/* No file is the running program: it has no path to start it by again. */
int cosmic_sys_executable (lua_State *L) { return cosmic_fail(L, ENOSYS); }
int cosmic_sys_core_path (lua_State *L) { return cosmic_fail(L, ENOSYS); }

int cosmic_sys_getuid (lua_State *L) { lua_pushinteger(L, (lua_Integer)getuid()); return 1; }
int cosmic_sys_geteuid (lua_State *L) { lua_pushinteger(L, (lua_Integer)geteuid()); return 1; }
int cosmic_sys_getgid (lua_State *L) { lua_pushinteger(L, (lua_Integer)getgid()); return 1; }
int cosmic_sys_getegid (lua_State *L) { lua_pushinteger(L, (lua_Integer)getegid()); return 1; }
int cosmic_sys_profile_span_open (lua_State *L) { lua_pushinteger(L, 0); return 1; }
int cosmic_sys_profile_span_close (lua_State *L) { lua_pushboolean(L, 1); return 1; }
int cosmic_sys_memory_available (lua_State *L) { return cosmic_fail(L, ENOSYS); }
int cosmic_sys_flock_kind (lua_State *L) { lua_pushliteral(L, "apart"); return 1; }
int cosmic_sys_cpu_count (lua_State *L) { lua_pushinteger(L, 1); return 1; }

/* A raw module of a file left out: a table whose every field is a function
 * that raises. */
static int absent_field (lua_State *L) {
  push_absent(L, luaL_tolstring(L, 2, NULL));
  return 1;
}

static int open_absent (lua_State *L) {
  lua_newtable(L);
  lua_createtable(L, 0, 1);
  lua_pushcfunction(L, absent_field);
  lua_setfield(L, -2, "__index");
  lua_setmetatable(L, -2);
  return 1;
}

int cosmic_open_vector (lua_State *L) { return open_absent(L); }
int cosmic_open_tls (lua_State *L) { return open_absent(L); }
int cosmic_open_socket (lua_State *L) { return open_absent(L); }

/* The stand-ins below do what each does where a process has no such thing:
 * no signal is ever caught, no profile is ever taken. */
bool cosmic_signal_caught (void) { return false; }
void cosmic_fd_closed (int fd) { (void)fd; }
bool cosmic_artifact_core_matches (struct cosmic_artifact *artifact) { (void)artifact; return false; }

int cosmic_profile_signal (void) { return 0; }
void cosmic_profile_sample (lua_State *L) { (void)L; }
void cosmic_profile_install (lua_State *L) { (void)L; }
void cosmic_profile_release (lua_State *L) { (void)L; }
bool cosmic_profile_taking (void) { return false; }
int64_t cosmic_profile_span_open (const char *prefix, const char *name) { (void)prefix; (void)name; return 0; }
bool cosmic_profile_span_close (int64_t token) { (void)token; return true; }
void cosmic_profile_report (void) {}

/* SQL's vector functions are not there: a query that names one is refused. */
int cosmic_vector_functions (sqlite3 *db) { (void)db; return SQLITE_OK; }

/* core/tls.c reads these parts of a certificate for core/trust.c. */
bool cosmic_tls_push_certificate (lua_State *L, X509 *crt) {
  (void)crt;
  luaL_error(L, "certificate: a wasm program has no TLS");
  return false;
}
bool cosmic_tls_push_public_key (lua_State *L, X509_PUBKEY *key) {
  (void)key;
  luaL_error(L, "public key: a wasm program has no TLS");
  return false;
}

/* Only a test of the core uses these. */
void cosmic_add_vector_kernel (lua_State *L) { (void)L; }
void cosmic_add_test_thread (lua_State *L) { (void)L; }
void cosmic_add_namespace_calls (lua_State *L) { (void)L; }
void cosmic_add_start_memory (lua_State *L) { (void)L; }
void cosmic_add_held_waits (lua_State *L) { (void)L; }

pid_t waitpid (pid_t pid, int *status, int options) {
  (void)pid;
  (void)status;
  (void)options;
  errno = ECHILD;
  return -1;
}

/* SQLite's fcntl. No other process has the files this one was given, and
 * SQLite keeps the locks of its own connections apart itself, so every
 * lock on a file is granted. The numbers are the ones SQLite makes up where
 * WASI's headers have none. */
enum { SQLITE_GETLK = 12, SQLITE_SETLK = 13, SQLITE_SETLKW = 14 };
int cosmic_wasm_fcntl (int fd, int operation, ...);
int cosmic_wasm_fcntl (int fd, int operation, ...) {
  va_list rest;
  va_start(rest, operation);
  int result = 0;
  if (operation == SQLITE_GETLK) va_arg(rest, struct flock *)->l_type = F_UNLCK;
  else if (operation != SQLITE_SETLK && operation != SQLITE_SETLKW) result = fcntl(fd, operation, va_arg(rest, int));
  va_end(rest);
  return result;
}

/* flock(2) among the opens of this program, as no other has its files: a
 * lock is of the descriptor it was taken through. One that is closed, or
 * open on another file since, holds nothing. */
int flock (int fd, int operation) {
  static struct { bool taken, alone; int fd; dev_t device; ino_t inode; } locks[64];
  struct stat asked, held;
  if (fstat(fd, &asked) != 0) return -1;
  size_t place = sizeof locks / sizeof *locks;
  for (size_t i = 0; i < sizeof locks / sizeof *locks; i++) {
    if (locks[i].taken && (fstat(locks[i].fd, &held) != 0 || held.st_ino != locks[i].inode || held.st_dev != locks[i].device))
      locks[i].taken = false;
    if (locks[i].taken && locks[i].fd == fd) locks[i].taken = false;
    if (!locks[i].taken) place = i;
  }
  if (operation & LOCK_UN) return 0;
  bool alone = (operation & LOCK_EX) != 0;
  for (size_t i = 0; i < sizeof locks / sizeof *locks; i++) {
    if (locks[i].taken && locks[i].inode == asked.st_ino && locks[i].device == asked.st_dev && (alone || locks[i].alone)) {
      errno = EWOULDBLOCK;
      return -1;
    }
  }
  if (place == sizeof locks / sizeof *locks) {
    errno = ENOLCK;
    return -1;
  }
  locks[place].taken = true;
  locks[place].alone = alone;
  locks[place].fd = fd;
  locks[place].device = asked.st_dev;
  locks[place].inode = asked.st_ino;
  return 0;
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
