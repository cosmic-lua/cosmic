#define _POSIX_C_SOURCE 200809L
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#else
#define _GNU_SOURCE
#endif

#include "coverage.h"
#include "store.h"

#include <fcntl.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if !defined(__wasm__)
#include <sys/mman.h>
#include <sys/resource.h>
#endif
#include <sys/stat.h>
#include <unistd.h>

#include "check.h"
#include "hook.h"
#include "meta.h"
#include "profile.h"
#include "retry.h"
#include "surface.h"
#include "lauxlib.h"
#include "lapi.h"
/* setsvalue2s checks the string is live when Lua is built with its own
 * assertions (LUAI_ASSERT), and that check is lgc.h's isdead. */
#include "lgc.h"
#include "lstate.h"

#define SOURCE_BUCKETS 256
#define PAGE_BITS 4096

typedef struct HitPage {
  struct HitPage *next;
  unsigned index;
  uint64_t bits[PAGE_BITS / 64];
} HitPage;

typedef struct HitSource {
  struct HitSource *next;
  TString *source;
  HitPage *pages;
  HitPage *last_page;
} HitSource;

typedef struct Collector {
  HitSource *buckets[SOURCE_BUCKETS];
  HitSource *last_source;
  int active;
  /* Collecting since the state was made, for the first `start` to keep. */
  int from_startup;
  /* VM instructions `budget` allows before it raises, or 0 when unarmed.
   * It shares the one hook slot with collection, so both are always
   * installed together ([`install_hook`]). */
  int budget;
} Collector;

static char collector_key;

/* What a spent `budget` raises, exactly: a caught value equal to it is
 * the budget's, never a program's own error. */
#define BUDGET_MESSAGE "instruction budget exceeded"

/* The collector's uservalue: the source strings it roots. */
#define ROOTED 1

/* Installed before any Lua code runs (cosmic_surface_open). Lua copies the
 * main thread's extraspace into new coroutines. Keep this userdata rooted and
 * at a stable address for the entire state's lifetime, across all sessions. */
_Static_assert(LUA_EXTRASPACE >= sizeof(Collector *), "coverage needs a pointer");

static Collector *current_collector (lua_State *L) {
  Collector *collector;
  memcpy(&collector, lua_getextraspace(L), sizeof(collector));
  return collector;
}

static void collector_clear (Collector *collector) {
  collector->active = 0;
  for (unsigned i = 0; i < SOURCE_BUCKETS; i++) {
    HitSource *source = collector->buckets[i];
    while (source) {
      HitSource *next = source->next;
      HitPage *page = source->pages;
      while (page) {
        HitPage *next_page = page->next;
        free(page);
        page = next_page;
      }
      free(source);
      source = next;
    }
    collector->buckets[i] = NULL;
  }
  collector->last_source = NULL;
}

static int collector_gc (lua_State *L) {
  collector_clear(lua_touserdata(L, 1));
  return 0;
}

/* Which blocks' lines [`native_collect`] adds: every one, or those hit since
 * the window opened. */
enum native_want { NATIVE_ALL, NATIVE_HIT };

/* The core's own C, observed through clang's sancov: every basic block of
 * the files built with COSMIC_NATIVE_COVERAGE owns one flag byte, which the
 * block's own code sets as it runs, with no call. The flags and the table
 * saying which line each block begins on are both indexed by block, in link
 * order: core/coverage_map.zig reads a first link's debug information and
 * writes the table, and the second link carries it. No runtime work happens
 * per block, so collection is simply clearing the flags when a window opens
 * and reading them when it is read. */
#ifdef COSMIC_NATIVE_COVERAGE
#include <stdbool.h>

void __sanitizer_cov_bool_flag_init (bool *start, bool *stop);
void __sanitizer_cov_pcs_init (const uintptr_t *start, const uintptr_t *stop);

/* The first link carries an empty table (core/coverage_map_empty.c), and
 * is only ever read, never run. */
extern const uint32_t cosmic_native_coverage_blocks;
extern const char *const cosmic_native_coverage_paths[];
extern const uint16_t cosmic_native_coverage_path[];
extern const uint32_t cosmic_native_coverage_line[];
extern const uint8_t cosmic_native_coverage_entry[];
extern const char *const cosmic_native_coverage_function[];

static bool *native_flags;
static size_t native_count;

/* Every instrumented object's constructor calls this with the same, whole
 * section; on a later call it is the same range again. */
void __sanitizer_cov_bool_flag_init (bool *start, bool *stop) {
  native_flags = start;
  native_count = (size_t)(stop - start);
}

/* The PC table is only ever read from the file, by the map generator. */
void __sanitizer_cov_pcs_init (const uintptr_t *start, const uintptr_t *stop) {
  (void)start;
  (void)stop;
}

/* A table from another link would put hits on the wrong lines, so a
 * mismatch is an error rather than an empty result. */
static int native_ready (lua_State *L) {
  if (!native_flags) return 0;
  if (cosmic_native_coverage_blocks != native_count) {
    return luaL_error(L, "coverage: the core's block table does not match its %d blocks",
                      (int)native_count);
  }
  return 1;
}

