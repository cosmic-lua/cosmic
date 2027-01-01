/* The calls that the core makes of its host: those of WASI's first preview,
 * each as core/wasm/host.mjs answers it, over the system's files. Each gives
 * one of WASI's numbers, 0 where it was done. `at` is where in the program's
 * memory an answer goes. A program that was stopped leaves at its next call. */

#include "inside.h"

#include <dirent.h>
#include <fcntl.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/uio.h>
#include <unistd.h>

#if defined(__APPLE__)
#define st_atim st_atimespec
#define st_mtim st_mtimespec
#define st_ctim st_ctimespec
#endif

/* The parts that one read or write takes at once: it is done in part where
 * it has more. */
#define PARTS_MOST 64
#define HOW_CREATE 1u
#define HOW_FOLDER 2u
#define HOW_NEW 4u
#define HOW_EMPTY 8u

/* Returns the `size` bytes of the program's memory at `at`, or NULL if it has
 * none there. The memory stays whole while the program is in a call. */
static void *guest (program *p, uint32_t at, uint64_t size) {
  return at + size <= p->length ? p->core.w2c_memory.data + at : NULL;
}

static bool set32 (program *p, uint32_t at, uint32_t value) {
  void *to = guest(p, at, sizeof value);
  if (to != NULL) memcpy(to, &value, sizeof value);
  return to != NULL;
}

static bool set64 (program *p, uint32_t at, uint64_t value) {
  void *to = guest(p, at, sizeof value);
  if (to != NULL) memcpy(to, &value, sizeof value);
  return to != NULL;
}

#define CALL(name) uint32_t w2c_wasi__snapshot__preview1_##name
#define ENTER(p) do { if (atomic_load(&(p)->stopped)) host_leave(p, STOPS); } while (0)
#define NAMED(p, name, fd) \
  struct open *name = host_named(p, fd); \
  if (name == NULL) return W_BADF
/* The open file `fd`, which was opened for what `right` asks. */
#define A_FILE(p, name, fd, right, without) \
  NAMED(p, name, fd); \
  if (name->is != IS_FILE) return name->is == IS_FOLDER ? W_ISDIR : W_SPIPE; \
  if ((name->rights & (right)) != (right)) return without
#define NUMBER(result) ((result) == 0 ? 0 : host_errno(errno))

static uint32_t sizes (program *p, char *const *words, uint32_t count_at, uint32_t size_at) {
  uint32_t count = 0, size = 0;
  for (; words[count] != NULL; count++) size += (uint32_t)strlen(words[count]) + 1;
  return set32(p, count_at, count) && set32(p, size_at, size) ? 0 : W_FAULT;
}

static uint32_t copies (program *p, char *const *words, uint32_t at, uint32_t to) {
  for (; *words != NULL; words++, at += 4) {
    size_t size = strlen(*words) + 1;
    void *room = guest(p, to, size);
    if (room == NULL || !set32(p, at, to)) return W_FAULT;
    memcpy(room, *words, size);
    to += (uint32_t)size;
  }
  return 0;
}

CALL(args_sizes_get) (program *p, uint32_t count, uint32_t size) { return sizes(p, p->args, count, size); }
CALL(args_get) (program *p, uint32_t at, uint32_t to) { return copies(p, p->args, at, to); }
CALL(environ_sizes_get) (program *p, uint32_t count, uint32_t size) { return sizes(p, p->env, count, size); }
CALL(environ_get) (program *p, uint32_t at, uint32_t to) { return copies(p, p->env, at, to); }

CALL(clock_time_get) (program *p, uint32_t clock, uint64_t precision, uint32_t at) {
  (void)precision;
  ENTER(p);
  return clock > 1 ? W_INVAL : set64(p, at, (uint64_t)(host_now((int)clock) + (clock == 0 ? 0 : p->host->ahead))) ? 0 : W_FAULT;
}

void host_random (uint8_t *to, size_t size) {
#if defined(__APPLE__)
  arc4random_buf(to, size);
#else
  for (size_t done = 0; done < size; done += 256)
    if (getentropy(to + done, size - done < 256 ? size - done : 256) != 0) abort();
#endif
}

CALL(random_get) (program *p, uint32_t at, uint32_t size) {
  uint8_t *to = guest(p, at, size);
  if (to == NULL) return W_FAULT;
  host_random(to, size);
  return 0;
}

_Noreturn void w2c_wasi__snapshot__preview1_proc_exit (program *p, uint32_t status);
void w2c_wasi__snapshot__preview1_proc_exit (program *p, uint32_t status) {
  p->code = (int)status;
  host_leave(p, ENDS);
}

CALL(fd_close) (program *p, uint32_t fd) {
  ENTER(p);
  return host_release(p, fd, false);
}

CALL(fd_renumber) (program *p, uint32_t from, uint32_t to) {
  NAMED(p, open, from);
  if (from == to) {
    p->passed[to] = true;
    return 0;
  }
  if (to > DESCRIPTOR_MOST) return W_BADF;
  if (to == (uint32_t)p->root) return W_BUSY;
  if (host_named(p, to) != NULL) host_release(p, to, false);
  p->fds[from] = NULL;
  p->passed[from] = false;
  host_put(p, to, open);
  atomic_fetch_sub(&open->holders, 1);
  p->passed[to] = true;
  return 0;
}

