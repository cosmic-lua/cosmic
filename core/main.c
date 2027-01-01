/*
 * The entry. A portable launch opens the database range from its retained
 * artifact descriptor. A raw core has no database and can only bridge into
 * Teal from a source tree through `--boot`.
 */

#define _DEFAULT_SOURCE /* realpath, as glibc and musl hide it under -std=c11 */
#define _DARWIN_C_SOURCE

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "boot.h"
#include "check.h"
#include "coverage.h"
#include "executable.h"
#include "process.h"
#include "profile.h"
#include "socket.h"
#include "sqlite3.h"
#include "store.h"
#include "startup.h"
#include "surface.h"
#include "vfs.h"

static int complain (const char *what, const char *detail) {
  if (detail == NULL) {
    fprintf(stderr, "cosmic: %s\n", what);
  } else {
    fprintf(stderr, "cosmic: %s: %s\n", what, detail);
  }
  return 2;
}

static sqlite3 *open_artifact (const char *path, int retained_fd,
                               int64_t offset, int64_t length) {
  if (cosmic_vfs_register(path, retained_fd, offset, length) !=
      SQLITE_OK) {
    return NULL;
  }
  char uri[8192];
  sqlite3 *db = NULL;
  if (!cosmic_vfs_uri(uri, sizeof uri, path) ||
      sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI,
                      COSMIC_VFS_NAME) != SQLITE_OK) {
    sqlite3_close_v2(db);
    /* The door may still be open on a descriptor the caller now closes:
     * registering no path shuts it. */
    (void)cosmic_vfs_register("", -1, 0, 0);
    return NULL;
  }
  return db;
}

/* Reads the meta row `key` of `db` into `out`: 1 when it holds a value,
 * 0 when it has no row (or an empty one), -1 when the query fails,
 * `*why` then SQLite's own words. */
static int meta_row (sqlite3 *db, const char *key, char *out, size_t size,
                     const char **why) {
  sqlite3_stmt *stmt = NULL;
  out[0] = '\0';
  if (sqlite3_prepare_v2(db, "SELECT value FROM main.meta WHERE key = ?1", -1,
                         &stmt, NULL) != SQLITE_OK) {
    *why = sqlite3_errmsg(db);
    return -1;
  }
  sqlite3_bind_text(stmt, 1, key, -1, SQLITE_STATIC);
  int rc = sqlite3_step(stmt);
  int found = 0;
  if (rc == SQLITE_ROW) {
    const char *value = (const char *)sqlite3_column_text(stmt, 0);
    size_t length = (size_t)sqlite3_column_bytes(stmt, 0);
    if (value != NULL && length > 0 && length < size) {
      memcpy(out, value, length + 1);
      found = 1;
    }
  } else if (rc != SQLITE_DONE) {
    *why = sqlite3_errmsg(db);
    found = -1;
  }
  sqlite3_finalize(stmt);
  return found;
}

/* Opens the database file `path` of a `--database` start, read-only and
 * immutable, and holds the running core to it: the file must be a SQLite
 * database with a `main` meta row, and its `core_sha256` row must be the
 * digest of the core running. SQLite reads the descriptor checked here,
 * through core/vfs.c, and never opens the path again, so a path swapped
 * after the check reaches nothing. The descriptor is `*held`, for the
 * caller to close once the database is closed. A `given` descriptor is the
 * file a parent opened and checked and handed on: it is read as the
 * descriptor, and `path` only names it (and must still be the same file).
 * Nothing falls back: false,
 * with `*why` naming what is wrong with the file, closes both. */
