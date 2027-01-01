/* The syscall table's file and directory half. */

#if defined(__APPLE__)
/* Darwin hides mkdtemp, a POSIX call, once _XOPEN_SOURCE narrows the
 * headers below __DARWIN_C_FULL; asking for the full level back is what
 * this system calls opting back in, not an extension of its own. */
#define _DARWIN_C_SOURCE
#endif
#define _XOPEN_SOURCE 700
/* A directory entry's type, which readdir fills on both systems, is a
 * BSD extension musl shows only when asked. */
#define _DEFAULT_SOURCE

#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/statfs.h>
#include <sys/syscall.h>
/* glibc shows O_PATH only to _GNU_SOURCE, which this file does not ask
 * for; its value is the kernel's, the same on every target here. */
#ifndef O_PATH
#define O_PATH 010000000
#endif
/* Likewise AT_EMPTY_PATH, and fchmodat2 (Linux 6.6), whose number is
 * the same on every target here. */
#ifndef AT_EMPTY_PATH
#define AT_EMPTY_PATH 0x1000
#endif
#ifndef SYS_fchmodat2
#define SYS_fchmodat2 452
#endif
/* Likewise RENAME_NOREPLACE. */
#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE 1
#endif
/* The magic number of /proc's filesystem (linux/magic.h), and the inode
 * of its root (PROC_ROOT_INO). */
#define COSMIC_PROC_SUPER_MAGIC 0x9fa0
#define COSMIC_PROC_ROOT_INO 1
#endif

#include "check.h"
#include "fail.h"
#include "fault.h"
#include "guard.h"
#include "lauxlib.h"
#include "memory.h"
#include "process.h"
#include "portable.h"
#include "retry.h"
#include "sqlite.h"
#include "store.h"
#include "syscalls.h"
#if defined(__wasi__)
#include "wasm/leases.h"
#endif

/* The one place the two systems name the same field differently: macOS
 * has the timespec fields as st_mtimespec once _DARWIN_C_SOURCE asks for
 * the full header level mkdtemp needs too, Linux as st_mtim. */
#if defined(__APPLE__)
#define COSMIC_MTIME_SECONDS(st) ((st).st_mtimespec.tv_sec)
#define COSMIC_MTIME_NANOSECONDS(st) ((st).st_mtimespec.tv_nsec)
#define COSMIC_ATIME_SECONDS(st) ((st).st_atimespec.tv_sec)
#define COSMIC_ATIME_NANOSECONDS(st) ((st).st_atimespec.tv_nsec)
#define COSMIC_CTIME_SECONDS(st) ((st).st_ctimespec.tv_sec)
#define COSMIC_CTIME_NANOSECONDS(st) ((st).st_ctimespec.tv_nsec)
#else
#define COSMIC_MTIME_SECONDS(st) ((st).st_mtim.tv_sec)
#define COSMIC_MTIME_NANOSECONDS(st) ((st).st_mtim.tv_nsec)
#define COSMIC_ATIME_SECONDS(st) ((st).st_atim.tv_sec)
#define COSMIC_ATIME_NANOSECONDS(st) ((st).st_atim.tv_nsec)
#define COSMIC_CTIME_SECONDS(st) ((st).st_ctim.tv_sec)
#define COSMIC_CTIME_NANOSECONDS(st) ((st).st_ctim.tv_nsec)
#endif

/* What a mode says a path is, in the words `stat` and `readdir` return. */
static const char *mode_kind (mode_t mode) {
  if (S_ISREG(mode)) return "file";
  if (S_ISDIR(mode)) return "dir";
  if (S_ISLNK(mode)) return "link";
  if (S_ISSOCK(mode)) return "socket";
  if (S_ISFIFO(mode)) return "fifo";
  if (S_ISCHR(mode)) return "char";
  if (S_ISBLK(mode)) return "block";
  return "other";
}

static void push_field (lua_State *L, const char *name, lua_Integer value) {
  lua_pushinteger(L, value);
  lua_setfield(L, -2, name);
}

void cosmic_push_stat (lua_State *L, const struct stat *st) {
  lua_createtable(L, 0, 14);
  push_field(L, "size", (lua_Integer)st->st_size);
  push_field(L, "mode", (lua_Integer)st->st_mode);
  push_field(L, "mtime", (lua_Integer)COSMIC_MTIME_SECONDS(*st));
  push_field(L, "mtime_ns", (lua_Integer)COSMIC_MTIME_NANOSECONDS(*st));
  push_field(L, "atime", (lua_Integer)COSMIC_ATIME_SECONDS(*st));
  push_field(L, "atime_ns", (lua_Integer)COSMIC_ATIME_NANOSECONDS(*st));
  push_field(L, "ctime", (lua_Integer)COSMIC_CTIME_SECONDS(*st));
  push_field(L, "ctime_ns", (lua_Integer)COSMIC_CTIME_NANOSECONDS(*st));
  push_field(L, "ino", (lua_Integer)st->st_ino);
  push_field(L, "dev", (lua_Integer)st->st_dev);
  push_field(L, "nlink", (lua_Integer)st->st_nlink);
  push_field(L, "uid", (lua_Integer)st->st_uid);
  push_field(L, "gid", (lua_Integer)st->st_gid);

  lua_pushstring(L, mode_kind(st->st_mode));
  lua_setfield(L, -2, "kind");
}

#if !defined(__linux__)
/* Whether `path`, spelled plainly, is a descriptor's own name that
 * reaches `artifact`: /dev/fd/<its descriptor> -- on macOS no link but
 * a node of its own (fdesc), whose stat need not be the artifact's, and
 * which an open copies the descriptor from and a chmod reaches it
 * through -- or any /dev/fd/<n> or /proc/.../fd/<n> (/proc/<pid>/fd,
 * /proc/<pid>/task/<tid>/fd, /proc/self/fd, /proc/thread-self/fd) whose
 * target is the artifact. */
static bool descriptor_name (const char *path, const struct cosmic_artifact *artifact) {
  /* A leading "//" is one "/" here, but realpath may keep it. */
  while (path[0] == '/' && path[1] == '/') path++;
  const char *number = NULL;
  bool dev = strncmp(path, "/dev/fd/", 8) == 0;
  if (dev) {
    number = path + 8;
  } else if (strncmp(path, "/proc/", 6) == 0) {
    const char *last = strrchr(path, '/');
    if (last == NULL || last < path + 9 || strncmp(last - 3, "/fd/", 4) != 0) return false;
    number = last + 1;
  } else {
    return false;
  }
  if (*number == '\0') return false;
  long value = 0;
  for (const char *at = number; *at != '\0'; at++) {
    if (*at < '0' || *at > '9' || value > INT_MAX / 10) return false;
    value = value * 10 + (*at - '0');
  }
  if (dev && value == artifact->fd) return true;
  struct stat st;
  return stat(path, &st) == 0 && (uint64_t)st.st_dev == artifact->device &&
         (uint64_t)st.st_ino == artifact->inode;
}

/* Whether `path` reaches a descriptor's own name ([`descriptor_name`]):
 * as given, with its directory resolved -- "//dev/fd/<n>", "/./proc/...",
 * a name relative to /proc/self/fd, a directory that is a link to one --
 * and, where `follow` says, through a link at its last part, each
 * followed in turn; without it, the last part is the call's own, which
 * a link there leaves as it is. */
static bool reaches_descriptor_name (const char *path, bool follow,
                                     const struct cosmic_artifact *artifact) {
  char at[PATH_MAX], directory[PATH_MAX], real[PATH_MAX], joined[PATH_MAX],
      target[PATH_MAX];
  if (snprintf(at, sizeof at, "%s", path) >= (int)sizeof at) return false;
  for (int hops = 0;; hops++) {
    if (descriptor_name(at, artifact)) return true;
    const char *slash = strrchr(at, '/');
    const char *base = slash == NULL ? at : slash + 1;
    if (slash == NULL) snprintf(directory, sizeof directory, ".");
    else if (slash == at) snprintf(directory, sizeof directory, "/");
    else snprintf(directory, sizeof directory, "%.*s", (int)(slash - at), at);
    if (*base != '\0' && realpath(directory, real) != NULL &&
        snprintf(joined, sizeof joined, "%s/%s", strcmp(real, "/") == 0 ? "" : real,
                 base) < (int)sizeof joined &&
        descriptor_name(joined, artifact))
      return true;
    /* As many links as the kernel follows (Linux's 40) before ELOOP. */
    if (!follow || hops == 40) return false;
    ssize_t length = readlink(at, target, sizeof target - 1);
    if (length < 0) return false;
    target[length] = '\0';
    int made = target[0] == '/'
                   ? snprintf(joined, sizeof joined, "%s", target)
                   : snprintf(joined, sizeof joined, "%s/%s", directory, target);
    if (made < 0 || made >= (int)sizeof joined) return false;
    memcpy(at, joined, (size_t)made + 1);
  }
}
#endif

#if defined(__linux__)
/* Walks `path` as the kernel would, one part at a time, and holds the
 * file it names in an O_PATH descriptor in *found, which the caller
 * closes: 0, or the errno the walk met. No part is ever resolved twice:
 * each is opened O_PATH|O_NOFOLLOW from the descriptor held for the one
 * before it, and a link met (a last one only where `follow` says) is
 * read from the descriptor held on it and its text walked on, so what
 * the walk ends on is the file the names it held lead to, whatever a
 * process swaps in on the path meanwhile. A descriptor link -- a link
 * of /proc/<pid>/..., anywhere but /proc's own root, where "self" and
 * the like are plain links -- cannot be read: the walk jumps it, as the
 * kernel does, by one openat on the descriptor it holds, which lands on
 * the file the link's descriptor holds, and sets *through. The caller
 * judges that file, which is the one it then acts on, so the kernel's
 * resolution and the judgment are one. ELOOP past the 40 links the
 * kernel follows.
 *
 * This stands in for openat2's RESOLVE_NO_MAGICLINKS, which cannot be had
 * under a promises filter: classic BPF cannot read openat2's `struct
 * open_how`, so core/promises.c fails it with ENOSYS. */