static uint8_t kind_of (const struct open *open) {
  return open->is == IS_FILE ? K_FILE : open->is == IS_FOLDER ? K_DIRECTORY : open->is == IS_DEVICE ? K_DEVICE : K_STREAM;
}

CALL(fd_fdstat_get) (program *p, uint32_t fd, uint32_t at) {
  NAMED(p, open, fd);
  uint8_t *to = guest(p, at, 24);
  if (to == NULL) return W_FAULT;
  memset(to, 0, 24);
  to[0] = kind_of(open);
  /* No seek or tell of a terminal, which is how wasi-libc knows one. */
  bool terminal = open->is == IS_DEVICE && isatty(open->fd) == 1;
  /* A stream never blocks, but a pipe that a program made. */
  bool waits = terminal || (to[0] == K_STREAM && open->is != IS_PIPE_READER && open->is != IS_PIPE_WRITER);
  uint16_t flags = waits ? FLAG_NONBLOCK : (uint16_t)atomic_load(&open->flags);
  uint64_t rights = terminal ? RIGHTS_ALL & ~0x24ull : open->rights & RIGHTS_ALL, inherited = RIGHTS_ALL;
  memcpy(to + 2, &flags, 2);
  memcpy(to + 8, &rights, 8);
  memcpy(to + 16, &inherited, 8);
  return 0;
}

CALL(fd_fdstat_set_flags) (program *p, uint32_t fd, uint32_t flags) {
  NAMED(p, open, fd);
  atomic_store(&open->flags, flags);
  if (open->is != IS_FILE || !open->ours) return 0;
  int now = fcntl(open->fd, F_GETFL);
  return NUMBER(now < 0 || fcntl(open->fd, F_SETFL, flags & FLAG_APPEND ? now | O_APPEND : now & ~O_APPEND) != 0);
}

CALL(fd_sync) (program *p, uint32_t fd) {
  ENTER(p);
  NAMED(p, open, fd);
  if (open->is != IS_FILE && open->is != IS_FOLDER) return 0;
  if (open->fd < 0) return 0;
#if defined(__APPLE__)
  /* fsync(2) there leaves the bytes in the disk's own memory. */
  if (fcntl(open->fd, F_FULLFSYNC) == 0) return 0;
#endif
  return NUMBER(fsync(open->fd));
}

/* 64 and 65 ask for a lease of a lock (core/wasm/leases.c), which saves a
 * page's program a way that costs nothing here. */
CALL(fd_advise) (program *p, uint32_t fd, uint64_t from, uint64_t length, uint32_t advice) {
  (void)from;
  (void)length;
  NAMED(p, open, fd);
  (void)open;
  return advice > 63 ? W_NOSYS : 0;
}

static uint32_t tell_stat (program *p, uint32_t at, const struct stat *st) {
  uint8_t *to = guest(p, at, 64);
  if (to == NULL) return W_FAULT;
  mode_t kind = st->st_mode & S_IFMT;
  /* The mode goes where a count of links needs no room, and with it whether
   * this is a named pipe (core/wasm/compat.h). */
  uint64_t mode = (st->st_mode & 07777) | (kind == S_IFIFO ? 010000 : 0);
  uint64_t words[8] = {
    (uint64_t)st->st_dev, st->st_ino,
    kind == S_IFDIR ? K_DIRECTORY : kind == S_IFREG ? K_FILE : kind == S_IFLNK ? K_LINK : kind == S_IFCHR ? K_DEVICE : kind == S_IFSOCK || kind == S_IFIFO ? K_STREAM : K_NONE,
    (uint32_t)st->st_nlink | (mode + 1) << 32, (uint64_t)st->st_size,
    (uint64_t)st->st_atim.tv_sec * 1000000000 + (uint64_t)st->st_atim.tv_nsec,
    (uint64_t)st->st_mtim.tv_sec * 1000000000 + (uint64_t)st->st_mtim.tv_nsec,
    (uint64_t)st->st_ctim.tv_sec * 1000000000 + (uint64_t)st->st_ctim.tv_nsec,
  };
  memcpy(to, words, sizeof words);
  return 0;
}

CALL(fd_filestat_get) (program *p, uint32_t fd, uint32_t at) {
  ENTER(p);
  NAMED(p, open, fd);
  struct stat st = {0};
  /* A connection that is made still has the pipe that it is waited for by. */
  int system = host_connecting(open) ? open->ear : open->fd;
  if (system < 0) {
    st.st_mode = S_IFSOCK | 0600;
    char real[PATH_MOST];
    if (open->is == IS_FOLDER && stat(host_real(p->host, "/", real), &st) != 0) return host_errno(errno);
  } else if (fstat(system, &st) != 0) return host_errno(errno);
  /* A pipe of a program is a stream, as a socket is. */
  else if (kind_of(open) == K_STREAM && open->path == NULL) st.st_mode = S_IFSOCK | (st.st_mode & 07777);
  /* Of a file that the host answers itself, and on macOS of each connection
   * of TCP. A program takes device 0 and inode 0 for its own core, which it
   * refuses to open. */
  if (st.st_dev == 0 && st.st_ino == 0) st.st_dev = (dev_t)-1;
  return tell_stat(p, at, &st);
}

