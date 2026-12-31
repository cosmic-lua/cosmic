/*
 * A VFS over SQLite's own that keeps the shared lock of a database between
 * two reads. To take that lock and to look for a journal is some twenty calls
 * of the host, for each read, which is most of what a small read costs in a
 * page.
 *
 * As a read ends, the host is asked for a lease: the lock stays, and the host
 * takes it back by itself once another program asks for the database alone
 * (`recall` in core/wasm/host.mjs). A read that begins on a lease calls nothing
 * for its lock, and later only for pages that SQLite does not hold. No program
 * wrote in the database in the meantime, so no journal has to be rolled back,
 * and what says whether the database changed is as it was. A writer that was
 * killed before it had the database alone may leave a journal, but wrote
 * nothing else.
 *
 * A transaction that wrote, or that rolled a journal back, gets no lease: if
 * it failed, its journal is there for the next that takes the lock. Neither
 * does a read that found a journal and ended before SQLite had judged it.
 */

#include "leases.h"

#include <stdbool.h>
#include <string.h>
#include <sys/stat.h>
#include <wasi/api.h>

#include "compat.h"
#include "sqlite3.h"

/* The advice that asks for a lease or gives it back, and the one that takes
 * the lock again under it; and the only answer that grants either. WASI knows
 * none of the three, so other hosts refuse, or answer 0. A host with leases
 * that has none to give now answers EAGAIN. */
enum { LEASE_GIVE = 64, LEASE_TAKE = 65, LEASED = 100 };

/* Where the bytes are by which SQLite tells whether a database changed. */
enum { VERSION_AT = 24, VERSION_SIZE = 16 };

/* A database. SQLite's own file lies after this. */
struct leased_file {
  sqlite3_file base;
  sqlite3_file *real;
  /* The path, which SQLite keeps while the file is open. */
  const char *name;
  struct leased_file *next;
  dev_t device;
  ino_t inode;
  /* The descriptor, which the first lock tells; -1 before. */
  int fd;
  int level;
  /* Whether the lock is kept by a lease, while `level` is none. */
  bool leased;
  /* Whether this read began on a lease. */
  bool fresh;
  /* Whether the lock is to be given up as this transaction ends. */
  bool unleased;
  /* Whether more than the shared lock was held since it was taken. */
  bool wrote;
  /* Whether SQLite may have found a journal that it did not judge yet. */
  bool doubt;
  /* Whether the host has no leases for this file. */
  bool refused;
  /* What was read since the lock was taken: valid while it is held. */
  bool has_version, has_size;
  unsigned char version[VERSION_SIZE];
  sqlite3_int64 size;
};

static struct leased_file *files;

static struct leased_file *leased (sqlite3_file *file) { return (struct leased_file *)file; }
static sqlite3_file *real (sqlite3_file *file) { return leased(file)->real; }

/* Asks the host for a lease of `f`, which it keeps to have been refused. */
static bool gives (struct leased_file *f) {
  if (f->refused) return false;
  __wasi_errno_t answer = __wasi_fd_advise(f->fd, 0, 0, LEASE_GIVE);
  f->refused = answer != LEASED && answer != __WASI_ERRNO_AGAIN;
  return answer == LEASED;
}

static void forget (struct leased_file *f) { f->has_version = f->has_size = false; }

/* Gives up the lock that a lease keeps, which the host may have taken back. */
static int end_lease (struct leased_file *f) {
  if (!f->leased) return SQLITE_OK;
  f->leased = false;
  forget(f);
  return f->real->pMethods->xUnlock(f->real, SQLITE_LOCK_NONE);
}

/* Whether this program has the database open by another file too. The two
 * share the lock of the process, so neither can lease it. */
static bool is_shared (const struct leased_file *f) {
  for (const struct leased_file *one = files; one != NULL; one = one->next)
    if (one != f && one->device == f->device && one->inode == f->inode) return true;
  return false;
}

static int leased_close (sqlite3_file *file) {
  struct leased_file *f = leased(file);
  for (struct leased_file **at = &files; *at != NULL; at = &(*at)->next) {
    if (*at == f) {
      *at = f->next;
      break;
    }
  }
  (void)end_lease(f);
  return f->real->pMethods->xClose(f->real);
}

static int leased_read (sqlite3_file *file, void *into, int amount, sqlite3_int64 at) {
  struct leased_file *f = leased(file);
  bool version = at == VERSION_AT && amount == VERSION_SIZE && f->level >= SQLITE_LOCK_SHARED;
  if (version && f->has_version) {
    memcpy(into, f->version, VERSION_SIZE);
    return SQLITE_OK;
  }
  int rc = f->real->pMethods->xRead(f->real, into, amount, at);
  if (rc == SQLITE_OK) f->doubt = false;
  if (version && rc == SQLITE_OK) {
    memcpy(f->version, into, VERSION_SIZE);
    f->has_version = true;
  }
  return rc;
}

