/*
 * The checked core's test instruments. The failing allocator wraps the
 * state's own, so memory it hands out and memory the real one hands out
 * are the same memory: it can be put in and taken out mid-run, as Lua's
 * own test suite does with its memory limit. Only growth is refused --
 * Lua requires that freeing and shrinking never fail -- and a refused
 * growth is what raises "not enough memory" wherever Lua asked for it.
 *
 * The core's own C allocates through core/memory.h, which in this core
 * is the counted heap below: it draws from the same countdown, so one
 * walk of `fail_allocations` refuses a C allocation wherever it would
 * refuse a Lua one, and it keeps the live bytes and blocks, so a test
 * can see a C allocation nothing freed. core/fault.h's fault points are
 * armed here too.
 */

/* This file is the checked core's alone, which build.zig compiles with
 * COSMIC_CHECKED set; a tool that reads it on its own -- `cosmic fix`,
 * the analyzer -- reads it as that core does. */
#ifndef COSMIC_CHECKED
#define COSMIC_CHECKED 1
#endif

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#elif defined(__linux__)
/* For syscall. */
#define _GNU_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include "testing.h"

#include <dirent.h>
#if defined(__linux__)
#include <fcntl.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>
#endif
#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>
#include <string.h>

#include <openssl/rand.h>
#include <openssl/x509.h>

#include "check.h"
#include "fault.h"
#include "fail.h"
#include "executable.h"
#include "crypto.h"
#include "database_record.h"
#include "lauxlib.h"
#include "memory.h"
#include "namespace_calls.h"
#include "vector.h"
#include "sqlite3.h"
#include "socket.h"
#include "store.h"
#include "syscalls.h"
#include "trust.h"

#if defined(__linux__) && !defined(RENAME_EXCHANGE)
#define RENAME_EXCHANGE 2
#endif

/* One state per process, and a test worker is its own process. */
static struct {
  lua_Alloc real;
  void *real_ud;
  int installed;
  int failing;
  lua_Integer left;
  lua_Integer refused;
  /* Allocations granted since fail_allocations. */
  lua_Integer used;
  /* Refuse only the allocation the countdown ends on and the one after
   * it, Lua's own retry of it after an emergency collection (lmem.c's
   * tryagain), and grant the rest; 0 to refuse every one. */
  int once;
} allocator;

/* Whether the next growing allocation, Lua's or the C heap's, is
 * granted: always, unless a countdown is running and has run out. */
static int granted (int lua) {
  if (!allocator.failing) return 1;
  if (allocator.left == 0) {
    allocator.refused++;
    /* Lua tries a refused allocation once more, after a collection; the
     * C heap does not. */
    if (allocator.once && (!lua || --allocator.once == 0)) allocator.left = -1;
    return 0;
  }
  if (allocator.left > 0) allocator.left--;
  allocator.used++;
  return 1;
}

/* The high-water mark of the Lua heap and the core's C heap together,
 * since heap_peak last reset it: what a test reads to bound a call's
 * memory (index_pack, fetch) without a hook, which coverage holds. */
static struct {
  int tracking;
  /* Bytes the Lua allocator gained since the reset: signed, since what
   * was made before it may be freed after. */
  int64_t lua_delta;
  /* The C heap's bytes at the reset. */
  size_t c_base;
  /* The most both gained together since the reset. */
  int64_t peak;
} heap;

static struct {
  size_t bytes;
  size_t blocks;
} c_heap;

static int64_t heap_gained (size_t c_bytes) {
  return heap.lua_delta + ((int64_t)c_bytes - (int64_t)heap.c_base);
}

static void note_peak (size_t c_bytes) {
  if (!heap.tracking) return;
  int64_t now = heap_gained(c_bytes);
  if (now > heap.peak) heap.peak = now;
}

static void *failing_alloc (void *ud, void *ptr, size_t osize, size_t nsize) {
  (void)ud;
  /* With ptr NULL, osize names the kind of object, not a size. */
  int grows = nsize > 0 && (ptr == NULL || nsize > osize);
  if (grows && !granted(1)) return NULL;
  void *got = allocator.real(allocator.real_ud, ptr, osize, nsize);
  if (heap.tracking && (got != NULL || nsize == 0)) {
    size_t was = ptr == NULL ? 0 : osize;
    heap.lua_delta += (int64_t)nsize - (int64_t)was;
    if (grows) note_peak(c_heap.bytes);
  }
  return got;
}

/* ---- the counted C heap (core/memory.h) ---------------------------- */

