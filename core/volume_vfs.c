/*
 * SQLite's file calls, for a database that is a file of a mounted volume
 * ([`cosmic.volume`]): each goes to a function of Teal, and what is in no
 * volume goes to SQLite's own VFS.
 */

#define _XOPEN_SOURCE 700

#include "volume_vfs.h"

#include <stdbool.h>
#include <string.h>

#include "lauxlib.h"
#include "sealed_vfs.h"
#include "sqlite3.h"

/* Writes of a log that wait for the next one, because each is a message to the
 * server or a transaction of the volume. SQLite writes a frame in two parts,
 * the page and then the short head before it, and a page alone is no frame yet.
 * So the page waits for the head. Frames that commit nothing wait for the next
 * ones: nobody reads them before the last frame of the transaction, whose
 * write tells of a refusal. */
struct kept_frames {
  /* Where in the log bytes[from] goes, and where the bytes end. */
  sqlite3_int64 at;
  int from, upto;
  /* The place of the head that is not there yet; -1 if none is missing. */
  int head;
  unsigned char bytes[1 << 17];
};

/* The head of a frame: its length, and where it has the size of the database
 * if the frame ends a transaction. In a log with seals (core/sealed_vfs.c) it
 * is longer, and so is the head of the log, with 72 bytes. */
#define FRAME_HEAD 24
#define COMMIT_AT 4
#define LONGEST_HEAD 80

/* How many times SQLite tries again at once for an index of a log. Most often
 * another writes the index just then. After that it would sleep. */
#define AT_ONCE 5

