/* The wasm core's `main`: a program is the wasm module with its database
 * in linear memory, or a bare core told to read one,
 *
 *     cosmic-core.wasm --database FILE [program args]
 *
 * as every other core takes it. There is no launcher, no artifact and no
 * descriptor to hold: SQLite reads the bytes where they lie, in the
 * memory or in the file. */

#include "compat.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "lauxlib.h"
#include "leases.h"
#include "sqlite3.h"
#include "process.h"
#include "portable.h"
#include "startup.h"
#include "store.h"
#include "surface.h"
#include "wait.h"

/* The program this module carries: none in a bare core. A program's
 * writer (internal/build/wasm_program.tl) adds the database as a data
 * segment past the core's own memory, and a second segment over this
 * record, whose address the module exports by its name. Volatile, as the
 * compiler sees nothing write it. */
struct cosmic_wasm_carried {
  unsigned char *database;
  size_t length;
};
extern volatile struct cosmic_wasm_carried cosmic_wasm_program;
volatile struct cosmic_wasm_carried cosmic_wasm_program;

static int complain (const char *what, const char *path) {
  if (path == NULL) fprintf(stderr, "cosmic: %s\n", what);
  else fprintf(stderr, "cosmic: %s: %s\n", path, what);
  return 2;
}

/* Opens `program`'s bytes as a database, read where they lie, or NULL. */
static sqlite3 *open_carried (const struct cosmic_wasm_carried *program) {
  sqlite3 *db = NULL;
  sqlite3_int64 length = (sqlite3_int64)program->length;
  if (sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE, NULL) == SQLITE_OK &&
      sqlite3_deserialize(db, "main", program->database, length, length, SQLITE_DESERIALIZE_READONLY) == SQLITE_OK) {
    return db;
  }
  sqlite3_close_v2(db);
  return NULL;
}

/* Opens the file at `path` as a database that nothing changes while the
 * program runs, so SQLite reads each page when it is asked for: a host may
 * fetch the file's bytes as they are read. */
static sqlite3 *open_file (const char *path) {
  sqlite3 *db = NULL;
  sqlite3_str *text = sqlite3_str_new(NULL);
  /* An absolute path follows an empty host, so that `//` begins none. */
  sqlite3_str_appendall(text, path[0] == '/' ? "file://" : "file:");
  for (; *path != '\0'; path++) {
    if (strchr("%?#", *path) == NULL) sqlite3_str_appendchar(text, 1, *path);
    else sqlite3_str_appendf(text, "%%%02X", (unsigned char)*path);
  }
  sqlite3_str_appendall(text, "?immutable=1");
  char *uri = sqlite3_str_finish(text);
  int opened = uri == NULL ? SQLITE_NOMEM
                           : sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, NULL);
  sqlite3_free(uri);
  if (opened == SQLITE_OK) return db;
  sqlite3_close_v2(db);
  return NULL;
}

/* The running program: its state, the coroutine its main function runs in
 * where the host gives the thread back, and what it reads. */
static struct {
  lua_State *L;
  lua_State *thread;
  sqlite3 *db;
  /* What it was told to run, where a file names it: the host starts it
   * again, or another like it, by that name. */
  struct cosmic_artifact file;
} running;

/* What a host of a page reads where the program waits: descriptors as
 * poll(2) takes them, or none, and how long at most, -1 for no limit. */
struct cosmic_wasm_wait {
  struct pollfd *fds;
  size_t count;
  int64_t timeout_ns;
};
extern volatile struct cosmic_wasm_wait cosmic_wasm_waiting;
volatile struct cosmic_wasm_wait cosmic_wasm_waiting;

/* Whether the host started the program by [`cosmic_wasm_start`], whether the
 * coroutine yielded for a wait, and when it last went on. */
static bool hosted, parked;
static int64_t resumed_ms;

