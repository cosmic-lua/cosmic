/* The locks of files that a process holds, as fcntl(2) has them. All
 * programs of a host are one process of the system, whose own locks would
 * not keep one from another, so the host has them in a table. What the
 * table holds in all, the host also locks for itself (F_OFD_SETLK): so a
 * program of another process, such as a cosmic of the shell, keeps out of a
 * database that is written here, and the other way round. */

#include "inside.h"

#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <unistd.h>

struct range {
  int pid;
  bool alone;
  /* `end` is LLONG_MAX for all that follows. */
  long long start, end;
};

struct locked_file {
  dev_t dev;
  ino_t ino;
  /* The descriptor of the host's own locks, or -1. */
  int fd;
  bool writes;
  /* On a system whose flock(2) and fcntl(2) locks are in one list: how many
   * open files of the host have the lock of the whole file, and if the one
   * that has it is alone with it. */
  size_t wholes;
  bool whole_alone;
  struct range *ranges;
  size_t count;
  struct locked_file *next;
};

static struct locked_file **place_of (cosmic_host *host, dev_t dev, ino_t ino) {
  struct locked_file **at = &host->locks;
  while (*at != NULL && ((*at)->dev != dev || (*at)->ino != ino)) at = &(*at)->next;
  return at;
}

static bool apart (const struct range *one, long long start, long long end) { return one->end <= start || one->start >= end; }

/* Has the system hold on the bytes from `start` to `end` what the table
 * does; false where another process has a lock that keeps it out. */
static bool mirrored (struct locked_file *file, long long start, long long end) {
  if (file->fd < 0) return true;
  bool all = true;
  while (start < end) {
    long long until = end;
    short kind = file->wholes == 0 ? F_UNLCK : file->whole_alone && file->writes ? F_WRLCK : F_RDLCK;
    for (size_t i = 0; i < file->count; i++) {
      const struct range *one = &file->ranges[i];
      if (one->start <= start && one->end > start) {
        if (one->alone && file->writes) kind = F_WRLCK;
        else if (kind == F_UNLCK) kind = F_RDLCK;
        if (one->end < until) until = one->end;
      } else if (one->start > start && one->start < until) until = one->start;
    }
    struct flock lock = { .l_type = kind, .l_whence = SEEK_SET, .l_start = start, .l_len = until == LLONG_MAX ? 0 : until - start };
    if (fcntl(file->fd, F_OFD_SETLK, &lock) != 0 && (errno == EAGAIN || errno == EACCES)) all = false;
    start = until;
  }
  return all;
}

/* Adds one range to the table, or takes the bytes away from `pid`. */
static void change (struct locked_file *file, int pid, char kind, long long start, long long end) {
  struct range *next = host_checked(malloc((2 * file->count + 1) * sizeof *next));
  size_t count = 0;
  for (size_t i = 0; i < file->count; i++) {
    struct range one = file->ranges[i];
    if (one.pid != pid || apart(&one, start, end)) {
      next[count++] = one;
      continue;
    }
    if (one.start < start) next[count++] = (struct range){ pid, one.alone, one.start, start };
    if (one.end > end) next[count++] = (struct range){ pid, one.alone, end, one.end };
  }
  if (kind != 'u') next[count++] = (struct range){ pid, kind == 'w', start, end };
  free(file->ranges);
  file->ranges = next;
  file->count = count;
}

/* Takes a file that holds no lock out of the table. Returns true if it did. */
static bool lapse (struct locked_file **at) {
  struct locked_file *file = *at;
  if (file == NULL || file->count > 0 || file->wholes > 0) return false;
  *at = file->next;
  if (file->fd >= 0) close(file->fd);
  free(file->ranges);
  free(file);
  return true;
}

/* Opens the file again for the host's own locks, because a program that closes
 * its descriptor would let go of them. */