static int walk_once (const char *path, bool follow, int *found, bool *through) {
  char rest[PATH_MAX], target[PATH_MAX];
  *through = false;
  if (snprintf(rest, sizeof rest, "%s", path) >= (int)sizeof rest) return ENAMETOOLONG;
  if (rest[0] == '\0') return ENOENT;
  int at = open(rest[0] == '/' ? "/" : ".", O_PATH | O_DIRECTORY | O_CLOEXEC);
  if (at < 0) return errno;
  int links = 0;
  size_t used = 0;
  for (;;) {
    while (rest[used] == '/') used++;
    if (rest[used] == '\0') break;
    size_t length = strcspn(rest + used, "/");
    char part[NAME_MAX + 1];
    if (length > NAME_MAX) {
      close(at);
      return ENAMETOOLONG;
    }
    memcpy(part, rest + used, length);
    part[length] = '\0';
    used += length;
    /* A last part with a "/" after it is followed whatever `follow` says. */
    bool last = rest[used] == '\0';
    int next = openat(at, part, O_PATH | O_NOFOLLOW | O_CLOEXEC);
    if (next < 0) {
      int number = errno;
      close(at);
      return number;
    }
    struct stat st;
    if (fstat(next, &st) != 0) {
      int number = errno;
      close(next);
      close(at);
      return number;
    }
    if (!S_ISLNK(st.st_mode) || (last && !follow)) {
      close(at);
      at = next;
      continue;
    }
    struct statfs fs;
    struct stat parent;
    int number = 0;
    ssize_t size = 0;
    bool jump = false;
    if (fstatfs(next, &fs) != 0 || fstat(at, &parent) != 0) number = errno;
    else if ((uint64_t)fs.f_type == COSMIC_PROC_SUPER_MAGIC &&
             (uint64_t)parent.st_ino != COSMIC_PROC_ROOT_INO) jump = true;
    else if (++links > 40) number = ELOOP;
    else if ((size = readlinkat(next, "", target, sizeof target - 1)) < 0) number = errno;
    else if (size == 0) number = ENOENT;
    if (jump) {
      /* The kernel follows the descriptor link from `at` itself. */
      int jumped = ++links > 40 ? -1 : openat(at, part, O_PATH | O_CLOEXEC);
      number = jumped < 0 ? (links > 40 ? ELOOP : errno) : 0;
      close(next);
      close(at);
      if (jumped < 0) return number;
      *through = true;
      at = jumped;
      continue;
    }
    close(next);
    if (number != 0) {
      close(at);
      return number;
    }
    target[size] = '\0';
    char joined[PATH_MAX];
    int made = snprintf(joined, sizeof joined, "%s/%s", target, rest + used);
    if (made < 0 || made >= (int)sizeof joined) {
      close(at);
      return ENAMETOOLONG;
    }
    memcpy(rest, joined, (size_t)made + 1);
    used = 0;
    if (target[0] == '/') {
      close(at);
      at = open("/", O_PATH | O_DIRECTORY | O_CLOEXEC);
      if (at < 0) return errno;
    }
  }
  *found = at;
  return 0;
}

/* [`walk_once`] for a file the call may act on: 0 with the descriptor in
 * *found, which the caller closes, or why not. A walk that reached
 * `artifact` through a descriptor link is refused, EACCES, and so is one
 * that failed with ELOOP; else the walk's own errno. */
static int walk_judged (const char *path, bool follow,
                        const struct cosmic_artifact *artifact, int *found) {
  bool through;
  int number = walk_once(path, follow, found, &through);
  if (number == ELOOP) return EACCES;
  if (number != 0) return number;
  struct stat st;
  if (fstat(*found, &st) != 0) {
    number = errno;
    close(*found);
    return number;
  }
  if (through && (uint64_t)st.st_dev == artifact->device &&
      (uint64_t)st.st_ino == artifact->inode) {
    close(*found);
    return EACCES;
  }
  return 0;
}
#endif

/* Why a call may not act on `path` (EACCES), or 0 where it may: whether
 * `path` names the file `artifact` retains a descriptor on --
 * following a last link where `follow` says, as the call it is asked
 * for will -- reached through a descriptor rather than by a name it
 * has: /proc/<pid>/fd/<n>, /dev/fd/<n> or a link to either, which hand
 * a caller the artifact whatever the sandbox gives it by name, as the
 * retained descriptor itself would (core/check.h's `cosmic_checkfd`).
 * `reached` is the stat of the file the call holds or has opened by
 * `path` ([`probe_file`], `open`), which is the file judged; NULL judges
 * the file `path` names now, asked before a call that may write
 * (O_TRUNC, chmod), so a refusal leaves the file as it was.
 *
 * On Linux every such name stats as the file it reaches, so a path whose
 * stat is not the artifact's costs that stat alone. One that is is
 * walked again, refusing the artifact reached through a descriptor link
 * ([`walk_judged`]), and reaches the artifact only by
 * a name, where it could be reached as well -- and where it could, the
 * name gives it anyway, so a link swapped on the path between the call
 * and this walk gains nothing; with `reached`, a walk that fails, or
 * reaches another file, refuses: a link flipped from the artifact's
 * descriptor to a plain file after the call resolved it must not
 * clear the call, which holds the artifact. The walk, not a name
 * resolved afresh, is what is judged, so the check holds under a
 * promises filter too, as openat2 would not. That refuses the program
 * named through /proc/self/cwd/... or /proc/self/root/... too, which are
 * such links: this program's own file is the one file refused that way,
 * and it has a name of its own to be reached by. A walk that fails
 * otherwise returns its own errno, which the call would have met.
 * Elsewhere -- macOS -- the path is walked by name
 * ([`reaches_descriptor_name`]), and what resolves under /dev or /proc
 * is refused too. */
static int artifact_through_descriptor (const char *path, bool follow,
                                        const struct cosmic_artifact *artifact,
                                        const struct stat *reached) {
  if (artifact == NULL) return 0;
  struct stat st;
  bool named = false;
  if (reached != NULL) {
    st = *reached;
    named = true;
  } else {
    named = (follow ? stat(path, &st) : lstat(path, &st)) == 0;
  }
  named = named && (uint64_t)st.st_dev == artifact->device &&
          (uint64_t)st.st_ino == artifact->inode;
#if defined(__linux__)
  if (!named) return 0;
  int walked;
  int number = walk_judged(path, follow, artifact, &walked);
  if (number == 0) {
    struct stat again;
    bool same = fstat(walked, &again) == 0 && again.st_dev == st.st_dev &&
                again.st_ino == st.st_ino;
    close(walked);
    return same ? 0 : EACCES;
  }
  if (number == EACCES) return EACCES;
  return reached != NULL ? EACCES : number;
#else
  if (reaches_descriptor_name(path, follow, artifact)) return EACCES;
  if (!named) return 0;
  char resolved[PATH_MAX];
  if (realpath(path, resolved) == NULL) return reached != NULL ? EACCES : errno;
  bool through = strncmp(path, "/dev/", 5) == 0 || strncmp(path, "/proc/", 6) == 0 ||
                 strncmp(resolved, "/dev/", 5) == 0 || strncmp(resolved, "/proc/", 6) == 0;
  return through ? EACCES : 0;
#endif
}

#if defined(__linux__)
/* The file `path` names -- through a link at its last part where
 * `follow` says -- held by an O_PATH descriptor in *probe, which the
 * caller closes, once [`walk_judged`] lets a call act on
 * it: 0, else why not, or the errno the walk met, which the call would
 * have. The call then acts on the descriptor, never on the name again,
 * so a link a process swaps in on the path after the check moves
 * nothing: what was judged is what changes. */
static int probe_file (const char *path, bool follow, const struct cosmic_artifact *artifact,
                       int *probe) {
  *probe = open(path, O_PATH | O_CLOEXEC | (follow ? 0 : O_NOFOLLOW));
  if (*probe < 0) return errno;
  if (artifact == NULL) return 0;
  struct stat st;
  if (fstat(*probe, &st) != 0) {
    int number = errno;
    close(*probe);
    *probe = -1;
    return number;
  }
  if ((uint64_t)st.st_dev != artifact->device || (uint64_t)st.st_ino != artifact->inode) {
    return 0;
  }
  /* The artifact: resolve once more, by the walk, and act on what it
   * holds, so the file judged is the file changed. */
  close(*probe);
  int refused = walk_judged(path, follow, artifact, probe);
  if (refused != 0) {
    *probe = -1;
    return refused == ENOENT || refused == ENOTDIR ? EACCES : refused;
  }
  return 0;
}

/* `probe`'s own name in this process's /proc, where a call that takes
 * no descriptor reaches the file it holds: false where it does not fit. */
static bool probe_name (int probe, char *name, size_t room) {
  int made = snprintf(name, room, "/proc/self/fd/%d", probe);
  return made > 0 && (size_t)made < room;
}
#endif

#if defined(__linux__)
/* Truncates `fd`, opened by `open` from `flags` less O_TRUNC, as
 * O_TRUNC would have: a regular file alone, and one opened only to read
 * through its /proc name, which asks the write permission O_TRUNC does:
 * so an open for reading alone with O_TRUNC needs /proc mounted, and
 * fails ENOENT where it is not. 0, or an errno. */
static int truncate_opened (int fd, int flags) {
  struct stat st;
  if (fstat(fd, &st) != 0) return errno;
  if (!S_ISREG(st.st_mode)) return 0;
  if ((flags & O_ACCMODE) != O_RDONLY) return ftruncate(fd, 0) == 0 ? 0 : errno;
  char name[32];
  if (!probe_name(fd, name, sizeof name)) return ENAMETOOLONG;
  return truncate(name, 0) == 0 ? 0 : errno;
}
#endif

/* The last held file opened to be read, and how often descriptors had been
 * shared then ([`cosmic_files_shared`]). One is enough: a whole read opens
 * and closes with no other between. */
static struct {
  int fd;
  unsigned shares;
} read_of_held = { -1, 0 };
static unsigned shares;

void cosmic_files_shared (void) {
  shares++;
}

int cosmic_close_file (int fd) {
  bool again = fd == read_of_held.fd && shares == read_of_held.shares;
  if (fd == read_of_held.fd) read_of_held.fd = -1;
  if (!cosmic_unix_holds(NULL)) return close(fd);
#if defined(__linux__)
  /* The close of an O_PATH descriptor ends no lock. */
  int flags = fcntl(fd, F_GETFL);
  if (flags >= 0 && (flags & O_PATH) != 0) return close(fd);
#endif
#if defined(__wasi__)
  /* A lock that is only kept for the next read keeps no descriptor open. */
  cosmic_wasm_end_lease(fd);
#endif
  int kept = cosmic_unix_keep_fd(fd, again);
  if (kept == 0) return close(fd);
  if (kept < 0) {
    errno = EBADF;
    return -1;
  }
  return 0;
}

/* An open of `path` from `dir` that only reads a file this process holds an
 * SQLite lock on: a descriptor kept from an earlier read of it, at its
 * start, or -1 where there is none. */
static int read_held_again (int dir, const char *path, int flags) {
  int plain = flags & ~(O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC);
  struct stat st;
  if (plain != O_RDONLY || !cosmic_unix_holds(NULL) ||
      fstatat(dir, path, &st, (flags & O_NOFOLLOW) != 0 ? AT_SYMLINK_NOFOLLOW : 0) != 0)
    return -1;
  int fd = cosmic_unix_take_fd(&st);
  if (fd >= 0) (void)lseek(fd, 0, SEEK_SET);
  return fd;
}

