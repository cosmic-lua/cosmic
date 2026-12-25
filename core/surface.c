#include "surface.h"

#include <limits.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <malloc/malloc.h>
#define COSMIC_USABLE_SIZE(block) malloc_size(block)
#else
#include <malloc.h>
#define COSMIC_USABLE_SIZE(block) malloc_usable_size(block)
#endif

#include "assertions.h"
#include "check.h"
#include "coverage.h"
#include "profile.h"
#include "errnos.h"
#include "fail.h"
#include "json.h"
#include "lauxlib.h"
#include "lualib.h"
#include "retry.h"
#include "store.h"
#include "syscalls.h"
#include "testing.h"

/* The names this surface removed. Each says what took its place, at
 * the site that reached for it, rather than in a document somewhere
 * else -- and for io, os and debug, what took the place of the very
 * field used: reading one gives a stand-in table whose every field
 * raises. The words come from cosmic.removed's `message`, the same
 * function a compile refused for the same name quotes, so the two
 * cannot drift apart. */
struct removed {
  const char *name;
  bool fields;
};

static const struct removed removed_names[] = {
  {"io", true},        {"os", true},        {"debug", true},
  {"dofile", false},   {"loadfile", false}, {NULL, false},
};

/* Whether `print` shows the value at `index` as JSON: a table with no
 * `__tostring` or `__name` of its own (a record, a list, a map, an
 * instance of a class with no `__tostring`, whose fields alone are
 * shown), whose address alone says nothing. `tostring` still gives the
 * address. */
static bool shown_as_json (lua_State *L, int index) {
  if (lua_type(L, index) != LUA_TTABLE) return false;
  if (luaL_getmetafield(L, index, "__tostring") != LUA_TNIL) {
    lua_pop(L, 1);
    return false;
  }
  if (luaL_getmetafield(L, index, "__name") != LUA_TNIL) {
    lua_pop(L, 1);
    return false;
  }
  return true;
}

/* `print`, writing its line to standard output with write(2) directly
 * rather than through Lua's buffered stdio. A plain table is shown as
 * JSON (cosmic_json_show), where JSON can say it. Each argument's text is
 * pushed above the open buffer, so it goes in with luaL_addvalue: every
 * other buffer call needs the buffer's own slot on top, and once the
 * line outgrows the buffer's inline room that slot is a heap box a
 * stray pop would free. */
static int surface_print (lua_State *L) {
  int count = lua_gettop(L);
  luaL_Buffer line;
  luaL_buffinit(L, &line);
  for (int i = 1; i <= count; i++) {
    if (i > 1) {
      luaL_addchar(&line, '\t');
    }
    if (!shown_as_json(L, i) || !cosmic_json_show(L, i)) {
      luaL_tolstring(L, i, NULL);
    }
    luaL_addvalue(&line);
  }
  luaL_addchar(&line, '\n');
  luaL_pushresult(&line);

  size_t len;
  const char *text = lua_tolstring(L, -1, &len);
  int failure = cosmic_write_whole(STDOUT_FILENO, text, len);
  if (failure != 0) return luaL_error(L, "print: %s", cosmic_errno_describe(failure, NULL));
  lua_pop(L, 1);
  return 0;
}

/* A traceback built from Lua's internal debugging support: a program
 * reporting a failure needs to say where it happened. */
static int surface_trace (lua_State *L) {
  const char *message = luaL_optstring(L, 1, NULL);
  int level = cosmic_optint(L, 2, 1);
  luaL_traceback(L, L, message, level);
  return 1;
}

/* The traceback of the coroutine at 1, from its top: where one that
 * raised stopped, of which `coroutine.resume` returns only the error.
 * The running coroutine's starts at the frame `level` (argument 3,
 * default 1) counts up from the binding, 1 being its caller as in
 * `trace`; another's is from its top. */
static int surface_trace_of (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTHREAD);
  lua_State *co = lua_tothread(L, 1);
  const char *message = luaL_optstring(L, 2, NULL);
  int level = cosmic_optint(L, 3, 1);
  luaL_traceback(L, co, message, co == L ? level : 0);
  return 1;
}

/* The place of the Lua frame at or above `level` (argument 1, default 1,
 * the binding's caller as in `trace`): "source:line" of the first frame from
 * there that is running a Lua function, or nil where the stack holds none.
 * A caller that must name where a value came from asks this, which costs a
 * frame and not the traceback `trace` builds. */
static int surface_where (lua_State *L) {
  int level = cosmic_optint(L, 1, 1);
  lua_Debug ar;
  while (lua_getstack(L, level, &ar)) {
    lua_getinfo(L, "Sl", &ar);
    if (ar.currentline > 0) {
      lua_pushfstring(L, "%s:%d", ar.short_src, ar.currentline);
      return 1;
    }
    level++;
  }
  lua_pushnil(L);
  return 1;
}

static bool starts_with (const char *text, const char *prefix) {
  return strncmp(text, prefix, strlen(prefix)) == 0;
}

/* The name of the chunk whose frame `ar` holds the source of: a name given
 * with '@' or '=' whole, since `short_src` cuts it. */
static const char *chunk_name (const lua_Debug *ar) {
  return ar->source[0] == '@' || ar->source[0] == '=' ? ar->source + 1 : ar->short_src;
}

bool cosmic_surface_raised (lua_State *L, int level, char *out, size_t size) {
  lua_Debug ar;
  int first = -1, outside = -1;
  bool programs = false;
  /* Each lookup counts from the top, so the search is bounded. A stack this
   * deep of the tool's names alone is a program's recursion. */
  int last = level + 1000;
  for (; !programs && lua_getstack(L, level, &ar); level++) {
    if (level == last) {
      programs = outside >= 0;
      break;
    }
    lua_getinfo(L, "Sl", &ar);
    if (ar.currentline <= 0) {
      continue;
    }
    if (first < 0) first = level;
    const char *chunk = chunk_name(&ar);
    if (starts_with(chunk, "cosmic.") || starts_with(chunk, "internal.cosmic.")) {
      continue;
    }
    if (outside < 0) outside = level;
    /* The tool's modules stand outermost around a program it runs. A program
     * may have modules of the same names, but a frame of another name is
     * then outside them. */
    programs = !starts_with(chunk, "internal.build.") && !starts_with(chunk, "cmd.cosmic.");
  }
  int at = programs ? outside : first;
  if (at < 0 || !lua_getstack(L, at, &ar)) {
    return false;
  }
  lua_getinfo(L, "Sl", &ar);
  snprintf(out, size, "%s:%d", chunk_name(&ar), ar.currentline);
  return true;
}

