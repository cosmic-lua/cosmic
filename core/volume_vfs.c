/*
 * SQLite's file calls, for a database that is a file of a mounted volume
 * ([`cosmic.volume`]): each goes to a function of Teal, and what is in no
 * volume goes to SQLite's own VFS.
 */

#define _XOPEN_SOURCE 700

#include "volume_vfs.h"

#include <stdbool.h>
#include <string.h>

#include "check.h"
#include "lauxlib.h"
#include "sealed_vfs.h"
#include "sqlite3.h"

/* A file of a volume. */
struct volume_file {
  sqlite3_file base;
  /* The descriptor that the calls know it by. */
  lua_Integer fd;
  /* A database's locks and its shared memory are those of a file of the
   * system beside the volume's own database, opened through SQLite's own
   * VFS: NULL where nobody but this process has the volume, or nothing can
   * change it. */
  sqlite3_file *beside;
  sqlite3_filename beside_name;
  /* The lock level held, where `beside` is NULL. */
  int level;
  /* The path that it was opened by, which SQLite keeps. */
  sqlite3_filename name;
  /* What a write-ahead log's readers share, where nothing changes the
   * file: each connection then keeps it for itself. */
  void **regions;
  int region_count;
};

/* What a call answers for a file that is in no volume, and for one that is
 * to be made where nothing can be. */
#define ELSEWHERE (-1)
#define NOWHERE (-2)

/* The registry holds the table of calls and the thread that runs them at
 * the addresses of these two. SQLite calls from within whatever Lua is
 * running, so the calls have a stack of their own. */
static const char calls_key, thread_key;
static lua_State *caller;

/* One call of the table: what it is given, and what it answers. */
struct ask {
  const char *name;
  lua_Integer fd, amount, at;
  const void *bytes;
  size_t length;
  /* The answer: a number, or how many bytes a string
   * put in `out`, which holds `room`. */
  lua_Integer got;
  char *out;
  size_t room;
};

/* Runs under lua_pcall, so anything here may raise. */
static int ask_in_lua (lua_State *L) {
  struct ask *ask = lua_touserdata(L, 1);
  lua_rawgetp(L, LUA_REGISTRYINDEX, &calls_key);
  lua_getfield(L, -1, ask->name);
  lua_pushinteger(L, ask->fd);
  lua_pushinteger(L, ask->amount);
  lua_pushinteger(L, ask->at);
  if (ask->bytes != NULL) lua_pushlstring(L, ask->bytes, ask->length);
  else lua_pushliteral(L, "");
  lua_call(L, 4, 1);
  if (lua_type(L, -1) == LUA_TSTRING) {
    size_t length;
    const char *text = lua_tolstring(L, -1, &length);
    if (length > ask->room) return luaL_error(L, "sqlite: %s answered too much", ask->name);
    if (length > 0) memcpy(ask->out, text, length);
    if (length < ask->room) ask->out[length] = '\0';
    ask->got = (lua_Integer)length;
  }
  else if (lua_isinteger(L, -1)) ask->got = lua_tointeger(L, -1);
  else if (!lua_toboolean(L, -1)) return luaL_error(L, "sqlite: %s failed", ask->name);
  return 0;
}

static bool answered (struct ask *ask) {
  if (caller == NULL || !lua_checkstack(caller, LUA_MINSTACK)) return false;
  lua_pushcfunction(caller, ask_in_lua);
  lua_pushlightuserdata(caller, ask);
  if (lua_pcall(caller, 1, 0, 0) == LUA_OK) return true;
  lua_pop(caller, 1);
  return false;
}

/* The database that SQLite locked last. It locks one and then looks for its
 * journal and its log, by name. */
static struct volume_file *locked_last;

/* Whether the name of `f` is another file's by now, or none's. */
static bool has_moved (const struct volume_file *f) {
  struct ask ask = { .name = "moved", .fd = f->fd, .bytes = f->name, .length = strlen(f->name) };
  return !answered(&ask) || ask.got != 0;
}

/* Whether `path` is the journal or the log beside the database locked last,
 * and that no longer has its name: they are then another database's. */
static bool is_of_another (const char *path) {
  if (locked_last == NULL || locked_last->name == NULL) return false;
  size_t length = strlen(locked_last->name);
  if (strncmp(path, locked_last->name, length) != 0) return false;
  if (strcmp(path + length, "-journal") != 0 && strcmp(path + length, "-wal") != 0) return false;
  return has_moved(locked_last);
}