/* Notes `fd`, just opened with `flags`, where it is a read of a held file. */
static void note_opened (int fd, int flags) {
  int plain = flags & ~(O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC);
  struct stat st;
  if (fd == read_of_held.fd) read_of_held.fd = -1;
  if (plain == O_RDONLY && cosmic_unix_holds(NULL) && fstat(fd, &st) == 0 && cosmic_unix_holds(&st)) {
    read_of_held.fd = fd;
    read_of_held.shares = shares;
  }
}

#if defined(__linux__)
/* `open` where an artifact is retained and /proc is mounted: the path is
 * resolved by the kernel once, and only a file that is not the artifact
 * is handed back from that open. The artifact is closed again and the
 * path walked ([`walk_judged`], which refuses it reached through a
 * descriptor link); the file the walk holds is opened through its own
 * /proc/self/fd name, so the file judged is the file opened, whatever a
 * process swaps in on the path. O_TRUNC waits for the judgment; O_CREAT,
 * O_EXCL and O_NOFOLLOW, which the walk has settled, do not apply to
 * the reopen. */
static int open_resolved_once (lua_State *L, const char *path, int flags, int mode, bool follow,
                               const struct cosmic_artifact *artifact) {
  int truncating = flags & O_TRUNC;
  int fd;
  COSMIC_RETRY(fd, open(path, (flags & ~truncating) | O_CLOEXEC, (mode_t)mode));
  if (fd < 0) return cosmic_fail(L, errno);
  struct stat st;
  if (fstat(fd, &st) != 0) {
    int number = errno;
    close(fd);
    return cosmic_fail(L, number);
  }
  if ((uint64_t)st.st_dev != artifact->device || (uint64_t)st.st_ino != artifact->inode) {
    int refused = truncating ? truncate_opened(fd, flags) : 0;
    if (refused != 0) {
      cosmic_close_file(fd);
      return cosmic_fail(L, refused);
    }
    note_opened(fd, flags);
    lua_pushinteger(L, fd);
    return 1;
  }
  close(fd);
  /* Its bytes are every module's: a test that started this process is
   * told so (core/store.c's `observed`), before the walk, so an open
   * then refused is told too, which only reruns a test more. */
  cosmic_store_observe_file();
  int held;
  int refused = walk_judged(path, follow, artifact, &held);
  if (refused != 0) return cosmic_fail(L, refused == ENOENT || refused == ENOTDIR ? EACCES : refused);
  char name[32];
  if (!probe_name(held, name, sizeof name)) {
    close(held);
    return cosmic_fail(L, ENAMETOOLONG);
  }
  int reopen = flags & ~(O_CREAT | O_EXCL | O_NOFOLLOW | O_TRUNC);
  COSMIC_RETRY(fd, open(name, reopen | O_CLOEXEC));
  int number = errno;
  close(held);
  if (fd < 0) return cosmic_fail(L, number);
  refused = truncating ? truncate_opened(fd, flags) : 0;
  if (refused != 0) {
    cosmic_close_file(fd);
    return cosmic_fail(L, refused);
  }
  note_opened(fd, flags);
  lua_pushinteger(L, fd);
  return 1;
}
#endif

COSMIC_SYSCALL(open, 3) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail(L, EINVAL);
  int flags = cosmic_checkint(L, 2);
  int mode = cosmic_optint(L, 3, 0644);
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
  bool follow = (flags & O_NOFOLLOW) == 0;
  int again = read_held_again(AT_FDCWD, path, flags);
  if (again >= 0) {
    note_opened(again, flags);
    lua_pushinteger(L, again);
    return 1;
  }
#if defined(__linux__)
  if (artifact != NULL && access("/proc/self/fd", F_OK) == 0) {
    return open_resolved_once(L, path, flags, mode, follow, artifact);
  }
#endif
  int refused = artifact_through_descriptor(path, follow, artifact, NULL);
  if (refused != 0) return cosmic_fail(L, refused);
  /* The file opened is judged again, once it is open: a link swapped on
   * the path since the check could have led the open to the artifact.
   * So where there is one, a truncation waits for that judgment -- on
   * Linux without /proc; elsewhere a process runs unsandboxed, and has
   * the program by its name anyway. */
  int truncating = 0;
#if defined(__linux__)
  if (artifact != NULL) truncating = flags & O_TRUNC;
#endif
  int fd;
  /* Every descriptor this table opens is close-on-exec: a child
   * process is never handed a file it was not given on purpose. */
  COSMIC_RETRY(fd, open(path, (flags & ~truncating) | O_CLOEXEC, (mode_t)mode));
  if (fd < 0) {
    return cosmic_fail(L, errno);
  }
  if (artifact != NULL) {
    struct stat st;
    refused = fstat(fd, &st) != 0 ? errno : artifact_through_descriptor(path, follow, artifact, &st);
    if (refused == 0 && (uint64_t)st.st_dev == artifact->device && (uint64_t)st.st_ino == artifact->inode)
      cosmic_store_observe_file();
#if defined(__linux__)
    if (refused == 0 && truncating) refused = truncate_opened(fd, flags);
#endif
    if (refused != 0) {
      cosmic_close_file(fd);
      return cosmic_fail(L, refused);
    }
  }
  note_opened(fd, flags);
  lua_pushinteger(L, fd);
  return 1;
}

/* The result is built before the file is opened, with "fd" already a
 * key, so that setting the descriptor into it allocates nothing: an
 * allocation that raised while the descriptor was open would leak it. */
COSMIC_SYSCALL(open_temporary, 2) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail(L, EINVAL);
  int mode = cosmic_optint(L, 2, 0644);
  static unsigned long serial;
  char temporary[PATH_MAX];
  /* The bytes of `path` the name begins with: all of it, so that what
   * clears a directory knows whose file it is, or the directory alone
   * where the file system finds that name too long. */
  size_t whole = strlen(path);
  if (whole >= sizeof temporary) return cosmic_fail(L, ENAMETOOLONG);
  int kept = (int)whole;
  const char *slash = strrchr(path, '/');
  int directory = slash == NULL ? 0 : (int)(slash - path) + 1;
  lua_createtable(L, 0, 2);
  push_field(L, "fd", -1);

  for (unsigned int attempt = 0; attempt < 100; attempt++) {
    unsigned long number = ++serial;
    int length = snprintf(temporary, sizeof temporary, "%.*s.writing.%ld.%lu",
                          kept, path, (long)getpid(), number);
    int fd = -1;
    if (length < 0 || (size_t)length >= sizeof temporary) {
      errno = ENAMETOOLONG;
    } else {
      lua_pushstring(L, temporary);
      lua_setfield(L, -2, "path");
      COSMIC_RETRY(fd, open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, (mode_t)mode));
    }
    if (fd >= 0) {
      push_field(L, "fd", (lua_Integer)fd);
      return 1;
    }
    if (errno == ENAMETOOLONG && kept != directory) {
      /* A name that is too long by itself fails here, before a byte is
       * written, and not at the rename. */
      struct stat there;
      if (lstat(path, &there) != 0 && errno == ENAMETOOLONG) {
        return cosmic_fail(L, errno);
      }
      kept = directory;
    } else if (errno != EEXIST) {
      return cosmic_fail(L, errno);
    }
  }
  return cosmic_fail(L, EEXIST);
}