/* [`cosmic_surface_raised`] for a message handler written in Teal, which
 * calls this: the frame that raised is above the handler's, at 2. */
static int surface_raised (lua_State *L) {
  char place[COSMIC_RAISED_CAPACITY];
  if (cosmic_surface_raised(L, 2, place, sizeof place)) {
    lua_pushstring(L, place);
  } else {
    lua_pushnil(L);
  }
  return 1;
}

/* `table`: returns the table of the program's globals, which `load`
 * takes as the environment of a chunk that needs all of them. */
static int globals_table (lua_State *L) {
  lua_pushglobaltable(L);
  return 1;
}

static int open_globals (lua_State *L) {
  lua_createtable(L, 0, 1);
  lua_pushcfunction(L, globals_table);
  lua_setfield(L, -2, "table");
  return 1;
}

static int open_errors (lua_State *L) {
  lua_createtable(L, 0, 4);
  lua_pushcfunction(L, surface_raised);
  lua_setfield(L, -2, "raised");
  lua_pushcfunction(L, surface_where);
  lua_setfield(L, -2, "where");
  lua_pushcfunction(L, surface_trace);
  lua_setfield(L, -2, "trace");
  lua_pushcfunction(L, surface_trace_of);
  lua_setfield(L, -2, "trace_of");
  return 1;
}

/* cosmic.removed's `message` for the name at index 1 and the field at
 * index 2 (nil for the bare name). */
static int removed_message (lua_State *L) {
  lua_settop(L, 2);
  lua_getglobal(L, "require");
  lua_pushliteral(L, "cosmic.removed");
  lua_call(L, 1, 1);
  lua_getfield(L, -1, "message");
  lua_pushvalue(L, 1);
  lua_pushvalue(L, 2);
  lua_call(L, 2, 1);
  return 1;
}

/* Pushes what to write instead of the removed `name` -- or of its
 * field `field`, when that is a string. When cosmic.removed cannot
 * be asked (no module searcher yet, no memory, or a held process whose
 * closure lacks it), the bare fact is pushed instead, naming the field
 * as the catalog's words would. */
static void push_removed (lua_State *L, int name, int field) {
  name = lua_absindex(L, name);
  field = field == 0 ? 0 : lua_absindex(L, field);
  lua_pushcfunction(L, removed_message);
  lua_pushvalue(L, name);
  if (field != 0 && lua_type(L, field) == LUA_TSTRING) {
    lua_pushvalue(L, field);
  } else {
    lua_pushnil(L);
  }
  if (lua_pcall(L, 2, 1, 0) != LUA_OK || lua_type(L, -1) != LUA_TSTRING) {
    lua_pop(L, 1);
    lua_pushvalue(L, name);
    if (field != 0 && lua_type(L, field) == LUA_TSTRING) {
      lua_pushliteral(L, ".");
      lua_pushvalue(L, field);
      lua_concat(L, 3);
    }
    lua_pushliteral(L, " is not available");
    lua_concat(L, 2);
  }
}

/* Raises what to write instead of the removed `name` -- or of its
 * field `field` -- at the Lua code that reached for it. */
static _Noreturn void raise_removed (lua_State *L, int name, int field) {
  name = lua_absindex(L, name);
  field = field == 0 ? 0 : lua_absindex(L, field);
  luaL_where(L, 1);
  push_removed(L, name, field);
  lua_concat(L, 2);
  lua_error(L);
  abort(); /* lua_error does not return */
}

bool cosmic_surface_push_removed_library (lua_State *L, const char *name) {
  for (const struct removed *r = removed_names; r->name != NULL; r++) {
    if (r->fields && strcmp(r->name, name) == 0) {
      lua_pushstring(L, name);
      push_removed(L, -1, 0);
      lua_remove(L, -2);
      return true;
    }
  }
  return false;
}

/* A field of a removed library's stand-in, read or written: the
 * library's name is upvalue 1, the field argument 2. */
static int removed_field (lua_State *L) {
  raise_removed(L, lua_upvalueindex(1), 2);
}

/* The stand-in itself, called. */
static int removed_call (lua_State *L) {
  raise_removed(L, lua_upvalueindex(1), 0);
}

/* The fields of `package` the surface removed: a module comes only from
 * the database, so none of them has a use. Each is the name of an entry
 * cosmic.removed's `package.` replacements carry. */
static const char *const removed_package_fields[] = {
  "path", "cpath", "loadlib", "searchpath", NULL,
};

static bool removed_package_field (lua_State *L, int field) {
  if (lua_type(L, field) != LUA_TSTRING) {
    return false;
  }
  const char *name = lua_tostring(L, field);
  for (const char *const *f = removed_package_fields; *f != NULL; f++) {
    if (strcmp(*f, name) == 0) {
      return true;
    }
  }
  return false;
}

/* `package`'s __index, reached for a field the table lacks: one of the
 * removed fields says what to write instead, any other is nil. */
static int package_missing (lua_State *L) {
  if (removed_package_field(L, 2)) {
    lua_pushliteral(L, "package");
    raise_removed(L, -1, 2);
  }
  lua_pushnil(L);
  return 1;
}

/* `package`'s __newindex: a removed field is refused as a read is, and
 * any other field is set as an ordinary table's. */
static int package_assign (lua_State *L) {
  if (removed_package_field(L, 2)) {
    lua_pushliteral(L, "package");
    raise_removed(L, -1, 2);
  }
  lua_settop(L, 3);
  lua_rawset(L, 1);
  return 0;
}