static bool open_database (const char *path, int given,
                           struct cosmic_artifact *artifact,
                           sqlite3 **out, int *held, const char **why) {
  static char message[256];
  char resolved[COSMIC_ARTIFACT_PATH_CAPACITY];
  /* O_NONBLOCK: opening a FIFO for reading waits for a writer, which a
   * database path must never do. */
  int file = given >= 0 ? given
                        : open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
  struct stat checked;
  if (given >= 0 && fcntl(file, F_SETFD, FD_CLOEXEC) != 0) {
    snprintf(message, sizeof message, "descriptor %d: %s", given,
             strerror(errno));
    *why = message;
    close(file);
    return false;
  }
  if (file < 0) {
    snprintf(message, sizeof message, "%s", strerror(errno));
    *why = message;
    return false;
  }
  if (fstat(file, &checked) != 0 || !S_ISREG(checked.st_mode)) {
    close(file);
    *why = "it is not a regular file";
    return false;
  }
  /* The resolved path is the database's name, which a relaunch and the
   * store's own paths use; the bytes are the descriptor's. */
  if (realpath(path, resolved) == NULL) {
    snprintf(message, sizeof message, "%s", strerror(errno));
    *why = message;
    close(file);
    return false;
  }
  /* A link swapped between the open and realpath would name another file
   * than the one SQLite reads, which a relaunch and the store's paths would
   * then reach. */
  struct stat resolved_stat;
  if (stat(resolved, &resolved_stat) != 0 ||
      resolved_stat.st_dev != checked.st_dev ||
      resolved_stat.st_ino != checked.st_ino) {
    close(file);
    *why = "the file changed while it was being opened";
    return false;
  }
  sqlite3 *db = open_artifact(resolved, file, 0, (int64_t)checked.st_size);
  if (db == NULL) {
    close(file);
    *why = "SQLite cannot open it";
    return false;
  }
  char main_name[256], recorded[2 * COSMIC_PORTABLE_SHA256_LENGTH + 2];
  const char *trouble = NULL;
  /* The file's schema is still trusted here, as SQLite trusts one by
   * default, until cosmic_store_install turns trusted_schema off: it is
   * the program the caller chose to run, opened immutable and read-only,
   * so a view it holds can do nothing its own code could not. */
  int named = meta_row(db, "main", main_name, sizeof main_name, &trouble);
  if (named < 0) {
    snprintf(message, sizeof message, "not a cosmic database: %s", trouble);
    *why = message;
    sqlite3_close_v2(db);
    close(file);
    return false;
  }
  if (named == 0) {
    *why = "it has no main meta row, so it names no program to run";
    sqlite3_close_v2(db);
    close(file);
    return false;
  }
  int digest = meta_row(db, "core_sha256", recorded, sizeof recorded, &trouble);
  if (digest < 0) {
    snprintf(message, sizeof message, "not a cosmic database: %s", trouble);
    *why = message;
    sqlite3_close_v2(db);
    close(file);
    return false;
  }
  if (!cosmic_database_bind(artifact, resolved, digest == 1 ? recorded : NULL,
                            why)) {
    sqlite3_close_v2(db);
    close(file);
    return false;
  }
  *out = db;
  *held = file;
  return true;
}

/* Where the stack stood when the error that ended the program was raised
 * (core/surface.c), or "" where no Lua frame did or memory ran out, for
 * which Lua calls no handler. Kept here and not in the state, since noting
 * it must not allocate. */
static char raised[COSMIC_RAISED_CAPACITY];

/* The message handler of the program's run: notes where the error was
 * raised, before the stack unwinds, and hands the error on. */
static int note_raised (lua_State *L) {
  if (!cosmic_surface_raised(L, 1, raised, sizeof raised)) {
    raised[0] = '\0';
  }
  lua_settop(L, 1);
  return 1;
}

/* Calls [`cosmic.errors`]'s function named by the light userdata at 1 with
 * the uncaught error at 2 and where it was raised, which `position` takes and
 * `guidance` does not, and returns what it says beneath the error, as lines
 * to print, or nothing. */
static int ask_errors (lua_State *L) {
  const char *ask = lua_touserdata(L, 1);
  lua_getglobal(L, "require");
  lua_pushliteral(L, "cosmic.errors");
  lua_call(L, 1, 1);
  lua_getfield(L, -1, ask);
  lua_pushvalue(L, 2);
  if (raised[0] == '\0') {
    lua_pushnil(L);
  } else {
    lua_pushstring(L, raised);
  }
  lua_call(L, 2, 1);
  return 1;
}