CALL(fd_filestat_set_size) (program *p, uint32_t fd, uint64_t size) {
  ENTER(p);
  A_FILE(p, open, fd, RIGHT_SIZE, W_INVAL);
  return (int64_t)size < 0 ? W_INVAL : NUMBER(ftruncate(open->fd, (off_t)size));
}

static void times_of (struct timespec to[2], uint64_t accessed, uint64_t written, uint32_t flags) {
  uint64_t given[2] = { accessed, written };
  for (int i = 0; i < 2; i++) {
    uint32_t how = flags >> (2 * i) & 3;
    to[i].tv_sec = (time_t)((int64_t)given[i] / 1000000000);
    to[i].tv_nsec = how & 2 ? UTIME_NOW : how & 1 ? (long)((int64_t)given[i] % 1000000000) : UTIME_OMIT;
    if (how == 1 && to[i].tv_nsec < 0) {
      to[i].tv_sec--;
      to[i].tv_nsec += 1000000000;
    }
  }
}

CALL(fd_filestat_set_times) (program *p, uint32_t fd, uint64_t accessed, uint64_t written, uint32_t flags) {
  ENTER(p);
  A_FILE(p, open, fd, 0, W_BADF);
  struct timespec times[2];
  uint32_t trouble = open->path == NULL ? 0 : host_attributes(p, open->path, open);
  if (trouble != 0) return trouble;
  times_of(times, accessed, written, flags);
  return NUMBER(futimens(open->fd, times));
}

CALL(fd_prestat_get) (program *p, uint32_t fd, uint32_t at) {
  /* wasi-libc asks from 3 on until one is not open: those a child is handed
   * come before the root, and are none. */
  if (fd > (uint32_t)p->root) return W_BADF;
  return set32(p, at, fd == (uint32_t)p->root ? 0 : 1) && set32(p, at + 4, 1) ? 0 : W_FAULT;
}

CALL(fd_prestat_dir_name) (program *p, uint32_t fd, uint32_t at, uint32_t size) {
  (void)fd;
  char *to = guest(p, at, 1);
  if (to == NULL || size == 0) return W_FAULT;
  *to = '/';
  return 0;
}

CALL(fd_seek) (program *p, uint32_t fd, uint64_t by, uint32_t from, uint32_t at) {
  ENTER(p);
  A_FILE(p, open, fd, 0, W_BADF);
  off_t to = lseek(open->fd, (off_t)by, from == 0 ? SEEK_SET : from == 1 ? SEEK_CUR : SEEK_END);
  return to < 0 ? host_errno(errno) : set64(p, at, (uint64_t)to) ? 0 : W_FAULT;
}

CALL(fd_tell) (program *p, uint32_t fd, uint32_t at) { return w2c_wasi__snapshot__preview1_fd_seek(p, fd, 0, 1, at); }

/* Reads the list at `list`, which names parts of the program's memory. Returns
 * false if the list or a part lies outside of the memory. */
static bool parts_of (program *p, uint32_t list, uint32_t *count, struct iovec to[PARTS_MOST]) {
  if (*count > PARTS_MOST) *count = PARTS_MOST;
  const uint8_t *from = guest(p, list, 8 * (uint64_t)*count);
  for (uint32_t i = 0; from != NULL && i < *count; i++) {
    uint32_t pair[2];
    memcpy(pair, from + 8 * (size_t)i, 8);
    void *data = guest(p, pair[0], pair[1]);
    if (data == NULL) return false;
    to[i] = (struct iovec){ data, pair[1] };
  }
  return from != NULL;
}

CALL(fd_read) (program *p, uint32_t fd, uint32_t list, uint32_t count, uint32_t at) {
  ENTER(p);
  NAMED(p, open, fd);
  struct iovec parts[PARTS_MOST];
  size_t done = 0;
  uint32_t trouble = 0;
  if (!parts_of(p, list, &count, parts)) return W_FAULT;
  if (open->is == IS_FOLDER) return W_ISDIR;
  if (open->is == IS_FILE) {
    if (!(open->rights & RIGHT_READ)) return W_BADF;
    ssize_t got = readv(open->fd, parts, (int)count);
    if (got < 0) return host_errno(errno);
    done = (size_t)got;
  } else if (open->is == IS_SAYS || open->is == IS_ASKS) {
    if (open->is == IS_ASKS) trouble = host_asked(p, open);
    pthread_mutex_lock(&open->turn);
    for (uint32_t i = 0; trouble == 0 && i < count; i++) {
      size_t left = open->length - open->at, size = parts[i].iov_len < left ? parts[i].iov_len : left;
      if (size > 0) memcpy(parts[i].iov_base, open->text + open->at, size);
      open->at += size;
      done += size;
    }
    pthread_mutex_unlock(&open->turn);
  } else if (open->is == IS_LISTENER) {
    char text[16];
    int size = snprintf(text, sizeof text, "%d", open->port);
    if (count > 0) memcpy(parts[0].iov_base, text, done = parts[0].iov_len < (size_t)size ? parts[0].iov_len : (size_t)size);
  } else if (open->is == IS_WATCHER) trouble = count == 0 ? 0 : host_watch_read(open, parts[0].iov_base, parts[0].iov_len, &done);
  else trouble = host_read(open, parts, (int)count, &done);
  return trouble != 0 ? trouble : set32(p, at, (uint32_t)done) ? 0 : W_FAULT;
}