/* Reached when a program reads a global nothing defines: a removed
 * library's stand-in (upvalue 1 maps each such name to one), a removed
 * function's replacement raised, or nil for any other name. */
static int surface_missing (lua_State *L) {
  lua_pushvalue(L, 2);
  lua_rawget(L, lua_upvalueindex(1));
  if (lua_istable(L, -1)) {
    return 1;
  }
  if (lua_toboolean(L, -1)) {
    raise_removed(L, 2, 0);
  }
  lua_pushnil(L);
  return 1;
}

static void open_library (lua_State *L, const char *name, lua_CFunction opener,
                          int global) {
  luaL_requiref(L, name, opener, global);
  lua_pop(L, 1);
}

static void clear_field (lua_State *L, const char *table, const char *field) {
  lua_getglobal(L, table);
  lua_pushnil(L);
  lua_setfield(L, -2, field);
  lua_pop(L, 1);
}

/*
 * The state's allocator: the C library's, with a few freed big blocks
 * kept for the next allocation of their size. musl hands a block past
 * 32 KiB to the kernel and back on every allocation and free, so a loop
 * of 64 KiB strings -- the chunk every stream reads in -- pays an mmap
 * and an munmap per string, and runs at a sixth of the speed of one at
 * 24 KiB. A block from 32 KiB to 2 MiB is rounded up to one of four
 * sizes per power of two, and a freed one is kept instead of freed, up
 * to 8 MiB in all. A collection over a heap of some megabytes frees a
 * hundred or more blocks of one size at once, and a loop then allocates
 * as many again: a size keeps enough of them that the 8 MiB, not its
 * count, is the bound (with 64 a size, a loop of 60 KB strings missed
 * the cache for a third of them). One size may so hold all 8 MiB, and
 * the others then miss until its blocks are taken again. Everything
 * else, and anything the cache has no room for, is plain malloc,
 * realloc and free.
 *
 * A block is filed under the largest size its C library says it can
 * hold, never under the size Lua asked for, so a block that came from
 * anywhere -- realloc, or luaL_newstate's own allocator before this one
 * replaced it -- is only ever handed out for as much as it holds.
 */
#define CACHE_SIZES 24         /* 40, 48, 56, 64, 80, ... 2048 KiB */
#define CACHE_ABOVE (32 << 10) /* no block Lua asked for as this or less is kept */
#define CACHE_BUDGET (8 << 20) /* bytes kept in all */
/* Blocks kept per size: as many as the budget holds of the smallest, 204. */
#define CACHE_DEPTH (CACHE_BUDGET / (5 << 13))

/* Whether the cache keeps anything. AddressSanitizer sees a read past a block,
 * or of a freed one, only where the block is malloc's, of the size asked for. */
#define CACHE_KEEPS (!__has_feature(address_sanitizer))

static struct {
  void *blocks[CACHE_SIZES][CACHE_DEPTH];
  size_t usable[CACHE_SIZES][CACHE_DEPTH];
  int count[CACHE_SIZES];
  size_t bytes;
} cache;

/* The size of cache entry `i`: five to eight eighths of a power of two. */
static size_t cache_size (int i) {
  return (size_t)(5 + i % 4) << (13 + i / 4);
}

/* The smallest entry that holds `n` bytes, or -1 when `n` is not a size
 * the cache keeps. */
static int cache_fit (size_t n) {
  if (!CACHE_KEEPS || n <= CACHE_ABOVE || n > cache_size(CACHE_SIZES - 1)) return -1;
  int i = 0;
  while (cache_size(i) < n) i++;
  return i;
}

/* The largest entry a block of `usable` bytes can stand for, or -1. */
static int cache_floor (size_t usable) {
  if (!CACHE_KEEPS || usable < cache_size(0) || usable > 2 * cache_size(CACHE_SIZES - 1))
    return -1;
  int i = CACHE_SIZES - 1;
  while (cache_size(i) > usable) i--;
  return i;
}

/* Frees `block`, which Lua asked for as `osize` bytes, or keeps it.
 * Nearly every block Lua frees is small, and asking the C library what
 * each one holds is a tenth of the instructions of a loop that makes
 * closures, so a small one is freed unasked. That frees the block of a
 * buffer that shrank to a small size in place, too. */
static void cache_release (void *block, size_t osize) {
  if (osize <= CACHE_ABOVE) {
    free(block);
    return;
  }
  size_t usable = COSMIC_USABLE_SIZE(block);
  int i = cache_floor(usable);
  if (i >= 0 && cache.count[i] < CACHE_DEPTH &&
      cache.bytes + usable <= CACHE_BUDGET) {
    cache.blocks[i][cache.count[i]] = block;
    cache.usable[i][cache.count[i]] = usable;
    cache.count[i]++;
    cache.bytes += usable;
    return;
  }
  free(block);
}

static void *cache_take (int i) {
  if (cache.count[i] == 0) return malloc(cache_size(i));
  cache.count[i]--;
  cache.bytes -= cache.usable[i][cache.count[i]];
  return cache.blocks[i][cache.count[i]];
}

/* Lua's resize of `block` (osize bytes; with block NULL, osize names the
 * kind of object, not a size) to `nsize` bytes, nsize not 0. */
static void *cached_resize (void *block, size_t osize, size_t nsize) {
  int fit = cache_fit(nsize);
  if (block == NULL) return fit < 0 ? malloc(nsize) : cache_take(fit);
  if (fit < 0) return realloc(block, nsize);
  if (cache_floor(COSMIC_USABLE_SIZE(block)) == fit) return block;
  void *moved = cache_take(fit);
  if (moved == NULL) return realloc(block, nsize);
  memcpy(moved, block, osize < nsize ? osize : nsize);
  cache_release(block, osize);
  return moved;
}