COSMIC_SYSCALL(close, 1) {
  int fd = cosmic_checkfd(L, 1);
  /* Closed even where close fails, as Linux closes it on EINTR. */
  cosmic_fd_closed(fd);
  if (cosmic_close_file(fd) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

/* A read of at most this many bytes goes through one reused buffer:
 * a box of the asked size would be fresh memory each call, since the
 * allocator purges a freed block at once and fences big ones with guard
 * pages, so each such read cost ~6 more system calls and 2-3 page faults
 * (~10 us), more than a small socket read itself. */
#define READ_SMALL ((lua_Integer)1 << 16)

/* How many of `count` bytes one read of `fd` at `offset` (or, when
 * negative, at its own position) asks for, which is what its buffer
 * costs: a count past what the read could return is never allocated,
 * so a huge count is no out-of-memory and a small file no huge buffer.
 * A read of a regular file returns at most what is left of it -- but
 * never less than READ_SMALL, since a file that says it is empty or
 * small (the ones under /proc) may hold more -- and anything else
 * (a pipe, a socket, a terminal) at most READ_SMALL. A read may always
 * return short, so a caller that loops until the empty string sees the
 * same bytes either way. */
static size_t read_room (int fd, lua_Integer count, off_t offset) {
  if (count <= READ_SMALL) return (size_t)count;
  lua_Integer room = READ_SMALL;
  struct stat st;
  if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
    if (offset < 0) offset = lseek(fd, 0, SEEK_CUR);
    if (offset >= 0) {
      lua_Integer left =
          st.st_size > offset ? (lua_Integer)(st.st_size - offset) : 0;
      if (left > READ_SMALL) room = left;
    }
  }
  return cosmic_size((uint64_t)(count < room ? count : room));
}

/* Where a read of up to READ_SMALL bytes lands before its bytes become
 * a string. Not on the stack: the release core zeroes every local, and
 * zeroing 64 KiB on each read cost more than the box it replaced. It
 * holds no heap resource across the allocation of the result, and
 * lua_pushlstring copies it out before any code of the program can run
 * (finalizers wait for a call, patch/lua/19), so no other read reuses it
 * first. One state runs at a time (core/main.c), so one buffer serves.
 * What a read leaves here stays until the next read, as a freed box's
 * bytes stay in the allocator's free memory. */
static char read_scratch[READ_SMALL];

/* Reads up to `count` bytes of `fd` at `offset` (at its own position
 * when negative) and pushes them, or fails as the system call did. Up
 * to READ_SMALL go through read_scratch; more go straight into the
 * result's box, sized by read_room. */
static int push_read (lua_State *L, int fd, lua_Integer count, off_t offset) {
  size_t room = read_room(fd, count, offset);
  ssize_t got;
  if (room <= sizeof read_scratch) {
    char *data = read_scratch;
    if (offset < 0) {
      COSMIC_RETRY(got, read(fd, data, room));
    } else {
      COSMIC_RETRY(got, pread(fd, data, room, offset));
    }
    if (got < 0) return cosmic_fail(L, errno);
    lua_pushlstring(L, data, (size_t)got);
    return 1;
  }
  luaL_Buffer buffer;
  char *into = luaL_buffinitsize(L, &buffer, room);
  if (offset < 0) {
    COSMIC_RETRY(got, read(fd, into, room));
  } else {
    COSMIC_RETRY(got, pread(fd, into, room, offset));
  }
  if (got < 0) {
    int number = errno;
    luaL_pushresultsize(&buffer, 0);
    lua_pop(L, 1);
    return cosmic_fail(L, number);
  }
  luaL_pushresultsize(&buffer, (size_t)got);
  return 1;
}

COSMIC_SYSCALL(read, 2) {
  int fd = cosmic_checkfd(L, 1);
  lua_Integer count = luaL_checkinteger(L, 2);
  if (count < 0) {
    return luaL_argerror(L, 2, "count is negative");
  }
  return push_read(L, fd, count, -1);
}

COSMIC_SYSCALL(pread, 3) {
  int fd = cosmic_checkfd(L, 1);
  lua_Integer count = luaL_checkinteger(L, 2);
  lua_Integer offset = luaL_checkinteger(L, 3);
  if (count < 0) {
    return luaL_argerror(L, 2, "count is negative");
  }
  if (offset < 0) {
    return luaL_argerror(L, 3, "offset is negative");
  }
  /* The checked core's fault point fails a read as a failing disk would. */
  if (COSMIC_FAULT("pread")) return cosmic_fail(L, EIO);
  return push_read(L, fd, count, (off_t)offset);
}

COSMIC_SYSCALL(write, 4) {
  int fd = cosmic_checkfd(L, 1);
  size_t len;
  const char *data = luaL_checklstring(L, 2, &len);
  /* Where to start and how many at most, so a caller writing a big
   * string in parts hands each part as it stands, with no copy. */
  lua_Integer from = luaL_optinteger(L, 3, 1);
  luaL_argcheck(L, from >= 1, 3, "from is below 1");
  luaL_argcheck(L, (lua_Unsigned)from - 1 <= len, 3,
                "from is past one after the data's end");
  size_t start = (size_t)(from - 1);
  size_t left = len - start;
  if (!lua_isnoneornil(L, 4)) {
    lua_Integer most = luaL_checkinteger(L, 4);
    luaL_argcheck(L, most >= 0, 4, "count is negative");
    if ((lua_Unsigned)most < left) left = (size_t)most;
  }
  /* The checked core's fault point fails a write as a full disk would. */
  if (COSMIC_FAULT("write")) return cosmic_fail(L, ENOSPC);
  ssize_t put;
  COSMIC_RETRY(put, write(fd, data + start, left));
  if (put < 0) {
    return cosmic_fail(L, errno);
  }
  lua_pushinteger(L, (lua_Integer)put);
  return 1;
}

COSMIC_SYSCALL(copy_file_range, 3) {
  int from = cosmic_checkfd(L, 1);
  int to = cosmic_checkfd(L, 2);
  lua_Integer count = luaL_checkinteger(L, 3);
  luaL_argcheck(L, count >= 0, 3, "count is negative");
#if defined(__linux__)
  /* The most one call moves, as the kernel caps a read or a write. */
  size_t most = count > INT_MAX ? (size_t)INT_MAX : (size_t)count;
  long copied;
  COSMIC_RETRY(copied, syscall(SYS_copy_file_range, from, NULL, to, NULL,
                               most, 0U));
  if (copied < 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, (lua_Integer)copied);
  return 1;
#else
  (void)from;
  (void)to;
#if defined(__wasi__)
  return cosmic_wasm_without(L);
#else
  return cosmic_fail(L, ENOSYS);
#endif
#endif
}

COSMIC_SYSCALL(lseek, 3) {
  int fd = cosmic_checkfd(L, 1);
  lua_Integer offset = luaL_checkinteger(L, 2);
  int whence = cosmic_checkint(L, 3);
  off_t at = lseek(fd, (off_t)offset, whence);
  if (at < 0) {
    return cosmic_fail(L, errno);
  }
  lua_pushinteger(L, (lua_Integer)at);
  return 1;
}

/* The tree a test worker holds the times and inodes of
 * (`hold_tree_times`): "" until held, then for good. */
static char tree_held[PATH_MAX];
static size_t tree_held_length;

/* The time every file of a held tree reports for each of its three
 * times: 1980-01-01, the earliest a zip entry's DOS date can name. */
#define COSMIC_TREE_TIME 315532800

/* Where an open descriptor's file is, as a path: false where that
 * cannot be said. */
static bool descriptor_path (int fd, char out[PATH_MAX]) {
#if defined(__APPLE__)
  return fcntl(fd, F_GETPATH, out) == 0;
#else
  char link[64];
  snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
  ssize_t got = readlink(link, out, PATH_MAX - 1);
  if (got <= 0 || got >= PATH_MAX - 1 || out[0] != '/') return false;
  out[got] = '\0';
  return true;
#endif
}

COSMIC_SYSCALL(hold_tree_times, 1) {
  const char *root = cosmic_path(L, 1);
  if (root == NULL || root[0] != '/') return cosmic_fail_effect(L, EINVAL);
  char real[PATH_MAX];
  if (realpath(root, real) == NULL) return cosmic_fail_effect(L, errno);
  struct stat st;
  if (stat(real, &st) != 0) return cosmic_fail_effect(L, errno);
  if (!S_ISDIR(st.st_mode)) return cosmic_fail_effect(L, ENOTDIR);
  /* `fstat` places a descriptor by its name (/proc/self/fd): where that
   * cannot be read, a descriptor's file would read as it is, so the
   * hold is refused rather than left to fail open. */
#if defined(__linux__)
  /* O_PATH: a worker's ruleset need not let it list the tree. */
  int fd = open(real, O_PATH | O_DIRECTORY | O_CLOEXEC);
#else
  int fd = open(real, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
#endif
  if (fd < 0) return cosmic_fail_effect(L, errno);
  char named[PATH_MAX];
  bool placed = descriptor_path(fd, named) && strcmp(named, real) == 0;
  close(fd);
  if (!placed) return cosmic_fail_effect(L, ENOENT);
  size_t length = strlen(real);
  if (tree_held_length > 0) {
    if (length == tree_held_length && memcmp(real, tree_held, length) == 0) return cosmic_ok(L);
    return cosmic_fail_effect(L, EEXIST);
  }
  memcpy(tree_held, real, length + 1);
  tree_held_length = length;
  return cosmic_ok(L);
}

COSMIC_SYSCALL(held_tree, 0) {
  if (tree_held_length == 0) lua_pushnil(L);
  else lua_pushlstring(L, tree_held, tree_held_length);
  return 1;
}

/* The inode each file of a held tree was first read by, by the
 * device and inode it has: a file reached at two places of the tree (a
 * hard link, a bind) reads as one, at the place it was first stat'd,
 * so a check of whether two paths are one file answers as it would
 * unheld. Open addressing, grown at half full; where it cannot grow,
 * a file reads its place's own. */
struct held_inode {
  dev_t dev;
  ino_t ino;
  uint64_t hash;
  bool used;
};
static struct held_inode *held_inodes;
static size_t held_inodes_size, held_inodes_count;

static size_t held_slot (struct held_inode *table, size_t size, dev_t dev, ino_t ino) {
  uint64_t key = ((uint64_t)dev * 1099511628211ULL) ^ (uint64_t)ino;
  size_t at = (size_t)(key ^ (key >> 29)) & (size - 1);
  while (table[at].used && !(table[at].dev == dev && table[at].ino == ino)) at = (at + 1) & (size - 1);
  return at;
}

static uint64_t held_inode (const struct stat *st, uint64_t hash) {
  if (held_inodes_count * 2 >= held_inodes_size) {
    size_t size = held_inodes_size == 0 ? 256 : held_inodes_size * 2;
    struct held_inode *grown = cosmic_calloc(size, sizeof *grown);
    if (grown == NULL) return hash;
    for (size_t i = 0; i < held_inodes_size; i++) {
      if (held_inodes[i].used) grown[held_slot(grown, size, held_inodes[i].dev, held_inodes[i].ino)] = held_inodes[i];
    }
    cosmic_free(held_inodes);
    held_inodes = grown;
    held_inodes_size = size;
  }
  size_t at = held_slot(held_inodes, held_inodes_size, st->st_dev, st->st_ino);
  if (held_inodes[at].used) return held_inodes[at].hash;
  held_inodes[at] = (struct held_inode){ st->st_dev, st->st_ino, hash, true };
  held_inodes_count++;
  return hash;
}

/* Gives the Stat table on top of the stack fixed times and an inode of
 * its path where `real`, a path with no link in it, is the held tree or
 * beneath it: every time COSMIC_TREE_TIME and the inode a hash of its
 * place in the tree, so a test reads what every checkout of the same
 * content gives (internal/build/test_key.tl's rule). */
static void hold_fields (lua_State *L, const char *real, const struct stat *st) {
  /* A leading "//" is one "/" here, but realpath may keep it. */
  while (real[0] == '/' && real[1] == '/') real++;
  if (tree_held_length == 0 || strncmp(real, tree_held, tree_held_length) != 0) return;
  const char *rest = real + tree_held_length;
  if (rest[0] != '\0' && rest[0] != '/' && tree_held[tree_held_length - 1] != '/') return;
  uint64_t hash = 14695981039346656037ULL;
  for (const char *c = rest; *c != '\0'; c++) {
    hash ^= (unsigned char)*c;
    hash *= 1099511628211ULL;
  }
  hash = (hash & 0x3fffffffffffffffULL) | 1;
  static const char *const times[] = { "mtime", "atime", "ctime" };
  for (size_t i = 0; i < 3; i++) {
    push_field(L, times[i], COSMIC_TREE_TIME);
    char nanos[16];
    snprintf(nanos, sizeof nanos, "%s_ns", times[i]);
    push_field(L, nanos, 0);
  }
  push_field(L, "ino", (lua_Integer)held_inode(st, hash));
}

/* [`hold_fields`] of the file `path` names, the link itself where `link`:
 * its directory resolved and its last name kept. A path that no longer
 * resolves once its stat succeeded (a directory on it made unsearchable
 * between the two) reads as it is. Each costs a realpath, an lstat a
 * part, on every stat of the process once a tree is held. */
static void hold_path (lua_State *L, const char *path, bool link, const struct stat *st) {
  if (tree_held_length == 0) return;
  char real[PATH_MAX];
  if (!link) {
    if (realpath(path, real) != NULL) hold_fields(L, real, st);
    return;
  }
  const char *slash = strrchr(path, '/');
  const char *name = slash == NULL ? path : slash + 1;
  char directory[PATH_MAX];
  if (slash == NULL) {
    strcpy(directory, ".");
  } else if (slash == path) {
    strcpy(directory, "/");
  } else {
    size_t length = (size_t)(slash - path);
    if (length >= sizeof directory) return;
    memcpy(directory, path, length);
    directory[length] = '\0';
  }
  if (realpath(directory, real) == NULL) return;
  if (name[0] == '\0' || strcmp(name, ".") == 0 || strcmp(name, "..") == 0) {
    if (realpath(path, real) != NULL) hold_fields(L, real, st);
    return;
  }
  size_t used = strlen(real);
  if (used + 1 + strlen(name) >= sizeof real) return;
  if (!(used == 1 && real[0] == '/')) real[used++] = '/';
  strcpy(real + used, name);
  hold_fields(L, real, st);
}

/* [`hold_fields`] of `name` in the directory open at `dir`, or of the
 * descriptor's own file where `name` is NULL. */
static void hold_descriptor (lua_State *L, int dir, const char *name, const struct stat *st) {
  if (tree_held_length == 0) return;
  char real[PATH_MAX];
  if (!descriptor_path(dir, real)) return;
#if defined(__linux__)
  /* A file gone from its place since it was opened has no place:
   * /proc names it "<path> (deleted)". */
  static const char deleted[] = " (deleted)";
  size_t named = strlen(real);
  if (named >= sizeof deleted - 1 && strcmp(real + named - (sizeof deleted - 1), deleted) == 0) return;
#endif
  if (name != NULL) {
    size_t used = strlen(real);
    if (used + 1 + strlen(name) >= sizeof real) return;
    if (!(used == 1 && real[0] == '/')) real[used++] = '/';
    strcpy(real + used, name);
  }
  hold_fields(L, real, st);
}

COSMIC_SYSCALL(fstat, 1) {
  int fd = cosmic_checkfd(L, 1);
  struct stat st;
  if (fstat(fd, &st) != 0) {
    return cosmic_fail(L, errno);
  }
  cosmic_push_stat(L, &st);
  hold_descriptor(L, fd, NULL, &st);
  return 1;
}

COSMIC_SYSCALL(stat, 1) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail(L, EINVAL);
  struct stat st;
  if (stat(path, &st) != 0) {
    return cosmic_fail(L, errno);
  }
  cosmic_push_stat(L, &st);
  hold_path(L, path, false, &st);
  return 1;
}

COSMIC_SYSCALL(lstat, 1) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail(L, EINVAL);
  struct stat st;
  if (lstat(path, &st) != 0) {
    return cosmic_fail(L, errno);
  }
  cosmic_push_stat(L, &st);
  hold_path(L, path, true, &st);
  return 1;
}