CALL(fd_pread) (program *p, uint32_t fd, uint32_t list, uint32_t count, uint64_t from, uint32_t at) {
  ENTER(p);
  A_FILE(p, open, fd, RIGHT_READ, W_BADF);
  struct iovec parts[PARTS_MOST];
  if (!parts_of(p, list, &count, parts)) return W_FAULT;
  ssize_t got = preadv(open->fd, parts, (int)count, (off_t)from);
  return got < 0 ? host_errno(errno) : set32(p, at, (uint32_t)got) ? 0 : W_FAULT;
}

CALL(fd_write) (program *p, uint32_t fd, uint32_t list, uint32_t count, uint32_t at) {
  ENTER(p);
  NAMED(p, open, fd);
  struct iovec parts[PARTS_MOST];
  size_t done = 0;
  uint32_t trouble = 0;
  if (!parts_of(p, list, &count, parts)) return W_FAULT;
  if (open->is == IS_FOLDER) return W_ISDIR;
  if (open->is == IS_FILE) {
    if (!(open->rights & RIGHT_WRITE)) return W_BADF;
    ssize_t got = writev(open->fd, parts, (int)count);
    if (got < 0) return host_errno(errno);
    done = (size_t)got;
  } else if (open->is == IS_ASKS) {
    pthread_mutex_lock(&open->turn);
    if (open->asked) trouble = W_BADF;
    for (uint32_t i = 0; trouble == 0 && i < count; i++) {
      open->text = host_checked(realloc(open->text, open->length + parts[i].iov_len + 1));
      memcpy(open->text + open->length, parts[i].iov_base, parts[i].iov_len);
      open->length += parts[i].iov_len;
      done += parts[i].iov_len;
    }
    pthread_mutex_unlock(&open->turn);
  } else if (open->is == IS_SAYS) return W_BADF;
  else trouble = host_write(p, open, parts, (int)count, &done);
  return trouble != 0 ? trouble : set32(p, at, (uint32_t)done) ? 0 : W_FAULT;
}

CALL(fd_pwrite) (program *p, uint32_t fd, uint32_t list, uint32_t count, uint64_t to, uint32_t at) {
  ENTER(p);
  A_FILE(p, open, fd, RIGHT_WRITE, W_BADF);
  struct iovec parts[PARTS_MOST];
  if (!parts_of(p, list, &count, parts)) return W_FAULT;
  ssize_t got = pwritev(open->fd, parts, (int)count, (off_t)to);
  return got < 0 ? host_errno(errno) : set32(p, at, (uint32_t)got) ? 0 : W_FAULT;
}

struct listed {
  size_t count;
  struct { char *name; uint64_t ino; uint8_t kind; } *all;
};

void host_forget_list (struct listed *list) {
  if (list == NULL) return;
  for (size_t i = 0; i < list->count; i++) free(list->all[i].name);
  free(list->all);
  free(list);
}

/* Reads what the directory at `real` holds, in the order that the system has
 * it. */
static uint32_t list_of (const char *real, struct listed **out) {
  DIR *directory = opendir(real);
  if (directory == NULL) return host_errno(errno);
  struct listed *list = host_checked(calloc(1, sizeof *list));
  size_t room = 0;
  for (struct dirent *one; errno = 0, (one = readdir(directory)) != NULL;) {
    if (strcmp(one->d_name, ".") == 0 || strcmp(one->d_name, "..") == 0) continue;
    if (list->count == room) list->all = host_checked(realloc(list->all, (room = 2 * room + 16) * sizeof *list->all));
    uint8_t kind = one->d_type == DT_DIR ? K_DIRECTORY : one->d_type == DT_REG ? K_FILE : one->d_type == DT_LNK ? K_LINK
      : one->d_type == DT_CHR ? K_DEVICE : K_NONE;
    list->all[list->count].name = host_copied(one->d_name);
    list->all[list->count].ino = one->d_ino;
    list->all[list->count++].kind = kind;
  }
  uint32_t trouble = host_errno(errno);
  closedir(directory);
  if (trouble != 0) host_forget_list(list);
  else *out = list;
  return trouble;
}

/* Refuses a directory held open that was removed, or that another process
 * moved, whatever has its name now. The caller has the lock `files`. */
static uint32_t standing (program *p, const struct open *open) {
  if (open->is != IS_FOLDER) return W_NOTDIR;
  if (open->fd < 0) return 0;
  char real[PATH_MOST];
  struct stat st;
  if (lstat(host_real(p->host, open->path, real), &st) != 0) return host_errno(errno);
  return st.st_dev == open->dev && st.st_ino == open->ino ? 0 : W_NOENT;
}