/* The bytes the state's blocks hold, as Lua asked for them: its objects,
 * which LUA_GCCOUNT counts, and the blocks it counts not -- a buffer's
 * box as luaL_Buffer grows it, and the external string luaL_pushresult
 * makes of it (table.concat, a stream's read, gsub). Lua hands every
 * block back with the size it asked for it (osize), so the sum is exact.
 * One state runs in a process, on one thread. The blocks
 * luaL_newstate's own allocator made are counted as the state's objects
 * were when this allocator replaced it (cosmic_surface_open), exactly,
 * so the sum stays at or above 0; it is signed, and read clamped at 0,
 * as a guard only. */
static int64_t allocated;
/* The bytes of each block made or made larger, ever. */
static int64_t given;

static void *cached_alloc (void *unused, void *block, size_t osize,
                           size_t nsize) {
  (void)unused;
  if (nsize == 0) {
    cache_release(block, osize);
    if (block != NULL) allocated -= (int64_t)osize;
    return NULL;
  }
  void *held = cached_resize(block, osize, nsize);
  if (held != NULL) {
    /* `osize` of no block is the kind of object it is for. */
    if (block == NULL) osize = 0;
    allocated += (int64_t)nsize - (int64_t)osize;
    if (nsize > osize) given += (int64_t)nsize;
  }
  return held;
}

size_t cosmic_surface_allocated (void) {
  return allocated > 0 ? (size_t)allocated : 0;
}

int64_t cosmic_surface_given (void) {
  return given;
}

void cosmic_surface_close (lua_State *L) {
  cosmic_profile_release(L);
  lua_close(L);
  for (int i = 0; i < CACHE_SIZES; i++) {
    while (cache.count[i] > 0) free(cache_take(i));
  }
}

/* lua_finish, of patch/lua/44-exit-finalize-all-api.txt: declared here,
 * as the core's C is read against the unpatched tree. */
LUA_API void lua_finish (lua_State *L);

void cosmic_surface_finish (lua_State *L) {
#ifdef COSMIC_CHECKED
  /* The checked core frees all, so Lua's own asserts there (every byte
   * and every interned string given back, lstate.c and lgc.c) still
   * run at each exit. */
  cosmic_surface_close(L);
#else
  cosmic_profile_release(L);
  lua_finish(L);
#endif
}

/* The registry key of the template of the environment `load` gives a
 * chunk it is given none for. */
#define COSMIC_LOAD_ENV "cosmic.load_env"

/* The globals a chunk built by `load` with no environment of its own can
 * read (`print` writes to the host's standard output, as it does for
 * every chunk): the base functions that reach nothing else and share no state
 * with the host (so not `collectgarbage`, which stops or restarts the
 * host's collector, nor `warn`, which switches the host's warnings), and
 * the libraries (copied, below). Neither `require` nor `package` is
 * among them, nor `_G` or `_ENV`, and the table has no metatable, so no
 * path leads from it to either. A program that needs more passes an
 * environment. */
static const char *const load_env_names[] = {
  "assert", "error", "ipairs", "must", "next", "pairs", "pcall", "print",
  "rawequal", "rawget", "rawlen", "rawset", "select", "setmetatable",
  "tonumber", "tostring", "type", "xpcall", "_VERSION", NULL,
};

/* The libraries a chunk reads, each copied for it so that a chunk that
 * assigns into `string` or `table` changes its own and nothing else. */
static const char *const load_env_libraries[] = {
  "coroutine", "math", "string", "table", "utf8", NULL,
};

/* What a copy leaves out: `string.dump`, which makes the binary chunk
 * that crafted bytecode imitates, and `math.random` and
 * `math.randomseed`, whose state is the host's, not the chunk's. (A
 * method call on a string, `("x").dump`, still reaches the host's
 * `string.dump` through the real metatable; that is harmless, since a
 * chunk can load text alone.) */
static const char *const load_env_left_out[][2] = {
  {"string", "dump"}, {"math", "random"}, {"math", "randomseed"}, {NULL, NULL},
};

/* Pushes a copy of the table at `from`, and with `deep` a copy of each
 * table in it too, one level down. */
static void copy_table (lua_State *L, int from, bool deep) {
  from = lua_absindex(L, from);
  lua_createtable(L, 0, 32);
  lua_pushnil(L);
  while (lua_next(L, from) != 0) {
    if (deep && lua_type(L, -1) == LUA_TTABLE) {
      copy_table(L, -1, false);
      lua_remove(L, -2);
    }
    lua_pushvalue(L, -2);
    lua_insert(L, -2);
    lua_rawset(L, -4);
  }
}

/* `getmetatable`, except that the metatable of a string it returns is a
 * copy whose `__index` is a copy of the template's `string`. (A method
 * call on a string, `("x"):rep(2)`, goes through the real metatable to
 * the host's own library, which a chunk cannot reach to change.) Upvalue
 * 1 is Lua's own. */
static int surface_getmetatable (lua_State *L) {
  lua_settop(L, 1);
  if (lua_type(L, 1) == LUA_TSTRING) {
    lua_createtable(L, 0, 1);
    lua_getfield(L, LUA_REGISTRYINDEX, COSMIC_LOAD_ENV);
    lua_getfield(L, -1, "string");
    copy_table(L, -1, false);
    lua_setfield(L, 2, "__index");
    lua_settop(L, 2);
    return 1;
  }
  lua_pushvalue(L, lua_upvalueindex(1));
  lua_insert(L, 1);
  lua_call(L, 1, 1);
  return 1;
}

/* Lua's `load` (upvalue 1), except that it reads text alone, and that a
 * chunk given no environment gets a fresh copy of the template above
 * rather than the globals. A binary chunk is code no checker read, and
 * Lua checks no bytecode: a hand-made one reaches OP_CLASSOF, and
 * anything else an instruction can do, through any environment. So a
 * mode that holds 'b' is refused, as is one that holds 'c', which reads
 * the class forms; the tree loads its own bytecode through
 * internal.cosmic.compiled's `load_binary`, and the Lua the compiler
 * writes through its `load`. A binary chunk passed with no mode, or the
 * mode "t", is refused by Lua itself ("attempt to load a binary chunk").
 * An environment passed as the fourth argument, nil included, is Lua's
 * own rule. Its chunk is never named with '@' (surface_require). */