/* The flags start clear and count from the process's first instruction, so
 * the first window keeps what ran before it opened -- startup, which no
 * window could otherwise see. Every later window starts empty. */
static int native_opened;

/* Every block a process that reports to a test has hit, across the
 * windows it opens itself (a nested test run's): allocated only then. */
static bool *native_ever;

static void native_open (void) {
  if (native_opened++ && native_flags) {
    if (native_ever) {
      for (size_t block = 0; block < native_count; block++) native_ever[block] |= native_flags[block];
    }
    memset(native_flags, 0, native_count);
  }
}

/* Adds to the {path: {line: true}} table at `hits` the line of every mapped
 * block `want` names. */
static void native_collect (lua_State *L, int hits, enum native_want want) {
  if (!native_ready(L)) return;
  for (size_t block = 0; block < native_count; block++) {
    uint16_t path = cosmic_native_coverage_path[block];
    if (path == UINT16_MAX) continue;
    if (want == NATIVE_HIT && !native_flags[block]) continue;
    const char *name = cosmic_native_coverage_paths[path];
    lua_getfield(L, hits, name);
    if (lua_isnil(L, -1)) {
      lua_pop(L, 1);
      lua_newtable(L);
      lua_pushvalue(L, -1);
      lua_setfield(L, hits, name);
    }
    lua_pushboolean(L, 1);
    lua_rawseti(L, -2, (lua_Integer)cosmic_native_coverage_line[block]);
    lua_pop(L, 1);
  }
}
#else
static void native_open (void) {}
static void native_collect (lua_State *L, int hits, enum native_want want) {
  (void)L;
  (void)hits;
  (void)want;
}
#endif

/* A process a test starts reports the C it ran to a directory that test's
 * worker names, so it counts for the test (internal/build/test_worker.tl). The
 * directory travels as COSMIC_COVERAGE_CHILDREN in every environment the
 * core starts a process with, whatever environment the program gave it.
 * It is taken out of this process's own environment before any Lua runs,
 * so a program never sees it and a verdict's key never holds it.
 *
 * The value carries the signature of the core that named the directory
 * (`signature`), and a process reports only where that is its own. Another
 * core -- the pinned release bin/zig runs, which a test starts and which
 * passes the variable on -- would report lines of another build's C under
 * the same paths, crediting this build's functions with lines they do not
 * have.
 *
 * Between the two is the name of a file of that directory, which the
 * process that starts another makes for it ahead ([`expect_reads`]) and the
 * one started takes to tell what it reads of its program
 * ([`open_loads`]), or `-` where it made none. The file has its header
 * alone until then, which the test reads as a read of every module: so a
 * process that never tells -- another program, or one its sandbox keeps
 * from the directory and that is handed no descriptor of the file -- is
 * never taken for one that read nothing.
 * It is `=` where the program that starts it named the variable empty: that
 * program takes what the process read into its own account another way, as
 * `cosmic test` takes a worker's from its report (internal/build/test_key.tl's
 * `judge`), so the process tells none of it here. */
#define CHILDREN_NAME "COSMIC_COVERAGE_CHILDREN"
#define SIGNATURE_SIZE 16
#define NO_FILE "-"
#define VOUCHED "="
/* Between the file's name and the number of a descriptor of it, where the
 * process is handed one (core/coverage.h's struct cosmic_told). */
#define HANDED_AT '@'
/* What a file of reads starts with, and its size: room for the names of
 * most of the modules, and a process that reads more is told as one that
 * read every module. */
#define LOADS_HEADER "loads\n"
#define LOADS_ROOM ((size_t)128 * 1024)
/* The signature and the directory the processes this one starts are given, or NULL. */
static char children_signature[SIGNATURE_SIZE + 1];
static char *children_directory;
static int reports;          /* this process is one a test started */
/* Where it tells the test what it read of its program
 * ([`open_loads`]): the directory it was started with, which a
 * process that gathers its own children's reports does not change. */
static char *observed_directory;

/* This core's block map, hashed (FNV-1a, 64 bits) to SIGNATURE_SIZE hex
 * digits: its block count, and each block's path and line. The same
 * build's cores agree, and another's all but never. */
static const char *signature (void) {
  static char text[SIGNATURE_SIZE + 1];
  if (text[0] != '\0') return text;
  uint64_t hash = 14695981039346656037ULL;
#define MIX(byte) (hash = (hash ^ (uint8_t)(byte)) * 1099511628211ULL)
#ifdef COSMIC_NATIVE_COVERAGE
  for (uint32_t block = 0; block < cosmic_native_coverage_blocks; block++) {
    uint16_t file = cosmic_native_coverage_path[block];
    uint32_t line = cosmic_native_coverage_line[block];
    for (int shift = 0; shift < 32; shift += 8) MIX(line >> shift);
    if (file == UINT16_MAX) continue;
    for (const char *at = cosmic_native_coverage_paths[file]; *at != '\0'; at++) MIX(*at);
  }
#endif
#undef MIX
  snprintf(text, sizeof text, "%016llx", (unsigned long long)hash);
  return text;
}