static int leased_write (sqlite3_file *file, const void *data, int amount, sqlite3_int64 at) {
  forget(leased(file));
  return real(file)->pMethods->xWrite(real(file), data, amount, at);
}

static int leased_truncate (sqlite3_file *file, sqlite3_int64 size) {
  forget(leased(file));
  return real(file)->pMethods->xTruncate(real(file), size);
}

static int leased_sync (sqlite3_file *file, int flags) { return real(file)->pMethods->xSync(real(file), flags); }

static int leased_size (sqlite3_file *file, sqlite3_int64 *size) {
  struct leased_file *f = leased(file);
  if (!f->has_size || f->level < SQLITE_LOCK_SHARED) {
    int rc = f->real->pMethods->xFileSize(f->real, &f->size);
    if (rc != SQLITE_OK) return rc;
    f->has_size = f->level >= SQLITE_LOCK_SHARED;
  }
  /* SQLite asks for the size again once it has judged a journal. */
  f->doubt = false;
  *size = f->size;
  return SQLITE_OK;
}

static int leased_lock (sqlite3_file *file, int level) {
  struct leased_file *f = leased(file);
  if (level <= f->level) return SQLITE_OK;
  if (f->level == SQLITE_LOCK_NONE) {
    if (f->leased && __wasi_fd_advise(f->fd, 0, 0, LEASE_TAKE) == LEASED) {
      f->leased = false;
      f->level = SQLITE_LOCK_SHARED;
      f->fresh = true;
      return SQLITE_OK;
    }
    int ended = end_lease(f);
    if (ended != SQLITE_OK) return ended;
    forget(f);
    cosmic_wasm_locked_fd = -1;
  }
  int rc = f->real->pMethods->xLock(f->real, level);
  if (level > SQLITE_LOCK_SHARED) f->wrote = true;
  if (rc != SQLITE_OK) return rc;
  if (f->level == SQLITE_LOCK_NONE) f->fd = cosmic_wasm_locked_fd;
  f->level = level;
  return SQLITE_OK;
}

static int leased_unlock (sqlite3_file *file, int level) {
  struct leased_file *f = leased(file);
  if (level == SQLITE_LOCK_NONE) {
    bool reads = f->level == SQLITE_LOCK_SHARED && !f->wrote && !f->doubt && !f->unleased && f->fd >= 0;
    f->fresh = f->wrote = f->doubt = f->unleased = false;
    if (reads && !is_shared(f) && gives(f)) {
      f->level = SQLITE_LOCK_NONE;
      f->leased = true;
      return SQLITE_OK;
    }
    /* One that SQLite asks for again, as it closes the file. */
    f->leased = false;
    forget(f);
  }
  f->level = level;
  return f->real->pMethods->xUnlock(f->real, level);
}

static int leased_reserved (sqlite3_file *file, int *held) {
  return real(file)->pMethods->xCheckReservedLock(real(file), held);
}

static int leased_control (sqlite3_file *file, int op, void *arg) {
  return real(file)->pMethods->xFileControl(real(file), op, arg);
}

static int leased_sector (sqlite3_file *file) { return real(file)->pMethods->xSectorSize(real(file)); }

static int leased_traits (sqlite3_file *file) { return real(file)->pMethods->xDeviceCharacteristics(real(file)); }

/* Version 1: WASI has no memory that two programs share, so a write-ahead log
 * is only for a handle that has its database alone, and no file is mapped. */
static const sqlite3_io_methods leased_methods = {
  .iVersion = 1,
  .xClose = leased_close,
  .xRead = leased_read,
  .xWrite = leased_write,
  .xTruncate = leased_truncate,
  .xSync = leased_sync,
  .xFileSize = leased_size,
  .xLock = leased_lock,
  .xUnlock = leased_unlock,
  .xCheckReservedLock = leased_reserved,
  .xFileControl = leased_control,
  .xSectorSize = leased_sector,
  .xDeviceCharacteristics = leased_traits,
};

static sqlite3_vfs *base_vfs (sqlite3_vfs *vfs) { return (sqlite3_vfs *)vfs->pAppData; }

/* Whether `name` is that of the database `f` with `suffix` after it. */
static bool is_beside (const struct leased_file *f, const char *name, const char *suffix) {
  size_t length = strlen(f->name);
  return strncmp(name, f->name, length) == 0 && strcmp(name + length, suffix) == 0;
}

/* Says of each database that is being read, and whose journal is `name`, that
 * the journal is not judged yet. Returns whether each of them is read on a
 * lease, and there is one. Two can have one name, as a database may be moved
 * and another put in its place. */
static bool judges_journal (const char *name) {
  bool any = false, fresh = true;
  for (struct leased_file *f = files; f != NULL; f = f->next) {
    if (f->level < SQLITE_LOCK_SHARED || !is_beside(f, name, "-journal")) continue;
    any = true;
    if (f->fresh && f->level == SQLITE_LOCK_SHARED) continue;
    fresh = false;
    f->doubt = true;
  }
  return any && fresh;
}