static int surface_load (lua_State *L) {
  int count = lua_gettop(L);
  if (lua_type(L, 3) == LUA_TSTRING) {
    const char *mode = lua_tostring(L, 3);
    if (strchr(mode, 'c') != NULL)
      return luaL_argerror(L, 3,
                           "mode 'c' is the compiler's (internal.cosmic.compiled)");
    if (strchr(mode, 'b') != NULL)
      return luaL_argerror(L, 3,
                           "mode 'b' is refused: a binary chunk is code no checker "
                           "read, which Lua does not check either; load the "
                           "source text instead");
  }
  if (count < 3) {
    lua_settop(L, 3);
    count = 3;
  }
  /* A name that begins with '@' names a chunk the store or the compiler
   * loaded, which surface_require trusts; this chunk is named with '='
   * instead, which Lua shows the same way. */
  if (lua_type(L, 2) == LUA_TSTRING) {
    const char *name = lua_tostring(L, 2);
    if (name[0] == '@') {
      lua_pushfstring(L, "=%s", name + 1);
      lua_replace(L, 2);
    }
  }
  lua_pushliteral(L, "t");
  lua_replace(L, 3);
  if (count < 4) {
    lua_getfield(L, LUA_REGISTRYINDEX, COSMIC_LOAD_ENV);
    copy_table(L, -1, true);
    lua_remove(L, -2);
    count = 4;
  }
  lua_pushvalue(L, lua_upvalueindex(1));
  lua_insert(L, 1);
  lua_call(L, count, LUA_MULTRET);
  return lua_gettop(L);
}

/* `load` for the Lua the compiler writes: the text at argument 1, as the
 * chunk named by argument 2, with the table at argument 3 as its
 * environment, read in the mode that takes the class forms of
 * patch/lua/ (`{ ... } @ C` and `@v`). The `load` above refuses that mode
 * and every other loader of text leaves it out, so no text but what is
 * loaded here spells `@v`, which reads a metatable whatever `__metatable`
 * says. A binary chunk is no text, and the global `load` refuses one
 * (surface_load): only `load_binary` below reads bytecode. The chunk, or
 * nil and Lua's message, as `load` returns. */
static int compiled_load (lua_State *L) {
  size_t length;
  const char *text = luaL_checklstring(L, 1, &length);
  const char *name = luaL_checkstring(L, 2);
  luaL_checktype(L, 3, LUA_TTABLE);
  lua_settop(L, 3);
  if (luaL_loadbufferx(L, text, length, name, "tc") != LUA_OK) return cosmic_refused_from_top(L);
  lua_pushvalue(L, 3);
  lua_setupvalue(L, -2, 1); /* a main chunk's one upvalue, _ENV */
  return 1;
}

/* `load` for bytecode the tree dumped itself (internal.build.lua_tail's checks of
 * what it wrote, and the tests of the dump format and the class forms):
 * the binary chunk at argument 1, as the chunk named by argument 2, with
 * the table at argument 3 as its environment. Lua checks no bytecode, so
 * this is the one way to load it, and only the modules the tree check
 * `requirers` names may require this module. The chunk, or nil and
 * Lua's message, as `load` returns. */
static int compiled_load_binary (lua_State *L) {
  size_t length;
  const char *bytes = luaL_checklstring(L, 1, &length);
  const char *name = luaL_checkstring(L, 2);
  luaL_checktype(L, 3, LUA_TTABLE);
  lua_settop(L, 3);
  if (luaL_loadbufferx(L, bytes, length, name, "b") != LUA_OK) return cosmic_refused_from_top(L);
  /* A main chunk's first upvalue is _ENV; a dumped function may have
   * none, and then the table is left to pop, as `load` sets it only where
   * there is one. */
  lua_pushvalue(L, 3);
  if (lua_setupvalue(L, -2, 1) == NULL) lua_pop(L, 1);
  return 1;
}

/* The function at 1 called with the arguments after it, and the first value
 * it returns. The call is made from C, so an `error(e, 2)` in the function
 * finds no line to name, rather than one of the tool's. The function may
 * yield, as a program in a page does where it waits. */
static int compiled_called (lua_State *L, int status, lua_KContext context) {
  (void)L;
  (void)status;
  (void)context;
  return 1;
}

static int compiled_call (lua_State *L) {
  luaL_checktype(L, 1, LUA_TFUNCTION);
  lua_callk(L, lua_gettop(L) - 1, 1, 0, compiled_called);
  return compiled_called(L, LUA_OK, 0);
}

static int open_compiled (lua_State *L) {
  lua_createtable(L, 0, 4);
  lua_pushcfunction(L, compiled_call);
  lua_setfield(L, -2, "call");
  lua_pushcfunction(L, cosmic_store_give_words);
  lua_setfield(L, -2, "give_words");
  lua_pushcfunction(L, compiled_load);
  lua_setfield(L, -2, "load");
  lua_pushcfunction(L, compiled_load_binary);
  lua_setfield(L, -2, "load_binary");
  return 1;
}

/* The prefix of the modules that are the tool's own raw C tables
 * (core/store.c's `raw_values`), which a program reaches only through the
 * public modules that wrap them. */
static const char internal_prefix[] = "internal.cosmic";

/* The tool's modules that run a name, a text, a file or a store their
 * caller chose as chunks of the tree, which are served the raw tables:
 * one would hand them to a chunk that asks it. The checker refuses a
 * project the same (internal/build/project_refusals.tl's `loaders`,
 * which core/load_env_test.tl holds this list to). */
static const char *const tree_loaders[] = {
  "internal.build.load_module", "internal.build.standalone",
  "internal.build.test_worker", "cmd.cosmic.agent_worker",
  "cmd.cosmic.dispatch", "cmd.cosmic.eval", "cmd.cosmic.invoke",
  "cmd.cosmic.main", NULL,
};

/* Whether `name` is a module served only to the tree's own code: one
 * under `internal.cosmic`, one of `tree_loaders`, or `package` (its
 * `loaded`, `preload` and `searchers` hold every raw table) and `_G`
 * (which holds `package`), modules too by the names luaL_requiref gave
 * them. */