CALL(fd_readdir) (program *p, uint32_t fd, uint32_t to, uint32_t length, uint64_t cookie, uint32_t at) {
  ENTER(p);
  NAMED(p, open, fd);
  uint8_t *room = guest(p, to, length);
  if (room == NULL) return W_FAULT;
  pthread_rwlock_rdlock(&p->host->files);
  uint32_t trouble = standing(p, open);
  if (trouble == 0 && !host_obeys(p, open->path, GIVES_R, false)) trouble = W_ACCES;
  pthread_mutex_lock(&p->host->lock);
  /* One list for one reading: a program may remove what it is told of. */
  if (trouble == 0 && (cookie == 0 || open->list == NULL)) {
    char real[PATH_MOST];
    host_forget_list(open->list);
    open->list = NULL;
    trouble = list_of(host_real(p->host, open->path, real), &open->list);
  }
  uint32_t used = 0;
  for (uint64_t i = cookie; trouble == 0 && open->list != NULL && i < open->list->count && used < length; i++) {
    uint8_t entry[24 + 1024] = {0};
    uint64_t next = i + 1;
    uint32_t size = (uint32_t)strnlen(open->list->all[i].name, 1024);
    memcpy(entry, &next, 8);
    memcpy(entry + 8, &open->list->all[i].ino, 8);
    memcpy(entry + 16, &size, 4);
    entry[20] = open->list->all[i].kind;
    memcpy(entry + 24, open->list->all[i].name, size);
    size = size + 24 < length - used ? size + 24 : length - used;
    memcpy(room + used, entry, size);
    used += size;
  }
  pthread_mutex_unlock(&p->host->lock);
  pthread_rwlock_unlock(&p->host->files);
  return trouble != 0 ? trouble : set32(p, at, used) ? 0 : W_FAULT;
}

/* Follows the `size` bytes at `name` from the directory `fd`. As WASI has
 * it, a path is under its directory whether a slash begins it or not. The
 * caller has the lock `files`. */
static uint32_t place_of (program *p, uint32_t fd, uint32_t name, uint32_t size, bool follows, struct place *to) {
  NAMED(p, from, fd);
  const char *text = guest(p, name, size);
  if (text == NULL) return W_FAULT;
  uint32_t trouble = standing(p, from);
  if (trouble != 0) return trouble;
  char path[PATH_MOST];
  if (size >= sizeof path - 2) return 37;
  memcpy(path, "./", 2);
  memcpy(path + 2, text, size);
  return host_follow(p, from->path, path, size + 2, follows, to);
}

/* Follows the path of a name that is to be removed or put in place: a link
 * itself, and not what the link leads to. A name with a slash after it is a
 * directory's. */
static uint32_t name_of (program *p, uint32_t fd, uint32_t name, uint32_t size, struct place *to) {
  const char *text = guest(p, name, size);
  if (text == NULL) return W_FAULT;
  uint32_t bare = size;
  while (bare > 0 && text[bare - 1] == '/') bare--;
  if (bare == 0) bare = size;
  uint32_t trouble = place_of(p, fd, name, bare, false, to);
  if (trouble == 0 && bare < size) {
    to->slashed = true;
    if (to->exists && !S_ISDIR(to->st.st_mode)) return W_NOTDIR;
  }
  return trouble;
}

static bool may_change (const program *p, const char *path, bool renamed) {
  for (size_t i = 0; i < p->policy_count; i++) if (!host_policy_changes(p->policies[i], path, renamed)) return false;
  return true;
}

/* Returns true if a mount is at `path`, or beneath it. */
static bool mounts (const cosmic_host *host, const char *path) {
  size_t length = strlen(path);
  for (size_t i = 0; i < host->mount_count; i++)
    if (strncmp(host->mounts[i].at, path, length) == 0 && (host->mounts[i].at[length] == '\0' || host->mounts[i].at[length] == '/')) return true;
  return strcmp(path, "/") == 0;
}

CALL(path_filestat_get) (program *p, uint32_t fd, uint32_t follows, uint32_t name, uint32_t size, uint32_t at) {
  ENTER(p);
  struct place found;
  pthread_rwlock_rdlock(&p->host->files);
  uint32_t trouble = place_of(p, fd, name, size, follows & 1, &found);
  pthread_rwlock_unlock(&p->host->files);
  if (trouble != 0) return trouble;
  if (!found.exists) return W_NOENT;
  if (found.slashed && !S_ISDIR(found.st.st_mode)) return W_NOTDIR;
  return tell_stat(p, at, &found.st);
}

CALL(path_filestat_set_times) (program *p, uint32_t fd, uint32_t follows, uint32_t name, uint32_t size, uint64_t accessed, uint64_t written, uint32_t flags) {
  ENTER(p);
  struct place found;
  struct timespec times[2];
  times_of(times, accessed, written, flags);
  pthread_rwlock_rdlock(&p->host->files);
  uint32_t trouble = place_of(p, fd, name, size, follows & 1, &found);
  if (trouble == 0) trouble = found.exists ? host_attributes(p, found.path, NULL) : W_NOENT;
  if (trouble == 0) trouble = NUMBER(utimensat(AT_FDCWD, found.real, times, AT_SYMLINK_NOFOLLOW));
  pthread_rwlock_unlock(&p->host->files);
  return trouble;
}