/* Prints what [`cosmic.errors`]'s function `ask` says beneath the uncaught
 * error on top of the stack, leaves the stack as it was, and says whether
 * the function could be asked. The state is sound after the failed call that
 * raised the error; anything that goes wrong asking -- memory, a catalog
 * that raises, a sealed program without the module -- prints nothing. */
static bool print_beneath (lua_State *L, char *ask) {
  int top = lua_gettop(L);
  if (!lua_checkstack(L, 3)) {
    return false;
  }
  lua_pushcfunction(L, ask_errors);
  lua_pushlightuserdata(L, ask);
  lua_pushvalue(L, top);
  bool asked = lua_pcall(L, 2, 1, 0) == LUA_OK;
  if (asked && lua_type(L, -1) == LUA_TSTRING) {
    size_t len = 0;
    const char *text = lua_tolstring(L, -1, &len);
    fwrite(text, 1, len, stderr);
  }
  lua_settop(L, top);
  return asked;
}

/* The text of the error object at 1 that is no string or number: what
 * its `__tostring` returns (a cosmic.failure's `path: message`), which
 * luaL_tolstring runs, or nil where it has none or it raises. */
static int error_text (lua_State *L) {
  if (luaL_getmetafield(L, 1, "__tostring") == LUA_TNIL) {
    lua_pushnil(L);
    return 1;
  }
  lua_pop(L, 1);
  luaL_tolstring(L, 1, NULL);
  return 1;
}

/* Whether `text` goes on with a line's number and a colon. */
static bool line_follows (const char *text) {
  size_t digits = strspn(text, "0123456789");
  return digits > 0 && text[digits] == ':';
}

/* Whether `message` opens with a line of the chunk `raised` names, or with
 * one of a name Lua cut to `...`, which may be that chunk's. */
static bool names_line (const char *message) {
  const char *colon = strrchr(raised, ':');
  if (colon == NULL) {
    return false;
  }
  size_t name = (size_t)(colon - raised) + 1;
  if (strncmp(message, raised, name) == 0) {
    return line_follows(message + name);
  }
  /* A cut name fills Lua's buffer for one, but for the NUL. */
  size_t cut = LUA_IDSIZE - 1;
  return strncmp(message, "...", 3) == 0 && strnlen(message, cut + 1) > cut && message[cut] == ':' &&
         line_follows(message + cut + 1);
}

/* An uncaught error: its message, then where in the Teal source it was
 * raised, then the guidance the catalog holds for it. An error object
 * that is a value with a `__tostring` is reported by the text that
 * `__tostring` returns, or by the error it raised; one with no text is
 * `failed` and its place. */
static int failed (lua_State *L) {
  if (!lua_isstring(L, -1) && lua_checkstack(L, 3)) {
    int top = lua_gettop(L);
    lua_pushcfunction(L, error_text);
    lua_pushvalue(L, top);
    int called = lua_pcall(L, 1, 1, 0);
    if (called == LUA_OK && lua_type(L, -1) == LUA_TSTRING) {
      lua_replace(L, top);
    } else if (called != LUA_OK && lua_type(L, -1) == LUA_TSTRING) {
      /* Its own error says why the text could not be read, which a bare
       * "failed" would lose. */
      lua_pushfstring(L, "an error whose __tostring raised: %s",
                      lua_tostring(L, -1));
      lua_replace(L, top);
    }
    lua_settop(L, top);
  }
  const char *message = lua_tostring(L, -1);
  fprintf(stderr, "cosmic: %s\n", message == NULL ? "failed" : message);
  static char position[] = "position", guidance[] = "guidance";
  if (message == NULL) {
    lua_pushliteral(L, "");
    message = "";
  }
  if (!print_beneath(L, position) && raised[0] != '\0' && !names_line(message)) {
    /* No source to read the line from: the place as it is. */
    fprintf(stderr, "cosmic: at %s\n", raised);
  }
  if (message[0] != '\0') {
    print_beneath(L, guidance);
  }
  return 1;
}

/* The one main module a process runs: its name, its command line, and
 * the exit status it came to. */
static struct {
  char name[256];
  int argc;
  char **argv;
  int status;
} entry;