static bool tree_only (const char *name) {
  size_t prefix = sizeof internal_prefix - 1;
  if (strncmp(name, internal_prefix, prefix) == 0 &&
      (name[prefix] == '\0' || name[prefix] == '.')) return true;
  for (const char *const *loader = tree_loaders; *loader != NULL; loader++)
    if (strcmp(name, *loader) == 0) return true;
  return strcmp(name, LUA_LOADLIBNAME) == 0 || strcmp(name, LUA_GNAME) == 0;
}

/* The coroutine the program's main function runs in, where it is not the
 * main thread. */
static lua_State *main_coroutine;

#if defined(__wasm__)
void cosmic_surface_set_main (lua_State *L) { main_coroutine = L; }
#endif

/* Whether the tree's own code asked for the module that the running
 * surface_require is to load: a chunk named with '@', as the store and
 * the compiler name theirs and surface_load never does, whose own
 * instruction calls the global `require`. A tree function that calls what
 * it was handed calls it by another name, or by none: `f(item)`, an
 * `xpcall` handler over what it raises, a metamethod, an iterator. So a
 * loaded chunk that hands `require` to one borrows no trust. Nor is a call
 * through a C function the tree's: `pcall(require, name)` is refused to
 * the tree too, which writes `pcall(function() return require(name) end)`
 * for one of these modules. The bytecode the store ships keeps its source and
 * drops the names of upvalues, `_ENV` among them (internal/build/lua_tail.tl),
 * so its globals are each a "field" to lua_getinfo. With no Lua function
 * below, the caller is the core's own C on the main thread, or a coroutine
 * whose body is `require` itself, which any chunk can make. */
static bool asked_by_tree (lua_State *L) {
  lua_Debug ar;
  int level = 1;
  for (;; level++) {
    if (!lua_getstack(L, level, &ar)) {
      bool main_thread = lua_pushthread(L) == 1;
      lua_pop(L, 1);
      return main_thread || L == main_coroutine;
    }
    if (!lua_getinfo(L, "S", &ar)) return false;
    if (strcmp(ar.what, "C") != 0) break;
  }
  if (level != 1 || ar.source[0] != '@') return false;
  if (!lua_getstack(L, 0, &ar) || !lua_getinfo(L, "n", &ar)) return false;
  return ar.name != NULL && strcmp(ar.name, "require") == 0 &&
         (strcmp(ar.namewhat, "global") == 0 ||
          strcmp(ar.namewhat, "field") == 0);
}

/* Lua's `require` (upvalue 1), except that a module kept to the tree
 * (tree_only) is served only where a tree chunk calls it (asked_by_tree).
 * The checker refuses a `require` of one in a project's code
 * (internal/build/project_refusals.tl), but no checker read the text a
 * program hands to `load`, which may name any module through a `require`
 * its environment holds. A public module that requires its raw table on
 * such a chunk's behalf is its own caller, and is served. What counts is
 * the source a chunk carries, which a stripped dump drops ("=?", refused)
 * and bytecode attached unchecked may name as it likes; such bytecode is
 * trusted whole already. */
static int surface_require (lua_State *L) {
  const char *name = luaL_checkstring(L, 1);
  if (tree_only(name) && !asked_by_tree(L))
    return luaL_error(L, "require(\"%s\"): internal.cosmic, `package`, `_G` "
                         "and the tool's loaders are the tool's own, served "
                         "to its own code where that calls `require` "
                         "directly, not to a chunk that load built nor "
                         "through pcall: require the public module that "
                         "wraps what it needs", name);
  lua_pushvalue(L, lua_upvalueindex(1));
  lua_insert(L, 1);
  lua_call(L, lua_gettop(L) - 1, LUA_MULTRET);
  return lua_gettop(L);
}

/* Replaces the global `load` with surface_load, and makes the template
 * of the environment it gives a chunk, whose libraries are copies made
 * now, so that a later change to the host's does not reach it. The
 * `load` in the template is the same text-only one. Replaces the global
 * `require` with surface_require. */
static void install_load (lua_State *L) {
  lua_getglobal(L, "load");
  lua_pushvalue(L, -1);
  lua_pushcclosure(L, surface_load, 1);
  lua_createtable(L, 0, 32);
  for (const char *const *name = load_env_names; *name != NULL; name++) {
    lua_getglobal(L, *name);
    lua_setfield(L, -2, *name);
  }
  for (const char *const *name = load_env_libraries; *name != NULL; name++) {
    lua_getglobal(L, *name);
    copy_table(L, -1, false);
    lua_remove(L, -2);
    lua_setfield(L, -2, *name);
  }
  for (int i = 0; load_env_left_out[i][0] != NULL; i++) {
    lua_getfield(L, -1, load_env_left_out[i][0]);
    lua_pushnil(L);
    lua_setfield(L, -2, load_env_left_out[i][1]);
    lua_pop(L, 1);
  }
  lua_getglobal(L, "getmetatable");
  lua_pushcclosure(L, surface_getmetatable, 1);
  lua_setfield(L, -2, "getmetatable");
  lua_pushvalue(L, -2);
  lua_setfield(L, -2, "load");
  lua_setfield(L, LUA_REGISTRYINDEX, COSMIC_LOAD_ENV);
  lua_pop(L, 1);
  lua_pushcclosure(L, surface_load, 1);
  lua_setglobal(L, "load");
  lua_getglobal(L, "require");
  lua_pushcclosure(L, surface_require, 1);
  lua_setglobal(L, "require");
}

/* lua_setinert, of patch/lua/26-finalizers-at-c-calls-inert-gc.txt: declared
 * here, as the core's C is read against the unpatched tree. */
LUA_API int lua_setinert (lua_State *L, int idx);