/* Names `directory`, behind `named_by`, the signature of the core that named
 * it, for the processes this one starts. */
static int set_children_value (const char *named_by, const char *directory) {
  char *kept = strdup(directory);
  if (!kept) return 0;
  free(children_directory);
  children_directory = kept;
  snprintf(children_signature, sizeof children_signature, "%s", named_by);
  return 1;
}

/* Whether `envp` has an entry of the variable `entry` (`NAME=value`)
 * names. */
static int has_entry (char **envp, const char *entry) {
  const char *equals = strchr(entry, '=');
  size_t name = equals ? (size_t)(equals - entry) + 1 : strlen(entry);
  for (size_t i = 0; envp[i]; i++) {
    if (strncmp(envp[i], entry, name) == 0) return 1;
  }
  return 0;
}

/* Whether `envp` names COSMIC_PROFILE: a directory, or "" for none. */
static bool names_profile (char **envp) {
  static const char name[] = "COSMIC_PROFILE=";
  for (size_t i = 0; envp[i]; i++) {
    if (strncmp(envp[i], name, sizeof name - 1) == 0) return true;
  }
  return false;
}

/* Makes a file in `directory` for what a process reads of its program, with
 * its header alone, and writes its path to `path`; false where it cannot. */
static bool make_loads (const char *directory, char path[static COSMIC_LOADS_PATH]) {
#if defined(__wasm__)
  (void)directory; /* no file is mapped there */
  (void)path;
  return false;
#else
  /* A file past this process's own limit would end it with SIGXFSZ. */
  struct rlimit limit;
  if (getrlimit(RLIMIT_FSIZE, &limit) != 0 || limit.rlim_cur < LOADS_ROOM) return false;
  static atomic_uint made; /* a process makes one for each it starts */
  int length = snprintf(path, COSMIC_LOADS_PATH, "%s/%ld.%u.loads.XXXXXX", directory,
                        (long)getpid(), atomic_fetch_add(&made, 1));
  if (length < 0 || length >= COSMIC_LOADS_PATH) return false;
  int fd = mkostemp(path, O_CLOEXEC);
  if (fd < 0) return false;
  /* Written whole, not made with a hole: a page the disk has no room for
   * when the process first writes it would end that process with SIGBUS. */
  char page[4096] = LOADS_HEADER;
  bool ok = true;
  for (size_t at = 0; ok && at < LOADS_ROOM; at += sizeof page) {
    ok = cosmic_write_whole(fd, page, sizeof page) == 0;
    if (at == 0) memset(page, 0, sizeof LOADS_HEADER);
  }
  close(fd);
  if (!ok) (void)unlink(path);
  return ok;
#endif
}

/* Makes the file a process about to be started tells its reads in
 * ([`make_loads`]). Where there can be none, what it reads would be told
 * nowhere, so this process tells a read of every module itself. */
static bool expect_reads (const char *directory, char path[static COSMIC_LOADS_PATH]) {
  if (make_loads(directory, path)) return true;
  path[0] = '\0';
  cosmic_store_observe_all("a process it started had no file to tell its reads in");
  return false;
}

/* The index in `envp` of an empty entry of the variable, or of its end. */
static size_t vouched_entry (char **envp) {
  size_t at = 0;
  while (envp[at] && strcmp(envp[at], CHILDREN_NAME "=") != 0) at++;
  return at;
}

/* Set once this process starts processes whose reads it is to take into
 * its own account: until it ends, or becomes another program, what it
 * told is not all it has to tell. */
static bool gathering;

static void gathers (void) {
  if (gathering) return;
  gathering = true;
  cosmic_coverage_tell("gathers", NULL);
}

bool cosmic_coverage_gathered (void) {
  return children_directory != NULL;
}

bool cosmic_coverage_vouched (char **envp) {
  return envp[vouched_entry(envp)] != NULL;
}