/* A file of a volume. */
struct volume_file {
  sqlite3_file base;
  /* The descriptor that the calls know it by. */
  lua_Integer fd;
  /* A database's locks and its shared memory are those of a file of the
   * system beside the volume's own database, opened through SQLite's own
   * VFS: NULL where no other process opens the volume's database, or nothing
   * can change it. */
  sqlite3_file *beside;
  sqlite3_filename beside_name;
  /* Whether another program serves the files, or this one serves them to
   * others. The system frees the locks of a program that ends, but the server
   * can still have a last change of it to do. So who means to change the
   * database, or opens its log, has the server's lock too, which is free only
   * once all that its last owner asked is done. Who only reads asks nobody. */
  bool served;
  /* The server's lock level, where `beside` is NULL or `served`. */
  int level;
  /* Whether the log is open, and the server's lock stays with SHARED. */
  bool logs;
  /* Which of the log's first two locks are the server's too: bit 0 to write
   * the log, bit 1 to write it back to the database. */
  unsigned log_locks;
  /* How many of the locks by which a log is read it has. */
  int reads;
  /* How many times in a row it did not get the lock to write a log that it
   * has no index of. */
  int refusals;
  /* For a log, its database and what waits; for a database, its log. */
  struct volume_file *other;
  struct kept_frames *kept;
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

static int write_now (struct volume_file *f, const void *buf, int amount, sqlite3_int64 at) {
  struct ask ask = { .name = "write", .fd = f->fd, .at = at, .bytes = buf, .length = (size_t)amount };
  return answered(&ask) ? SQLITE_OK : SQLITE_IOERR_WRITE;
}

static void drop_kept (struct volume_file *f) {
  if (f->kept == NULL) return;
  f->kept->from = f->kept->upto = LONGEST_HEAD;
  f->kept->head = -1;
}

/* Writes what waits. */
static int write_kept (struct volume_file *f) {
  struct kept_frames *k = f->kept;
  if (k == NULL || k->from == k->upto) return SQLITE_OK;
  int rc = SQLITE_OK;
  int from = k->from;
  if (k->head >= 0) {
    /* The last page has no head. */
    if (k->head > from) rc = write_now(f, k->bytes + from, k->head - from, k->at);
    from = k->head + FRAME_HEAD;
  }
  if (rc == SQLITE_OK && from < k->upto) rc = write_now(f, k->bytes + from, k->upto - from, k->at + from - k->from);
  drop_kept(f);
  return rc;
}

/* Writes to a log, or keeps the write for the next one. */
static int write_log (struct volume_file *f, const unsigned char *buf, int amount, sqlite3_int64 at) {
  struct kept_frames *k = f->kept;
  sqlite3_int64 end = k->at + k->upto - k->from;
  bool empty = k->from == k->upto;
  if (amount > LONGEST_HEAD) {
    /* A page, which follows the frames that wait or is the first. */
    bool follows = !empty && k->head < 0 && at == end + FRAME_HEAD && amount <= (int)sizeof k->bytes - FRAME_HEAD - k->upto;
    if (!follows) {
      int rc = write_kept(f);
      if (rc != SQLITE_OK) return rc;
      if (amount > (int)sizeof k->bytes - LONGEST_HEAD) return write_now(f, buf, amount, at);
      k->at = at;
    }
    else {
      k->head = k->upto;
      k->upto += FRAME_HEAD;
    }
    memcpy(k->bytes + k->upto, buf, (size_t)amount);
    k->upto += amount;
    return SQLITE_OK;
  }
  if (!empty && k->head >= 0 && amount == FRAME_HEAD && at == k->at + k->head - k->from) {
    memcpy(k->bytes + k->head, buf, FRAME_HEAD);
    k->head = -1;
  }
  else if (!empty && k->from == LONGEST_HEAD && at + amount == k->at) {
    k->from -= amount;
    k->at = at;
    memcpy(k->bytes + k->from, buf, (size_t)amount);
  }
  else {
    int rc = write_kept(f);
    return rc != SQLITE_OK ? rc : write_now(f, buf, amount, at);
  }
  static const unsigned char none[4];
  if (amount == FRAME_HEAD && memcmp(buf + COMMIT_AT, none, sizeof none) == 0) return SQLITE_OK;
  return write_kept(f);
}

static int volume_close (sqlite3_file *file) {
  struct volume_file *f = (struct volume_file *)file;
  if (f->other != NULL) f->other->other = NULL;
  sqlite3_free(f->kept);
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
  if (write_kept((struct volume_file *)file) != SQLITE_OK) return SQLITE_IOERR_READ;
  struct ask ask = { .name = "read", .fd = ((struct volume_file *)file)->fd, .amount = amount, .at = at,
    .out = buf, .room = (size_t)amount };
  if (!answered(&ask)) return SQLITE_IOERR_READ;
  if (ask.got == amount) return SQLITE_OK;
  memset((char *)buf + ask.got, 0, (size_t)(amount - ask.got));
  return SQLITE_IOERR_SHORT_READ;
}

static int volume_write (sqlite3_file *file, const void *buf, int amount, sqlite3_int64 at) {
  struct volume_file *f = (struct volume_file *)file;
  return f->kept != NULL ? write_log(f, buf, amount, at) : write_now(f, buf, amount, at);
}

static int volume_truncate (sqlite3_file *file, sqlite3_int64 size) {
  if (write_kept((struct volume_file *)file) != SQLITE_OK) return SQLITE_IOERR_TRUNCATE;
  struct ask ask = { .name = "truncate", .fd = ((struct volume_file *)file)->fd, .amount = size };
  return answered(&ask) ? SQLITE_OK : SQLITE_IOERR_TRUNCATE;
}

static int volume_sync (sqlite3_file *file, int flags) {
  (void)flags;
  int rc = write_kept((struct volume_file *)file);
  if (rc != SQLITE_OK) return rc;
  struct ask ask = { .name = "sync", .fd = ((struct volume_file *)file)->fd };
  return answered(&ask) ? SQLITE_OK : SQLITE_IOERR_FSYNC;
}

static int volume_size (sqlite3_file *file, sqlite3_int64 *out) {
  if (write_kept((struct volume_file *)file) != SQLITE_OK) return SQLITE_IOERR_FSTAT;
  struct ask ask = { .name = "size", .fd = ((struct volume_file *)file)->fd };
  if (!answered(&ask)) return SQLITE_IOERR_FSTAT;
  *out = ask.got;
  return SQLITE_OK;
}

/* Goes to `level`, up or down, among those that the calls in Teal know of:
 * the connections of this process, and of each that it serves. */
static int go_to (struct volume_file *f, int level) {
  struct ask ask = { .name = "lock", .fd = f->fd, .amount = level };
  if (!answered(&ask)) return SQLITE_IOERR_LOCK;
  if (ask.got == 0) return SQLITE_BUSY;
  f->level = level;
  return SQLITE_OK;
}

/* Says whether nobody else changes the bytes that this connection reads from
 * now on, for what reads ahead of it. */
static void is_steady (const struct volume_file *f, bool steady) {
  struct ask ask = { .name = "steady", .fd = f->fd, .amount = steady };
  if (f->served) answered(&ask);
}

/* The server's level for a file that has `level` beside it. */
static int served_level (const struct volume_file *f, int level) {
  bool asks = level > SQLITE_LOCK_SHARED || (f->logs && level > SQLITE_LOCK_NONE);
  return asks ? level : SQLITE_LOCK_NONE;
}

static int volume_lock (sqlite3_file *file, int level) {
  struct volume_file *f = (struct volume_file *)file;
  locked_last = f;
  if (f->beside == NULL) return f->level >= level ? SQLITE_OK : go_to(f, level);
  int rc = f->beside->pMethods->xLock(f->beside, level);
  if (rc == SQLITE_OK) is_steady(f, true);
  if (rc != SQLITE_OK || !f->served || f->level >= served_level(f, level)) return rc;
  int before = f->level;
  rc = go_to(f, level);
  /* SQLite keeps what it has if it cannot get more: SHARED, or RESERVED, for
   * which more than that does no harm. */
  if (rc != SQLITE_OK && before < SQLITE_LOCK_RESERVED) {
    int kept = level > SQLITE_LOCK_SHARED ? SQLITE_LOCK_SHARED : SQLITE_LOCK_NONE;
    go_to(f, before);
    f->beside->pMethods->xUnlock(f->beside, kept);
  }
  return rc;
}

static int volume_unlock (sqlite3_file *file, int level) {
  struct volume_file *f = (struct volume_file *)file;
  if (f->beside == NULL) return f->level <= level ? SQLITE_OK : go_to(f, level);
  if (level == SQLITE_LOCK_NONE) {
    f->logs = false;
    is_steady(f, false);
  }
  int rc = SQLITE_OK;
  if (f->served && f->level > served_level(f, level)) rc = go_to(f, served_level(f, level));
  int beside = f->beside->pMethods->xUnlock(f->beside, level);
  return rc != SQLITE_OK ? rc : beside;
}

/* Takes the server's lock SHARED for the log `name` of the database that was
 * locked last, before it is opened: the program that closed the database last
 * can have died as it removed the log. Puts that database in `database`. */
static int ready_for_log (const char *name, struct volume_file **database) {
  struct volume_file *f = locked_last;
  if (f == NULL || f->name == NULL || !f->served) return SQLITE_OK;
  size_t length = strlen(f->name);
  if (strncmp(name, f->name, length) != 0 || strcmp(name + length, "-wal") != 0) return SQLITE_OK;
  if (f->level < SQLITE_LOCK_SHARED) {
    int rc = go_to(f, SQLITE_LOCK_SHARED);
    if (rc != SQLITE_OK) return rc;
  }
  *database = f;
  f->logs = true;
  /* Others write the log back to the database from now on. */
  is_steady(f, false);
  return SQLITE_OK;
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

/* Takes those of the server's locks of the log that `parts` has, or lets go
 * of them. */
static int log_locks (struct volume_file *f, unsigned parts, bool takes) {
  for (int part = 0; part < 2; part++) {
    if ((parts & (1u << part)) == 0) continue;
    struct ask ask = { .name = "log_lock", .fd = f->fd, .amount = part, .at = takes };
    if (!answered(&ask)) return SQLITE_IOERR_SHMLOCK;
    if (ask.got == 0) return SQLITE_BUSY;
    if (takes) f->log_locks |= 1u << part;
    else f->log_locks &= ~(1u << part);
  }
  return SQLITE_OK;
}

static int volume_shm_lock (sqlite3_file *file, int offset, int count, int flags) {
  struct volume_file *f = (struct volume_file *)file;
  if (f->beside == NULL) return SQLITE_OK;
  unsigned parts = (((1u << count) - 1) << offset) & 3;
  if (!f->served || (flags & SQLITE_SHM_EXCLUSIVE) == 0 || parts == 0) {
    int rc = f->beside->pMethods->xShmLock(f->beside, offset, count, flags);
    /* While one reads, no page that it takes from the database changes: it
     * takes those that do from the log. */
    if ((flags & SQLITE_SHM_SHARED) != 0) {
      bool takes = (flags & SQLITE_SHM_LOCK) != 0;
      if (rc == SQLITE_OK) f->reads += takes ? 1 : -1;
      is_steady(f, rc == SQLITE_OK && takes);
    }
    return rc;
  }
  if ((flags & SQLITE_SHM_UNLOCK) != 0) {
    /* What no commit ended is of no use, and its place is for others now. */
    if ((parts & 1) != 0 && f->other != NULL) drop_kept(f->other);
    int rc = log_locks(f, parts & f->log_locks, false);
    int beside = f->beside->pMethods->xShmLock(f->beside, offset, count, flags);
    return rc != SQLITE_OK ? rc : beside;
  }
  /* Who takes only the lock to write, and neither reads nor writes back, has
   * found no index of the log that it can use. If another has the lock, SQLite
   * sleeps and tries again for 10 s, and does not ask the busy handler. But
   * the other can wait for the server, which can be this very thread. With
   * this code the busy handler is asked, and a call that can wait as a task
   * lets the tasks of the server run.
   * TODO: let `exec`, `wal` and pragmas wait so too (core/sqlite.c): in the
   * program that serves, they hold its thread until their time is over. */
  bool recovers = parts == 1 && count == 1 && f->reads == 0 && f->log_locks == 0;
  int busy = recovers && ++f->refusals > AT_ONCE ? SQLITE_BUSY_RECOVERY : SQLITE_BUSY;
  int rc = f->beside->pMethods->xShmLock(f->beside, offset, count, flags);
  if (rc != SQLITE_OK) return rc == SQLITE_BUSY ? busy : rc;
  unsigned before = f->log_locks;
  rc = log_locks(f, parts & ~before, true);
  if (rc != SQLITE_OK) {
    log_locks(f, f->log_locks & ~before, false);
    f->beside->pMethods->xShmLock(f->beside, offset, count, SQLITE_SHM_UNLOCK | SQLITE_SHM_EXCLUSIVE);
  }
  else f->refusals = 0;
  return rc == SQLITE_BUSY ? busy : rc;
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

/* Opens the file of the system at `path` for the locks of `f`. */
static int open_beside (struct volume_file *f, const char *path) {
  f->beside_name = sqlite3_create_filename(path, "", "", 0, NULL);
  f->beside = sqlite3_malloc64((sqlite3_uint64)system_vfs->szOsFile);
  int rc = SQLITE_NOMEM;
  if (f->beside_name != NULL && f->beside != NULL) {
    memset(f->beside, 0, (size_t)system_vfs->szOsFile);
    rc = system_vfs->xOpen(system_vfs, f->beside_name, f->beside,
                           SQLITE_OPEN_MAIN_DB | SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL);
  }
  if (rc != SQLITE_OK) {
    sqlite3_free(f->beside);
    sqlite3_free_filename(f->beside_name);
    f->beside = NULL;
  }
  return rc;
}

static int volume_open (sqlite3_vfs *vfs, sqlite3_filename name, sqlite3_file *file, int flags,
                        int *out_flags) {
  (void)vfs;
  struct volume_file *f = (struct volume_file *)file;
  memset(f, 0, sizeof *f);
  /* A file with no name is a temporary one, which the system keeps. */
  if (name == NULL) return system_vfs->xOpen(system_vfs, name, file, flags, out_flags);
  struct volume_file *database = NULL;
  if ((flags & SQLITE_OPEN_WAL) != 0) {
    int ready = ready_for_log(name, &database);
    if (ready != SQLITE_OK) return ready;
    if (is_of_another(name)) return SQLITE_CANTOPEN;
  }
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
  f->served = beside[0] == 'b';
  if (database != NULL && database->other == NULL) {
    f->kept = sqlite3_malloc64(sizeof *f->kept);
    if (f->kept == NULL) {
      volume_close(file);
      return SQLITE_NOMEM;
    }
    drop_kept(f);
    f->other = database;
    database->other = f;
  }
  if ((flags & SQLITE_OPEN_MAIN_DB) != 0 && (beside[0] == 's' || f->served)) {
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