/* Says in `out` whether the write-ahead log `name` is there, as SQLite asks at
 * each read of a database. On a lease there is none: a program makes one only
 * once it has the database alone. A read that finds one keeps no lock, so that
 * the next one looks again. Returns false if `name` is the log of no database
 * that is being read. */
static bool finds_log (sqlite3_vfs *base, const char *name, int flags, int *out, int *rc) {
  bool any = false, fresh = true;
  for (struct leased_file *f = files; f != NULL; f = f->next) {
    if (f->level < SQLITE_LOCK_SHARED || !is_beside(f, name, "-wal")) continue;
    any = true;
    fresh &= f->fresh && f->level == SQLITE_LOCK_SHARED;
  }
  if (!any) return false;
  *out = 0;
  *rc = fresh ? SQLITE_OK : base->xAccess(base, name, flags, out);
  if (*rc == SQLITE_OK && *out == 0) return true;
  for (struct leased_file *f = files; f != NULL; f = f->next)
    if (f->level >= SQLITE_LOCK_SHARED && is_beside(f, name, "-wal")) f->unleased = true;
  return true;
}

static int leased_open (sqlite3_vfs *vfs, sqlite3_filename name, sqlite3_file *file, int flags, int *out_flags) {
  sqlite3_vfs *base = base_vfs(vfs);
  if (name != NULL && (flags & SQLITE_OPEN_MAIN_JOURNAL) != 0) (void)judges_journal(name);
  if (name == NULL || (flags & SQLITE_OPEN_MAIN_DB) == 0) return base->xOpen(base, name, file, flags, out_flags);
  struct leased_file *f = leased(file);
  *f = (struct leased_file){ .real = (sqlite3_file *)(void *)(f + 1), .name = name, .fd = -1 };
  int rc = base->xOpen(base, name, f->real, flags, out_flags);
  if (rc != SQLITE_OK) return rc;
  struct stat st;
  if (stat(name, &st) != 0) {
    f->real->pMethods->xClose(f->real);
    return SQLITE_CANTOPEN;
  }
  f->device = st.st_dev;
  f->inode = st.st_ino;
  f->next = files;
  files = f;
  for (struct leased_file *one = files; one != NULL; one = one->next)
    if (one->leased && is_shared(one)) (void)end_lease(one);
  f->base.pMethods = &leased_methods;
  return SQLITE_OK;
}

static int leased_delete (sqlite3_vfs *vfs, const char *name, int sync) {
  return base_vfs(vfs)->xDelete(base_vfs(vfs), name, sync);
}

static int leased_access (sqlite3_vfs *vfs, const char *name, int flags, int *out) {
  if (judges_journal(name)) {
    *out = 0;
    return SQLITE_OK;
  }
  int rc = SQLITE_OK;
  if (finds_log(base_vfs(vfs), name, flags, out, &rc)) return rc;
  return base_vfs(vfs)->xAccess(base_vfs(vfs), name, flags, out);
}

static int leased_full_pathname (sqlite3_vfs *vfs, const char *name, int room, char *out) {
  return base_vfs(vfs)->xFullPathname(base_vfs(vfs), name, room, out);
}

void cosmic_wasm_end_lease (int fd) {
  bool any = false;
  for (const struct leased_file *f = files; f != NULL; f = f->next) any |= f->leased || f->level != SQLITE_LOCK_NONE;
  struct stat st;
  if (!any || fstat(fd, &st) != 0) return;
  for (struct leased_file *f = files; f != NULL; f = f->next) {
    if (f->device != st.st_dev || f->inode != st.st_ino) continue;
    if (f->level == SQLITE_LOCK_NONE) (void)end_lease(f);
    else f->unleased = true;
  }
}

void cosmic_wasm_lease_locks (void) {
  static sqlite3_vfs vfs;
  sqlite3_vfs *base = sqlite3_vfs_find(NULL);
  if (base == NULL || base->iVersion < 2 || base == &vfs) return;
  vfs = (sqlite3_vfs){
    .iVersion = 2,
    .szOsFile = (int)sizeof(struct leased_file) + base->szOsFile,
    .mxPathname = base->mxPathname,
    .zName = "leased",
    .pAppData = base,
    .xOpen = leased_open,
    .xDelete = leased_delete,
    .xAccess = leased_access,
    .xFullPathname = leased_full_pathname,
    /* SQLite's own, which read nothing of the VFS they are handed. */
    .xRandomness = base->xRandomness,
    .xSleep = base->xSleep,
    .xCurrentTimeInt64 = base->xCurrentTimeInt64,
  };
  /* Where it cannot be the default, each read takes the lock. */
  (void)sqlite3_vfs_register(&vfs, 1);
}