static int volume_close (sqlite3_file *file) {
  struct volume_file *f = (struct volume_file *)file;
  if (locked_last == f) locked_last = NULL;
  if (f->beside != NULL) {
    if (f->beside->pMethods != NULL) f->beside->pMethods->xClose(f->beside);
    sqlite3_free(f->beside);
    sqlite3_free_filename(f->beside_name);
  }
  struct ask ask = { .name = "close", .fd = f->fd };
  return answered(&ask) ? SQLITE_OK : SQLITE_IOERR_CLOSE;
}

static int volume_read (sqlite3_file *file, void *buf, int amount, sqlite3_int64 at) {
  struct ask ask = { .name = "read", .fd = ((struct volume_file *)file)->fd, .amount = amount, .at = at,
    .out = buf, .room = (size_t)amount };
  if (!answered(&ask)) return SQLITE_IOERR_READ;
  if (ask.got == amount) return SQLITE_OK;
  memset((char *)buf + ask.got, 0, (size_t)(amount - ask.got));
  return SQLITE_IOERR_SHORT_READ;
}

static int volume_write (sqlite3_file *file, const void *buf, int amount, sqlite3_int64 at) {
  struct ask ask = { .name = "write", .fd = ((struct volume_file *)file)->fd, .at = at, .bytes = buf,
    .length = (size_t)amount };
  return answered(&ask) ? SQLITE_OK : SQLITE_IOERR_WRITE;
}

static int volume_truncate (sqlite3_file *file, sqlite3_int64 size) {
  struct ask ask = { .name = "truncate", .fd = ((struct volume_file *)file)->fd, .amount = size };
  return answered(&ask) ? SQLITE_OK : SQLITE_IOERR_TRUNCATE;
}

static int volume_sync (sqlite3_file *file, int flags) {
  (void)flags;
  struct ask ask = { .name = "sync", .fd = ((struct volume_file *)file)->fd };
  return answered(&ask) ? SQLITE_OK : SQLITE_IOERR_FSYNC;
}

static int volume_size (sqlite3_file *file, sqlite3_int64 *out) {
  struct ask ask = { .name = "size", .fd = ((struct volume_file *)file)->fd };
  if (!answered(&ask)) return SQLITE_IOERR_FSTAT;
  *out = ask.got;
  return SQLITE_OK;
}

/* Goes to `level`, up or down, among the connections of this process. */
static int go_to (struct volume_file *f, int level) {
  struct ask ask = { .name = "lock", .fd = f->fd, .amount = level };
  if (!answered(&ask)) return SQLITE_IOERR_LOCK;
  if (ask.got == 0) return SQLITE_BUSY;
  f->level = level;
  return SQLITE_OK;
}

static int volume_lock (sqlite3_file *file, int level) {
  struct volume_file *f = (struct volume_file *)file;
  locked_last = f;
  if (f->beside != NULL) return f->beside->pMethods->xLock(f->beside, level);
  return f->level >= level ? SQLITE_OK : go_to(f, level);
}

static int volume_unlock (sqlite3_file *file, int level) {
  struct volume_file *f = (struct volume_file *)file;
  if (f->beside != NULL) return f->beside->pMethods->xUnlock(f->beside, level);
  return f->level <= level ? SQLITE_OK : go_to(f, level);
}

static int volume_check_reserved (sqlite3_file *file, int *out) {
  struct volume_file *f = (struct volume_file *)file;
  if (f->beside != NULL) return f->beside->pMethods->xCheckReservedLock(f->beside, out);
  struct ask ask = { .name = "reserved", .fd = f->fd };
  if (!answered(&ask)) return SQLITE_IOERR_CHECKRESERVEDLOCK;
  *out = ask.got != 0;
  return SQLITE_OK;
}

static int volume_control (sqlite3_file *file, int op, void *arg) {
  struct volume_file *f = (struct volume_file *)file;
  if (op == SQLITE_FCNTL_HAS_MOVED && f->name != NULL) {
    *(int *)arg = has_moved(f);
    return SQLITE_OK;
  }
  if (op != SQLITE_FCNTL_VFSNAME) return SQLITE_NOTFOUND;
  *(char **)arg = sqlite3_mprintf("volume");
  return SQLITE_OK;
}

/* Each write is a transaction of the volume's own database, whose log
 * keeps their order. */
static int volume_characteristics (sqlite3_file *file) {
  (void)file;
  return SQLITE_IOCAP_SEQUENTIAL | SQLITE_IOCAP_SAFE_APPEND | SQLITE_IOCAP_POWERSAFE_OVERWRITE;
}

