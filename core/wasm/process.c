/* Child processes of the wasm core, in place of core/spawn.c: a child is
 * another instance of this module in the same host, on the same files, that
 * runs a program of its own (core/wasm/host.mjs). WASI has no such calls, and
 * an import of our own would shut the module out of every other host, so each
 * is a file the host has at /dev/process/: a host with none refuses with
 * ENOSYS. One runs while the others wait, so a signal reaches a program
 * where it waits, and it runs in this program's own user. The host
 * holds it to a sandbox's `page`; any other sandbox, credentials and a
 * terminal are refused. */

#include "compat.h"

#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <wasi/api.h>

#include "check.h"
#include "coverage.h"
#include "fail.h"
#include "lauxlib.h"
#include "leases.h"
#include "portable.h"
#include "process.h"
#include "sqlite.h"
#include "syscalls.h"

/* Opens the host's file `what` of processes; -1 and an errno. */
static int ask (const char *what, int flags) {
  char path[128];
  int length = snprintf(path, sizeof path, "/dev/process/%s", what);
  if (length < 0 || (size_t)length >= sizeof path) {
    errno = ENAMETOOLONG;
    return -1;
  }
  int fd = (open)(path, flags, 0);
  if (fd < 0 && errno == ENOENT) errno = ENOSYS;
  return fd;
}

/* Asks the host for `what`, which it does as it opens the file. */
static int tell (const char *what) {
  int fd = ask(what, O_RDONLY);
  if (fd < 0) return -1;
  close(fd);
  return 0;
}

/* Reads the text of the file `fd`, which it closes: its length, or -1. */
static ssize_t answer (int fd, char *text, size_t size) {
  if (fd < 0) return -1;
  ssize_t got = read(fd, text, size - 1);
  int number = errno;
  close(fd);
  errno = number;
  if (got >= 0) text[got] = '\0';
  return got;
}

bool cosmic_wasm_making (mode_t mode) {
  char what[32];
  int before = errno;
  snprintf(what, sizeof what, "making:%u", (unsigned)(mode & ~cosmic_wasm_umask & 07777));
  bool told = tell(what) == 0;
  errno = before;
  return told;
}

int cosmic_wasm_openat (int dir, const char *name, int flags, ...) {
  if (flags & O_CREAT) {
    va_list rest;
    va_start(rest, flags);
    mode_t mode = va_arg(rest, mode_t);
    va_end(rest);
    cosmic_wasm_making(mode);
  }
  return (openat)(dir, name, flags);
}

int fchmod (int fd, mode_t mode) {
  char what[48];
  snprintf(what, sizeof what, "chmod:%d:%u", fd, (unsigned)(mode & 07777));
  return tell(what);
}