/* Loads cosmic.volume, which mounts what COSMIC_VOLUMES says as it loads. */
static void enter_mounts (lua_State *L) {
  lua_pushcfunction(L, cosmic_store_run);
  lua_pushliteral(L, "cosmic.volume");
  lua_newtable(L);
  lua_call(L, 2, 0);
}

/* Whether the argument `index` is a path to /n or /prog, or in one; or, for
 * a listing, the directory that they are in. */
static bool meets_late (lua_State *L, int index, bool lists) {
  if (lua_type(L, index) != LUA_TSTRING) return false;
  const char *path = lua_tostring(L, index);
  if (path[0] != '/') return false;
  while (path[0] == '/' || (path[0] == '.' && (path[1] == '/' || path[1] == '\0'))) path++;
  if (path[0] == '\0') return lists;
  size_t length = strcspn(path, "/");
  return (length == 1 && path[0] == 'n') || (length == 4 && memcmp(path, "prog", 4) == 0);
}

/* Whether the system's own walk of `path`, by its links and each `..`, comes
 * to /n or /prog, or for a listing ends at the directory that they are in. */
static bool leads_late (const char *path, bool lists) {
  char at[PATH_MAX], rest[PATH_MAX], target[PATH_MAX];
  size_t length = 0;
  if (path[0] != '/') {
    if (getcwd(at, sizeof at) == NULL) return false;
    length = strcmp(at, "/") == 0 ? 0 : strlen(at);
  }
  at[length] = '\0';
  if ((size_t)snprintf(rest, sizeof rest, "%s", path) >= sizeof rest) return false;
  const char *next = rest;
  for (int links = 0; links < 40;) {
    next += strspn(next, "/");
    size_t part = strcspn(next, "/");
    if (part == 0) return lists && length == 0;
    const char *name = next;
    next += part;
    if (part == 1 && name[0] == '.') continue;
    size_t above = length;
    if (part == 2 && name[0] == '.' && name[1] == '.') {
      while (length > 0 && at[--length] != '/') continue;
      at[length] = '\0';
      continue;
    }
    if (length + part + 2 > sizeof at) return false;
    at[length++] = '/';
    memcpy(at + length, name, part);
    length += part;
    at[length] = '\0';
    if (strcmp(at, "/n") == 0 || strcmp(at, "/prog") == 0) return true;
    ssize_t size = readlink(at, target, sizeof target - 1);
    if (size < 0 && errno == EINVAL) continue;
    if (size < 0) return false;
    target[size] = '\0';
    links++;
    length = target[0] == '/' ? 0 : above;
    at[length] = '\0';
    char joined[PATH_MAX];
    if ((size_t)snprintf(joined, sizeof joined, "%s%s", target, next) >= sizeof joined) return false;
    memcpy(rest, joined, strlen(joined) + 1);
    next = rest;
  }
  return false;
}

static bool argument_leads (lua_State *L, int index, bool lists) {
  return lua_type(L, index) == LUA_TSTRING && leads_late(lua_tostring(L, index), lists);
}

static int late_ended (lua_State *L, int status, lua_KContext context) {
  (void)status;
  (void)context;
  return lua_gettop(L);
}

/* Calls what the table has now with the arguments, which are the whole stack,
 * once the late mounts are there. */
static int call_mounted (lua_State *L) {
  enter_mounts(L);
  lua_pushvalue(L, lua_upvalueindex(2));
  lua_gettable(L, lua_upvalueindex(1));
  lua_insert(L, 1);
  lua_callk(L, lua_gettop(L) - 1, LUA_MULTRET, 0, late_ended);
  return late_ended(L, LUA_OK, 0);
}

/* A call of cosmic.sys, with its table, its name and the system's function as
 * upvalues. The first one that meets a late mount has them mounted, which
 * takes COSMIC_VOLUMES away and puts other functions in the table. A path that
 * leads to one by a link or a `..` is not there for the system: that call did
 * nothing, and is made again. A function that a program took from the table
 * before stays the system's, as for a mount that the program makes itself. */