/* Returns the mode that the program told for the file that it makes next,
 * once. */
static mode_t making (program *p, mode_t without) {
  mode_t mode = p->making < 0 ? without : (mode_t)p->making;
  p->making = -1;
  return mode;
}

CALL(path_create_directory) (program *p, uint32_t fd, uint32_t name, uint32_t size) {
  ENTER(p);
  struct place found;
  struct stat st;
  mode_t mode = making(p, 0755);
  pthread_rwlock_rdlock(&p->host->files);
  uint32_t trouble = name_of(p, fd, name, size, &found);
  if (trouble == W_NOTDIR && found.exists) trouble = W_EXIST;
  if (trouble == 0 && found.exists) trouble = W_EXIST;
  if (trouble == 0 && !may_change(p, found.path, false)) trouble = W_ACCES;
  if (trouble == 0) trouble = NUMBER(mkdir(found.real, mode));
  /* The app's own mask is none of the program's. */
  if (trouble == 0 && lstat(found.real, &st) == 0 && (st.st_mode & 0777) != (mode & 0777)) trouble = NUMBER(chmod(found.real, mode));
  pthread_rwlock_unlock(&p->host->files);
  return trouble;
}

CALL(path_remove_directory) (program *p, uint32_t fd, uint32_t name, uint32_t size) {
  ENTER(p);
  struct place found;
  pthread_rwlock_rdlock(&p->host->files);
  uint32_t trouble = name_of(p, fd, name, size, &found);
  if (trouble == 0 && !found.exists) trouble = W_NOENT;
  if (trouble == 0 && !S_ISDIR(found.st.st_mode)) trouble = W_NOTDIR;
  if (trouble == 0 && mounts(p->host, found.path)) trouble = W_INVAL;
  if (trouble == 0 && !may_change(p, found.path, false)) trouble = W_ACCES;
  if (trouble == 0) trouble = NUMBER(rmdir(found.real));
  pthread_rwlock_unlock(&p->host->files);
  return trouble;
}

CALL(path_unlink_file) (program *p, uint32_t fd, uint32_t name, uint32_t size) {
  ENTER(p);
  struct place found;
  pthread_rwlock_rdlock(&p->host->files);
  uint32_t trouble = name_of(p, fd, name, size, &found);
  if (trouble == 0 && !found.exists) trouble = W_NOENT;
  if (trouble == 0 && S_ISDIR(found.st.st_mode)) trouble = W_ISDIR;
  if (trouble == 0 && mounts(p->host, found.path)) trouble = W_INVAL;
  if (trouble == 0 && !may_change(p, found.path, false)) trouble = W_ACCES;
  if (trouble == 0) trouble = NUMBER(unlink(found.real));
  pthread_rwlock_unlock(&p->host->files);
  return trouble;
}

/* Has each directory that some program holds open go with its name. */
static void move_folders (cosmic_host *host, const char *from, const char *into) {
  size_t length = strlen(from);
  pthread_mutex_lock(&host->lock);
  for (struct open *one = host->folders; one != NULL; one = one->next_folder) {
    if (strncmp(one->path, from, length) != 0 || (one->path[length] != '\0' && one->path[length] != '/')) continue;
    char *moved = host_checked(malloc(strlen(into) + strlen(one->path + length) + 1));
    strcpy(moved, into);
    strcat(moved, one->path + length);
    free(one->path);
    one->path = moved;
  }
  pthread_mutex_unlock(&host->lock);
}

static uint32_t renames (program *p, const struct place *from, const struct place *into) {
  if (!from->exists) return W_NOENT;
  if (strcmp(from->path, into->path) == 0) return 0;
  bool folder = S_ISDIR(from->st.st_mode);
  if (!folder && into->slashed) return W_NOTDIR;
  if (!may_change(p, from->path, folder) || !may_change(p, into->path, folder)) return W_ACCES;
  /* Nothing gains a right by its move, as Landlock has it. */
  for (size_t i = 0; i < p->policy_count; i++)
    for (unsigned letter = GIVES_R; letter <= GIVES_C; letter *= 2)
      if (host_policy_gives(p->policies[i], into->path, letter, false) && !host_policy_gives(p->policies[i], from->path, letter, false)) return W_XDEV;
  if (mounts(p->host, from->path) || mounts(p->host, into->path)) return W_INVAL;
  if (rename(from->real, into->real) != 0) return host_errno(errno);
  if (folder) move_folders(p->host, from->path, into->path);
  return 0;
}

CALL(path_rename) (program *p, uint32_t fd, uint32_t name, uint32_t size, uint32_t other, uint32_t to, uint32_t to_size) {
  ENTER(p);
  struct place from, into;
  pthread_rwlock_wrlock(&p->host->files);
  uint32_t trouble = name_of(p, fd, name, size, &from);
  if (trouble == 0) trouble = name_of(p, other, to, to_size, &into);
  if (trouble == 0) trouble = renames(p, &from, &into);
  pthread_rwlock_unlock(&p->host->files);
  return trouble;
}

