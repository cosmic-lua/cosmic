/*
 * A VFS over SQLite's own that notes each change it makes to a file, in
 * order, and then makes it: what a test needs to say what a loss of
 * power would have left. It is the default VFS while a test records, so
 * the code under test opens its databases as ever. A temporary file of
 * SQLite's own has no name and is not noted, nor is the shared memory
 * of a write-ahead log, which no loss of power leaves. Its fault points
 * (core/fault.h) fail one write, sync, truncation or removal as a full
 * or a broken disk does.
 */

#ifndef COSMIC_CHECKED
#define COSMIC_CHECKED 1
#endif

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include "database_record.h"

#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "fault.h"
#include "lauxlib.h"
#include "memory.h"
#include "sqlite3.h"

/* The changes noted and not yet taken, each `string.pack`'s
 * "<c1 i8 i8 i8 s4": what, the file's device and inode, a number, and
 * bytes. */
static struct {
  bool on;
  char *bytes;
  size_t used;
  size_t room;
} notes;

static void put_integer (char *into, uint64_t value, int bytes) {
  for (int i = 0; i < bytes; i++) into[i] = (char)(value >> (8 * i) & 0xff);
}

/* Notes a change; false where there is no memory for it. */
static bool note (char what, sqlite3_int64 device, sqlite3_int64 inode, sqlite3_int64 number, const void *data,
                  size_t length) {
  if (!notes.on) return true;
  size_t more = 1 + 3 * 8 + 4 + length;
  if (length > INT32_MAX || more > SIZE_MAX / 2 - notes.used) return false;
  if (notes.used + more > notes.room) {
    size_t room = (notes.used + more) * 2;
    char *moved = cosmic_realloc(notes.bytes, room);
    if (moved == NULL) return false;
    notes.bytes = moved;
    notes.room = room;
  }
  char *at = notes.bytes + notes.used;
  *at = what;
  put_integer(at + 1, (uint64_t)device, 8);
  put_integer(at + 9, (uint64_t)inode, 8);
  put_integer(at + 17, (uint64_t)number, 8);
  put_integer(at + 25, length, 4);
  if (length > 0) memcpy(at + 29, data, length);
  notes.used += more;
  return true;
}

/* A file of the base VFS, which lies after this, and which file it is. */
struct recorded_file {
  sqlite3_file base;
  sqlite3_file *real;
  sqlite3_int64 device;
  sqlite3_int64 inode;
};

static struct recorded_file *recorded (sqlite3_file *file) {
  return (struct recorded_file *)file;
}

static sqlite3_file *real (sqlite3_file *file) {
  return recorded(file)->real;
}

static int noted (sqlite3_file *file, char what, sqlite3_int64 number, const void *data, size_t length) {
  return note(what, recorded(file)->device, recorded(file)->inode, number, data, length) ? SQLITE_OK : SQLITE_NOMEM;
}

static int record_close (sqlite3_file *file) {
  return real(file)->pMethods->xClose(real(file));
}

static int record_read (sqlite3_file *file, void *into, int amount, sqlite3_int64 at) {
  return real(file)->pMethods->xRead(real(file), into, amount, at);
}

static int record_write (sqlite3_file *file, const void *data, int amount, sqlite3_int64 at) {
  /* A disk that fills up takes the start of a write. */
  bool full = COSMIC_FAULT("database_write");
  if (full) amount /= 2;
  int rc = real(file)->pMethods->xWrite(real(file), data, amount, at);
  if (full && rc == SQLITE_OK) {
    rc = noted(file, 'w', at, data, (size_t)amount);
    return rc == SQLITE_OK ? SQLITE_FULL : rc;
  }
  return rc == SQLITE_OK ? noted(file, 'w', at, data, (size_t)amount) : rc;
}

static int record_truncate (sqlite3_file *file, sqlite3_int64 size) {
  if (COSMIC_FAULT("database_truncate")) return SQLITE_IOERR_TRUNCATE;
  int rc = real(file)->pMethods->xTruncate(real(file), size);
  return rc == SQLITE_OK ? noted(file, 't', size, NULL, 0) : rc;
}