/* Names to the VM each C function of the standard library the checker
 * counts as running no code of the program (lang/check/tests.tl's
 * [`Tests.inert_callee`] and [`Tests.quiet_callee`]), so a Lua function's
 * call of one runs no pending finalizer, which a call of any other C
 * function does (patch/lua/31-finalizers-at-c-calls-run-call.txt). Every
 * function of `string`, `math` and `utf8`; `table.concat`,
 * `table.unpack` and `table.insert`; the base functions below, and the
 * iterators `ipairs` and `pairs` return (`ipairs`'s own and `next`,
 * which a generic for calls at each step); and `print`, which writes
 * the strings of plain values (surface_print). `math.random` and
 * `math.randomseed` are closures, named by their C function. False when the VM's
 * list is full, which a new function of one of those libraries could
 * make it. */
bool cosmic_surface_set_inert (lua_State *L, int idx) {
  return lua_setinert(L, idx) != 0;
}

static bool mark_inert (lua_State *L) {
  static const char *const base[] = {
    "assert", "must", "type", "tostring", "tonumber", "select", "rawlen",
    "ipairs", "pairs", "next",
  };
  static const char *const libraries[] = {
    LUA_STRLIBNAME, LUA_MATHLIBNAME, LUA_UTF8LIBNAME,
  };
  static const char *const table[] = {"concat", "unpack", "insert"};
  bool full = false;
  for (size_t i = 0; i < sizeof base / sizeof base[0]; i++) {
    lua_getglobal(L, base[i]);
    full |= !lua_setinert(L, -1);
    lua_pop(L, 1);
  }
  for (size_t i = 0; i < sizeof libraries / sizeof libraries[0]; i++) {
    lua_getglobal(L, libraries[i]);
    lua_pushnil(L);
    while (lua_next(L, -2) != 0) {
      full |= !lua_setinert(L, -1);
      lua_pop(L, 1);
    }
    lua_pop(L, 1);
  }
  lua_getglobal(L, LUA_TABLIBNAME);
  for (size_t i = 0; i < sizeof table / sizeof table[0]; i++) {
    lua_getfield(L, -1, table[i]);
    full |= !lua_setinert(L, -1);
    lua_pop(L, 1);
  }
  lua_pop(L, 1);
  lua_pushcfunction(L, surface_print);
  full |= !lua_setinert(L, -1);
  lua_pop(L, 1);
  /* `ipairs`'s iterator is static to lbaselib.c: the first value it
   * returns for an empty table. */
  lua_getglobal(L, "ipairs");
  lua_newtable(L);
  lua_call(L, 1, 3);
  full |= !lua_setinert(L, -3);
  lua_pop(L, 3);
  return !full;
}

/* Returns `x` rounded by `round` as an integer, or raises: Lua's own
 * `math.floor` and `math.ceil` return a float where no integer equals the
 * result (1e300, an infinity, NaN), and their declared type is an integer. */
static int whole (lua_State *L, lua_Number (*round)(lua_Number)) {
  if (lua_isinteger(L, 1)) {
    lua_settop(L, 1);
    return 1;
  }
  lua_Number x = round(luaL_checknumber(L, 1));
  /* False of a NaN too. */
  if (!(x >= -0x1p63 && x < 0x1p63)) {
    return luaL_argerror(L, 1, "number has no integer representation");
  }
  lua_pushinteger(L, (lua_Integer)x);
  return 1;
}

static int surface_floor (lua_State *L) {
  return whole(L, floor);
}

static int surface_ceil (lua_State *L) {
  return whole(L, ceil);
}

/* The longest list [`surface_sort`] sorts on the stack. */
#define STACK_SORT 16

/* Whether the value at `a` goes before the one at `b`: by the comparator at
 * 2, or by `<` where that is nil. Leaves the stack as it was. */
static int goes_before (lua_State *L, int a, int b) {
  if (lua_isnil(L, 2)) {
    return lua_compare(L, a, b, LUA_OPLT);
  }
  lua_pushvalue(L, 2);
  lua_pushvalue(L, a);
  lua_pushvalue(L, b);
  lua_call(L, 2, 1);
  int before = lua_toboolean(L, -1);
  lua_pop(L, 1);
  return before;
}

/* Sorts the values from `first` to the top of the stack by the comparator
 * at 2, or by `<` where that is nil: each goes in where a binary search of
 * those before it says. An order that contradicts itself ends all the same. */
static void sort_on_stack (lua_State *L, int first) {
  int last = lua_gettop(L);
  luaL_checkstack(L, 3, NULL);
  for (int i = first + 1; i <= last; i++) {
    int low = first, high = i;
    while (low < high) {
      /* The first look is at the last value, where a sorted list ends it. */
      int middle = high == i ? i - 1 : (low + high) / 2;
      if (goes_before(L, i, middle)) {
        high = middle;
      } else {
        low = middle + 1;
      }
    }
    if (low < i) {
      lua_pushvalue(L, i);
      lua_insert(L, low);
      lua_remove(L, i + 1);
    }
  }
}

/* `table.sort(list, comp?)` over a copy of the list, which it writes back
 * sorted. Lua's own sort, the upvalue, takes the length once and sorts in
 * place, so a comparator (or an `__lt`) that shortens the list would be
 * given nil, which its declared parameters say it never is. No comparator
 * reaches the copy. A short one is on the stack, and costs no table. */
static int surface_sort (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  lua_settop(L, 2);
  lua_Integer n = luaL_len(L, 1);
  if (n < 2) {
    return 0;
  }
  luaL_argcheck(L, n < INT_MAX, 1, "array too big");
  int runs_code = !lua_isnil(L, 2);
  if (runs_code) {
    luaL_checktype(L, 2, LUA_TFUNCTION);
  } else {
    /* One element with an `__lt` runs code, wherever it stands. */
    for (lua_Integer i = 1; i <= n && !runs_code; i++) {
      int kind = lua_geti(L, 1, i);
      runs_code = kind == LUA_TTABLE || kind == LUA_TUSERDATA;
      lua_pop(L, 1);
    }
  }
  if (runs_code && n <= STACK_SORT) {
    luaL_checkstack(L, STACK_SORT, NULL);
    for (lua_Integer i = 1; i <= n; i++) {
      lua_geti(L, 1, i);
    }
    sort_on_stack(L, 3);
    for (lua_Integer i = n; i >= 1; i--) {
      lua_seti(L, 1, i);
    }
    return 0;
  }
  if (runs_code) {
    lua_createtable(L, (int)n, 0);
    for (lua_Integer i = 1; i <= n; i++) {
      lua_geti(L, 1, i);
      lua_rawseti(L, 3, i);
    }
  } else {
    lua_pushvalue(L, 1);
  }
  lua_pushvalue(L, lua_upvalueindex(1));
  lua_pushvalue(L, 3);
  lua_pushvalue(L, 2);
  lua_call(L, 2, 0);
  if (runs_code) {
    for (lua_Integer i = 1; i <= n; i++) {
      lua_rawgeti(L, 3, i);
      lua_seti(L, 1, i);
    }
  }
  return 0;
}