char **cosmic_coverage_environment (char **envp, struct cosmic_told *told) {
  told->fd = -1;
  told->path[0] = '\0';
  char *const *profile = NULL;
  size_t profiled = cosmic_profile_entries(&profile);
  size_t vouched = vouched_entry(envp);
  bool telling = children_directory && (envp[vouched] || !has_entry(envp, CHILDREN_NAME "="));
  if (children_directory && !telling)
    cosmic_store_observe_all("a process it started was told to tell its reads elsewhere");
  if (!telling && profiled == 0) return envp;
  size_t count = 0;
  for (; envp[count]; count++) {}
  const char *file = NO_FILE;
  char handed[16] = ""; /* the number it is handed the file's descriptor at */
  if (envp[vouched]) gathers();
  if (telling && envp[vouched])
    file = VOUCHED;
  else if (telling && expect_reads(children_directory, told->path)) {
    file = strrchr(told->path, '/') + 1;
    if (told->at >= 0) told->fd = open(told->path, O_RDWR | O_CLOEXEC);
    if (told->fd >= 0) snprintf(handed, sizeof handed, "%c%d", HANDED_AT, told->at);
  }
  /* The entry of the variable is in the array's own block, past its end, so
   * one free takes both. */
  size_t entry_size = telling ? sizeof CHILDREN_NAME + SIGNATURE_SIZE + strlen(file) + strlen(handed) + strlen(children_directory) + 3 : 0;
  size_t slots = count + 2 + profiled;
  char **given = malloc(slots * sizeof *given + entry_size);
  if (!given) {
    if (told->fd >= 0) close(told->fd);
    told->fd = -1;
    /* The child goes unreported rather than unstarted. */
    if (telling) cosmic_store_observe_all("a process it started was not told where to tell its reads");
    return envp;
  }
  memcpy(given, envp, count * sizeof *given);
  size_t at = count;
  if (telling) {
    char *entry = (char *)(given + slots);
    snprintf(entry, entry_size, "%s=%s:%s%s:%s", CHILDREN_NAME, children_signature, file, handed, children_directory);
    given[envp[vouched] ? vouched : at++] = entry;
  }
  /* A profile's variables the child's own environment leaves out: the
   * child profiles itself into the same directory, or on the same relay
   * where spawn hands it on (core/spawn.c). One it sets wins, and a
   * COSMIC_PROFILE it names, a directory or "" for none, wins over a
   * relay. */
  static const char relay_name[] = "COSMIC_PROFILE_FD=";
  bool own_profile = names_profile(envp);
  bool relayed = cosmic_profile_relay() >= 0;
  for (size_t i = 0; i < profiled; i++) {
    bool relay_entry = strncmp(profile[i], relay_name, sizeof relay_name - 1) == 0;
    if (!has_entry(envp, profile[i]) && !(relayed && own_profile && relay_entry)) given[at++] = profile[i];
  }
  if (at == count && !telling) {
    free(given);
    return envp;
  }
  given[at] = NULL;
  return given;
}

/* The file this process tells the test that started it what it read of
 * its program in, made with its header alone before it started, and the
 * process it is of. It is mapped as the process starts ([`open_loads`]),
 * and each read is written there before anything is done with it
 * ([`cosmic_coverage_tell`]), as a line: `live` first, once what was read
 * before the file was mapped is told; then `module NAME` and `all WHY`. So
 * a process that is killed, that holds itself from its files, or that
 * closes every descriptor has told all it read, with no call of the
 * system's. One that takes what its own processes read into its account
 * (`gathers`) has told nothing of them until it ends (`end`). A file
 * with neither `live` nor, after a `gathers`, an `end`, or whose last line
 * is not whole, is a read of every module to the test
 * (internal/build/test_worker.tl's `child_loads`). */
static char observed_path[COSMIC_LOADS_PATH];
static pid_t observed_pid;
static char *told_text;  /* the mapping, or NULL */
static size_t told_used;

/* The line of a process whose file has no room for what it read, which
 * the last bytes of the file are kept for. */
static const char crowded[] = "all it read more names than its report has room for\n";

/* Writes `text` after what is told, and its length after it is whole. */
static void tell_bytes (const char *text, size_t length) {
  memcpy(told_text + told_used, text, length);
  told_used += length;
}

void cosmic_coverage_tell (const char *what, const char *name) {
  if (!told_text || told_used == LOADS_ROOM) return;
  size_t length = strlen(what), named = name ? strlen(name) + 1 : 0;
  /* The last byte stays 0. */
  size_t room = LOADS_ROOM - sizeof crowded - told_used;
  if (length + named + 1 > room) {
    tell_bytes(crowded, sizeof crowded - 1);
    told_used = LOADS_ROOM;
    return;
  }
  tell_bytes(what, length);
  if (name) {
    tell_bytes(" ", 1);
    tell_bytes(name, named - 1);
  }
  tell_bytes("\n", 1);
}

static void close_loads (void) {
#if !defined(__wasm__)
  if (told_text) (void)munmap(told_text, LOADS_ROOM);
#endif
  told_text = NULL;
}

/* Maps the file this process tells its reads in, by the descriptor of it
 * `handed`, which it closes, or its path where that is -1, and tells the
 * reads it has made. Where it cannot, the file keeps its header alone. */
static void open_loads (int handed) {
  close_loads();
#if defined(__wasm__)
  (void)handed;
#else
  if (observed_path[0] == '\0') {
    if (handed >= 0) close(handed);
    return;
  }
  int fd = handed >= 0 ? handed : open(observed_path, O_RDWR | O_CLOEXEC);
  if (fd < 0) return;
  struct stat st;
  void *mapped = MAP_FAILED;
  if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size == LOADS_ROOM)
    mapped = mmap(NULL, LOADS_ROOM, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  close(fd);
  if (mapped == MAP_FAILED) return;
  told_text = mapped;
  told_used = sizeof LOADS_HEADER - 1;
  cosmic_store_tell_observed();
  cosmic_coverage_tell("live", NULL);
#endif
}

/* What a fork's child tells its reads in, made before the fork, while a
 * failure can still be told by this process. */
static char forked_path[COSMIC_LOADS_PATH];

/* Where a copy of this process tells its reads: with the processes it
 * starts, once it gathers their reports itself, else where it tells its own. */