int fchmodat (int dir, const char *name, mode_t mode, int flags) {
  (void)flags;
  int fd = (openat)(dir, name, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return -1;
  /* The host closes it too: a close here would let go of this process's
   * locks of the file. */
  char what[48];
  snprintf(what, sizeof what, "chmod:%d:%u:close", fd, (unsigned)(mode & 07777));
  int result = tell(what), number = errno;
  if (result != 0) close(fd);
  errno = number;
  return result;
}

int cosmic_wasm_signals (void) {
  int before = errno, fd = ask("signals", O_RDONLY | O_NONBLOCK);
  errno = before;
  return fd;
}

long long cosmic_wasm_signal_stamp (void) {
  int before = errno;
  char text[32];
  long long stamp = answer(ask("stamp", O_RDONLY), text, sizeof text) > 0 ? atoll(text) : 0;
  errno = before;
  return stamp;
}

/* This instance's number among its host's; 1 where the host has none. */
pid_t getpid (void) {
  static pid_t own;
  if (own == 0) {
    int before = errno;
    char text[32];
    own = answer(ask("self", O_RDONLY), text, sizeof text) > 0 ? (pid_t)atoi(text) : 1;
    errno = before;
  }
  return own;
}

/* Takes, gives back (`u`) or asks for (`q`, a write) a lock, shared (`r`) or
 * alone (`w`): one of the open file, as flock(2) has them, or one of this
 * process on a range of its bytes, `length` 0 for all that follow. */
int cosmic_wasm_lock (int fd, char kind, int file, long long start, long long length) {
  char what[96];
  snprintf(what, sizeof what, "%s:%d:%c:%lld:%lld", file ? "flock" : "lock", fd, kind, start, length);
  if (tell(what) == 0) return 0;
  /* A host with no processes has no other holder. */
  return errno == ENOSYS ? 0 : -1;
}

/* A program to run: what `spawn` and `execve` hand the host, checked before
 * the host's file is opened, as a raise would leave it open. */
struct program {
  const char *path, *cwd;
  /* What holds the child, or NULL. */
  const char *policy;
  char fds[1024];
  /* The stack's slots of the words and of the environment, which is nil for
   * this process's own. */
  int argv, env;
};

/* Writes `text` and a NUL to the request `fd`. */
static bool put (int fd, const char *text) {
  size_t length = strlen(text) + 1;
  return write(fd, text, length) == (ssize_t)length;
}

static bool put_program (lua_State *L, int fd, const struct program *program) {
  size_t count = (size_t)lua_rawlen(L, program->argv);
  char words[32];
  snprintf(words, sizeof words, "%zu", count);
  char here[PATH_MAX];
  if (getcwd(here, sizeof here) == NULL) strcpy(here, "/");
  bool whole = (program->policy == NULL || put(fd, program->policy)) && put(fd, program->path) && put(fd, here) && put(fd, program->cwd) && put(fd, program->fds) && put(fd, words);
  for (size_t i = 1; whole && i <= count; i++) {
    lua_rawgeti(L, program->argv, (lua_Integer)i);
    whole = put(fd, lua_tostring(L, -1));
    lua_pop(L, 1);
  }
  if (lua_isnil(L, program->env)) {
    for (char **one = environ; whole && one != NULL && *one != NULL; one++) whole = put(fd, *one);
    return whole;
  }
  lua_pushnil(L);
  while (lua_next(L, program->env) != 0) {
    const char *name = lua_tostring(L, -2), *value = lua_tostring(L, -1);
    whole = whole && write(fd, name, strlen(name)) == (ssize_t)strlen(name) && write(fd, "=", 1) == 1 && put(fd, value);
    lua_pop(L, 1);
  }
  return whole;
}

/* Hands the program to the host's file `what` and reads its answer. */
static ssize_t hand (lua_State *L, const char *what, const struct program *program, char *text, size_t size) {
  int fd = ask(what, O_RDWR);
  if (fd < 0) return -1;
  if (put_program(L, fd, program)) return answer(fd, text, size);
  int number = errno;
  close(fd);
  errno = number;
  return -1;
}

static const char *plain (lua_State *L, int index, int arg, const char *what) {
  size_t length = 0;
  const char *text = lua_type(L, index) == LUA_TSTRING ? lua_tolstring(L, index, &length) : NULL;
  if (text == NULL || memchr(text, '\0', length) != NULL)
    luaL_argerror(L, arg, lua_pushfstring(L, "%s must be a string without a NUL byte", what));
  return text;
}

static void check_words (lua_State *L, int arg, const struct program *program) {
  if (!lua_istable(L, program->argv) || lua_rawlen(L, program->argv) == 0)
    luaL_argerror(L, arg, "argv: must be a list of strings that is not empty");
  for (size_t i = 1; i <= (size_t)lua_rawlen(L, program->argv); i++) {
    lua_rawgeti(L, program->argv, (lua_Integer)i);
    plain(L, -1, arg, "argv: an entry");
    lua_pop(L, 1);
  }
  if (lua_isnil(L, program->env)) return;
  if (!lua_istable(L, program->env)) luaL_argerror(L, arg, "environment: must be a table of names and values");
  lua_pushnil(L);
  while (lua_next(L, program->env) != 0) {
    const char *name = plain(L, -2, arg, "environment: a name");
    plain(L, -1, arg, "environment: a value");
    if (*name == '\0' || strchr(name, '=') != NULL) luaL_argerror(L, arg, "environment: a name is empty or contains '='");
    lua_pop(L, 1);
  }
}

/* Adds "child=ours," to the descriptors the child is handed. */
static void add_descriptor (lua_State *L, struct program *program, lua_Integer child, int index) {
  if (!lua_isinteger(L, index)) luaL_argerror(L, 1, "a descriptor must be an integer");
  if (child < 0 || child > 255) luaL_argerror(L, 1, "fds: a child descriptor must be 3 to 255");
  lua_Integer ours = lua_tointeger(L, index);
  if (ours < 0 || ours > INT_MAX) luaL_argerror(L, 1, "a descriptor is out of range");
  cosmic_argfd(L, 1, ours);
  size_t used = strlen(program->fds);
  int more = snprintf(program->fds + used, sizeof program->fds - used, "%d=%d,", (int)child, (int)ours);
  if (more < 0 || (size_t)more >= sizeof program->fds - used) luaL_argerror(L, 1, "fds: too many descriptors");
}

int cosmic_sys_spawn (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_settop(L, 1);
  static const char *const refused[] = { "credentials", "terminal" };
  for (size_t i = 0; i < sizeof refused / sizeof *refused; i++) {
    bool asked = lua_getfield(L, 1, refused[i]) != LUA_TNIL && lua_toboolean(L, -1);
    lua_pop(L, 1);
    if (asked) return cosmic_fail(L, ENOSYS);
  }
  cosmic_files_shared();
  struct program program = { .cwd = "", .argv = 2, .env = 3 };
  if (lua_getfield(L, 1, "sandbox") != LUA_TNIL) {
    luaL_checktype(L, -1, LUA_TTABLE);
    lua_pushnil(L);
    while (lua_next(L, -2) != 0) {
      if (lua_type(L, -2) != LUA_TSTRING || strcmp(lua_tostring(L, -2), "page") != 0) return cosmic_fail(L, ENOSYS);
      program.policy = plain(L, -1, 1, "sandbox: page");
      lua_pop(L, 1);
    }
    /* The options hold the text for as long as the call runs. */
    if (program.policy == NULL) return cosmic_fail(L, ENOSYS);
  }
  lua_settop(L, 1);
  lua_getfield(L, 1, "argv");
  lua_getfield(L, 1, "environment");
  lua_getfield(L, 1, "path");
  program.path = plain(L, 4, 1, "path");
  if (lua_getfield(L, 1, "cwd") != LUA_TNIL) program.cwd = plain(L, 5, 1, "cwd");
  check_words(L, 1, &program);
  static const char *const streams[] = { "stdin", "stdout", "stderr" };
  for (int i = 0; i < 3; i++) {
    if (lua_getfield(L, 1, streams[i]) != LUA_TNIL) add_descriptor(L, &program, i, -1);
    lua_pop(L, 1);
  }
  if (lua_getfield(L, 1, "fds") != LUA_TNIL) {
    luaL_checktype(L, -1, LUA_TTABLE);
    int fds = lua_gettop(L);
    lua_pushnil(L);
    while (lua_next(L, fds) != 0) {
      if (!lua_isinteger(L, -2) || lua_tointeger(L, -2) < 3) luaL_argerror(L, 1, "fds: a child descriptor must be 3 to 255");
      add_descriptor(L, &program, lua_tointeger(L, -2), -1);
      lua_pop(L, 1);
    }
  }
  lua_getfield(L, 1, "process_group");
  lua_getfield(L, 1, "ends_with_parent");
  char what[32], text[32];
  snprintf(what, sizeof what, "%s:%d:%d", program.policy == NULL ? "spawn" : "hold", lua_toboolean(L, -2), lua_toboolean(L, -1));
  /* What the child writes to a stream of ours comes after what we wrote. */
  fflush(NULL);
  if (hand(L, what, &program, text, sizeof text) <= 0) return cosmic_fail(L, errno == 0 ? EIO : errno);
  lua_pushinteger(L, atoi(text));
  return 1;
}

int cosmic_sys_execve (lua_State *L) {
  luaL_checkany(L, 2);
  lua_settop(L, 3);
  struct program program = { .path = plain(L, 1, 1, "path"), .cwd = "", .argv = 2, .env = 3 };
  check_words(L, 2, &program);
  char text[32];
  cosmic_coverage_report(); /* nothing of this instance remains to report later */
  fflush(NULL);
  (void)hand(L, "exec", &program, text, sizeof text);
  int number = errno;
  cosmic_coverage_went_on();
  return cosmic_fail_effect(L, number);
}

int cosmic_sys_waitpid (lua_State *L) {
  lua_Integer pid = luaL_checkinteger(L, 1);
  if (pid == 0 || pid < -INT_MAX || pid > INT_MAX) return luaL_argerror(L, 1, "pid is out of range");
  char what[48], text[64];
  snprintf(what, sizeof what, "status:%lld", (long long)pid);
  if (answer(ask(what, O_RDONLY), text, sizeof text) < 0) return cosmic_fail(L, errno == ENOSYS ? ECHILD : errno);
  int found = 0, code = -1, number = -1;
  if (sscanf(text, "%d %d %d", &found, &code, &number) != 3) return cosmic_fail(L, EIO);
  /* A child runs only while this process gives the thread back, so a wait
   * for one that still runs would never end. */
  if (found == 0 && !lua_toboolean(L, 2)) return cosmic_fail(L, EDEADLK);
  lua_createtable(L, 0, 3);
  lua_pushinteger(L, found);
  lua_setfield(L, -2, "pid");
  lua_pushinteger(L, code);
  lua_setfield(L, -2, "code");
  lua_pushinteger(L, number);
  lua_setfield(L, -2, "signal");
  return 1;
}

int cosmic_sys_exit_watch (lua_State *L) {
  lua_Integer pid = luaL_checkinteger(L, 1);
  if (pid <= 0 || pid > INT_MAX) return luaL_argerror(L, 1, "pid is out of range");
  char what[48];
  snprintf(what, sizeof what, "exit:%lld", (long long)pid);
  int fd = ask(what, O_RDONLY);
  if (fd < 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, fd);
  return 1;
}

int cosmic_sys_kill (lua_State *L) {
  lua_Integer pid = luaL_checkinteger(L, 1), number = luaL_checkinteger(L, 2);
  if (pid == 0 || pid < -INT_MAX || pid > INT_MAX) return luaL_argerror(L, 1, "pid is out of range");
  if (number < 0 || number > 64) return luaL_argerror(L, 2, "signal is out of range");
  /* A signal this process watches would not reach it, but end it. */
  if (pid == getpid() && cosmic_wasm_signal_watched((int)number)) return cosmic_fail_effect(L, ENOSYS);
  char what[64];
  snprintf(what, sizeof what, "kill:%lld:%lld", (long long)pid, (long long)number);
  if (tell(what) != 0) return cosmic_fail_effect(L, errno == ENOSYS ? ESRCH : errno);
  return cosmic_ok(L);
}

int cosmic_sys_children (lua_State *L) {
  char text[4096];
  if (answer(ask("children", O_RDONLY), text, sizeof text) < 0) return cosmic_fail(L, errno);
  lua_newtable(L);
  lua_Integer count = 0;
  for (char *at = strtok(text, " "); at != NULL; at = strtok(NULL, " ")) {
    lua_pushinteger(L, atoi(at));
    lua_rawseti(L, -2, ++count);
  }
  return 1;
}

/* No process is held here, and none adopts another's. */
int cosmic_sys_sandbox_inits (lua_State *L) { lua_newtable(L); return 1; }
int cosmic_sys_subreaper (lua_State *L) { return cosmic_wasm_without_effect(L); }
/* A write to a pipe nobody reads fails with EPIPE, and no signal comes. */
int cosmic_sys_ignore_sigpipe (lua_State *L) { return cosmic_ok(L); }

int cosmic_sys_pipe (lua_State *L) {
  int reader = ask("pipe", O_RDONLY);
  if (reader < 0) return cosmic_fail(L, errno);
  int writer = ask("pipe:writer", O_WRONLY);
  if (writer < 0) {
    int number = errno;
    close(reader);
    return cosmic_fail(L, number);
  }
  lua_createtable(L, 0, 2);
  lua_pushinteger(L, reader);
  lua_setfield(L, -2, "reader");
  lua_pushinteger(L, writer);
  lua_setfield(L, -2, "writer");
  return 1;
}

/* Describes a program run from the database at `path` as core/startup.c does
 * for a core with `--database`: the core is named by what the host reads in
 * the module, whose own bytes no program can read. */
bool cosmic_wasm_adopt (const char *path, struct cosmic_artifact *artifact) {
  memset(artifact, 0, sizeof *artifact);
  if (realpath(path, artifact->logical_path) == NULL) return false;
  artifact->fd = open(path, O_RDONLY);
  if (artifact->fd < 0) return false;
  artifact->host = artifact->split = 1;
  artifact->portable.selected.target_id = COSMIC_TARGET_ID;
  artifact->portable.selected.configuration_id = COSMIC_CONFIGURATION_ID;
  char digest[COSMIC_PORTABLE_SHA256_LENGTH + 1];
  ssize_t got = answer(ask("core", O_RDONLY), digest, sizeof digest);
  if (got > 0) {
    memcpy(artifact->portable.selected.sha256, digest, (size_t)got);
    artifact->core_checked = 1;
  }
  return true;
}

/* The program's file: the database a core was told to run. A child runs
 * another of these on the same core. */
int cosmic_sys_executable (lua_State *L) {
  char text[PATH_MAX];
  ssize_t got = answer(ask("program", O_RDONLY), text, sizeof text);
  if (got <= 0) return cosmic_fail(L, got == 0 ? ENOSYS : errno);
  lua_pushstring(L, text);
  return 1;
}

static char entered[PATH_MAX] = "/";
void cosmic_process_entered (void) {
  if (getcwd(entered, sizeof entered) == NULL) strcpy(entered, "/");
}

int cosmic_sys_relaunch (lua_State *L) {
  int found = cosmic_sys_executable(L);
  if (found != 1) return found;
  lua_createtable(L, 0, 3);
  lua_rotate(L, -2, 1);
  lua_setfield(L, -2, "path");
  lua_pushboolean(L, 1);
  lua_setfield(L, -2, "host");
  lua_pushstring(L, entered);
  lua_setfield(L, -2, "cwd");
  return 1;
}

int cosmic_sys_getppid (lua_State *L) {
  char text[32];
  lua_pushinteger(L, answer(ask("parent", O_RDONLY), text, sizeof text) > 0 ? atoi(text) : 0);
  return 1;
}

int cosmic_sys_dup (lua_State *L) {
  char what[32];
  snprintf(what, sizeof what, "dup:%d", cosmic_checkfd(L, 1));
  cosmic_files_shared();
  int copy = ask(what, O_RDWR);
  if (copy < 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, copy);
  return 1;
}

int cosmic_sys_dup2 (lua_State *L) {
  int fd = cosmic_checkfd(L, 1), to = cosmic_checkfd(L, 2);
  struct stat st;
  if (to < 0) return cosmic_fail_effect(L, EBADF);
  cosmic_files_shared();
  if (fd == to) return fstat(fd, &st) == 0 ? cosmic_ok(L) : cosmic_fail_effect(L, errno);
  /* A copy put on `to` closes it, which would end its lock at once. */
  if (fstat(to, &st) == 0 && cosmic_unix_holds(&st)) {
    cosmic_wasm_end_lease(to);
    if (cosmic_unix_holds(&st)) return cosmic_fail_effect(L, EBUSY);
  }
  char what[32];
  snprintf(what, sizeof what, "dup:%d", fd);
  int copy = ask(what, O_RDWR);
  if (copy < 0) return cosmic_fail_effect(L, errno);
  /* The host keeps a descriptor for the next program (`execve`) only if it was renumbered. If `to` was the lowest free number,
   * the copy has it already, so another copy takes its place. */
  if (copy == to) {
    copy = ask(what, O_RDWR);
    if (copy < 0) {
      int failed = errno;
      close(to);
      return cosmic_fail_effect(L, failed);
    }
  }
  __wasi_errno_t number = __wasi_fd_renumber(copy, to);
  if (number == 0) return cosmic_ok(L);
  close(copy);
  return cosmic_fail_effect(L, number);
}

bool cosmic_wasm_has_child (void) {
  char text[4096];
  return answer(ask("children", O_RDONLY), text, sizeof text) > 0;
}

/* The changes of files, which a page's host queues ([`cosmic.watch`]). It
 * is asked as for a child: what goes in is written, and an answer read. */
int cosmic_sys_watch_open (lua_State *L) {
  int fd = ask("watch", O_RDONLY | O_NONBLOCK);
  if (fd < 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, fd);
  return 1;
}

int cosmic_sys_watch_add (lua_State *L) {
  int queue = cosmic_checkfd(L, 1);
  const char *path = cosmic_path(L, 2);
  luaL_checktype(L, 3, LUA_TBOOLEAN);
  if (path == NULL) return cosmic_fail(L, EINVAL);
  char what[48], text[32];
  snprintf(what, sizeof what, "watch-add:%d:%d", queue, lua_toboolean(L, 3));
  int fd = ask(what, O_RDWR);
  if (fd < 0) return cosmic_fail(L, errno);
  size_t length = strlen(path);
  if (length > 0 && write(fd, path, length) != (ssize_t)length) {
    int number = errno;
    close(fd);
    return cosmic_fail(L, number);
  }
  if (answer(fd, text, sizeof text) <= 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, atoll(text));
  return 1;
}

int cosmic_sys_watch_remove (lua_State *L) {
  char what[64];
  snprintf(what, sizeof what, "watch-remove:%d:%lld", cosmic_checkfd(L, 1), (long long)luaL_checkinteger(L, 2));
  return tell(what) == 0 ? cosmic_ok(L) : cosmic_fail_effect(L, errno);
}

int cosmic_sys_watch_read (lua_State *L) {
  int queue = cosmic_checkfd(L, 1);
  lua_newtable(L);
  char text[4096];
  lua_Integer count = 0;
  /* The host gives whole numbers, a space after each. */
  for (ssize_t got; (got = read(queue, text, sizeof text - 1)) != 0;) {
    if (got < 0 && errno == EAGAIN) break;
    if (got < 0) return cosmic_fail(L, errno);
    text[got] = '\0';
    for (char *at = strtok(text, " "); at != NULL; at = strtok(NULL, " ")) {
      lua_pushinteger(L, atoll(at));
      lua_rawseti(L, -2, ++count);
    }
  }
  return 1;
}
