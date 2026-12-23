/*
 * The entry. A portable launch opens the database range from its retained
 * artifact descriptor. A raw core has no database and can only bridge into
 * Teal from a source tree through `--boot`.
 */

#define _DEFAULT_SOURCE /* realpath, as glibc and musl hide it under -std=c11 */
#define _DARWIN_C_SOURCE

#include <ctype.h>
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
#include "compress.h"
#include "executable.h"
#include "memory.h"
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

/* Returns what [`cosmic.errors`]'s `guidance` says beneath the uncaught
 * error at 1: the catalog's guidance for it, as lines to print, or
 * nothing. */
static int ask_guidance (lua_State *L) {
  lua_getglobal(L, "require");
  lua_pushliteral(L, "cosmic.errors");
  lua_call(L, 1, 1);
  lua_getfield(L, -1, "guidance");
  lua_pushvalue(L, 1);
  lua_call(L, 1, 1);
  return 1;
}

/* Prints the guidance [`Errors.guidance`] finds for the uncaught error on
 * top of the stack, the one policy of a report that is more than its
 * message and line, and leaves the stack as it was. The state is sound
 * after the failed call that raised it; anything that goes wrong asking
 * -- memory, a catalog that raises -- prints nothing more. */
static void print_guidance (lua_State *L) {
  int top = lua_gettop(L);
  if (!lua_checkstack(L, 2)) {
    return;
  }
  lua_pushcfunction(L, ask_guidance);
  lua_pushvalue(L, top);
  if (lua_pcall(L, 1, 1, 0) == LUA_OK && lua_type(L, -1) == LUA_TSTRING) {
    size_t len = 0;
    const char *text = lua_tolstring(L, -1, &len);
    fwrite(text, 1, len, stderr);
  }
  lua_settop(L, top);
}

static bool source_line (lua_State *L, const char *name, long line);

/* Where an uncaught error's message says it was raised, as the source
 * it names: a Lua error message opens `chunk:line: `, and a module's
 * chunk name is its import path, so the line is one of that module's
 * own Teal lines -- tl's generated Lua keeps the line numbers of the
 * Teal it came from. Prints `cosmic: at <file>:<line>: <that line>`
 * from the first database, in the store's search order, that holds the module,
 * and says whether it did. */
static bool source_position (lua_State *L, const char *message) {
  if (message == NULL) {
    return false;
  }
  const char *colon = strchr(message, ':');
  if (colon == NULL || colon == message) {
    return false;
  }
  size_t name_len = (size_t)(colon - message);
  for (size_t i = 0; i < name_len; i++) {
    unsigned char c = (unsigned char)message[i];
    if (!isalnum(c) && c != '.' && c != '_' && c != '-') {
      return false;
    }
  }
  char *after = NULL;
  long line = strtol(colon + 1, &after, 10);
  if (after == colon + 1 || line <= 0 || *after != ':') {
    return false;
  }
  char name[256];
  if (name_len >= sizeof name) {
    return false;
  }
  memcpy(name, message, name_len);
  name[name_len] = '\0';
  /* A read of one module by name, as a test that started this process is
   * told (`cosmic_store_observe`, core/store.c). */
  cosmic_store_observe(name, true);
  bool shown = source_line(L, name, line);
  cosmic_store_observe(NULL, false);
  return shown;
}

/* Prints line `line` of module `name`'s source from the first database
 * that holds it, and answers whether it printed one. */
