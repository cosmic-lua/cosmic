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
  errno = EINVAL;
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

#define chown(path, uid, gid) ((void)(path), (void)(uid), (void)(gid), cosmic_wasm_absent())
#define lchown(path, uid, gid) ((void)(path), (void)(uid), (void)(gid), cosmic_wasm_absent())
#define SYS_renameat2 0
#define RENAME_NOREPLACE 1
/* A TLS session over a socket (core/tls.c) makes these calls. With libc's own,
 * every host of the module would have to import WASI's socket calls. */
#define send(fd, data, size, flags) ((void)(fd), (void)(data), (void)(size), (void)(flags), cosmic_wasm_absent())
#define recv(fd, data, size, flags) ((void)(fd), (void)(data), (void)(size), (void)(flags), cosmic_wasm_absent())
#define mkfifo(path, mode) ((void)(path), (void)(mode), cosmic_wasm_absent())
#define sigemptyset(set) ((void)(set), 0)
#define sigaddset(set, number) ((void)(set), (void)(number), 0)
#define pthread_sigmask(how, set, old) ((void)(how), (void)(set), (void)(old), 0)

pid_t waitpid (pid_t pid, int *status, int options);
int flock (int fd, int operation);
int mkstemp (char *name);
int mkostemp (char *name, int flags);
char *mkdtemp (char *name);

#endif