/* A sync that fails loses what it was to keep: the system takes those
 * pages for clean, and no later sync writes them. */
static int record_sync (sqlite3_file *file, int flags) {
  if (COSMIC_FAULT("database_sync")) {
    int rc = noted(file, 'l', 0, NULL, 0);
    return rc == SQLITE_OK ? SQLITE_IOERR_FSYNC : rc;
  }
  int rc = real(file)->pMethods->xSync(real(file), flags);
  return rc == SQLITE_OK ? noted(file, 's', 0, NULL, 0) : rc;
}

static int record_size (sqlite3_file *file, sqlite3_int64 *size) {
  return real(file)->pMethods->xFileSize(real(file), size);
}

static int record_lock (sqlite3_file *file, int level) {
  return real(file)->pMethods->xLock(real(file), level);
}

static int record_unlock (sqlite3_file *file, int level) {
  return real(file)->pMethods->xUnlock(real(file), level);
}

static int record_reserved (sqlite3_file *file, int *held) {
  return real(file)->pMethods->xCheckReservedLock(real(file), held);
}

static int record_control (sqlite3_file *file, int op, void *arg) {
  return real(file)->pMethods->xFileControl(real(file), op, arg);
}

static int record_sector (sqlite3_file *file) {
  return real(file)->pMethods->xSectorSize(real(file));
}

static int record_traits (sqlite3_file *file) {
  return real(file)->pMethods->xDeviceCharacteristics(real(file));
}

static int record_shm_map (sqlite3_file *file, int page, int size, int extend, void volatile **into) {
  return real(file)->pMethods->xShmMap(real(file), page, size, extend, into);
}

static int record_shm_lock (sqlite3_file *file, int offset, int count, int flags) {
  return real(file)->pMethods->xShmLock(real(file), offset, count, flags);
}

static void record_shm_barrier (sqlite3_file *file) {
  real(file)->pMethods->xShmBarrier(real(file));
}

static int record_shm_unmap (sqlite3_file *file, int remove) {
  return real(file)->pMethods->xShmUnmap(real(file), remove);
}

/* Version 2: no xFetch, so SQLite maps no file and writes through none. */
static const sqlite3_io_methods record_methods = {
  .iVersion = 2,
  .xClose = record_close,
  .xRead = record_read,
  .xWrite = record_write,
  .xTruncate = record_truncate,
  .xSync = record_sync,
  .xFileSize = record_size,
  .xLock = record_lock,
  .xUnlock = record_unlock,
  .xCheckReservedLock = record_reserved,
  .xFileControl = record_control,
  .xSectorSize = record_sector,
  .xDeviceCharacteristics = record_traits,
  .xShmMap = record_shm_map,
  .xShmLock = record_shm_lock,
  .xShmBarrier = record_shm_barrier,
  .xShmUnmap = record_shm_unmap,
};

static sqlite3_vfs *base_vfs (sqlite3_vfs *vfs) {
  return (sqlite3_vfs *)vfs->pAppData;
}

static int record_open (sqlite3_vfs *vfs, sqlite3_filename name, sqlite3_file *file, int flags, int *out_flags) {
  if (name == NULL || (flags & SQLITE_OPEN_DELETEONCLOSE) != 0) {
    return base_vfs(vfs)->xOpen(base_vfs(vfs), name, file, flags, out_flags);
  }
  struct recorded_file *f = recorded(file);
  *f = (struct recorded_file){ .real = (sqlite3_file *)(void *)(f + 1) };
  struct stat st;
  bool there = stat(name, &st) == 0;
  int rc = base_vfs(vfs)->xOpen(base_vfs(vfs), name, f->real, flags, out_flags);
  if (rc != SQLITE_OK) return rc;
  if (stat(name, &st) != 0) {
    f->real->pMethods->xClose(f->real);
    return SQLITE_CANTOPEN;
  }
  f->device = (sqlite3_int64)st.st_dev;
  f->inode = (sqlite3_int64)st.st_ino;
  if (!there && !note('c', f->device, f->inode, st.st_mode & 07777, name, strlen(name))) {
    f->real->pMethods->xClose(f->real);
    return SQLITE_NOMEM;
  }
  f->base.pMethods = &record_methods;
  return SQLITE_OK;
}