static bool source_line (lua_State *L, const char *name, long line) {
  int count = cosmic_store_count(L);
  for (int index = 1; index <= count; index++) {
    sqlite3 *db = cosmic_store_database(L, index);
    if (db == NULL) {
      continue;
    }
    sqlite3_stmt *stmt = NULL;
    const char *sql = "SELECT file, source FROM main.modules WHERE path = ?1";
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) != SQLITE_OK) {
      continue;
    }
    sqlite3_bind_text(stmt, 1, name, -1, SQLITE_STATIC);
    bool owned = false;
    bool found = false;
    unsigned char *source = NULL;
    if (sqlite3_step(stmt) == SQLITE_ROW) {
      owned = true;
      const char *file = (const char *)sqlite3_column_text(stmt, 0);
      /* The build stores source deflated ([`internal.build.writer`]). A row that
       * will not inflate prints no line rather than a wrong one. */
      const void *stream = sqlite3_column_blob(stmt, 1);
      size_t stream_len = (size_t)sqlite3_column_bytes(stmt, 1);
      size_t source_len = 0;
      if (stream != NULL &&
          cosmic_inflate_raw(stream, stream_len,
                             /* the store's own limit: no more than the
                              * database holds as one value */
                             (size_t)sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1),
                             &source, &source_len) != NULL) {
        source = NULL;
      }
      const char *p = source == NULL ? "" : (const char *)source;
      for (long at = 1; at < line && *p != '\0'; at++) {
        const char *nl = strchr(p, '\n');
        p = nl == NULL ? p + strlen(p) : nl + 1;
      }
      const char *nl = strchr(p, '\n');
      size_t len = nl == NULL ? strlen(p) : (size_t)(nl - p);
      while (len > 0 && (*p == ' ' || *p == '\t')) {
        p++;
        len--;
      }
      if (len > 0) {
        fprintf(stderr, "cosmic: at %s:%ld: %.*s\n", file == NULL ? name : file,
                line, (int)len, p);
        found = true;
      }
    }
    cosmic_free(source);
    sqlite3_finalize(stmt);
    if (owned) {
      return found;
    }
  }
  return false;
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

/* An uncaught error: its message, then where in the Teal source it was
 * raised, then the guidance the catalog holds for it. An error object
 * that is a value with a `__tostring` is reported by the text that
 * `__tostring` returns, or by the error it raised. */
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
  source_position(L, message);
  if (message != NULL) {
    print_guidance(L);
  }
  return 1;
}

/* What the entry hands the Lua side of running main, through one light
 * userdata, which pushing never allocates: everything it needs, and the
 * exit status it sets. */
struct entry {
  const char *main_name;
  int argc;
  char **argv;
  int status;
};

/* Requires the main module, whose top level gets the words after the
 * program's name as its `...`, calls what it returns with the command line
 * as a table whose slot 0 is the program's own name, and stores the
 * exit status that call returned (`cosmic_tostatus`) in `entry->status`,
 * refusing one that is not. Every step here can raise -- building the
 * command line on memory, if on nothing else -- so it runs under
 * lua_pcall, and a raise is an uncaught error like any other. */
static int enter_main (lua_State *L) {
  struct entry *entry = lua_touserdata(L, 1);
  lua_createtable(L, entry->argc, 1);
  for (int i = 0; i < entry->argc; i++) {
    lua_pushstring(L, entry->argv[i]);
    lua_seti(L, -2, i);
  }
  lua_pushcfunction(L, cosmic_store_give_words);
  lua_pushstring(L, entry->main_name);
  lua_pushvalue(L, -3);
  lua_call(L, 2, 0);
  lua_getglobal(L, "require");
  lua_pushstring(L, entry->main_name);
  lua_call(L, 1, 1);
  if (!lua_isfunction(L, -1)) {
    entry->status =
        complain("the main module is not a function", entry->main_name);
    return 0;
  }
  lua_insert(L, -2);
  lua_call(L, 1, 1);
  int status = cosmic_tostatus(L, -1);
  if (status < 0) {
    complain("the main function returned no exit status from 0 to 255",
             entry->main_name);
    status = 2;
  }
  entry->status = status;
  return 0;
}

/* Runs the main module the build recorded. */
static int run_main (lua_State *L, int argc, char **argv) {
  char main_name[256];
  if (!cosmic_store_meta(L, "main", main_name, sizeof main_name) ||
      main_name[0] == '\0') {
    return complain("the database names no main module", NULL);
  }

  struct entry entry = {main_name, argc, argv, 0};
  lua_pushcfunction(L, enter_main);
  lua_pushlightuserdata(L, &entry);
  if (lua_pcall(L, 1, 0, 0) != LUA_OK) {
    return failed(L);
  }
  return entry.status;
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
  cosmic_store_open_raw(L);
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
  int status = run_main(L, argc, argv);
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