/* Each block is preceded by its size, padded to libc's own alignment so
 * the block after it is as aligned as malloc's would be. */
typedef union {
  max_align_t align;
  size_t size;
} block_header;


void *cosmic_malloc (size_t size) {
  if (size > SIZE_MAX - sizeof(block_header) || !granted(0)) return NULL;
  block_header *h = malloc(sizeof *h + size);
  if (h == NULL) return NULL;
  h->size = size;
  c_heap.bytes += size;
  c_heap.blocks++;
  note_peak(c_heap.bytes);
  return h + 1;
}

void *cosmic_calloc (size_t count, size_t size) {
  if (size != 0 && count > SIZE_MAX / size) return NULL;
  void *block = cosmic_malloc(count * size);
  if (block != NULL) memset(block, 0, count * size);
  return block;
}

/* Growth is drawn from the countdown; shrinking, as in Lua's allocator,
 * never fails for want of it. */
void *cosmic_realloc (void *block, size_t size) {
  if (block == NULL) return cosmic_malloc(size);
  block_header *h = (block_header *)block - 1;
  size_t old = h->size;
  if (size > SIZE_MAX - sizeof(block_header)) return NULL;
  if (size > old && !granted(0)) return NULL;
  block_header *moved = realloc(h, sizeof *h + size);
  if (moved == NULL) return NULL;
  moved->size = size;
  c_heap.bytes = c_heap.bytes - old + size;
  note_peak(c_heap.bytes);
  return moved + 1;
}

void cosmic_free (void *block) {
  if (block == NULL) return;
  block_header *h = (block_header *)block - 1;
  c_heap.bytes -= h->size;
  c_heap.blocks--;
  free(h);
}

/* ---- AWS-LC's heap (vendor/aws-lc/crypto/mem.c) --------------------- */

/* AWS-LC allocates through OPENSSL_malloc and its kin, which call these
 * four where they are defined (the library declares them weak) in place
 * of libc. Defined here, in this core alone, they put every block the
 * library allocates on the counted heap: a walk of `fail_allocations`
 * refuses the library's allocations too, and c_heap counts them. The
 * library's contract: the free zeroes the block, it is never given
 * NULL, and none of the four calls back into the library. A realloc
 * moves a block by allocating, copying and freeing, so the old block is
 * zeroed too. */

static void zero (void *block, size_t size) {
  volatile unsigned char *byte = block;
  while (size-- > 0) *byte++ = 0;
}

/* AWS-LC allocates a thread's generator state on its first draw and
 * keeps it until the thread ends, and it aborts when that allocation is
 * refused. A draw before a count is armed or a heap is read makes the
 * state first, so no walk refuses it and no count sees it come. */
static void settle_library (void) {
  static int settled;
  if (settled) return;
  uint8_t byte;
  RAND_bytes(&byte, 1);
  settled = 1;
}
void *OPENSSL_memory_alloc (size_t size);
void OPENSSL_memory_free (void *block);
size_t OPENSSL_memory_get_size (void *block);
void *OPENSSL_memory_realloc (void *block, size_t size);

void *OPENSSL_memory_alloc (size_t size) {
  return cosmic_malloc(size);
}

size_t OPENSSL_memory_get_size (void *block) {
  return ((block_header *)block - 1)->size;
}

void OPENSSL_memory_free (void *block) {
  zero(block, OPENSSL_memory_get_size(block));
  cosmic_free(block);
}

void *OPENSSL_memory_realloc (void *block, size_t size) {
  if (block == NULL) return cosmic_malloc(size);
  void *moved = cosmic_malloc(size);
  if (moved == NULL) return NULL;
  size_t old = OPENSSL_memory_get_size(block);
  memcpy(moved, block, old < size ? old : size);
  OPENSSL_memory_free(block);
  return moved;
}

/* ---- fault points (core/fault.h) ----------------------------------- */

static struct {
  char point[64];
  lua_Integer skip;
  int armed;
  /* The two names the point swaps instead of failing (`exchange_at`),
   * or two empty strings. */
  char one[PATH_MAX];
  char other[PATH_MAX];
} fault;

bool cosmic_fault (const char *point) {
  if (!fault.armed || strcmp(point, fault.point) != 0) return false;
  if (fault.skip > 0) {
    fault.skip--;
    return false;
  }
  fault.armed = 0;
#if defined(__linux__)
  if (fault.one[0] != '\0') {
    /* The caller goes on, its errno as it was. A swap that fails leaves
     * the names as they were, for the test to see. */
    int number = errno;
    (void)syscall(SYS_renameat2, AT_FDCWD, fault.one, AT_FDCWD, fault.other, RENAME_EXCHANGE);
    errno = number;
    return false;
  }
#endif
  return true;
}