/* A page has no second name for a file either. */
CALL(path_link) (program *p, uint32_t fd, uint32_t follows, uint32_t name, uint32_t size, uint32_t other, uint32_t to, uint32_t to_size) {
  (void)p; (void)fd; (void)follows; (void)name; (void)size; (void)other; (void)to; (void)to_size;
  return W_NOSYS;
}

CALL(path_symlink) (program *p, uint32_t from, uint32_t from_size, uint32_t fd, uint32_t name, uint32_t size) {
  ENTER(p);
  struct place found;
  char target[PATH_MOST];
  const char *text = guest(p, from, from_size);
  if (text == NULL) return W_FAULT;
  if (from_size >= sizeof target) return 37;
  memcpy(target, text, from_size);
  target[from_size] = '\0';
  p->making = -1;
  pthread_rwlock_wrlock(&p->host->files);
  uint32_t trouble = place_of(p, fd, name, size, false, &found);
  if (trouble == 0 && found.exists) trouble = W_EXIST;
  if (trouble == 0 && (from_size == 0 || found.slashed)) trouble = W_NOENT;
  if (trouble == 0 && !may_change(p, found.path, false)) trouble = W_ACCES;
  if (trouble == 0) trouble = NUMBER(symlink(target, found.real));
  pthread_rwlock_unlock(&p->host->files);
  return trouble;
}

CALL(path_readlink) (program *p, uint32_t fd, uint32_t name, uint32_t size, uint32_t to, uint32_t room, uint32_t at) {
  ENTER(p);
  struct place found;
  char *into = guest(p, to, room);
  if (into == NULL) return W_FAULT;
  pthread_rwlock_rdlock(&p->host->files);
  uint32_t trouble = place_of(p, fd, name, size, false, &found);
  if (trouble == 0 && !found.exists) trouble = W_NOENT;
  ssize_t got = trouble == 0 ? readlink(found.real, into, room) : 0;
  if (got < 0) trouble = host_errno(errno);
  pthread_rwlock_unlock(&p->host->files);
  return trouble != 0 ? trouble : set32(p, at, (uint32_t)got) ? 0 : W_FAULT;
}

/* Opens what is at `found`, or makes a file there. The caller has the lock
 * `files`. */
static uint32_t open_place (program *p, const struct place *found, uint32_t how, uint64_t rights, uint32_t flags, struct open **out) {
  mode_t kind = found->exists ? found->st.st_mode & S_IFMT : S_IFREG;
  bool reads = rights & RIGHT_READ, writes = rights & (RIGHT_WRITE | RIGHT_ALLOCATE | RIGHT_SIZE);
  if (found->exists && (how & (HOW_CREATE | HOW_NEW)) == (HOW_CREATE | HOW_NEW)) return W_EXIST;
  if (!found->exists && !(how & HOW_CREATE)) return W_NOENT;
  if (!found->exists && found->slashed) return W_ISDIR;
  if (!found->exists && !may_change(p, found->path, false)) return W_ACCES;
  /* A directory opens for the names under it, and is read only where
   * `fd_readdir` lets it. The two devices are no files of anybody's. */
  bool device = strcmp(found->path, "/dev/null") == 0 || strcmp(found->path, "/dev/zero") == 0;
  unsigned needs = (reads ? GIVES_R : 0) | (writes || how & HOW_EMPTY ? GIVES_W : 0);
  if (kind != S_IFDIR && !device && !host_obeys(p, found->path, needs, needs == GIVES_R)) return W_ACCES;
  if (kind == S_IFLNK) return W_LOOP;
  if ((how & HOW_FOLDER || found->slashed) && kind != S_IFDIR) return W_NOTDIR;
  int asks = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY;
  if (kind == S_IFDIR) asks |= O_RDONLY | O_DIRECTORY;
  else {
    asks |= reads && writes ? O_RDWR : writes ? O_WRONLY : O_RDONLY;
    if (flags & FLAG_APPEND) asks |= O_APPEND;
    if (how & HOW_EMPTY) asks |= O_TRUNC;
    if (!found->exists) asks |= O_CREAT | (how & HOW_NEW ? O_EXCL : 0);
  }
  mode_t mode = making(p, 0644);
  int fd = open(found->real, asks, mode);
  if (fd < 0) return host_errno(errno);
  struct stat st;
  if (fstat(fd, &st) != 0) {
    int number = errno;
    close(fd);
    return host_errno(number);
  }
  /* The app's own mask is none of the program's. */
  if (!found->exists && (st.st_mode & 07777) != mode) fchmod(fd, mode);
  enum opened is = S_ISREG(st.st_mode) ? IS_FILE : S_ISDIR(st.st_mode) ? IS_FOLDER : S_ISCHR(st.st_mode) || S_ISBLK(st.st_mode) ? IS_DEVICE : IS_STREAM;
  struct open *open = *out = host_opened(is, fd, true);
  open->dev = st.st_dev;
  open->ino = st.st_ino;
  open->path = host_copied(found->path);
  open->by = p->pid;
  atomic_store(&open->flags, flags);
  if (is != IS_FOLDER) open->rights = rights;
#if defined(F_SETNOSIGPIPE)
  if (is == IS_STREAM) fcntl(fd, F_SETNOSIGPIPE, 1);
#endif
  if (is == IS_FOLDER) host_folder(p->host, open);
  return 0;
}