static int volume_shm_map (sqlite3_file *file, int region, int size, int extend, void volatile **out) {
  struct volume_file *f = (struct volume_file *)file;
  if (f->beside != NULL) return f->beside->pMethods->xShmMap(f->beside, region, size, extend, out);
  *out = NULL;
  if (region >= f->region_count) {
    if (extend == 0) return SQLITE_OK;
    void **wider = sqlite3_realloc64(f->regions, (sqlite3_uint64)(region + 1) * sizeof *wider);
    if (wider == NULL) return SQLITE_IOERR_NOMEM;
    f->regions = wider;
    while (f->region_count <= region) {
      void *made = sqlite3_malloc64((sqlite3_uint64)size);
      if (made == NULL) return SQLITE_IOERR_NOMEM;
      memset(made, 0, (size_t)size);
      f->regions[f->region_count++] = made;
    }
  }
  *out = f->regions[region];
  return SQLITE_OK;
}

static int volume_shm_lock (sqlite3_file *file, int offset, int count, int flags) {
  struct volume_file *f = (struct volume_file *)file;
  return f->beside != NULL ? f->beside->pMethods->xShmLock(f->beside, offset, count, flags) : SQLITE_OK;
}

static void volume_shm_barrier (sqlite3_file *file) {
  struct volume_file *f = (struct volume_file *)file;
  if (f->beside != NULL) f->beside->pMethods->xShmBarrier(f->beside);
}

static int volume_shm_unmap (sqlite3_file *file, int gone) {
  struct volume_file *f = (struct volume_file *)file;
  if (f->beside != NULL) return f->beside->pMethods->xShmUnmap(f->beside, gone);
  while (f->region_count > 0) sqlite3_free(f->regions[--f->region_count]);
  sqlite3_free(f->regions);
  f->regions = NULL;
  return SQLITE_OK;
}

#define VOLUME_METHODS(version) { \
  .iVersion = version, \
  .xClose = volume_close, \
  .xRead = volume_read, \
  .xWrite = volume_write, \
  .xTruncate = volume_truncate, \
  .xSync = volume_sync, \
  .xFileSize = volume_size, \
  .xLock = volume_lock, \
  .xUnlock = volume_unlock, \
  .xCheckReservedLock = volume_check_reserved, \
  .xFileControl = volume_control, \
  .xDeviceCharacteristics = volume_characteristics, \
  .xShmMap = volume_shm_map, \
  .xShmLock = volume_shm_lock, \
  .xShmBarrier = volume_shm_barrier, \
  .xShmUnmap = volume_shm_unmap, \
}

/* The second has the memory that a write-ahead log's readers share. */
static const sqlite3_io_methods volume_methods = VOLUME_METHODS(1);
static const sqlite3_io_methods shared_methods = VOLUME_METHODS(2);

/* SQLite's own VFS, and the one here, which is a copy of it but for the
 * four calls that take a path. */
static sqlite3_vfs *system_vfs;
static sqlite3_vfs volume_vfs;

/* Opens the file of the system at `path` for the locks of `f`. A server of
 * a volume that mounts none has not installed this VFS: SQLite's default
 * is then the system's own. */
static int open_beside (struct volume_file *f, const char *path) {
  sqlite3_vfs *system = system_vfs != NULL ? system_vfs : sqlite3_vfs_find(NULL);
  if (system == NULL) return SQLITE_ERROR;
  f->beside_name = sqlite3_create_filename(path, "", "", 0, NULL);
  f->beside = sqlite3_malloc64((sqlite3_uint64)system->szOsFile);
  int rc = SQLITE_NOMEM;
  if (f->beside_name != NULL && f->beside != NULL) {
    memset(f->beside, 0, (size_t)system->szOsFile);
    rc = system->xOpen(system, f->beside_name, f->beside,
                           SQLITE_OPEN_MAIN_DB | SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL);
  }
  if (rc != SQLITE_OK) {
    sqlite3_free(f->beside);
    sqlite3_free_filename(f->beside_name);
    f->beside = NULL;
  }
  return rc;
}

/* A lock of [`cosmic_volume_beside_lock`]: the file beside a database
 * that it is held on, by the key that the server gave it. */
struct held_beside {
  lua_Integer key;
  /* The level held, as SQLite's own VFS does not say it. */
  int level;
  sqlite3_file *file;
  sqlite3_filename name;
  struct held_beside *next;
};

static struct held_beside *helds;