static int record_delete (sqlite3_vfs *vfs, const char *name, int sync) {
  if (COSMIC_FAULT("database_delete")) return SQLITE_IOERR_DELETE;
  struct stat st = {0};
  (void)stat(name, &st);
  int rc = base_vfs(vfs)->xDelete(base_vfs(vfs), name, sync);
  if (rc != SQLITE_OK && rc != SQLITE_IOERR_DIR_FSYNC) return rc;
  bool synced = sync && rc == SQLITE_OK;
  if (!note('d', (sqlite3_int64)st.st_dev, (sqlite3_int64)st.st_ino, synced, name, strlen(name))) return SQLITE_NOMEM;
  return rc;
}

static int record_access (sqlite3_vfs *vfs, const char *name, int flags, int *out) {
  return base_vfs(vfs)->xAccess(base_vfs(vfs), name, flags, out);
}

static int record_full_pathname (sqlite3_vfs *vfs, const char *name, int room, char *out) {
  return base_vfs(vfs)->xFullPathname(base_vfs(vfs), name, room, out);
}

static int record_randomness (sqlite3_vfs *vfs, int amount, char *out) {
  return base_vfs(vfs)->xRandomness(base_vfs(vfs), amount, out);
}

static int record_sleep (sqlite3_vfs *vfs, int micros) {
  return base_vfs(vfs)->xSleep(base_vfs(vfs), micros);
}

static int record_time (sqlite3_vfs *vfs, sqlite3_int64 *out) {
  return base_vfs(vfs)->xCurrentTimeInt64(base_vfs(vfs), out);
}

static int record_last_error (sqlite3_vfs *vfs, int room, char *out) {
  return base_vfs(vfs)->xGetLastError(base_vfs(vfs), room, out);
}

/* record_databases(on): the databases opened from here are noted, or no
 * file is any more. One left open works on, and is not noted. */
static int record_databases (lua_State *L) {
  static sqlite3_vfs vfs;
  luaL_checktype(L, 1, LUA_TBOOLEAN);
  bool on = lua_toboolean(L, 1);
  if (on == notes.on) return 0;
  int rc;
  if (on) {
    sqlite3_vfs *base = sqlite3_vfs_find(NULL);
    if (base == NULL || base->iVersion < 2) return luaL_error(L, "record_databases: no VFS to record");
    vfs = (sqlite3_vfs){
      .iVersion = 2,
      .szOsFile = (int)sizeof(struct recorded_file) + base->szOsFile,
      .mxPathname = base->mxPathname,
      .zName = "recorded",
      .pAppData = base,
      .xOpen = record_open,
      .xDelete = record_delete,
      .xAccess = record_access,
      .xFullPathname = record_full_pathname,
      .xRandomness = record_randomness,
      .xSleep = record_sleep,
      .xGetLastError = record_last_error,
      .xCurrentTimeInt64 = record_time,
    };
    rc = sqlite3_vfs_register(&vfs, 1);
  } else {
    rc = sqlite3_vfs_register(base_vfs(&vfs), 1);
    if (rc == SQLITE_OK) rc = sqlite3_vfs_unregister(&vfs);
  }
  if (rc != SQLITE_OK) return luaL_error(L, "record_databases: SQLite refused the VFS (%d)", rc);
  notes.on = on;
  cosmic_free(notes.bytes);
  notes.bytes = NULL;
  notes.used = notes.room = 0;
  return 0;
}

/* database_changes(): the changes noted since the last call. */
static int database_changes (lua_State *L) {
  lua_pushlstring(L, notes.bytes == NULL ? "" : notes.bytes, notes.used);
  notes.used = 0;
  return 1;
}

void cosmic_add_database_record (lua_State *L) {
  lua_pushcfunction(L, record_databases);
  lua_setfield(L, -2, "record_databases");
  lua_pushcfunction(L, database_changes);
  lua_setfield(L, -2, "database_changes");
}