static const char *copies_directory (void) {
  return cosmic_store_unfolded ? children_directory : observed_directory;
}

void cosmic_coverage_before_fork (void) {
  forked_path[0] = '\0';
  const char *directory = copies_directory();
  if (directory) (void)expect_reads(directory, forked_path);
}

void cosmic_coverage_forked (pid_t pid) {
  if (pid < 0 && forked_path[0] != '\0') (void)unlink(forked_path);
  const char *directory = copies_directory();
  if (pid != 0 || !directory) return;
  if (observed_directory != directory) {
    /* It gathers no reports: its parent does. */
    observed_directory = strdup(directory);
    cosmic_store_unfolded = false;
  }
  memcpy(observed_path, forked_path, sizeof observed_path);
  observed_pid = getpid();
  /* The mapping is its parent's until here. What the parent read before the
   * fork is told again, since the copy has it loaded. */
  gathering = false;
  open_loads(-1);
}

/* Has the exit tell the C that ran, and that what was read is all told. */
static void tell_at_exit (void) {
  static bool told;
  if (told) return;
  told = true;
  atexit(cosmic_coverage_report);
}

/* Names `directory` for the processes this one starts, behind this
 * core's signature. */
static int set_children (const char *directory) {
  /* A process that gathers its own processes' reports keeps what they
   * read from a test that started it, until it takes them into its own. */
  if (cosmic_store_unfolded && children_directory && strcmp(children_directory, directory) != 0)
    cosmic_store_observe_all("it had its processes tell their reads in another directory than it gathers");
  cosmic_store_unfolded = true;
  gathers();
  /* A copy (a fork) that gathers them where it was to tell its own reads
   * reports those itself, as its parent did. */
  if (observed_directory && observed_pid == getpid() && observed_path[0] != '\0' &&
      strcmp(observed_directory, directory) == 0) {
    close_loads();
    (void)unlink(observed_path);
    observed_path[0] = '\0';
    free(observed_directory);
    observed_directory = NULL;
  }
  tell_at_exit();
  return set_children_value(signature(), directory);
}

void cosmic_coverage_went_on (void) {
  if (gathering) cosmic_coverage_tell("gathers", NULL);
}

void cosmic_coverage_report (void) {
  /* That it took its processes' reads into its own account, whatever the core. */
  if (told_text && gathering && observed_pid == getpid()) {
    cosmic_store_check_folded();
    cosmic_coverage_tell("end", NULL);
  }
#ifdef COSMIC_NATIVE_COVERAGE
  static unsigned reported; /* a process can report more than once: before a failed execve */
  if (!reports || !native_flags || cosmic_native_coverage_blocks != native_count) return;
  /* A name no other report takes: the pid alone is not one, since every
   * process a sandbox starts in a pid namespace of its own is pid 2
   * there (core/sandbox_root.c's `start_unveiled`). */
  char path[4096];
  int length = snprintf(path, sizeof path, "%s/%ld.%u.XXXXXX",
                        children_directory,
                        (long)getpid(), reported++);
  if (length < 0 || (size_t)length >= sizeof path) return;
  int fd = mkostemp(path, O_CLOEXEC);
  if (fd < 0) return;
  /* One "path TAB line" per hit block; a line hit twice is read once. */
  char buffer[8192];
  size_t used = 0;
  for (size_t block = 0; block <= native_count; block++) {
    int last = block == native_count;
    if (!last) {
      uint16_t file = cosmic_native_coverage_path[block];
      int hit = native_flags[block] || (native_ever && native_ever[block]);
      if (file == UINT16_MAX || !hit) continue;
      int wrote = snprintf(buffer + used, sizeof buffer - used, "%s\t%u\n",
                           cosmic_native_coverage_paths[file],
                           (unsigned)cosmic_native_coverage_line[block]);
      if (wrote < 0) break;
      if ((size_t)wrote < sizeof buffer - used) {
        used += (size_t)wrote;
        continue;
      }
      if (used == 0) {
        /* A line longer than the whole buffer: written on its own, so a
         * flush that frees no room does not repeat forever. */
        if (dprintf(fd, "%s\t%u\n", cosmic_native_coverage_paths[file],
                    (unsigned)cosmic_native_coverage_line[block]) < 0) {
          close(fd);
          return;
        }
        continue;
      }
      block--; /* did not fit: flush, then write this block again */
    }
    for (size_t at = 0; at < used;) {
      ssize_t written = write(fd, buffer + at, used - at);
      if (written <= 0) {
        close(fd);
        return;
      }
      at += (size_t)written;
    }
    used = 0;
  }
  close(fd);
#endif
}

static void install_hook (lua_State *L, Collector *collector);

/* The budget ran out: disarm it before raising, so nothing the unwinding
 * runs is counted against it again. A coroutine made while it was armed
 * keeps its inherited count after a disarm, until its next count event takes
 * it away (core/hook.c's `dispatch`). */
void cosmic_coverage_count (lua_State *L) {
  Collector *collector = current_collector(L);
  if (!collector || collector->budget == 0) return;
  collector->budget = 0;
  install_hook(L, collector);
  lua_pushliteral(L, BUDGET_MESSAGE);
  lua_error(L);
}