/* Unlocks and closes the lock at `at`, and takes it from the list. */
static void let_go_beside (struct held_beside **at) {
  struct held_beside *held = *at;
  *at = held->next;
  if (held->file->pMethods != NULL) {
    held->file->pMethods->xUnlock(held->file, SQLITE_LOCK_NONE);
    held->file->pMethods->xClose(held->file);
  }
  sqlite3_free(held->file);
  sqlite3_free_filename(held->name);
  sqlite3_free(held);
}

/* Opens the file `path` for a new lock `key`, and puts it first in the
 * list: NULL where it cannot be opened. */
static struct held_beside *hold_beside (const char *path, lua_Integer key) {
  struct volume_file opened;
  memset(&opened, 0, sizeof opened);
  if (open_beside(&opened, path) != SQLITE_OK) return NULL;
  struct held_beside *held = sqlite3_malloc64(sizeof *held);
  if (held == NULL) {
    opened.beside->pMethods->xClose(opened.beside);
    sqlite3_free(opened.beside);
    sqlite3_free_filename(opened.beside_name);
    return NULL;
  }
  *held = (struct held_beside){ .key = key, .level = SQLITE_LOCK_NONE, .file = opened.beside,
    .name = opened.beside_name, .next = helds };
  helds = held;
  return held;
}

int cosmic_volume_beside_lock (lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  lua_Integer key = luaL_checkinteger(L, 2);
  int level = cosmic_checkint(L, 3);
  luaL_argcheck(L, level >= -1 && level <= SQLITE_LOCK_EXCLUSIVE, 3, "a lock level of SQLite, or -1");
  struct held_beside **at = &helds;
  while (*at != NULL && (*at)->key != key) at = &(*at)->next;
  if (level == SQLITE_LOCK_NONE) {
    if (*at != NULL) let_go_beside(at);
    lua_pushboolean(L, 1);
    return 1;
  }
  struct held_beside *held = *at != NULL ? *at : hold_beside(path, key);
  if (held == NULL) {
    lua_pushboolean(L, 0);
    return 1;
  }
  sqlite3_file *file = held->file;
  if (level == -1) {
    int reserved = 0;
    int rc = file->pMethods->xCheckReservedLock(file, &reserved);
    lua_pushboolean(L, rc == SQLITE_OK && reserved != 0);
    return 1;
  }
  /* xUnlock takes only SHARED or NONE. A step down to RESERVED goes to
   * SHARED and up again. SQLite steps down from EXCLUSIVE only after its
   * commit, on its way to SHARED, so if another takes RESERVED between,
   * this one stays at SHARED, and the step down is done all the same. */
  if (level < held->level && level > SQLITE_LOCK_SHARED) {
    int rc = file->pMethods->xUnlock(file, SQLITE_LOCK_SHARED);
    if (rc == SQLITE_OK) {
      held->level = SQLITE_LOCK_SHARED;
      if (file->pMethods->xLock(file, level) == SQLITE_OK) held->level = level;
    }
    lua_pushboolean(L, rc == SQLITE_OK);
    return 1;
  }
  int rc = level > held->level ? file->pMethods->xLock(file, level) : file->pMethods->xUnlock(file, level);
  if (rc == SQLITE_OK) held->level = level;
  lua_pushboolean(L, rc == SQLITE_OK);
  return 1;
}