static void open_for_locks (const cosmic_host *host, const struct open *open, struct locked_file *file) {
  char real[PATH_MOST];
  struct stat st;
  file->fd = -1;
  if (open->path == NULL) return;
  host_real(host, open->path, real);
  int fd = openat(AT_FDCWD, real, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
  file->writes = fd >= 0;
  if (fd < 0) fd = openat(AT_FDCWD, real, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
  if (fd < 0) return;
  if (fstat(fd, &st) == 0 && st.st_dev == open->dev && st.st_ino == open->ino) file->fd = fd;
  else close(fd);
}

/* Finds the file of `open` in the table, or puts it there. The caller has
 * `locks_lock`. */
static struct locked_file **entered (cosmic_host *host, const struct open *open) {
  struct locked_file **at = place_of(host, open->dev, open->ino);
  if (*at != NULL) return at;
  *at = host_checked(calloc(1, sizeof **at));
  (*at)->dev = open->dev;
  (*at)->ino = open->ino;
  open_for_locks(host, open, *at);
  return at;
}

/* Takes or gives up the lock of the open file (flock(2)), `r`, `w` or `u`.
 * Where the system has flock(2) and fcntl(2) locks in one list, a real one
 * would refuse the host's own of the same file. So there the table has these
 * locks too, and the host locks for itself what both kinds need in all. */
uint32_t host_lock_whole (cosmic_host *host, struct open *open, char kind) {
  int how = (kind == 'w' ? LOCK_EX : kind == 'r' ? LOCK_SH : LOCK_UN) | LOCK_NB;
  uint32_t trouble = 0;
  pthread_mutex_lock(&host->locks_lock);
#if defined(__APPLE__)
  if (open->is == IS_FILE && open->stream == 0 && (kind != 'u' || open->locked != '\0')) {
    struct locked_file **at = entered(host, open), *file = *at;
    size_t wholes = file->wholes, others = wholes - (open->locked != '\0');
    bool alone = file->whole_alone, alone_else = alone && open->locked != 'w';
    if (alone_else ? kind != 'u' : kind == 'w' && others > 0) trouble = W_AGAIN;
    else {
      file->wholes = others + (kind != 'u');
      file->whole_alone = kind == 'w' || alone_else;
      /* A file that has no path any more has no lock of the host either. */
      if (file->fd >= 0 ? !mirrored(file, 0, LLONG_MAX) : flock(open->fd, how) != 0) trouble = file->fd >= 0 ? W_AGAIN : host_errno(errno);
      if (trouble != 0) {
        file->wholes = wholes;
        file->whole_alone = alone;
        mirrored(file, 0, LLONG_MAX);
      }
    }
    if (trouble == 0) open->locked = kind == 'u' ? '\0' : kind;
    lapse(at);
    pthread_mutex_unlock(&host->locks_lock);
    return trouble;
  }
#endif
  if (open->fd >= 0 && flock(open->fd, how) != 0) trouble = host_errno(errno);
  else open->locked = kind == 'u' ? '\0' : kind;
  pthread_mutex_unlock(&host->locks_lock);
  return trouble;
}

/* Takes, changes or gives up a lock. `kind` is `r`, `w`, `u`, or `q`, which
 * only asks if `w` would be given. */
uint32_t host_lock (program *p, struct open *open, char kind, long long start, long long length, bool file) {
  cosmic_host *host = p->host;
  /* A file opened to be neither read nor written is no way to hold a lock
   * of it. */
  if (open->is == IS_FOLDER ? !host_obeys(p, open->path, GIVES_R, false)
      : open->is == IS_FILE && p->policy_count > 0 && !(open->rights & (RIGHT_READ | RIGHT_WRITE))) return W_ACCES;
  if (file) return host_lock_whole(host, open, kind);
  if (open->is != IS_FILE) return 0;
  /* As fcntl(2) has it, a lock alone needs a file open to be written. */
  if (kind == 'w' && !(open->rights & RIGHT_WRITE)) return W_BADF;
  if (start < 0 || length < 0 || start > LLONG_MAX - length) return W_INVAL;
  long long end = length == 0 ? LLONG_MAX : start + length;
  pthread_mutex_lock(&host->locks_lock);
  struct locked_file **at = place_of(host, open->dev, open->ino), *found = *at;
  uint32_t trouble = 0;
  for (size_t i = 0; found != NULL && kind != 'u' && i < found->count; i++) {
    const struct range *one = &found->ranges[i];
    if (one->pid != p->pid && !apart(one, start, end) && (kind != 'r' || one->alone)) trouble = W_AGAIN;
  }
  if (trouble == 0 && kind == 'q' && found != NULL && found->fd >= 0) {
    struct flock lock = { .l_type = F_WRLCK, .l_whence = SEEK_SET, .l_start = start, .l_len = length };
    if (fcntl(found->fd, F_OFD_GETLK, &lock) == 0 && lock.l_type != F_UNLCK) trouble = W_AGAIN;
  }
  if (trouble == 0 && kind != 'q' && (found != NULL || kind != 'u')) {
    at = entered(host, open);
    found = *at;
    /* What was held stays so where another process refuses the new lock. */
    size_t count = found->count;
    struct range *before = host_checked(malloc((count + 1) * sizeof *before));
    if (count > 0) memcpy(before, found->ranges, count * sizeof *before);
    change(found, p->pid, kind, start, end);
    if (!mirrored(found, start, end)) {
      free(found->ranges);
      found->ranges = before;
      found->count = count;
      mirrored(found, start, end);
      trouble = W_AGAIN;
    } else free(before);
    lapse(at);
  }
  pthread_mutex_unlock(&host->locks_lock);
  return trouble;
}

static void unlock (struct locked_file *file, int pid) {
  bool held = false;
  for (size_t i = 0; i < file->count; i++) held = held || file->ranges[i].pid == pid;
  if (!held) return;
  change(file, pid, 'u', 0, LLONG_MAX);
  mirrored(file, 0, LLONG_MAX);
}

void host_unlock (cosmic_host *host, int pid, dev_t dev, ino_t ino) {
  pthread_mutex_lock(&host->locks_lock);
  struct locked_file **at = place_of(host, dev, ino);
  if (*at != NULL) unlock(*at, pid);
  lapse(at);
  pthread_mutex_unlock(&host->locks_lock);
}

void host_unlock_all (cosmic_host *host, int pid) {
  pthread_mutex_lock(&host->locks_lock);
  for (struct locked_file **at = &host->locks; *at != NULL;) {
    struct locked_file *file = *at;
    unlock(file, pid);
    if (!lapse(at)) at = &file->next;
  }
  pthread_mutex_unlock(&host->locks_lock);
}

void host_save_locks (cosmic_host *host, struct bytes *to) {
  int64_t count = 0;
  for (const struct locked_file *file = host->locks; file != NULL; file = file->next) count += (int64_t)file->count;
  host_puts_number(to, count);
  for (const struct locked_file *file = host->locks; file != NULL; file = file->next) {
    for (size_t i = 0; i < file->count; i++) {
      const struct range *one = &file->ranges[i];
      host_puts_number(to, (int64_t)file->dev);
      host_puts_number(to, (int64_t)file->ino);
      host_puts_number(to, one->pid);
      host_puts_number(to, one->alone);
      host_puts_number(to, one->start);
      host_puts_number(to, one->end);
    }
  }
}

/* Takes the locks that [`host_save_locks`] wrote, of files that are among
 * `opens`. Returns false if another process has one that keeps them out. */
bool host_resume_locks (cosmic_host *host, struct bytes *from, struct open **opens, size_t count) {
  bool all = true;
  for (int64_t left = host_takes_number(from); left > 0 && !from->cut; left--) {
    dev_t dev = (dev_t)host_takes_number(from);
    ino_t ino = (ino_t)host_takes_number(from);
    int pid = (int)host_takes_number(from);
    char kind = host_takes_number(from) != 0 ? 'w' : 'r';
    long long start = host_takes_number(from), end = host_takes_number(from);
    const struct open *open = NULL;
    for (size_t i = 0; i < count; i++) if (opens[i]->is == IS_FILE && opens[i]->dev == dev && opens[i]->ino == ino) open = opens[i];
    if (open == NULL) continue;
    struct locked_file **at = entered(host, open);
    change(*at, pid, kind, start, end);
    all = mirrored(*at, start, end) && all;
  }
  return all;
}