/* The line a function with no line information (a pure store's import,
 * numbered by instruction: internal/build/lua_tail.tl's `numbered`) counts its
 * instruction `pc` on: the ordinal of the instruction in its chunk, past
 * ORDINAL_BASE, which internal/build/lua_tail.tl's `ordinal_base` names too. A
 * numbered function but the chunk's own is defined on the ordinal before
 * its first instruction; the chunk's own, on line 0, starts the count. */
#define ORDINAL_BASE (1u << 24)

/* What Lua tells of each instruction a function with no line information
 * is about to run, declared here since the core's C is read against the
 * unpatched tree: patch/lua/11-instruction-coverage-defined.txt defines
 * it, and this declaration must match that definition. */
extern int (*luaG_instructionline) (lua_State *L, const Proto *p, int pc);

/* The window that is open, counted up as each opens. Lua gives the line
 * hook each instruction once a window: a second mark of a line says
 * nothing, and at every instruction the hook was a tenth of the time of a
 * run of tests. patch/lua/62-line-hook-once-defined.txt defines it, and
 * this declaration must match that definition. */
extern unsigned int luaG_window;

/* Lua's luaG_instructionline, while a window collects: the ordinal line of
 * the instruction `pc` of `p`, a function with no line information, for the
 * line hook to mark, or 0 for one that counts nowhere: a function with no
 * source (a chunk stripped whole) names nothing to count it under. */
static int instruction_line (lua_State *L, const Proto *p, int pc) {
  Collector *collector = current_collector(L);
  if (!collector || !collector->active || !p->source) return 0;
  /* Only a numbered chunk's: its own function, defined on line 0, or one
   * defined past ORDINAL_BASE. A chunk made another way, with no line
   * information but a function defined on a line of a text, would count
   * its instructions on lines no text of it holds. */
  if (p->linedefined != 0 && (unsigned)p->linedefined <= ORDINAL_BASE) return 0;
  unsigned first = p->linedefined > 0 ? (unsigned)p->linedefined : ORDINAL_BASE;
  return (int)(first + (unsigned)pc + 1);
}

/* The line hook (core/hook.c gives it each line event). Lua is pinned with the
 * core, so the hook reads the running closure's source straight from its
 * internals: lua_getinfo("S") would format a display name on every line.
 * It never caches a CallInfo, since Lua reuses frames. Each cached
 * TString, long strings included, is kept alive in the collector's
 * uservalue table. */
void cosmic_coverage_line (lua_State *L, lua_Debug *ar) {
  Collector *collector = current_collector(L);
  /* A coroutine can retain an inherited hook after its parent stops. */
  if (!collector || !collector->active || ar->currentline < 0) {
    return;
  }
  TString *name = clLvalue(s2v(ar->i_ci->func.p))->p->source;
  HitSource *source = collector->last_source;
  if (!source || source->source != name) {
    unsigned bucket = ((uintptr_t)name >> 3) % SOURCE_BUCKETS;
    for (source = collector->buckets[bucket]; source; source = source->next) {
      if (source->source == name) break;
    }
    if (!source) {
      /* Root only the original TString, not its closure and captured values.
       * Long strings are not interned: copying one would leave this pointer
       * unrooted. Pointer keys keep equal-but-distinct strings rooted too. */
      if (name) {
        lua_rawgetp(L, LUA_REGISTRYINDEX, &collector_key);
        lua_getiuservalue(L, -1, ROOTED);
        lua_pushlightuserdata(L, name);
        setsvalue2s(L, L->top.p, name);
        api_incr_top(L);
        lua_rawset(L, -3);
        lua_pop(L, 2);
      }
      source = calloc(1, sizeof(*source));
      if (!source) {
        luaL_error(L, "coverage: out of memory");
        return;
      }
      source->source = name;
      source->next = collector->buckets[bucket];
      collector->buckets[bucket] = source;
    }
    collector->last_source = source;
  }
  unsigned line = (unsigned)ar->currentline;
  unsigned index = line / PAGE_BITS;
  HitPage *page = source->last_page;
  if (!page || page->index != index) {
    for (page = source->pages; page; page = page->next) {
      if (page->index == index) break;
    }
    if (!page) {
      page = calloc(1, sizeof(*page));
      if (!page) {
        luaL_error(L, "coverage: out of memory");
        return;
      }
      page->index = index;
      page->next = source->pages;
      source->pages = page;
    }
    source->last_page = page;
  }
  unsigned offset = line % PAGE_BITS;
  page->bits[offset / 64] |= UINT64_C(1) << (offset % 64);
}

/* The hook slot (core/hook.c) carries lines while collecting and a count
 * while a budget is armed. */
static void install_hook (lua_State *L, Collector *collector) {
  cosmic_hook_set(L, collector && collector->active, collector ? collector->budget : 0);
  /* Lua asks it only while a line hook is set, and it counts nothing
   * while no window collects, so it stays set from the first. */
  luaG_instructionline = instruction_line;
}