static int volume_open (sqlite3_vfs *vfs, sqlite3_filename name, sqlite3_file *file, int flags,
                        int *out_flags) {
  (void)vfs;
  struct volume_file *f = (struct volume_file *)file;
  memset(f, 0, sizeof *f);
  /* A file with no name is a temporary one, which the system keeps. */
  if (name == NULL) return system_vfs->xOpen(system_vfs, name, file, flags, out_flags);
  if ((flags & SQLITE_OPEN_WAL) != 0 && is_of_another(name)) return SQLITE_CANTOPEN;
  struct ask ask = { .name = "open", .bytes = name, .length = strlen(name),
    .amount = flags & (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_EXCLUSIVE) };
  if (!answered(&ask)) return SQLITE_CANTOPEN;
  if (ask.got == ELSEWHERE) return system_vfs->xOpen(system_vfs, name, file, flags, out_flags);
  /* What reads a database that nothing changes may open a write-ahead log
   * that is not there: it is given an empty file of its own. */
  if (ask.got == NOWHERE) {
    if ((flags & SQLITE_OPEN_WAL) == 0) return SQLITE_CANTOPEN;
    return system_vfs->xOpen(system_vfs, NULL, file, SQLITE_OPEN_TEMP_DB | SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE |
                             SQLITE_OPEN_EXCLUSIVE | SQLITE_OPEN_DELETEONCLOSE, out_flags);
  }
  f->fd = ask.got;
  f->name = name;
  char beside[4096] = "";
  struct ask more = { .name = "beside", .fd = f->fd, .out = beside, .room = sizeof beside - 1 };
  if (!answered(&more)) {
    volume_close(file);
    return SQLITE_CANTOPEN;
  }
  /* The first letter says whether the file can be written. */
  if (out_flags != NULL && beside[0] == 'r') *out_flags = (flags & ~SQLITE_OPEN_READWRITE) | SQLITE_OPEN_READONLY;
  else if (out_flags != NULL) *out_flags = flags;
  if ((flags & SQLITE_OPEN_MAIN_DB) != 0 && beside[0] == 's') {
    int rc = open_beside(f, beside + 1);
    if (rc != SQLITE_OK) {
      volume_close(file);
      return rc;
    }
  }
  bool shares = beside[0] == 'r' ||
    (f->beside != NULL && f->beside->pMethods->iVersion >= 2 && f->beside->pMethods->xShmMap != NULL);
  f->base.pMethods = shares ? &shared_methods : &volume_methods;
  int rc = cosmic_sealed_look(file, flags);
  if (rc != SQLITE_OK) {
    volume_close(file);
    f->base.pMethods = NULL;
  }
  return rc;
}

static int volume_delete (sqlite3_vfs *vfs, const char *name, int sync) {
  (void)vfs;
  struct ask ask = { .name = "delete", .bytes = name, .length = strlen(name) };
  if (!answered(&ask)) return SQLITE_IOERR_DELETE;
  if (ask.got == ELSEWHERE) return system_vfs->xDelete(system_vfs, name, sync);
  return ask.got != 0 ? SQLITE_OK : SQLITE_IOERR_DELETE_NOENT;
}

static int volume_access (sqlite3_vfs *vfs, const char *name, int flags, int *out) {
  (void)vfs;
  *out = 0;
  if (is_of_another(name)) return SQLITE_OK;
  struct ask ask = { .name = "access", .bytes = name, .length = strlen(name) };
  if (!answered(&ask)) return SQLITE_IOERR_ACCESS;
  if (ask.got == ELSEWHERE) return system_vfs->xAccess(system_vfs, name, flags, out);
  *out = ask.got != 0;
  return SQLITE_OK;
}

static int volume_full_pathname (sqlite3_vfs *vfs, const char *name, int room, char *out) {
  (void)vfs;
  char whole[4096] = "";
  struct ask ask = { .name = "path", .bytes = name, .length = strlen(name), .out = whole, .room = sizeof whole - 1 };
  if (!answered(&ask)) return SQLITE_CANTOPEN;
  if (whole[0] == 's') return system_vfs->xFullPathname(system_vfs, whole + 1, room, out);
  size_t length = strlen(whole + 1);
  if (length >= (size_t)room) return SQLITE_CANTOPEN;
  memcpy(out, whole + 1, length + 1);
  return SQLITE_OK;
}

int cosmic_volume_vfs_files (lua_State *L) {
  if (lua_isnoneornil(L, 1)) {
    if (system_vfs != NULL) sqlite3_vfs_register(system_vfs, 1);
    return 0;
  }
  luaL_checktype(L, 1, LUA_TTABLE);
  if (caller == NULL) {
    lua_State *thread = lua_newthread(L);
    lua_rawsetp(L, LUA_REGISTRYINDEX, &thread_key);
    caller = thread;
  }
  lua_settop(L, 1);
  lua_rawsetp(L, LUA_REGISTRYINDEX, &calls_key);
  if (system_vfs == NULL) {
    system_vfs = sqlite3_vfs_find(NULL);
    volume_vfs = *system_vfs;
    volume_vfs.zName = "volume";
    volume_vfs.xOpen = volume_open;
    volume_vfs.xDelete = volume_delete;
    volume_vfs.xAccess = volume_access;
    volume_vfs.xFullPathname = volume_full_pathname;
    if (volume_vfs.szOsFile < (int)sizeof(struct volume_file)) volume_vfs.szOsFile = (int)sizeof(struct volume_file);
  }
  if (sqlite3_vfs_register(&volume_vfs, 1) != SQLITE_OK) return luaL_error(L, "sqlite: no VFS for a volume");
  return 0;
}