COSMIC_SYSCALL(mkdir, 2) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  int mode = cosmic_optint(L, 2, 0755);
  if (mkdir(path, (mode_t)mode) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(rmdir, 1) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  if (rmdir(path) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(unlink, 1) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  if (unlink(path) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(rename, 2) {
  const char *from = cosmic_path(L, 1);
  if (from == NULL) return cosmic_fail_effect(L, EINVAL);
  const char *to = cosmic_path(L, 2);
  if (to == NULL) return cosmic_fail_effect(L, EINVAL);
  if (rename(from, to) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

/* The host's own move that never replaces: 0, or the errno. */
static int renamed_new (const char *from, const char *to) {
  /* The checked core's fault point is a file system without it. */
  if (COSMIC_FAULT("rename_new")) return EINVAL;
#if defined(__APPLE__)
  return renamex_np(from, to, RENAME_EXCL) == 0 ? 0 : errno;
#elif defined(__wasi__)
  /* No other run of the page comes between the two calls. */
  struct stat there;
  if (lstat(to, &there) == 0) return EEXIST;
  if (errno != ENOENT) return errno;
  return rename(from, to) == 0 ? 0 : errno;
#else
  return syscall(SYS_renameat2, AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE) == 0 ? 0 : errno;
#endif
}

/* Ends a move done by links, `from` and `to` naming one file: 0 with
 * `to` alone left, or the errno. Where `from` stays, `to` is taken back,
 * but only once both are seen to name the file: an NFS server can say
 * ENOENT of an unlink it did, and then `to` is the file's one name. */
static int unlinked_old (const char *from, const char *to) {
  if (unlink(from) == 0) return 0;
  int number = errno;
  struct stat old;
  struct stat made;
  if (lstat(from, &old) != 0) return errno == ENOENT ? 0 : number;
  if (lstat(to, &made) == 0 && old.st_dev == made.st_dev && old.st_ino == made.st_ino)
    (void)unlink(to);
  return number;
}

COSMIC_SYSCALL(rename_new, 2) {
  const char *from = cosmic_path(L, 1);
  if (from == NULL) return cosmic_fail_effect(L, EINVAL);
  const char *to = cosmic_path(L, 2);
  if (to == NULL) return cosmic_fail_effect(L, EINVAL);
  /* The checked core's fault point is a file system with no such move and
   * no hard link to stand for it. */
  if (COSMIC_FAULT("rename_new_no_link")) return cosmic_fail_effect(L, EOPNOTSUPP);
  int number = renamed_new(from, to);
  if (number == 0) return cosmic_ok(L);
#if defined(__wasi__)
  return cosmic_fail_effect(L, number);
#endif
  /* EINVAL is Linux's answer for a file system without the move (NFS),
   * ENOTSUP macOS's, ENOSYS that of a kernel without the call. */
  if (number != EINVAL && number != ENOTSUP && number != ENOSYS)
    return cosmic_fail_effect(L, number);
  if (linkat(AT_FDCWD, from, AT_FDCWD, to, 0) != 0) return cosmic_fail_effect(L, errno);
  number = unlinked_old(from, to);
  return number == 0 ? cosmic_ok(L) : cosmic_fail_effect(L, number);
}

/* Opens the directory `path` names, reached with no link anywhere on it,
 * its last part's included, in *found, which the caller closes: 0, or
 * the errno met -- ELOOP for a link, ENOTDIR for a part that is no
 * directory. On Linux each part is opened O_PATH|O_NOFOLLOW from the
 * descriptor held for the one before it, so no part is resolved twice
 * and a link a process swaps in meanwhile is met, not followed; the
 * result is an O_PATH descriptor, which the *at calls take and which
 * asks the sandbox nothing to open. macOS has the walk as one flag,
 * O_NOFOLLOW_ANY. */
static int open_dir_unlinked (const char *path, int *found) {
  if (path[0] == '\0') return ENOENT;
#if defined(__linux__)
  char rest[PATH_MAX];
  if (snprintf(rest, sizeof rest, "%s", path) >= (int)sizeof rest) return ENAMETOOLONG;
  int at = open(rest[0] == '/' ? "/" : ".", O_PATH | O_DIRECTORY | O_CLOEXEC);
  if (at < 0) return errno;
  size_t used = 0;
  for (;;) {
    while (rest[used] == '/') used++;
    if (rest[used] == '\0') break;
    size_t length = strcspn(rest + used, "/");
    if (length > NAME_MAX) {
      close(at);
      return ENAMETOOLONG;
    }
    char part[NAME_MAX + 1];
    memcpy(part, rest + used, length);
    part[length] = '\0';
    used += length;
    int next = openat(at, part, O_PATH | O_NOFOLLOW | O_CLOEXEC);
    int number = next < 0 ? errno : 0;
    struct stat st;
    if (number == 0 && fstat(next, &st) != 0) number = errno;
    if (number == 0 && S_ISLNK(st.st_mode)) number = ELOOP;
    if (number == 0 && !S_ISDIR(st.st_mode)) number = ENOTDIR;
    close(at);
    if (number != 0) {
      if (next >= 0) close(next);
      return number;
    }
    at = next;
  }
  *found = at;
  return 0;
#else
#ifndef O_NOFOLLOW_ANY
#define O_NOFOLLOW_ANY 0x20000000
#endif
  int fd;
  COSMIC_RETRY(fd, open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC));
  if (fd < 0) return errno;
  *found = fd;
  return 0;
#endif
}

/* Whether `name` is one entry's name: not empty, no "/", not "." or "..". */
static bool one_name (const char *name) {
  return name[0] != '\0' && strchr(name, '/') == NULL && strcmp(name, ".") != 0 &&
         strcmp(name, "..") != 0;
}

COSMIC_SYSCALL(open_dir, 1) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail(L, EINVAL);
  int fd = -1;
  int number = open_dir_unlinked(path, &fd);
  if (number != 0) return cosmic_fail(L, number);
  lua_pushinteger(L, fd);
  return 1;
}

COSMIC_SYSCALL(openat, 4) {
  int dir = cosmic_checkfd(L, 1);
  const char *name = cosmic_path(L, 2);
  if (name == NULL || !one_name(name)) return cosmic_fail(L, EINVAL);
  int flags = cosmic_checkint(L, 3);
  int mode = cosmic_optint(L, 4, 0644);
  /* The program's own file is refused, by any name: on macOS /dev/fd
   * holds descriptor nodes, not links, which no O_NOFOLLOW meets, and
   * one of them is the retained descriptor of the program
   * ([`artifact_through_descriptor`]). Asked before the open, since
   * asking may raise. */
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
  int fd = read_held_again(dir, name, flags | O_NOFOLLOW);
  if (fd >= 0) {
    note_opened(fd, flags);
    lua_pushinteger(L, fd);
    return 1;
  }
  COSMIC_RETRY(fd, openat(dir, name, flags | O_NOFOLLOW | O_CLOEXEC, (mode_t)mode));
  if (fd < 0) return cosmic_fail(L, errno);
  if (artifact != NULL) {
    struct stat st;
    int refused = fstat(fd, &st) != 0 ? errno : 0;
    if (refused == 0 && (uint64_t)st.st_dev == artifact->device && (uint64_t)st.st_ino == artifact->inode) {
      refused = EACCES;
    }
    if (refused != 0) {
      close(fd);
      return cosmic_fail(L, refused);
    }
  }
  note_opened(fd, flags);
  lua_pushinteger(L, fd);
  return 1;
}

COSMIC_SYSCALL(open_dir_at, 2) {
  int dir = cosmic_checkfd(L, 1);
  const char *name = cosmic_path(L, 2);
  if (name == NULL || !one_name(name)) return cosmic_fail(L, EINVAL);
#if defined(__linux__)
  int fd = openat(dir, name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
  int number = fd < 0 ? errno : 0;
  struct stat st;
  if (number == 0 && fstat(fd, &st) != 0) number = errno;
  if (number == 0 && S_ISLNK(st.st_mode)) number = ELOOP;
  if (number == 0 && !S_ISDIR(st.st_mode)) number = ENOTDIR;
  if (number != 0) {
    if (fd >= 0) close(fd);
    return cosmic_fail(L, number);
  }
#else
  int fd;
  COSMIC_RETRY(fd, openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
  if (fd < 0) {
    /* macOS fails with ENOTDIR for a link when O_DIRECTORY is asked; a link
     * is ELOOP here, as on Linux. Only the errno is read again: nothing
     * is opened through the name. */
    int number = errno;
    struct stat st;
    if (number == ENOTDIR && fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISLNK(st.st_mode)) {
      number = ELOOP;
    }
    return cosmic_fail(L, number);
  }
#endif
  lua_pushinteger(L, fd);
  return 1;
}

COSMIC_SYSCALL(fstatat, 2) {
  int dir = cosmic_checkfd(L, 1);
  const char *name = cosmic_path(L, 2);
  if (name == NULL || !one_name(name)) return cosmic_fail(L, EINVAL);
  struct stat st;
  if (fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) != 0) return cosmic_fail(L, errno);
  cosmic_push_stat(L, &st);
  hold_descriptor(L, dir, name, &st);
  return 1;
}

COSMIC_SYSCALL(mkdirat, 3) {
  int dir = cosmic_checkfd(L, 1);
  const char *name = cosmic_path(L, 2);
  if (name == NULL || !one_name(name)) return cosmic_fail_effect(L, EINVAL);
  int mode = cosmic_optint(L, 3, 0755);
  if (mkdirat(dir, name, (mode_t)mode) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(renameat, 3) {
  int dir = cosmic_checkfd(L, 1);
  const char *from = cosmic_path(L, 2);
  if (from == NULL || !one_name(from)) return cosmic_fail_effect(L, EINVAL);
  const char *to = cosmic_path(L, 3);
  if (to == NULL || !one_name(to)) return cosmic_fail_effect(L, EINVAL);
  /* The checked core's fault point fails a rename as a full disk would. */
  if (COSMIC_FAULT("renameat")) return cosmic_fail_effect(L, ENOSPC);
  if (renameat(dir, from, dir, to) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(unlinkat, 2) {
  int dir = cosmic_checkfd(L, 1);
  const char *name = cosmic_path(L, 2);
  if (name == NULL || !one_name(name)) return cosmic_fail_effect(L, EINVAL);
  if (unlinkat(dir, name, 0) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(rmdirat, 2) {
  int dir = cosmic_checkfd(L, 1);
  const char *name = cosmic_path(L, 2);
  if (name == NULL || !one_name(name)) return cosmic_fail_effect(L, EINVAL);
  if (unlinkat(dir, name, AT_REMOVEDIR) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

/* [`cosmic_remove_held`], at the name `at`, which it cuts at its last part. */
static int remove_held_at (int fd, char *at) {
  struct stat own, there;
  if (fstat(fd, &own) != 0) return errno;
  char *slash = strrchr(at, '/');
  if (slash == NULL || slash[1] == '\0') return EINVAL;
  const char *name = slash + 1;
  *slash = '\0';
  int above = -1;
  int number = open_dir_unlinked(slash == at ? "/" : at, &above);
  if (number != 0) return number;
  if (fstatat(above, name, &there, AT_SYMLINK_NOFOLLOW) != 0) number = errno;
  else if (there.st_dev != own.st_dev || there.st_ino != own.st_ino) number = ESTALE;
  else if (unlinkat(above, name, S_ISDIR(own.st_mode) ? AT_REMOVEDIR : 0) != 0) number = errno;
  close(above);
  return number;
}

/* `path` with the links above its last part resolved, and that part as it
 * is, a link there being no name of the file. 0, or an errno. */
static int first_name (const char *path, char out[PATH_MAX]) {
  char above[PATH_MAX];
  const char *slash = strrchr(path, '/');
  const char *name = slash == NULL ? path : slash + 1;
  int length = slash == NULL ? snprintf(above, sizeof above, ".")
                             : snprintf(above, sizeof above, "%.*s/", (int)(slash - path), path);
  if (length < 0 || (size_t)length >= sizeof above) return ENAMETOOLONG;
  if (realpath(above, out) == NULL) return errno;
  size_t used = strlen(out);
  if (used == 1) used = 0;
  length = snprintf(out + used, PATH_MAX - used, "/%s", name);
  return length < 0 || (size_t)length >= PATH_MAX - used ? ENAMETOOLONG : 0;
}

/* Whether `number` is what a name gives that the file has left. */
static bool moved_away (int number) {
  return number == ENOENT || number == ESTALE || number == ENOTDIR || number == ELOOP;
}

int cosmic_remove_held (int fd, const char *path) {
  char at[PATH_MAX];
  /* First by `path`: of a file with a second link, the system may give
   * the other name, which is not this one's to remove. */
  int number = first_name(path, at);
  if (number == 0) number = remove_held_at(fd, at);
  /* One moved between the two steps is sought again, a few times: a
   * process may move it as often as it likes. */
  for (int tries = 0; moved_away(number) && tries < 8; tries++) {
    if (!descriptor_path(fd, at)) break;
    number = remove_held_at(fd, at);
  }
  return number;
}

COSMIC_SYSCALL(remove_held, 2) {
  int fd = cosmic_checkfd(L, 1);
  const char *path = cosmic_path(L, 2);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  int number = cosmic_remove_held(fd, path);
  if (number != 0) return cosmic_fail_effect(L, number);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(symlinkat, 3) {
  const char *target = cosmic_path(L, 1);
  if (target == NULL) return cosmic_fail_effect(L, EINVAL);
  int dir = cosmic_checkfd(L, 2);
  const char *name = cosmic_path(L, 3);
  if (name == NULL || !one_name(name)) return cosmic_fail_effect(L, EINVAL);
  if (symlinkat(target, dir, name) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(chmod, 2) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  int mode = cosmic_checkint(L, 2);
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
#if defined(__linux__)
  /* On the file the check held ([`probe_file`]): through fchmodat2, or,
   * on a kernel older than 6.6, the probe's /proc name. Without an
   * artifact there is nothing to check, and the call is by name. */
  if (artifact == NULL) {
    if (chmod(path, (mode_t)mode) != 0) return cosmic_fail_effect(L, errno);
    return cosmic_ok(L);
  }
  int probe = -1;
  int refused = probe_file(path, true, artifact, &probe);
  if (refused != 0) return cosmic_fail_effect(L, refused);
  int number = 0;
  if (syscall(SYS_fchmodat2, probe, "", (mode_t)mode, AT_EMPTY_PATH) != 0) {
    number = errno;
    char name[32];
    /* A filter that knows no fchmodat2 may fail it with EPERM, which
     * the call by name fails with again where it is the file's own.
     * Where that name is not there (no /proc), the first errno stands. */
    if ((number == ENOSYS || number == EPERM) && probe_name(probe, name, sizeof name)) {
      if (chmod(name, (mode_t)mode) == 0) number = 0;
      else if (errno != ENOENT) number = errno;
    }
  }
  close(probe);
  if (number != 0) return cosmic_fail_effect(L, number);
  return cosmic_ok(L);
#else
  /* Checked, then called by name: a link swapped between the two could
   * lead the call elsewhere, but only unsandboxed, where the program
   * is to be had by its name anyway. */
  int refused = artifact_through_descriptor(path, true, artifact, NULL);
  if (refused != 0) return cosmic_fail_effect(L, refused);
  if (chmod(path, (mode_t)mode) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
#endif
}

/* `chown`'s id argument `arg`: -1, which leaves the id as it is, or
 * an id, 0 to one short of -1 as a 32-bit id. A value outside them
 * raises. */
static unsigned owner_id (lua_State *L, int arg) {
  lua_Integer value = luaL_checkinteger(L, arg);
  if (value == -1) return (unsigned)-1;
  if (value < 0 || value >= (lua_Integer)UINT32_MAX)
    return (unsigned)luaL_argerror(L, arg, "an id is -1 or 0 to 4294967294");
  return (unsigned)value;
}

COSMIC_SYSCALL(chown, 3) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  uid_t user = (uid_t)owner_id(L, 2);
  gid_t group = (gid_t)owner_id(L, 3);
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
#if defined(__linux__)
  /* On the file the check held ([`probe_file`]), as `chmod` is. */
  if (artifact == NULL) {
    if (chown(path, user, group) != 0) return cosmic_fail_effect(L, errno);
    return cosmic_ok(L);
  }
  int probe = -1;
  int refused = probe_file(path, true, artifact, &probe);
  if (refused != 0) return cosmic_fail_effect(L, refused);
  int number = fchownat(probe, "", user, group, AT_EMPTY_PATH) == 0 ? 0 : errno;
  close(probe);
  if (number != 0) return cosmic_fail_effect(L, number);
  return cosmic_ok(L);
#else
  int refused = artifact_through_descriptor(path, true, artifact, NULL);
  if (refused != 0) return cosmic_fail_effect(L, refused);
  if (chown(path, user, group) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#endif
}

/* The most directories deep `remove_tree` goes, and the most passes over
 * one directory it makes before it says the directory will not empty. */
#define REMOVE_DEPTH_MAX 1000
#define REMOVE_PASSES_MAX 64

/* Removes `name` in the directory `parent` and, for a directory, all of
 * it, and returns 0 or an errno. Every step is relative to a descriptor
 * and never follows a link -- a directory is opened with O_NOFOLLOW from
 * its parent's descriptor, a link is unlinked as itself -- so a process
 * that swaps an entry for a link to somewhere else while this walks is
 * deleted with, not followed. A name already gone is not a failure.
 * Entries are removed in passes over a rewound directory, so one a pass
 * misses to a concurrent change is found by the next. */
static int remove_entry (int parent, const char *name, int depth) {
  if (depth > REMOVE_DEPTH_MAX) return ENAMETOOLONG;
  int fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  if (fd < 0) {
    int number = errno;
    if (number == ENOENT) return 0;
    if (number != ENOTDIR && number != ELOOP) return number;
    if (unlinkat(parent, name, 0) != 0 && errno != ENOENT) return errno;
    return 0;
  }
  DIR *dir = fdopendir(fd);
  if (dir == NULL) {
    int number = errno;
    close(fd);
    return number;
  }
  int passes = 0;
  for (;;) {
    bool found = false;
    rewinddir(dir);
    for (;;) {
      errno = 0;
      struct dirent *entry = readdir(dir);
      if (entry == NULL) {
        if (errno != 0) {
          int number = errno;
          closedir(dir);
          return number;
        }
        break;
      }
      if (cosmic_dot_entry(entry->d_name)) continue;
      found = true;
      int here = dirfd(dir);
      if (here < 0) {
        closedir(dir);
        return EBADF;
      }
      int number = remove_entry(here, entry->d_name, depth + 1);
      if (number != 0) {
        closedir(dir);
        return number;
      }
    }
    if (!found) break;
    if (++passes >= REMOVE_PASSES_MAX) {
      closedir(dir);
      return ENOTEMPTY;
    }
  }
  closedir(dir);
  if (unlinkat(parent, name, AT_REMOVEDIR) != 0 && errno != ENOENT) return errno;
  return 0;
}

COSMIC_SYSCALL(remove_tree, 1) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  /* The kernel follows a link whose path ends in "/", O_NOFOLLOW or not,
   * so the slashes go: "link/" removes the link, as "link" does. A path
   * of nothing but slashes is the root, which is not removed. */
  char room[PATH_MAX];
  size_t length = strlen(path);
  if (length >= sizeof room) return cosmic_fail_effect(L, ENAMETOOLONG);
  memcpy(room, path, length + 1);
  while (length > 1 && room[length - 1] == '/') room[--length] = '\0';
  if (strcmp(room, "/") == 0) return cosmic_fail_effect(L, EINVAL);
  int number = remove_entry(AT_FDCWD, room, 0);
  /* A part of the path that is no directory leaves nothing there to
   * remove, as a name that is not there. */
  if (number == ENOTDIR) number = 0;
  if (number != 0) return cosmic_fail_effect(L, number);
  return cosmic_ok(L);
}

static void release_dir (void *dir) { closedir(dir); }

COSMIC_SYSCALL(readdir, 1) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail(L, EINVAL);
  /* Filling the table allocates, and an allocation can raise: the guard
   * closes the directory then, and on every return. */
  struct cosmic_guard *guard = cosmic_guard_push(L, release_dir);
  DIR *dir = opendir(path);
  if (dir == NULL) {
    return cosmic_fail(L, errno);
  }
  guard->resource = dir;
  /* opendir's close-on-exec default is not guaranteed across the libc
   * this core links; asking outright costs one call and leaves nothing
   * to a platform's discretion. */
  int dir_fd = dirfd(dir);
  if (dir_fd >= 0) {
    fcntl(dir_fd, F_SETFD, FD_CLOEXEC);
  }
  lua_newtable(L);
  for (;;) {
    errno = 0;
    struct dirent *entry = readdir(dir);
    if (entry == NULL) {
      if (errno != 0) {
        int number = errno;
        lua_pop(L, 1);
        return cosmic_fail(L, number);
      }
      break;
    }
    if (cosmic_dot_entry(entry->d_name)) {
      continue;
    }
    /* The entry says what it is for free on every filesystem that
     * matters; a filesystem that does not say is asked with one lstat,
     * so a link is a link either way, as lstat returns it, and never
     * the kind of what it points at. The checked core's fault point
     * stands in for such a filesystem, one entry at a time. */
    unsigned char type = COSMIC_FAULT("readdir_d_type") ? DT_UNKNOWN : entry->d_type;
    const char *kind = "other";
    if (type == DT_DIR) {
      kind = "dir";
    } else if (type == DT_REG) {
      kind = "file";
    } else if (type == DT_LNK) {
      kind = "link";
    } else if (type == DT_SOCK) {
      kind = "socket";
    } else if (type == DT_FIFO) {
      kind = "fifo";
    } else if (type == DT_CHR) {
      kind = "char";
    } else if (type == DT_BLK) {
      kind = "block";
    } else if (type == DT_UNKNOWN) {
      struct stat st;
      if (dir_fd >= 0 && fstatat(dir_fd, entry->d_name, &st, AT_SYMLINK_NOFOLLOW) == 0) {
        kind = mode_kind(st.st_mode);
      }
    }
    lua_pushstring(L, kind);
    lua_setfield(L, -2, entry->d_name);
  }
  return 1;
}

COSMIC_SYSCALL(linked_names, 2) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail(L, EINVAL);
  bool skips = !lua_isnoneornil(L, 2);
  if (skips) luaL_checktype(L, 2, LUA_TTABLE);
  struct cosmic_guard *guard = cosmic_guard_push(L, release_dir);
  DIR *dir = opendir(path);
  if (dir == NULL) return cosmic_fail(L, errno);
  guard->resource = dir;
  /* As in `readdir` above. */
  int fd = dirfd(dir);
  if (fd < 0) return cosmic_fail(L, errno);
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  lua_createtable(L, 0, 3);
  int found = lua_gettop(L);
  lua_newtable(L);
  int dirs = found + 1;
  lua_newtable(L);
  int files = found + 2;
  lua_Integer dir_count = 0, file_count = 0;
  int untold = 0;
  for (;;) {
    errno = 0;
    struct dirent *entry = readdir(dir);
    if (entry == NULL) {
      if (errno != 0) return cosmic_fail(L, errno);
      break;
    }
    if (cosmic_dot_entry(entry->d_name)) continue;
    if (skips) {
      lua_pushstring(L, entry->d_name);
      lua_rawget(L, 2);
      bool skipped = lua_toboolean(L, -1);
      lua_pop(L, 1);
      if (skipped) continue;
    }
    unsigned char type = COSMIC_FAULT("readdir_d_type") ? DT_UNKNOWN : entry->d_type;
    if (type == DT_LNK) continue;
    struct stat st;
    if (type != DT_DIR) {
      if (fstatat(fd, entry->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
        if (errno != ENOENT && untold == 0) untold = errno;
        continue;
      }
      if (S_ISLNK(st.st_mode)) continue;
      if (S_ISDIR(st.st_mode)) type = DT_DIR;
    }
    if (type == DT_DIR) {
      lua_pushstring(L, entry->d_name);
      lua_rawseti(L, dirs, ++dir_count);
    } else if (st.st_nlink > 1) {
      lua_createtable(L, 0, 4);
      lua_pushstring(L, entry->d_name);
      lua_setfield(L, -2, "name");
      push_field(L, "dev", (lua_Integer)st.st_dev);
      push_field(L, "ino", (lua_Integer)st.st_ino);
      push_field(L, "nlink", (lua_Integer)st.st_nlink);
      lua_rawseti(L, files, ++file_count);
    }
  }
  lua_setfield(L, found, "files");
  lua_setfield(L, found, "dirs");
  push_field(L, "untold", untold);
  return 1;
}

COSMIC_SYSCALL(getcwd, 0) {
  char room[PATH_MAX];
  if (getcwd(room, sizeof room) == NULL) {
    return cosmic_fail(L, errno);
  }
  lua_pushstring(L, room);
  return 1;
}

COSMIC_SYSCALL(chdir, 1) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  if (chdir(path) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(realpath, 1) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail(L, EINVAL);
  char room[PATH_MAX];
  if (realpath(path, room) == NULL) {
    return cosmic_fail(L, errno);
  }
  lua_pushstring(L, room);
  return 1;
}

COSMIC_SYSCALL(mkdtemp, 1) {
  size_t len;
  const char *template = luaL_checklstring(L, 1, &len);
  if (memchr(template, '\0', len) != NULL) return cosmic_fail(L, EINVAL);
  if (len >= PATH_MAX) {
    return luaL_argerror(L, 1, "template is too long");
  }
  /* Linux refuses a template without the six X's; macOS takes it and
   * makes that exact directory, name and all, which is no temporary
   * directory at all. Refusing it here is what makes the call the same
   * on both. */
  if (len < 6 || strcmp(template + len - 6, "XXXXXX") != 0) {
    return luaL_argerror(L, 1, "template does not end in XXXXXX");
  }
  char room[PATH_MAX];
  memcpy(room, template, len + 1);
  if (mkdtemp(room) == NULL) {
    return cosmic_fail(L, errno);
  }
  lua_pushstring(L, room);
  return 1;
}

COSMIC_SYSCALL(symlink, 2) {
  const char *target = cosmic_path(L, 1);
  if (target == NULL) return cosmic_fail_effect(L, EINVAL);
  const char *path = cosmic_path(L, 2);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  if (symlink(target, path) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(link, 2) {
  const char *existing = cosmic_path(L, 1);
  if (existing == NULL) return cosmic_fail_effect(L, EINVAL);
  const char *path = cosmic_path(L, 2);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  /* linkat with no flag links a link itself, as Linux's link(2) does and
   * macOS's follows; one spelling gives both hosts the same call. */
  if (linkat(AT_FDCWD, existing, AT_FDCWD, path, 0) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(lchown, 3) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  uid_t user = (uid_t)owner_id(L, 2);
  gid_t group = (gid_t)owner_id(L, 3);
  /* The link's own owner: a link met on the path is never followed, so the
   * program's file named through /proc/self/fd/<n> is not reached. */
  if (lchown(path, user, group) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

/* The target of the link `name`, from the directory `dir` where the name
 * is relative, as a syscall answers it. */
static int link_target (lua_State *L, int dir, const char *name) {
  char room[PATH_MAX];
  ssize_t got = readlinkat(dir, name, room, sizeof room);
  if (got < 0) {
    return cosmic_fail(L, errno);
  }
  /* readlink truncates silently: a target that fills the whole room may
   * have been cut short. Neither Linux nor macOS stores one that long,
   * so no test can reach this. */
  if ((size_t)got >= sizeof room) return cosmic_fail(L, ENAMETOOLONG);
  lua_pushlstring(L, room, (size_t)got);
  return 1;
}

COSMIC_SYSCALL(readlink, 1) {
  const char *path = cosmic_path(L, 1);
  if (path == NULL) return cosmic_fail(L, EINVAL);
  return link_target(L, AT_FDCWD, path);
}

COSMIC_SYSCALL(readlinkat, 2) {
  int dir = cosmic_checkfd(L, 1);
  const char *name = cosmic_path(L, 2);
  if (name == NULL || !one_name(name)) return cosmic_fail(L, EINVAL);
  return link_target(L, dir, name);
}

/* Arguments `index` (whole seconds since the epoch) and `index + 1`
 * (the nanoseconds after them, 0 when absent) as a timespec, the shape
 * a Stat reports a time in; UTIME_OMIT when the seconds are nil or
 * absent. Nanoseconds outside [0, 1e9), or given without seconds,
 * raise. */
static struct timespec time_or_omit (lua_State *L, int index) {
  struct timespec at;
  if (lua_isnoneornil(L, index)) {
    luaL_argcheck(L, lua_isnoneornil(L, index + 1), index + 1,
                  "nanoseconds without seconds");
    at.tv_sec = 0;
    at.tv_nsec = UTIME_OMIT;
    return at;
  }
  lua_Integer seconds = luaL_checkinteger(L, index);
  lua_Integer ns = luaL_optinteger(L, index + 1, 0);
  luaL_argcheck(L, ns >= 0 && ns < 1000000000, index + 1,
                "nanoseconds outside [0, 1000000000)");
  at.tv_sec = (time_t)seconds;
  at.tv_nsec = (long)ns;
  return at;
}

/* Arguments 2 to 5 as the access and the modification time, one of which
 * must be given. */
static void two_times (lua_State *L, struct timespec times[2]) {
  luaL_argcheck(L, !lua_isnoneornil(L, 2) || !lua_isnoneornil(L, 4), 2,
                "neither an access nor a modification time");
  times[0] = time_or_omit(L, 2);
  times[1] = time_or_omit(L, 4);
}

COSMIC_SYSCALL(futimens, 5) {
  int fd = cosmic_checkfd(L, 1);
  struct timespec times[2];
  two_times(L, times);
  if (futimens(fd, times) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

COSMIC_SYSCALL(utimensat, 5) {
  const char *path = cosmic_path(L, 1);
  struct timespec times[2];
  two_times(L, times);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  /* Not followed, as the call is not: on Linux /proc/<pid>/fd/<n> is a
   * link, whose own times are the ones set, so this refuses only a name
   * that is no link -- macOS's /dev/fd/<n>. */
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
#if defined(__linux__)
  /* Without an artifact, by name, as there is nothing to check; with
   * one, on the file the check held ([`probe_file`]), by an empty path from
   * it -- which a kernel older than 5.8 refuses, EINVAL: there, by the
   * probe's /proc name, which leads to the file the probe holds and no
   * further, a link included. */
  if (artifact == NULL) {
    if (utimensat(AT_FDCWD, path, times, AT_SYMLINK_NOFOLLOW) != 0)
      return cosmic_fail_effect(L, errno);
    return cosmic_ok(L);
  }
  int probe = -1;
  int refused = probe_file(path, false, artifact, &probe);
  if (refused != 0) return cosmic_fail_effect(L, refused);
  int number = 0;
  if (utimensat(probe, "", times, AT_EMPTY_PATH | AT_SYMLINK_NOFOLLOW) != 0) {
    number = errno;
    char name[32];
    if (number == EINVAL && probe_name(probe, name, sizeof name))
      number = utimensat(AT_FDCWD, name, times, 0) == 0 ? 0 : errno;
  }
  close(probe);
  if (number != 0) return cosmic_fail_effect(L, number);
  return cosmic_ok(L);
#else
  /* As `chmod`'s: checked, then called by name. */
  int refused = artifact_through_descriptor(path, false, artifact, NULL);
  if (refused != 0) return cosmic_fail_effect(L, refused);
  if (utimensat(AT_FDCWD, path, times, AT_SYMLINK_NOFOLLOW) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
#endif
}

COSMIC_SYSCALL(ftruncate, 2) {
  int fd = cosmic_checkfd(L, 1);
  lua_Integer length = luaL_checkinteger(L, 2);
  luaL_argcheck(L, length >= 0, 2, "the length is negative");
  if (ftruncate(fd, (off_t)length) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(fchmod, 2) {
  int fd = cosmic_checkfd(L, 1);
  int mode = cosmic_checkint(L, 2);
  luaL_argcheck(L, mode >= 0 && mode <= 07777, 2, "the mode is outside 0 to 0xfff");
  if (fchmod(fd, (mode_t)mode) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(chmodat, 3) {
  int dir = cosmic_checkfd(L, 1);
  const char *name = cosmic_path(L, 2);
  if (name == NULL || !one_name(name)) return cosmic_fail_effect(L, EINVAL);
  int mode = cosmic_checkint(L, 3);
  luaL_argcheck(L, mode >= 0 && mode <= 07777, 3, "the mode is outside 0 to 0xfff");
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
  struct stat st;
#if defined(__linux__)
  /* The name is opened for no access (O_PATH), which a file without
   * read permission allows, and its mode set through that descriptor. */
  int fd;
  COSMIC_RETRY(fd, openat(dir, name, O_PATH | O_NOFOLLOW | O_CLOEXEC));
  if (fd < 0) return cosmic_fail_effect(L, errno);
  int number = fstat(fd, &st) != 0 ? errno : 0;
  if (number == 0 && S_ISLNK(st.st_mode)) number = ELOOP;
  else if (number == 0 && !S_ISREG(st.st_mode)) number = S_ISDIR(st.st_mode) ? EISDIR : EINVAL;
  else if (number == 0 && artifact != NULL && (uint64_t)st.st_dev == artifact->device
           && (uint64_t)st.st_ino == artifact->inode) number = EACCES;
  if (number == 0 && syscall(SYS_fchmodat2, fd, "", (mode_t)mode, AT_EMPTY_PATH) != 0) {
    number = errno;
    char path[32];
    /* A kernel before 6.6, or a filter that knows no fchmodat2, fails it
     * with ENOSYS or EPERM: the descriptor's /proc name is the same file. */
    if ((number == ENOSYS || number == EPERM) && probe_name(fd, path, sizeof path)) {
      if (chmod(path, (mode_t)mode) == 0) number = 0;
      else if (errno != ENOENT) number = errno;
    }
  }
  close(fd);
  if (number != 0) return cosmic_fail_effect(L, number);
  return cosmic_ok(L);
#else
  if (fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) != 0) return cosmic_fail_effect(L, errno);
  if (S_ISLNK(st.st_mode)) return cosmic_fail_effect(L, ELOOP);
  if (S_ISDIR(st.st_mode)) return cosmic_fail_effect(L, EISDIR);
  if (!S_ISREG(st.st_mode)) return cosmic_fail_effect(L, EINVAL);
  if (artifact != NULL && (uint64_t)st.st_dev == artifact->device && (uint64_t)st.st_ino == artifact->inode) {
    return cosmic_fail_effect(L, EACCES);
  }
  if (fchmodat(dir, name, (mode_t)mode, AT_SYMLINK_NOFOLLOW) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#endif
}

COSMIC_SYSCALL(lock_holder, 3) {
  int fd = cosmic_checkfd(L, 1);
  lua_Integer start = luaL_checkinteger(L, 2);
  lua_Integer length = luaL_checkinteger(L, 3);
  if (start < 0 || length < 0) return cosmic_fail(L, EINVAL);
  struct flock ask;
  memset(&ask, 0, sizeof ask);
  ask.l_type = F_WRLCK;
  ask.l_whence = SEEK_SET;
  ask.l_start = (off_t)start;
  ask.l_len = (off_t)length;
  if ((lua_Integer)ask.l_start != start || (lua_Integer)ask.l_len != length)
    return cosmic_fail(L, EINVAL);
  int got;
  COSMIC_RETRY(got, fcntl(fd, F_GETLK, &ask));
  if (got != 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, ask.l_type == F_UNLCK ? 0 : (lua_Integer)ask.l_pid);
  return 1;
}

COSMIC_SYSCALL(lock_bytes, 4) {
  int fd = cosmic_checkfd(L, 1);
  static const char *const names[] = {"exclusive", "shared", "unlock", "test", NULL};
  static const short kinds[] = {F_WRLCK, F_RDLCK, F_UNLCK, F_WRLCK};
  int how = luaL_checkoption(L, 2, NULL, names);
  lua_Integer start = luaL_checkinteger(L, 3);
  lua_Integer length = luaL_checkinteger(L, 4);
  if (start < 0 || length < 0) return cosmic_fail_effect(L, EINVAL);
#if !defined(__wasi__)
  struct flock ask;
  /* The holder's number must be 0 for a lock of an open file. */
  memset(&ask, 0, sizeof ask);
  ask.l_type = kinds[how];
  ask.l_whence = SEEK_SET;
  ask.l_start = (off_t)start;
  ask.l_len = (off_t)length;
  if ((lua_Integer)ask.l_start != start || (lua_Integer)ask.l_len != length)
    return cosmic_fail_effect(L, EINVAL);
  int got;
  COSMIC_RETRY(got, fcntl(fd, how == 3 ? F_OFD_GETLK : F_OFD_SETLK, &ask));
  if (got != 0) return cosmic_fail_effect(L, errno == EACCES ? EAGAIN : errno);
  if (how == 3 && ask.l_type != F_UNLCK) return cosmic_fail_effect(L, EAGAIN);
  return cosmic_ok(L);
#else
  (void)fd;
  (void)how;
  (void)kinds;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

COSMIC_SYSCALL(flock, 3) {
  int fd = cosmic_checkfd(L, 1);
  static const char *const names[] = {"exclusive", "shared", "unlock", NULL};
  static const int operations[] = {LOCK_EX, LOCK_SH, LOCK_UN};
  int operation = operations[luaL_checkoption(L, 2, NULL, names)];
  int timeout = cosmic_optint(L, 3, 0);
  luaL_argcheck(L, timeout >= -1, 3, "timeout is out of range");
  /* Asked without waiting, and again after each sleep, so the wait
   * can end at a deadline or a caught signal, which a blocking
   * flock could not. */
#if defined(__wasi__)
  /* In a page the holder runs only while this program gives the thread
   * back. A sleep here does so only by JSPI, which not every host has, so
   * none is tried: the lock is had at once or not at all. */
  if (timeout < 0) {
    if (flock(fd, operation | LOCK_NB) == 0) return cosmic_ok(L);
    return cosmic_fail_effect(L, errno == EWOULDBLOCK ? EDEADLK : errno);
  }
  timeout = 0;
#endif
  int64_t deadline = cosmic_deadline_ms(timeout);
  int64_t pause = 1;
  for (;;) {
    if (flock(fd, operation | LOCK_NB) == 0) return cosmic_ok(L);
    if (errno == EINTR) continue;
    if (errno != EWOULDBLOCK) return cosmic_fail_effect(L, errno);
    int failure = cosmic_paused(deadline, &pause);
    if (failure != 0) return cosmic_fail_effect(L, failure);
  }
}

COSMIC_SYSCALL(access, 2) {
  const char *path = cosmic_path(L, 1);
  int mode = cosmic_checkint(L, 2);
  luaL_argcheck(L, (mode & ~(R_OK | W_OK | X_OK)) == 0, 2,
                "not 0 or R_OK, W_OK and X_OK or'd together");
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  /* AT_EACCESS only where the effective ids differ from the real ones,
   * where alone it changes the result: musl asks faccessat2 for any
   * flag, which an older container's seccomp profile refuses with
   * EPERM rather than ENOSYS, so plain faccessat is asked otherwise. */
  int flags = (getuid() != geteuid() || getgid() != getegid()) ? AT_EACCESS : 0;
  if (faccessat(AT_FDCWD, path, mode, flags) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(mkfifo, 2) {
  const char *path = cosmic_path(L, 1);
  int mode = cosmic_optint(L, 2, 0644);
  if (path == NULL) return cosmic_fail_effect(L, EINVAL);
  if (mkfifo(path, (mode_t)mode) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(fsync, 1) {
  int fd = cosmic_checkfd(L, 1);
  if (fsync(fd) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
}

COSMIC_SYSCALL(full_fsync, 1) {
  int fd = cosmic_checkfd(L, 1);
#if defined(__APPLE__)
  if (fcntl(fd, F_FULLFSYNC) != 0) {
    return cosmic_fail_effect(L, errno);
  }
  return cosmic_ok(L);
#else
  (void)fd;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}