static int late_call (lua_State *L) {
  bool lists = strcmp(lua_tostring(L, lua_upvalueindex(2)), "readdir") == 0;
  bool waits = getenv("COSMIC_VOLUMES") != NULL;
  if (waits && (meets_late(L, 1, lists) || meets_late(L, 2, false) || (lists && argument_leads(L, 1, true))))
    return call_mounted(L);
  int count = lua_gettop(L);
  luaL_checkstack(L, count + 1, NULL);
  lua_pushvalue(L, lua_upvalueindex(3));
  for (int i = 1; i <= count; i++) lua_pushvalue(L, i);
  lua_call(L, count, LUA_MULTRET);
  if (waits && lua_gettop(L) == count + 3 && !lua_toboolean(L, count + 1) && lua_tointeger(L, -1) == ENOENT &&
      (argument_leads(L, 1, false) || argument_leads(L, 2, false))) {
    lua_settop(L, count);
    return call_mounted(L);
  }
  return lua_gettop(L) - count;
}

/* Has the calls that take a path mount what the program was given when one
 * first leads there. To load cosmic.volume takes longer than the rest of a
 * small program's start, and most never look at /n or /prog. */
static void await_mounts (lua_State *L) {
  static const char *const names[] = {
    "access", "chdir", "chmod", "chown", "lchown", "link", "linked_names", "lstat", "mkdir", "mkdtemp", "mkfifo",
    "open", "open_dir", "open_temporary", "readdir", "readlink", "realpath", "remove_tree", "rename", "rename_new",
    "rmdir", "stat", "symlink", "unlink", "utimensat", "watch_add",
  };
  lua_getglobal(L, "require");
  lua_pushliteral(L, "cosmic.sys");
  lua_call(L, 1, 1);
  for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) {
    lua_pushvalue(L, -1);
    lua_pushstring(L, names[i]);
    lua_getfield(L, -3, names[i]);
    lua_pushcclosure(L, late_call, 3);
    lua_setfield(L, -2, names[i]);
  }
  lua_pop(L, 1);
}

/* Loads the main module, whose top level gets the words after the
 * program's name as its `...`, and returns what it returns, a function, with
 * the command line as a table whose slot 0 is the program's own name. It
 * returns nothing for a module that is no function. Every step here can
 * raise -- building the command line on memory, if on nothing else -- so it
 * runs under lua_pcall, and a raise is an uncaught error like any other.
 *
 * Where the program that started this one had volumes mounted, cosmic.volume
 * mounts them as it loads: before the main module, which may be on one. Where
 * the variable begins with "late;", all are at /n and /prog, and the first
 * path that leads there has them mounted. A program that does not hold that
 * module has none. */
static int enter_main (lua_State *L) {
  const char *given = getenv("COSMIC_VOLUMES");
  if (given != NULL && strncmp(given, "late;", 5) == 0) {
    await_mounts(L);
  } else if (given != NULL) {
    enter_mounts(L);
  }
  lua_createtable(L, entry.argc, 1);
  for (int i = 0; i < entry.argc; i++) {
    lua_pushstring(L, entry.argv[i]);
    lua_seti(L, -2, i);
  }
  lua_pushcfunction(L, cosmic_store_run);
  lua_pushstring(L, entry.name);
  lua_pushvalue(L, -3);
  lua_call(L, 2, 2);
  if (!lua_toboolean(L, -2)) {
    lua_getglobal(L, "require");
    lua_pushstring(L, entry.name);
    lua_call(L, 1, 1);
  }
  if (!lua_isfunction(L, -1)) {
    entry.status = complain("the main module is not a function", entry.name);
    return 0;
  }
  lua_pushvalue(L, 1);
  return 2;
}

/* The main function has ended, with its result or its error on top: stores
 * the exit status (`cosmic_tostatus`) in `entry`, refusing one that is not. */
static int main_ended (lua_State *L, int status, lua_KContext context) {
  (void)context;
  if (status != LUA_OK && status != LUA_YIELD) {
    entry.status = failed(L);
    return 0;
  }
  entry.status = cosmic_tostatus(L, -1);
  if (entry.status < 0) {
    complain("the main function returned no exit status from 0 to 255",
             entry.name);
    entry.status = 2;
  }
  return 0;
}

