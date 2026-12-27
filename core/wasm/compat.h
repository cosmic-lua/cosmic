/* What the core's own C names that wasi-libc lacks, included before every
 * file of the wasm core (internal/build/wasm.zig). WASI has no users,
 * file locks, signal masks or named pipes: a call for one fails with
 * ENOSYS, as on a kernel without it, and a constant has Linux's value. */

#ifndef COSMIC_WASM_COMPAT_H
#define COSMIC_WASM_COMPAT_H

/* This is the first header of each file, so what a file asks libc for by its
 * own _XOPEN_SOURCE would come too late. */
#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/random.h>
#include <time.h>
#include <unistd.h>

#define F_GETLK 5
#define F_SETLK 6
#define F_SETLKW 7
#define F_RDLCK 0
#define F_WRLCK 1
#define F_UNLCK 2
#ifndef F_DUPFD_CLOEXEC
#define F_DUPFD_CLOEXEC 1030
#endif
#define SIG_BLOCK 0
#define SIG_SETMASK 2
#define POLLRDHUP 0x2000
#define RLIMIT_CPU 0
#define RLIMIT_FSIZE 1
#define RLIMIT_CORE 4
#define RLIMIT_NPROC 6
#define RLIMIT_NOFILE 7

static inline int cosmic_wasm_absent (void) {
  errno = ENOSYS;
  return -1;
}
static inline long syscall (long number, ...) {
  (void)number;
  return cosmic_wasm_absent();
}

/* wasi-libc's clockid_t is a pointer, which clock_gettime reads through:
 * a number a program hands [`cosmic.sys`] must not become one. A clock here
 * is its number on Linux. WASI has none that counts a thread's time. */
static inline int cosmic_wasm_clock_gettime (int which, struct timespec *now) {
  if (which == 0) return clock_gettime(CLOCK_REALTIME, now);
  if (which == 1) return clock_gettime(CLOCK_MONOTONIC, now);
  errno = which == 2 || which == 3 ? ENOSYS : EINVAL;
  return -1;
}
#undef CLOCK_REALTIME
#undef CLOCK_MONOTONIC
#define CLOCK_REALTIME 0
#define CLOCK_MONOTONIC 1
#define CLOCK_PROCESS_CPUTIME_ID 2
#define CLOCK_THREAD_CPUTIME_ID 3
#define clockid_t int
#define clock_gettime cosmic_wasm_clock_gettime

/* A program in a wasm instance is one user's, who owns every file. */
static inline uid_t getuid (void) { return 0; }
static inline uid_t geteuid (void) { return 0; }
static inline gid_t getgid (void) { return 0; }
static inline gid_t getegid (void) { return 0; }

/* A file given to the one user there is has that owner already. */
static inline int cosmic_wasm_chown (int found, uid_t user, gid_t group) {
  if (found != 0) return found;
  return (user == 0 || user == (uid_t)-1) && (group == 0 || group == (gid_t)-1) ? 0 : cosmic_wasm_absent();
}
#define chown(path, user, group) cosmic_wasm_chown(access(path, F_OK), user, group)
#define lchown(path, user, group) cosmic_wasm_chown((lstat)(path, &(struct stat){0}), user, group)
/* A TLS session over a socket (core/tls.c) makes these calls. With libc's own,
 * every host of the module would have to import WASI's socket calls. */
#define send(fd, data, size, flags) ((void)(fd), (void)(data), (void)(size), (void)(flags), cosmic_wasm_absent())
#define recv(fd, data, size, flags) ((void)(fd), (void)(data), (void)(size), (void)(flags), cosmic_wasm_absent())
#define mkfifo(path, mode) ((void)(path), (void)(mode), cosmic_wasm_absent())
#define sigemptyset(set) ((void)(set), 0)
#define sigaddset(set, number) ((void)(set), (void)(number), 0)
#define pthread_sigmask(how, set, old) ((void)(how), (void)(set), (void)(old), 0)

struct cosmic_artifact;
bool cosmic_wasm_adopt (const char *path, struct cosmic_artifact *artifact);
pid_t cosmic_wasm_getpid (void);
#define getpid cosmic_wasm_getpid
/* Whether this program watches the signal (core/wasm/system.c). */
bool cosmic_wasm_signal_watched (int number);
/* Opens the file of this program's signals, by which the host hands on those of a guard; -1 where it has none. */
int cosmic_wasm_signals (void);
/* How many of them came, times SIGNAL_STAMP_UNIT, plus the number of the last. */
long long cosmic_wasm_signal_stamp (void);
/* Whether it has a child it has not reaped (core/wasm/process.c). */
bool cosmic_wasm_has_child (void);
struct lua_State;
/* The failure of a call that cosmic goes on without: a value's, and an
 * effect's. */
int cosmic_wasm_without (struct lua_State *L);
int cosmic_wasm_without_effect (struct lua_State *L);
int cosmic_wasm_lock (int fd, char kind, int file, long long start, long long length);

/* A file's mode, which WASI has no word of: the host keeps it, as Linux does
 * for root, and holds nobody to it. It says it in the upper half of a file's
 * count of links, plus one. A host with no modes leaves that half 0: its files
 * are said to have the mode a file is made with. WASI has no word of a named
 * pipe either, so the mode says that a file is one. */
static inline int cosmic_wasm_moded (int result, struct stat *found) {
  unsigned said = result == 0 ? (unsigned)(found->st_nlink >> 32) : 0;
  if (said != 0) {
    mode_t kind = ((said - 1) & S_IFIFO) ? S_IFIFO : found->st_mode & S_IFMT;
    found->st_mode = kind | ((said - 1) & 07777);
    found->st_nlink &= 0xffffffff;
  } else if (result == 0) {
    found->st_mode |= S_ISDIR(found->st_mode) ? 0755 : 0644;
  }
  return result;
}
#define stat(path, found) cosmic_wasm_moded((stat)(path, found), found)
#define lstat(path, found) cosmic_wasm_moded((lstat)(path, found), found)
#define fstat(fd, found) cosmic_wasm_moded((fstat)(fd, found), found)
#define fstatat(dir, name, found, flags) cosmic_wasm_moded((fstatat)(dir, name, found, flags), found)
extern mode_t cosmic_wasm_umask;
/* Tells the host the mode of what the next call makes. */
bool cosmic_wasm_making (mode_t mode);
int cosmic_wasm_openat (int dir, const char *name, int flags, ...);
#define open(...) cosmic_wasm_openat(AT_FDCWD, __VA_ARGS__)
#define openat(...) cosmic_wasm_openat(__VA_ARGS__)
#define mkdir(path, mode) (cosmic_wasm_making(mode), (mkdir)(path, mode))
#define mkdirat(dir, name, mode) (cosmic_wasm_making(mode), (mkdirat)(dir, name, mode))

int cosmic_wasm_fchmod (int fd, mode_t mode);
int cosmic_wasm_fchmodat (int dir, const char *name, mode_t mode, int flags);
#define chmod(path, mode) cosmic_wasm_fchmodat(AT_FDCWD, path, mode, 0)
#define fchmod cosmic_wasm_fchmod
#define fchmodat cosmic_wasm_fchmodat
pid_t waitpid (pid_t pid, int *status, int options);
int flock (int fd, int operation);
int mkstemp (char *name);
int mkostemp (char *name, int flags);
char *mkdtemp (char *name);

#endif