lua_State *cosmic_surface_open (const char *logical_executable) {
  lua_State *L = luaL_newstate();
  if (L == NULL) {
    return NULL;
  }
  /* lauxlib's own state keeps its panic and warning handlers; only the
   * allocator changes, before anything but the state itself is made. */
  lua_setallocf(L, cached_alloc, NULL);
  /* What the state holds already came from luaL_newstate's allocator, and
   * is all objects, which the collector counts. */
  allocated = (int64_t)lua_gc(L, LUA_GCCOUNT, 0) * 1024 + lua_gc(L, LUA_GCCOUNTB, 0);

  if (logical_executable != NULL) {
    lua_pushstring(L, logical_executable);
    lua_setfield(L, LUA_REGISTRYINDEX, COSMIC_LOGICAL_EXECUTABLE);
  }

  open_library(L, LUA_GNAME, luaopen_base, 1);
  open_library(L, LUA_LOADLIBNAME, luaopen_package, 1);
  open_library(L, LUA_COLIBNAME, luaopen_coroutine, 1);
  open_library(L, LUA_TABLIBNAME, luaopen_table, 1);
  lua_getglobal(L, LUA_TABLIBNAME);
  lua_getfield(L, -1, "sort");
  lua_pushcclosure(L, surface_sort, 1);
  lua_setfield(L, -2, "sort");
  lua_pop(L, 1);
  open_library(L, LUA_STRLIBNAME, luaopen_string, 1);
  open_library(L, LUA_MATHLIBNAME, luaopen_math, 1);
  lua_getglobal(L, LUA_MATHLIBNAME);
  lua_pushcfunction(L, surface_floor);
  lua_setfield(L, -2, "floor");
  lua_pushcfunction(L, surface_ceil);
  lua_setfield(L, -2, "ceil");
  lua_pop(L, 1);
  open_library(L, LUA_UTF8LIBNAME, luaopen_utf8, 1);
  lua_pushcfunction(L, cosmic_must);
  lua_setglobal(L, "must");
  if (!mark_inert(L)) {
    cosmic_surface_close(L);
    return NULL;
  }

  /* The native coverage collector hooks lines in C and is exposed only
   * through the store searcher's trust-gated internal module. */
  cosmic_coverage_install(L);
  cosmic_store_set_raw(L, "internal.cosmic.debug");
  cosmic_profile_install(L);

  lua_pushnil(L);
  lua_setglobal(L, "dofile");
  lua_pushnil(L);
  lua_setglobal(L, "loadfile");

  /* A file path never resolves to a module: the database is the only
   * module source, and the searcher that reads it is installed later. */
  clear_field(L, LUA_LOADLIBNAME, "path");
  clear_field(L, LUA_LOADLIBNAME, "cpath");
  clear_field(L, LUA_LOADLIBNAME, "loadlib");
  clear_field(L, LUA_LOADLIBNAME, "searchpath");
  /* No __metatable, as with the stand-ins below and _G's: a program that
   * removes this metatable gets plain nils back. */
  lua_getglobal(L, LUA_LOADLIBNAME);
  lua_createtable(L, 0, 2);
  lua_pushcfunction(L, package_missing);
  lua_setfield(L, -2, "__index");
  lua_pushcfunction(L, package_assign);
  lua_setfield(L, -2, "__newindex");
  lua_setmetatable(L, -2);
  lua_pop(L, 1);

  lua_pushcfunction(L, surface_print);
  lua_setglobal(L, "print");

  lua_getfield(L, LUA_REGISTRYINDEX, LUA_PRELOAD_TABLE);
  lua_pushcfunction(L, cosmic_open_syscalls);
  lua_setfield(L, -2, "cosmic.sys");
  lua_pushcfunction(L, open_errors);
  lua_setfield(L, -2, "internal.cosmic.errors");
  lua_pushcfunction(L, open_globals);
  lua_setfield(L, -2, "internal.cosmic.globals");
  lua_pushcfunction(L, open_compiled);
  lua_setfield(L, -2, "internal.cosmic.compiled");
  lua_pushcfunction(L, cosmic_open_testing);
  lua_setfield(L, -2, "internal.cosmic.testing");
  lua_pop(L, 1);

  lua_newtable(L);
  for (const struct removed *r = removed_names; r->name != NULL; r++) {
    if (!r->fields) {
      lua_pushboolean(L, 1);
      lua_setfield(L, -2, r->name);
      continue;
    }
    lua_newtable(L); /* the stand-in */
    lua_createtable(L, 0, 3);
    lua_pushstring(L, r->name);
    lua_pushcclosure(L, removed_field, 1);
    lua_setfield(L, -2, "__index");
    lua_pushstring(L, r->name);
    lua_pushcclosure(L, removed_field, 1);
    lua_setfield(L, -2, "__newindex");
    lua_pushstring(L, r->name);
    lua_pushcclosure(L, removed_call, 1);
    lua_setfield(L, -2, "__call");
    lua_setmetatable(L, -2);
    lua_setfield(L, -2, r->name);
  }
  lua_pushglobaltable(L);
  lua_newtable(L);
  lua_pushvalue(L, -3);
  lua_pushcclosure(L, surface_missing, 1);
  lua_setfield(L, -2, "__index");
  lua_setmetatable(L, -2);
  lua_pop(L, 2);

  install_load(L);

  return L;
}