int cosmic_call_main (lua_State *L) {
  lua_pushcfunction(L, note_raised);
  lua_pushcfunction(L, enter_main);
  int status = lua_pcall(L, 0, 2, -2);
  if (status == LUA_OK) {
    if (lua_isnil(L, -2)) return 0;
    status = lua_pcallk(L, 1, 1, -3, 0, main_ended);
  }
  return main_ended(L, status, 0);
}

/* The two are called out of line: a core linked with no optimization over
 * the whole of it keeps a copy for core/wasm/entry.c that nothing native
 * would enter, and every C function must be one some test enters. */
__attribute__((noinline)) bool cosmic_prepare_main (lua_State *L, int argc, char **argv) {
  entry.argc = argc;
  entry.argv = argv;
  entry.status = 0;
  if (cosmic_store_meta(L, "main", entry.name, sizeof entry.name) && entry.name[0] != '\0') return true;
  entry.status = complain("the database names no main module", NULL);
  return false;
}

__attribute__((noinline)) int cosmic_main_status (void) { return entry.status; }

int cosmic_run_main (lua_State *L, int argc, char **argv) {
  if (cosmic_prepare_main(L, argc, argv)) cosmic_call_main(L);
  return cosmic_main_status();
}

int cosmic_runtime_entry (const struct cosmic_startup *startup, int argc,
                          char **argv) {
  cosmic_coverage_prepare();
  cosmic_profile_prepare(argc, argv);
  cosmic_process_entered();
  const char *startup_trouble = cosmic_startup_validate(startup);
  if (startup_trouble != NULL) {
    return complain(startup_trouble, NULL);
  }

  sqlite3_initialize();

  struct cosmic_artifact artifact;
  const char *adoption_error = NULL;
  if (!cosmic_startup_adopt(startup, &artifact, &adoption_error)) {
    return complain(adoption_error == NULL ? "portable startup failed" :
                                              adoption_error,
                    NULL);
  }
  cosmic_startup_test_phase(startup, COSMIC_STARTUP_TEST_ARTIFACT_ADOPTED);
  if (!cosmic_startup_test_pause(startup, &adoption_error)) {
    cosmic_artifact_close(&artifact);
    return complain(adoption_error, NULL);
  }
  cosmic_startup_test_phase(startup, COSMIC_STARTUP_TEST_STARTUP_RELEASED);
#if defined(__linux__)
  /* A policy's start holds a cosmic child to the policy and the files it
   * needs to start, this core among them; here, before any module loads,
   * the core holds itself to the policy alone, so it gives up its own `rx`.
   * The variable is read once and gone, so a program this one starts is
   * held to its own start's layer, not this one's again. */
  const char *layer = getenv(COSMIC_SANDBOX_LAYER);
  if (layer != NULL) {
    char message[PATH_MAX + 256];
    int failure = cosmic_boot_layer_apply(layer, message, sizeof message);
    unsetenv(COSMIC_SANDBOX_LAYER);
    if (failure != 0) {
      cosmic_artifact_close(&artifact);
      fprintf(stderr, "cosmic: sandbox: the layer its start handed this core: %s\n", message);
      return 125;
    }
  }
#elif defined(__APPLE__)
  /* macOS applies one profile to a process, so a policy's start leaves a
   * cosmic child's to its core: the trampoline executes the core with no
   * profile, and here, before any module loads, the core holds itself to
   * the policy's, which gives the core `r` and not `rx`, read from the
   * pipe the variable names, which the trampoline leaves it. A refusal
   * ends the core: the program never runs unconfined. */
  const char *profile = getenv(COSMIC_SEATBELT_PROFILE);
  if (profile != NULL) {
    char message[PATH_MAX + 256];
    int failure = cosmic_boot_seatbelt_apply(profile, message, sizeof message);
    unsetenv(COSMIC_SEATBELT_PROFILE);
    if (failure != 0) {
      cosmic_artifact_close(&artifact);
      fprintf(stderr, "cosmic: sandbox: the profile its start handed this core: %s\n", message);
      return 125;
    }
  }
#endif

  /* A database start runs the bare core, whose own path is its name. */
  bool carried = startup->kind == COSMIC_STARTUP_PORTABLE ||
                 startup->kind == COSMIC_STARTUP_HOST;
  char self[4096];
  if (carried) {
    if (snprintf(self, sizeof self, "%s", startup->artifact_path) >=
        (int)sizeof self) {
      cosmic_artifact_close(&artifact);
      return complain("artifact path is too long", NULL);
    }
  } else if (!cosmic_executable_path(self, sizeof self)) {
    cosmic_artifact_close(&artifact);
    return complain("cannot find my own path", NULL);
  }

  lua_State *L = cosmic_surface_open(self);
  if (L == NULL) {
    cosmic_artifact_close(&artifact);
    return complain("no memory for a Lua state", NULL);
  }

  sqlite3 *db = NULL;
  /* The database file of a `--database` start, which its connection reads
   * through until it is closed. */
  int database_fd = -1;
  if (startup->kind == COSMIC_STARTUP_DATABASE) {
    const char *trouble = NULL;
    if (!open_database(startup->database_path, startup->database_fd, &artifact, &db, &database_fd,
                       &trouble)) {
      cosmic_surface_close(L);
      cosmic_artifact_close(&artifact);
      fprintf(stderr, "cosmic: --database %s: %s\n", startup->database_path,
              trouble);
      return 2;
    }
    artifact.database_held = 1;
    artifact.database_fd = database_fd;
  } else if (startup->kind != COSMIC_STARTUP_NATIVE) {
    db = open_artifact(self, artifact.fd,
                       (int64_t)artifact.portable.database_offset,
                       (int64_t)artifact.portable.database_length);
    if (db == NULL) {
      cosmic_surface_close(L);
      cosmic_artifact_close(&artifact);
      return complain("cannot open my own database", self);
    }
    cosmic_startup_test_phase(startup, COSMIC_STARTUP_TEST_DATABASE_OPENED);
  }
  cosmic_store_install(L, db, startup->kind != COSMIC_STARTUP_NATIVE
                                  ? &artifact : NULL);
  cosmic_startup_test_phase(startup, COSMIC_STARTUP_TEST_STORE_INSTALLED);

  if (db == NULL) {
    /* No database: the tree is the only source, so this is a build
     * machine bridging into Teal. A shipped binary never gets here, and
     * everything reachable here is the tree's own trusted source, so
     * every raw module goes straight in package.preload for the
     * bridge's searcher, which does not go through the store's trust
     * check -- the wrappers are ordinary tree modules the bridge
     * compiles from source, and each still `require`s its raw half,
     * under `internal.cosmic.`, by the same name a shipped binary
     * resolves through the store's searcher instead (a plain raw value
     * by its name, the four others handed to their wrapper). */
    cosmic_store_preload_raw(L);

    if (argc >= 5 && strcmp(argv[1], "--boot") == 0) {
      int status = cosmic_boot(L, argv[2], argv[3], argc, argv);
      cosmic_surface_close(L);
      cosmic_artifact_close(&artifact);
      return status;
    }
    cosmic_surface_close(L);
    cosmic_artifact_close(&artifact);
    return complain("no database attached, and no tree to boot from", self);
  }

  cosmic_startup_test_phase(startup, COSMIC_STARTUP_TEST_MAIN_ENTERING);
  int status = cosmic_run_main(L, argc, argv);
  cosmic_startup_test_phase(startup, COSMIC_STARTUP_TEST_MAIN_RETURNED);
  cosmic_surface_finish(L);
  cosmic_startup_test_phase(startup, COSMIC_STARTUP_TEST_LUA_CLOSED);
  sqlite3_close_v2(db);
  if (database_fd >= 0) close(database_fd);
  cosmic_startup_test_phase(startup, COSMIC_STARTUP_TEST_DATABASE_CLOSED);
  cosmic_artifact_close(&artifact);
  cosmic_startup_test_phase(startup, COSMIC_STARTUP_TEST_ARTIFACT_CLOSED);
  return status;
}