static int64_t now_ms (void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/* How long a program that only asks what is ready may hold the thread:
 * what it asks about changes only while the page has it. */
#define HELD_MS 5

/* Returns whether the host is a page's, which cannot wait for a descriptor
 * while the program holds its thread. The native host answers `native:` with
 * EEXIST, as internal/cosmic/page_stream.tl reads it. */
static bool in_page (void) {
  static int known = -1;
  if (known < 0) {
    int kept = errno, fd = open("/dev/url/native:", O_RDWR | O_NONBLOCK);
    known = !(fd < 0 && errno == EEXIST);
    if (fd >= 0) close(fd);
    errno = kept;
  }
  return known == 1;
}

bool cosmic_wait_parks (lua_State *L, struct pollfd *fds, nfds_t count, int64_t timeout_ns) {
  if (!hosted) return false;
  if (timeout_ns == 0 && now_ms() - resumed_ms < HELD_MS) return false;
  if (L == running.thread && lua_isyieldable(L)) {
    cosmic_wasm_waiting.fds = fds;
    cosmic_wasm_waiting.count = count;
    cosmic_wasm_waiting.timeout_ns = timeout_ns;
    parked = true;
    return true;
  }
  /* In a page the clock goes on while the thread is held, but no descriptor
   * does: a host pauses a sleep at most (core/wasm/host.mjs). The native host
   * gives each program a thread of its own, so a wait holds only that one. */
  if (timeout_ns != 0 && count > 0 && in_page() && poll(fds, count, 0) == 0)
    luaL_error(L, "a program in a page can wait for a descriptor in its main function or in a task of `cosmic.poll`, "
                  "not in another coroutine or under a call of C");
  return false;
}

static int finish (int status) {
  cosmic_surface_finish(running.L);
  sqlite3_close_v2(running.db);
  fflush(NULL);
  return status;
}

/* Runs the program until it ends, and returns its exit status, or until it
 * waits, and returns -1. */
static int go_on (void) {
  int results = 0;
  resumed_ms = now_ms();
  int status = lua_resume(running.thread, running.L, 0, &results);
  if (status == LUA_YIELD && parked) {
    parked = false;
    fflush(NULL);
    return -1;
  }
  if (status == LUA_OK) return finish(cosmic_main_status());
  if (status == LUA_YIELD) return finish(complain("attempt to yield from outside a coroutine", NULL));
  return finish(complain(lua_type(running.thread, -1) == LUA_TSTRING ? lua_tostring(running.thread, -1) : "failed", NULL));
}

int main (int argc, char **argv) {
  struct cosmic_wasm_carried program = { cosmic_wasm_program.database, cosmic_wasm_program.length };
  const char *path = NULL;
  if (program.length == 0) {
    if (argc < 3 || strcmp(argv[1], "--database") != 0)
      return complain("this core carries no program: run it with --database FILE", NULL);
    path = argv[2];
    argv[2] = argv[0];
    argc -= 2;
    argv += 2;
  }
  sqlite3_initialize();
  cosmic_wasm_lease_locks();
  running.L = cosmic_surface_open(argc > 0 ? argv[0] : "cosmic");
  running.db = running.L == NULL ? NULL : path == NULL ? open_carried(&program) : open_file(path);
  if (running.db == NULL || sqlite3_exec(running.db, "SELECT 1 FROM meta LIMIT 1", NULL, NULL, NULL) != SQLITE_OK) {
    bool closed = running.db == NULL;
    sqlite3_close_v2(running.db);
    if (running.L == NULL) return complain("no memory for a Lua state", NULL);
    return complain(closed && path != NULL ? "cannot read it" : "it is not a cosmic database", path);
  }
  /* A host has no working directory to hand over but by name. One that hands
   * over its own environment may name a directory the program has not: it
   * then works in "/", as without a name. */
  const char *here = getenv("PWD");
  if (here != NULL) (void)chdir(here);
  cosmic_process_entered();
  bool named = path != NULL && cosmic_wasm_adopt(path, &running.file);
  cosmic_store_install(running.L, running.db, named ? &running.file : NULL);
  if (!hosted) return finish(cosmic_run_main(running.L, argc, argv));
  if (!cosmic_prepare_main(running.L, argc, argv)) return finish(cosmic_main_status());
  running.thread = lua_newthread(running.L);
  cosmic_surface_set_main(running.thread);
  lua_pushcfunction(running.thread, cosmic_call_main);
  return go_on();
}

/* What wasi-libc's `_start` calls: the constructors, and `main` with the
 * words the host has for it. */
void __wasm_call_ctors (void);
int __main_void (void);

/* A host whose thread must be given back calls these two in place of
 * `_start`: each returns the exit status of a program that has ended, or -1
 * for one that waits as the record `cosmic_wasm_waiting` says. The host then resumes
 * it once a descriptor is ready or the time has passed; sooner does no harm. */
int cosmic_wasm_start (void);
int cosmic_wasm_start (void) {
  __wasm_call_ctors();
  hosted = true;
  return __main_void();
}

int cosmic_wasm_resume (void);
int cosmic_wasm_resume (void) { return go_on(); }