/* ---- the instruments ----------------------------------------------- */

/* fail_allocations(after, once): grants the next `after` growing
 * allocations and refuses every one past them, until allow_allocations;
 * with `once`, refuses only the one after them (and Lua's retry of it,
 * when it is Lua's) and grants the rest. */
static int testing_fail_allocations (lua_State *L) {
  lua_Integer after = luaL_checkinteger(L, 1);
  luaL_argcheck(L, after >= 0, 1, "a count of allocations is not negative");
  settle_library();
  if (!allocator.installed) {
    allocator.real = lua_getallocf(L, &allocator.real_ud);
    allocator.installed = 1;
    lua_setallocf(L, failing_alloc, NULL);
  }
  allocator.left = after;
  allocator.refused = 0;
  allocator.used = 0;
  allocator.once = lua_toboolean(L, 2) ? 2 : 0;
  allocator.failing = 1;
  return 0;
}

/* allow_allocations(): grants every allocation again, and returns how
 * many were refused since fail_allocations, and how many granted. */
static int testing_allow_allocations (lua_State *L) {
  allocator.failing = 0;
  lua_pushinteger(L, allocator.refused);
  lua_pushinteger(L, allocator.used);
  allocator.refused = 0;
  allocator.used = 0;
  return 2;
}

/* Core-created sockets suppress SIGPIPE already. The macOS regression
 * clears that option before passing a channel, so sendfds must protect
 * a received socket rather than rely on how it was originally made. */
static int testing_socket_sigpipe (lua_State *L) {
  int fd = cosmic_checkfd(L, 1);
  luaL_checktype(L, 2, LUA_TBOOLEAN);
#if defined(SO_NOSIGPIPE)
  int on = lua_toboolean(L, 2);
  if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) != 0)
    return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#else
  (void)fd;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* Empties this process's capability bounding set, so a program it
 * executes, though root of a user namespace, is held to files' modes. */