/* start(): hooks lines and begins a collection. */
static int coverage_start (lua_State *L) {
  Collector *collector = current_collector(L);
  /* The first window after startup collection keeps what startup hit,
   * and the source strings rooted for it. */
  int keep = collector->from_startup;
  collector->from_startup = 0;
  if (!keep) {
    collector_clear(collector);
    lua_rawgetp(L, LUA_REGISTRYINDEX, &collector_key);
    lua_newtable(L);
    lua_setiuservalue(L, -2, ROOTED);
    lua_pop(L, 1);
  }
  collector->active = 1;
  luaG_window++;
  native_open();
  install_hook(L, collector);
  return 0;
}

/* Materialize fresh tables only when requested. Separate Lua source strings
 * may contain the same name; their hit sets must be merged, not overwritten.
 * Sparse pages bound storage even for chunks with very high line numbers. */
static int coverage_snapshot (lua_State *L) {
  lua_rawgetp(L, LUA_REGISTRYINDEX, &collector_key);
  Collector *collector = lua_touserdata(L, -1);
  lua_newtable(L);
  if (!collector) return 1;
  int hits = lua_gettop(L);
  native_collect(L, hits, NATIVE_HIT);
  for (unsigned i = 0; i < SOURCE_BUCKETS; i++) {
    for (HitSource *source = collector->buckets[i]; source; source = source->next) {
      const char *name = source->source ? getstr(source->source) : "=?";
      size_t length = source->source ? tsslen(source->source) : 2;
      if (length > 0 && name[0] == '@') { name++; length--; }
      lua_pushlstring(L, name, length);
      lua_rawget(L, hits);
      if (lua_isnil(L, -1)) {
        lua_pop(L, 1);
        lua_newtable(L);
        lua_pushlstring(L, name, length);
        lua_pushvalue(L, -2);
        lua_rawset(L, hits);
      }
      for (HitPage *page = source->pages; page; page = page->next) {
        for (unsigned word = 0; word < PAGE_BITS / 64; word++) {
          uint64_t bits = page->bits[word];
          if (!bits) continue;
          for (unsigned bit = 0; bit < 64; bit++) {
            if (bits & (UINT64_C(1) << bit)) {
              lua_pushboolean(L, 1);
              lua_rawseti(L, -2, (lua_Integer)page->index * PAGE_BITS + word * 64 + bit);
            }
          }
        }
      }
      lua_pop(L, 1);
    }
  }
  return 1;
}

static int coverage_stop (lua_State *L) {
  lua_rawgetp(L, LUA_REGISTRYINDEX, &collector_key);
  Collector *collector = lua_touserdata(L, -1);
  if (collector) collector->active = 0;
  install_hook(L, collector);
  lua_pop(L, 1);
  return coverage_snapshot(L);
}

/* budget([count]): arms a budget of `count` VM instructions on the calling
 * thread, and on every coroutine it makes while armed; spending them
 * raises BUDGET_MESSAGE. With no count, or 0, disarms. Collection is
 * unaffected either way: both share the one hook. A hang inside a single
 * C call is out of its reach, since the count runs between instructions. */
static int coverage_budget (lua_State *L) {
  int count = cosmic_optint(L, 1, 0);
  luaL_argcheck(L, count >= 0, 1, "is negative");
  Collector *collector = current_collector(L);
  if (!collector) return 0;
  if (cosmic_steps_counting()) return luaL_error(L, "budget: steps are being counted");
  collector->budget = count;
  install_hook(L, collector);
  return 0;
}

/* Every line of the core's own C that has a block starting on it, hit or
 * not, keyed like `snapshot`: what a hit is out of. Empty in a core built
 * without native coverage. */
static int coverage_lines (lua_State *L) {
  lua_newtable(L);
  native_collect(L, lua_gettop(L), NATIVE_ALL);
  return 1;
}

/* functions(): every one of the core's own C functions, as a sequence of
 * {path =, line =, name =}: its file by repository path, the line it
 * begins on, and its name. Empty in a core built without native coverage. */
static int coverage_functions (lua_State *L) {
  lua_newtable(L);
#ifdef COSMIC_NATIVE_COVERAGE
  if (!native_ready(L)) return 1;
  lua_Integer at = 0;
  for (size_t block = 0; block < native_count; block++) {
    uint16_t path = cosmic_native_coverage_path[block];
    const char *name = cosmic_native_coverage_function[block];
    if (path == UINT16_MAX || !cosmic_native_coverage_entry[block] || !name) continue;
    lua_createtable(L, 0, 3);
    lua_pushstring(L, cosmic_native_coverage_paths[path]);
    lua_setfield(L, -2, "path");
    lua_pushinteger(L, (lua_Integer)cosmic_native_coverage_line[block]);
    lua_setfield(L, -2, "line");
    lua_pushstring(L, name);
    lua_setfield(L, -2, "name");
    lua_rawseti(L, -2, ++at);
  }
#endif
  return 1;
}

/* children(directory): every process this one starts from now on, and
 * every one those start, reports the C it ran there as it exits. */
static int coverage_children (lua_State *L) {
  if (!set_children(luaL_checkstring(L, 1))) return luaL_error(L, "coverage: out of memory");
  return 0;
}