CALL(path_open) (program *p, uint32_t fd, uint32_t follows, uint32_t name, uint32_t size, uint32_t how, uint64_t rights, uint64_t inherited, uint32_t flags, uint32_t at) {
  (void)inherited;
  ENTER(p);
  NAMED(p, from, fd);
  const char *given = guest(p, name, size);
  if (given == NULL) return W_FAULT;
  struct open *made = NULL;
  uint32_t trouble;
  uint32_t slash = size > 0 && given[0] == '/' ? 1 : 0;
  bool url = size - slash >= 8 && memcmp(given + slash, "dev/url/", 8) == 0;
  bool process = size - slash >= 12 && memcmp(given + slash, "dev/process/", 12) == 0;
  if ((url || process) && from->is == IS_FOLDER && from->fd < 0) {
    uint32_t start = slash + (url ? 8 : 12);
    char what[PATH_MOST];
    if (size - start >= sizeof what) return 37;
    memcpy(what, given + start, size - start);
    what[size - start] = '\0';
    if (strlen(what) != size - start) return W_INVAL;
    trouble = url ? host_open_url(p, what, &made) : host_process(p, what, &made);
    if (trouble == 0 && url) atomic_store(&made->flags, flags);
  } else {
    struct place found;
    pthread_rwlock_rdlock(&p->host->files);
    /* One made anew and alone (O_EXCL) follows no link that has its name. */
    trouble = place_of(p, fd, name, size, (follows & 1) && (how & (HOW_CREATE | HOW_NEW)) != (HOW_CREATE | HOW_NEW), &found);
    if (trouble == 0) trouble = open_place(p, &found, how, rights, flags, &made);
    pthread_rwlock_unlock(&p->host->files);
  }
  if (trouble != 0) return trouble;
  return set32(p, at, (uint32_t)host_hold(p, made)) ? 0 : W_FAULT;
}

/* Answers poll(2), which asks what is ready now, and a sleep in C. */
CALL(poll_oneoff) (program *p, uint32_t list, uint32_t to, uint32_t count, uint32_t at) {
  ENTER(p);
  long long stamp = atomic_load(&p->stamp);
  const uint8_t *asks = guest(p, list, 48 * (uint64_t)count);
  uint8_t *events = guest(p, to, 32 * (uint64_t)count);
  if (asks == NULL || events == NULL || count == 0) return count == 0 ? W_INVAL : W_FAULT;
  struct want *wants = host_room(p, 1, count * sizeof *wants);
  /* The name of each, and which of the two it is. */
  struct { uint64_t name; uint8_t tag; } *said = host_room(p, 2, count * sizeof *said);
  uint64_t clock_name = 0;
  int64_t until = -1;
  size_t found = 0;
  for (uint32_t i = 0; i < count; i++) {
    const uint8_t *one = asks + 48 * (size_t)i;
    uint64_t name;
    uint32_t fd;
    memcpy(&name, one, 8);
    memcpy(&fd, one + 16, 4);
    if (one[8] != 0) {
      wants[found] = (struct want){ .open = host_named(p, fd), .wants = one[8] == 1 ? WANTS_IN : WANTS_OUT };
      said[found].name = name;
      said[found++].tag = one[8];
      continue;
    }
    uint64_t given;
    uint16_t absolute;
    memcpy(&given, one + 24, 8);
    memcpy(&absolute, one + 40, 2);
    /* All ends are held to the clock that nobody sets. */
    int64_t now = host_now(1), left = absolute & 1 ? (int64_t)given - host_now(fd == 0 ? 0 : 1) - (fd == 0 ? 0 : p->host->ahead) : (int64_t)given;
    int64_t ends = left <= 0 ? 0 : left > INT64_MAX - now ? INT64_MAX : now + left;
    if (until < 0 || ends < until) {
      until = ends;
      clock_name = name;
    }
  }
  if (host_waits(p, wants, found, until, found > 0 ? BREAKS_SIGNAL : 0, stamp) == WAITED_SIGNAL) return W_INTR;
  uint32_t told = 0;
  memset(events, 0, 32 * (size_t)count);
  for (size_t i = 0; i < found; i++) {
    if (!wants[i].ready) continue;
    uint8_t *event = events + 32 * (size_t)told++;
    uint16_t number = (uint16_t)wants[i].failed, closed = wants[i].closed;
    uint64_t bytes = wants[i].bytes;
    memcpy(event, &said[i].name, 8);
    memcpy(event + 8, &number, 2);
    event[10] = said[i].tag;
    memcpy(event + 16, &bytes, 8);
    memcpy(event + 24, &closed, 2);
  }
  if (told == 0 && until >= 0) memcpy(events + 32 * (size_t)told++, &clock_name, 8);
  return set32(p, at, told) ? 0 : W_FAULT;
}