static int testing_drop_capabilities (lua_State *L) {
#if defined(__linux__)
  for (int cap = 0; cap < 64; cap++) {
    if (prctl(PR_CAPBSET_DROP, cap, 0, 0, 0) != 0 && errno != EINVAL) return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
#else
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

/* Sends a batch above the public 16-right limit. This checked-only
 * hostile sender exercises full rejection cleanup, including Darwin's
 * kernel-installed rights that a short control buffer would hide. */
#define SENT_RIGHTS_MOST 253
static int testing_socket_send_rights (lua_State *L) {
  int fd = cosmic_checkfd(L, 1);
  int descriptor = cosmic_checkfd(L, 2);
  int count = cosmic_checkint(L, 3);
  luaL_argcheck(L, count >= 1 && count <= SENT_RIGHTS_MOST, 3, "expected 1 to 253 descriptors");
  int fds[SENT_RIGHTS_MOST];
  for (int i = 0; i < count; i++) fds[i] = descriptor;
  COSMIC_RIGHTS_ROOM(SENT_RIGHTS_MOST) room;
  int failure = cosmic_send_rights(fd, fds, (size_t)count, &room);
  if (failure != 0) return cosmic_fail_effect(L, failure);
  return cosmic_ok(L);
}

/* The count excludes the directory used for the census, and counts
 * every other descriptor, including one above the lowest free slot.
 * Enumeration ends before any Lua call that could allocate. */
static int testing_open_descriptors (lua_State *L) {
#if defined(__APPLE__)
  const char *path = "/dev/fd";
#else
  const char *path = "/proc/self/fd";
#endif
  DIR *directory = opendir(path);
  if (directory == NULL) return luaL_error(L, "cannot count descriptors: %s", strerror(errno));
  int census = dirfd(directory);
  lua_Integer count = 0;
  errno = 0;
  struct dirent *entry;
  while ((entry = readdir(directory)) != NULL) {
    const char *name = entry->d_name;
    if (name[0] < '0' || name[0] > '9') continue;
    char *end;
    long fd = strtol(name, &end, 10);
    if (*end == '\0' && fd != census) count++;
  }
  int failure = errno;
  if (closedir(directory) != 0 && failure == 0) failure = errno;
  if (failure != 0) return luaL_error(L, "cannot count descriptors: %s", strerror(failure));
  lua_pushinteger(L, count);
  return 1;
}

/* Whether `stmt` is the lookup by name the store keeps for its database
 * (COSMIC_STORE_STATEMENTS). */
static bool kept_statement (lua_State *L, sqlite3_stmt *stmt) {
  if (lua_getfield(L, LUA_REGISTRYINDEX, COSMIC_STORE_STATEMENTS) != LUA_TTABLE) {
    lua_pop(L, 1);
    return false;
  }
  bool kept = false;
  if (lua_rawgetp(L, -1, sqlite3_db_handle(stmt)) == LUA_TUSERDATA)
    kept = *(sqlite3_stmt **)lua_touserdata(L, -1) == stmt;
  lua_pop(L, 2);
  return kept;
}

/* open_statements(): how many statements are prepared and not yet
 * finalized, across every database the store searches, but for the
 * lookup by name the store keeps for each for the life of the state. */
static int testing_open_statements (lua_State *L) {
  lua_Integer open = 0;
  int count = cosmic_store_count(L);
  for (int i = 1; i <= count; i++) {
    sqlite3 *db = cosmic_store_database(L, i);
    for (sqlite3_stmt *s = db == NULL ? NULL : sqlite3_next_stmt(db, NULL);
         s != NULL; s = sqlite3_next_stmt(db, s)) {
      if (!kept_statement(L, s)) open++;
    }
  }
  lua_pushinteger(L, open);
  return 1;
}

/* c_heap(): the bytes, then the blocks, live on the core's own C heap. */
static int testing_c_heap (lua_State *L) {
  settle_library();
  lua_pushinteger(L, (lua_Integer)c_heap.bytes);
  lua_pushinteger(L, (lua_Integer)c_heap.blocks);
  return 2;
}

/* heap_peak(reset): the most bytes the Lua allocator and the core's C
 * heap gained together since the mark was reset, and what they have
 * gained now (less than 0 where more was freed than made); with
 * `reset`, or on the first call, the mark starts again from 0 now. The
 * first call puts the counting allocator in, as fail_allocations does. */
static int testing_heap_peak (lua_State *L) {
  settle_library();
  if (!allocator.installed) {
    allocator.real = lua_getallocf(L, &allocator.real_ud);
    allocator.installed = 1;
    lua_setallocf(L, failing_alloc, NULL);
  }
  if (!heap.tracking || lua_toboolean(L, 1)) {
    heap.lua_delta = 0;
    heap.c_base = c_heap.bytes;
    heap.peak = 0;
    heap.tracking = 1;
  }
  int64_t now = heap_gained(c_heap.bytes);
  if (heap.peak < now) heap.peak = now;
  lua_pushinteger(L, (lua_Integer)heap.peak);
  lua_pushinteger(L, (lua_Integer)now);
  return 2;
}

/* Arms the point argument 1 names, to fail, past as many calls as
 * argument `skip_at` says (0 by default). */
static void arm (lua_State *L, int skip_at) {
  size_t length = 0;
  const char *point = luaL_checklstring(L, 1, &length);
  lua_Integer skip = luaL_optinteger(L, skip_at, 0);
  luaL_argcheck(L, length > 0 && length < sizeof fault.point && strlen(point) == length,
                1, "a fault point is a short name");
  luaL_argcheck(L, skip >= 0, skip_at, "a count of calls is not negative");
  memcpy(fault.point, point, length + 1);
  fault.skip = skip;
  fault.one[0] = fault.other[0] = '\0';
  fault.armed = 1;
}

/* fail_at(point, skip): arms `point` to fail once, after letting `skip`
 * calls through it (0 by default); fail_at() disarms. Either way,
 * returns whether the point armed before was left unfired. */
static int testing_fail_at (lua_State *L) {
  int armed = fault.armed;
  if (lua_isnoneornil(L, 1)) fault.armed = 0;
  else arm(L, 2);
  lua_pushboolean(L, armed);
  return 1;
}

/* exchange_at(point, one, other, skip): arms `point` as fail_at does, to
 * swap the files `one` and `other` name, once, in place of a failure. */
static int testing_exchange_at (lua_State *L) {
#if defined(__linux__)
  const char *one = luaL_checkstring(L, 2), *other = luaL_checkstring(L, 3);
  size_t one_length = strlen(one), other_length = strlen(other);
  luaL_argcheck(L, one_length > 0 && one_length < sizeof fault.one, 2, "expected a path");
  luaL_argcheck(L, other_length > 0 && other_length < sizeof fault.other, 3, "expected a path");
  arm(L, 4);
  memcpy(fault.one, one, one_length + 1);
  memcpy(fault.other, other, other_length + 1);
  return 0;
#else
  return luaL_error(L, "exchange_at: this platform has no such rename");
#endif
}

/* chosen_reads(): how many stores of chosen roots were read. */
static int testing_chosen_reads (lua_State *L) {
  lua_pushinteger(L, cosmic_trust_chosen_reads);
  return 1;
}

/* chosen_store(pem): how many certificates the store
 * cosmic_trust_chosen_store gives for `pem` holds, or nil where it
 * gives none. */
static int testing_chosen_store (lua_State *L) {
  size_t len;
  const char *pem = luaL_checklstring(L, 1, &len);
  X509_STORE *store = cosmic_trust_chosen_store(pem, len);
  if (store == NULL) {
    lua_pushnil(L);
    return 1;
  }
  lua_Integer count = (lua_Integer)sk_X509_OBJECT_num(X509_STORE_get0_objects(store));
  X509_STORE_free(store);
  lua_pushinteger(L, count);
  return 1;
}

/* executable_path(room): the running executable's path, as
 * cosmic_executable_path writes it into a buffer of `room` bytes, or
 * nil when it reports that the path does not fit. */
static int testing_executable_path (lua_State *L) {
  char path[4096];
  lua_Integer room = luaL_checkinteger(L, 1);
  luaL_argcheck(L, room >= 1 && room <= (lua_Integer)sizeof path, 1,
                "a room is from 1 to 4096 bytes");
  if (!cosmic_executable_path(path, (size_t)room)) {
    lua_pushnil(L);
  } else {
    lua_pushstring(L, path);
  }
  return 1;
}

/* mountinfo_local_flock(text, device): whether the mountinfo `text`
 * lists the filesystem on `device` with local_lock "flock" or "all",
 * as cosmic_mountinfo_local_flock returns it for `flock_kind`. */
static int testing_mountinfo_local_flock (lua_State *L) {
  size_t used;
  const char *text = luaL_checklstring(L, 1, &used);
  const char *device = luaL_checkstring(L, 2);
  lua_pushboolean(L, cosmic_mountinfo_local_flock(text, used, device));
  return 1;
}

/* Every other core registers these names as stand-ins that raise
 * (core/testing.c): edit the two lists together. The raw namespace
 * calls, the vector kernel selector and the entropy source are no
 * instruments: core/namespace_calls.c, core/vector.c and core/crypto.c
 * add them to every core's table. */
static const luaL_Reg instruments[] = {
  {"fail_allocations", testing_fail_allocations},
  {"allow_allocations", testing_allow_allocations},
  {"open_statements", testing_open_statements},
  {"open_descriptors", testing_open_descriptors},
  {"socket_sigpipe", testing_socket_sigpipe},
  {"drop_capabilities", testing_drop_capabilities},
  {"socket_send_rights", testing_socket_send_rights},
  {"c_heap", testing_c_heap},
  {"fail_at", testing_fail_at},
  {"exchange_at", testing_exchange_at},
  {"heap_peak", testing_heap_peak},
  {"chosen_reads", testing_chosen_reads},
  {"chosen_store", testing_chosen_store},
  {"executable_path", testing_executable_path},
  {"mountinfo_local_flock", testing_mountinfo_local_flock},
  {NULL, NULL},
};

int cosmic_open_testing (lua_State *L) {
  luaL_newlib(L, instruments);
  cosmic_add_namespace_calls(L);
  cosmic_add_test_thread(L);
  cosmic_add_start_memory(L);
  cosmic_add_held_waits(L);
  cosmic_add_database_record(L);
  cosmic_add_vector_kernel(L);
  cosmic_add_entropy_source(L);
  lua_pushliteral(L, COSMIC_CONFIGURATION_NAME);
  lua_setfield(L, -2, "configuration");
  return 1;
}

#if __has_feature(address_sanitizer)
/* AddressSanitizer's options, compiled in because a test's worker has none
 * of the runner's ASAN_OPTIONS. Leaks are the counted heap's to see. The rest
 * keeps a whole report in the end of a worker's output that `cosmic test`
 * shows, 4096 bytes. */
const char *__asan_default_options (void);
const char *__asan_default_options (void) {
  return "detect_leaks=0:allocator_may_return_null=1:print_legend=0:malloc_context_size=6:"
         "stack_trace_format='#%n %f:%l'";
}

/* The runtime brings its own handlers of undefined behavior, which replace
 * zig's. Zig's end the program. These print and go on, unless
 * `halt_on_error` is set. */
const char *__ubsan_default_options (void);
const char *__ubsan_default_options (void) {
  return "halt_on_error=1:print_stacktrace=1";
}
#endif