void cosmic_coverage_prepare (void) {
  const char *children = getenv(CHILDREN_NAME);
  if (!children || observed_directory) return;
  /* The value as it was: unsetenv may free what getenv answered. */
  char *value = strdup(children);
  unsetenv(CHILDREN_NAME);
  char *file = value ? strchr(value, ':') : NULL;
  char *directory = file ? strchr(file + 1, ':') : NULL;
  if (directory && file == value + SIGNATURE_SIZE) {
    *file++ = '\0';
    *directory++ = '\0';
    if (!set_children_value(value, directory)) goto done;
    /* What it reads of its program is told whatever its core: the names of
     * modules are no build's own. */
    tell_at_exit();
    if (strcmp(file, VOUCHED) != 0) observed_directory = strdup(directory);
    char *handed = strchr(file, HANDED_AT);
    if (handed) *handed++ = '\0';
    int length = snprintf(observed_path, sizeof observed_path, "%s/%s", directory, file);
    if (strcmp(file, NO_FILE) == 0 || !observed_directory || length < 0 || (size_t)length >= sizeof observed_path) observed_path[0] = '\0';
    observed_pid = getpid();
    open_loads(handed ? atoi(handed) : -1);
    /* The C it ran is passed on by any core, but told only by one of the
     * same build, whose lines are the test's. */
    if (strcmp(value, signature()) != 0) goto done;
    reports = 1;
#ifdef COSMIC_NATIVE_COVERAGE
    if (native_count) native_ever = calloc(native_count, 1);
#endif
  }
  done:
  free(value);
}

void cosmic_coverage_install (lua_State *L) {
  cosmic_metatable(L, "cosmic.coverage.collector", collector_gc, NULL, NULL);
  Collector *collector = lua_newuserdatauv(L, sizeof(*collector), 1);
  *collector = (Collector){0};
  luaL_setmetatable(L, "cosmic.coverage.collector");
  lua_newtable(L);
  lua_setiuservalue(L, -2, ROOTED);
  lua_rawsetp(L, LUA_REGISTRYINDEX, &collector_key);
  memcpy(lua_getextraspace(L), &collector, sizeof(collector));
  /* A test worker's runner asks for the Lua that runs before its first
   * window -- the command line's dispatch and every module it loads --
   * by naming COSMIC_COVERAGE_STARTUP. The name is consumed here, before
   * any Lua runs, so neither the test nor anything it starts sees it. */
  const char *startup = getenv("COSMIC_COVERAGE_STARTUP");
  if (startup && startup[0]) {
    unsetenv("COSMIC_COVERAGE_STARTUP");
    collector->active = 1;
    luaG_window++;
    collector->from_startup = 1;
    install_hook(L, collector);
  }
  cosmic_coverage_prepare();
  lua_newtable(L);
  lua_pushcfunction(L, coverage_start);
  lua_setfield(L, -2, "start");
  lua_pushcfunction(L, coverage_stop);
  lua_setfield(L, -2, "stop");
  lua_pushcfunction(L, coverage_snapshot);
  lua_setfield(L, -2, "snapshot");
  lua_pushcfunction(L, coverage_lines);
  lua_setfield(L, -2, "lines");
  lua_pushcfunction(L, coverage_children);
  lua_setfield(L, -2, "children");
  lua_pushcfunction(L, coverage_functions);
  lua_setfield(L, -2, "functions");
}

int cosmic_open_budget (lua_State *L) {
  lua_createtable(L, 0, 1);
  lua_pushcfunction(L, coverage_budget);
  lua_setfield(L, -2, "budget");
  return 1;
}

/* count(work): calls `work` and returns the VM instructions it ran and the
 * bytes Lua's allocator gave it. The collector stands still meanwhile, so
 * that no finalizer's instructions, nor a string made again because it was
 * collected, are counted. What `work` raises is raised again. */
static int steps_count (lua_State *L) {
  luaL_checktype(L, 1, LUA_TFUNCTION);
  lua_settop(L, 1);
  Collector *collector = current_collector(L);
  if (cosmic_steps_counting() || (collector && collector->budget > 0)) {
    return luaL_error(L, "count: steps are being counted, or a budget is armed");
  }
  int collecting = lua_gc(L, LUA_GCISRUNNING);
  lua_gc(L, LUA_GCSTOP);
  int64_t before = cosmic_surface_given();
  cosmic_steps_start(L);
  int status = lua_pcall(L, 0, 0, 0);
  int64_t steps = cosmic_steps_stop(L);
  int64_t bytes = cosmic_surface_given() - before;
  if (collecting) lua_gc(L, LUA_GCRESTART);
  if (status != LUA_OK) return lua_error(L);
  lua_pushinteger(L, (lua_Integer)steps);
  lua_pushinteger(L, (lua_Integer)bytes);
  return 2;
}

int cosmic_open_steps (lua_State *L) {
  lua_createtable(L, 0, 1);
  lua_pushcfunction(L, steps_count);
  lua_setfield(L, -2, "count");
  return 1;
}
