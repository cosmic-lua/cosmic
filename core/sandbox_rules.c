/* What holds a process: Landlock's rights and the ruleset `grants`
 * make, the Seatbelt profile and the trampoline that applies it on
 * macOS, and `restrict_self`, which holds this process itself. */

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#define _XOPEN_SOURCE 700

#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <poll.h>
#include <pwd.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/statvfs.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/ioctl.h>
#include <termios.h>
#if defined(__linux__)
#include <linux/capability.h>
#include <linux/landlock.h>
#include <linux/sched.h>
#include <linux/if.h>
#include <linux/sockios.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <stddef.h>
#include <sys/auxv.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <sys/vfs.h>
/* _XOPEN_SOURCE intentionally hides these libc escape hatches: syscall,
 * for the calls musl has no wrapper for, and clone, which starts a child
 * on this process's memory (core/spawn.c's `start_child`). */
extern long syscall (long, ...);
extern int clone (int (*)(void *), void *, int, void *, ...);
#endif
#if defined(__APPLE__)
#include <spawn.h>
#include <dlfcn.h>
#include <libproc.h>
#include <sys/proc.h>
#include <sys/event.h>
#include <sys/sysctl.h>
#include <mach/mach.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#endif
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/utsname.h>

#include "cache_owner.h"
#include "check.h"
#include "coverage.h"
#include "fail.h"
#include "fault.h"
#include "guard.h"
#include "lauxlib.h"
#include "executable.h"
#include "memory.h"
#include "crypto.h"
#include "environment.h"
#include "syscalls.h"
#include "portable.h"
#include "process.h"
#include "profile.h"
#include "rand.h"
#include "read.h"
#include "retry.h"
#include "startup.h"
#include "store.h"

#include "sandbox.h"

COSMIC_SYSCALL(landlock_abi, 0) {
#if defined(__linux__)
  long abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
  if (abi < 1) return cosmic_fail(L, abi < 0 ? errno : ENOSYS);
  lua_pushinteger(L, (lua_Integer)abi);
  return 1;
#else
  return cosmic_fail(L, ENOSYS);
#endif
}

COSMIC_SYSCALL(mdwe, 0) {
#if defined(__linux__)
  int bits = prctl(66 /* PR_GET_MDWE */, 0, 0, 0, 0);
  if (bits < 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, (lua_Integer)bits);
  return 1;
#else
  return cosmic_fail(L, ENOSYS);
#endif
}

/* Whether this process can no longer run its own core -- restricted
 * (`restrict_self`) by grants none of which gives `x` at or above it --
 * and so hands its artifact's descriptor on to no child (core/spawn.c's `handed_on`):
 * none could be a relaunch of it. A worker of `cosmic test` whose
 * module does not declare `tool` is held so (internal/build/test_hold.tl)
 * before its test loads.
 *
 * Such a process is made undumpable too ([`keep_artifact`]), so what it
 * starts cannot take the descriptor as /proc/<its pid>/fd/<it> -- a
 * host program's `cat /proc/$PPID/fd/254`, which `open`'s refusal, in
 * this core's Lua alone, never sees. Following a link of another
 * process's /proc/<pid> (fd, map_files, cwd, root, exe) asks
 * PTRACE_MODE_READ of it, which an undumpable process grants only to
 * one holding CAP_SYS_PTRACE in the user namespace its memory was made
 * in. None the worker starts holds it: in a sandbox every capability is
 * given up for good before the worker runs (core/sandbox_root.c's `drop_capabilities`), root
 * as any user, and what it starts has none to gain; unsandboxed it has
 * the program by name anyway. The process itself is its own tracer
 * still, so its /proc/self stays its own to read. What moves is the
 * owner of its /proc/<pid>, which the kernel gives root of that user
 * namespace, or the host's where that has none: a child of it on its
 * memory before exec (core/sandbox_root.c's `spawn_child`), a process it confines or takes
 * offline, is refused writing its /proc/self/uid_map there, where the
 * process is not root (EACCES). A process held so is refused every
 * mount already (Landlock), so what this takes from it is a network
 * namespace of its own without a root of its own, which no test of the
 * tree that does not declare `tool` asks for. A file of its own
 * /proc/self that only its owner may read (environ, auxv) it may no
 * longer read either, where it is not root; no test of the tree does.
 * Nor, undumpable, does it write a core dump when it crashes. */
bool artifact_kept;

#if defined(__linux__)
/* Marks this process as held from running its core (`artifact_kept`)
 * and undumpable, so nothing it starts reaches its artifact descriptor
 * through /proc. 0, or an errno. */
static int keep_artifact (void) {
  if (prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) != 0) return errno;
  artifact_kept = true;
  return 0;
}
#endif

#if defined(__linux__)
/* Whether `path` is `listed` or beneath it, by their bytes. */
static bool beneath_bytes (const char *path, const char *listed, size_t size) {
  return size <= strlen(path) && strncmp(path, listed, size) == 0 &&
         (path[size] == '\0' || path[size] == '/' || (size > 0 && listed[size - 1] == '/'));
}

/* Whether the file at `path`, a real path, is `grant` or beneath it, as
 * the grant resolves now (a relative one from the working directory). A
 * grant that does not resolve holds nothing. */
static bool path_beneath (const char *path, const char *grant) {
  char real[PATH_MAX];
  if (realpath(grant, real) == NULL) return false;
  return beneath_bytes(path, real, strlen(real));
}
#endif


#if defined(__APPLE__)

/* Past every RLIMIT_ resource Darwin has (the most is 9): setrlimit
 * itself fails with EINVAL for one in between, and this keeps the cast to
 * `int` honest. */
#define TRAMPOLINE_RESOURCE_MAX 32

/* `text` as the whole of an unsigned decimal number. */
static bool trampoline_number (const char *text, unsigned long long *into) {
  if (text[0] < '0' || text[0] > '9') return false;
  char *end;
  errno = 0;
  *into = strtoull(text, &end, 10);
  return errno == 0 && *end == '\0';
}

bool cosmic_trampoline_asked (int argc, char **argv) {
  unsigned long long status;
  struct stat held;
  return argc >= TRAMPOLINE_LEAST && strcmp(argv[0], COSMIC_TRAMPOLINE) == 0 &&
         trampoline_number(argv[1], &status) && status <= (unsigned long long)CHILD_FD_MAX + 1 &&
         fstat((int)status, &held) == 0 && S_ISFIFO(held.st_mode);
}

/* Writes the whole of `bytes` to `fd`, as far as it can be. */
static bool trampoline_write (int fd, const void *bytes, size_t length) {
  return cosmic_write_whole(fd, bytes, length) == 0;
}

/* A trampoline's failure, which ends it: the errno and then, where there
 * is one, the text of the refusal, on the status pipe, which the parent
 * reads to its end (the spawn binding). Where the pipe cannot be
 * written the parent would take the start for a success, so the trampoline
 * kills itself instead, and the program is a child that died of a signal
 * and never ran. */
static _Noreturn void trampoline_fail (int status, int number, const char *message) {
  if (!trampoline_write(status, &number, sizeof number)) {
    cosmic_coverage_report();
    kill(getpid(), SIGKILL);
    _exit(127);
  }
  if (message != NULL) {
    size_t length = strlen(message);
    trampoline_write(status, message, length < TRAMPOLINE_MESSAGE_MAX ? length : TRAMPOLINE_MESSAGE_MAX);
  }
  cosmic_coverage_report();
  _exit(127);
}

/* The system's own symbol `name`, which libSystem carries but no header
 * the build has declares, as an address. */
static void *seatbelt_symbol (const char *name) {
  return dlsym(RTLD_DEFAULT, name);
}

typedef void (*seatbelt_free_function) (char *error);

/* libsystem_sandbox's private sandbox_init_with_parameters, or NULL where
 * this system has none. Found at run time, so the build needs no SDK
 * header for it, and where it is not found a start that needs it fails
 * rather than runs unconfined.
 * TODO: fall back to /usr/bin/sandbox-exec, which applies a profile and
 * executes a program too, once a macOS release is seen to lack the symbol:
 * every release the macOS leg runs on has it. A refusal of a profile is
 * never retried either way. */
seatbelt_init_function seatbelt_init (void) {
  void *symbol = seatbelt_symbol("sandbox_init_with_parameters");
  seatbelt_init_function function = NULL;
  memcpy(&function, &symbol, sizeof function);
  return function;
}

static seatbelt_free_function seatbelt_release (void) {
  void *symbol = seatbelt_symbol("sandbox_free_error");
  seatbelt_free_function function = NULL;
  memcpy(&function, &symbol, sizeof function);
  return function;
}

/* Whether this process holds itself to a Seatbelt profile already
 * (`restrict_self`). macOS refuses a second profile to a process (EPERM),
 * so neither a second restriction nor a child's own profile, which the
 * trampoline would apply beneath this one, is tried once one holds: each
 * is refused in words first. A process forked from this one has both the
 * profile and this flag; one it executes has the profile alone, and the
 * system refuses it a second. */
static bool seatbelt_held;

typedef int (*seatbelt_check_function) (pid_t pid, const char *operation, int type, ...);

/* Whether a Seatbelt profile holds this process, as told by
 * libsystem_sandbox's sandbox_check called with no operation
 * (SANDBOX_FILTER_NONE, 0): one it was started under -- a policy's
 * child, which the trampoline's profile holds -- as well as one it
 * applied (`seatbelt_held`). 1 where one does,
 * 0 where none does or the system has no sandbox_check (which a system
 * with sandbox_init has), and -1 with the errno in `error` where
 * sandbox_check fails, which tells neither. */
int seatbelt_holding (int *error) {
  if (seatbelt_held) return 1;
  void *symbol = seatbelt_symbol("sandbox_check");
  seatbelt_check_function check = NULL;
  memcpy(&check, &symbol, sizeof check);
  if (check == NULL) return 0;
  errno = 0;
  int answer = check(getpid(), NULL, 0);
  if (answer < 0) {
    *error = errno != 0 ? errno : EPERM;
    return -1;
  }
  return answer != 0;
}

/* Applies the Seatbelt `profile` to this process, with `parameters` (names
 * and values alternating, then NULL): 0, or the errno of the refusal, with
 * the reason in `text` (of `size` bytes). Shared by the trampoline and every
 * other start that confines a process, so none words a refusal otherwise. */
static int apply_seatbelt (const char *profile, const char *const parameters[], char *text,
                           size_t size) {
  seatbelt_init_function init = seatbelt_init();
  if (init == NULL) {
    snprintf(text, size, "sandbox_init_with_parameters is missing");
    return ENOSYS;
  }
  char *error = NULL;
  errno = 0;
  if (init(profile, 0, parameters, &error) == 0) return 0;
  int failure = errno != 0 ? errno : EINVAL;
  snprintf(text, size, "sandbox_init_with_parameters: %s", error != NULL ? error : "refused the profile");
  seatbelt_free_function release = seatbelt_release();
  if (error != NULL && release != NULL) release(error);
  return failure;
}

/* A profile and its parameters as the profile pipe carried them: `words`,
 * which `bytes` holds, is the profile's text, then the names and values
 * alternating, then NULL. */
struct seatbelt_words {
  char *bytes;
  const char **words;
};

static void seatbelt_words_free (struct seatbelt_words *into) {
  cosmic_free(into->bytes);
  cosmic_free((void *)into->words);
  into->bytes = NULL;
  into->words = NULL;
}

/* Reads the profile pipe `fd` to its end, as core/spawn.c's
 * `seatbelt_payload` words it: words each ended by a NUL, the first the
 * count of parameter words in decimal, then the profile's text, then each
 * parameter's name and its value. The count is checked against the words
 * there, so a pipe cut short is refused, never applied as a shorter
 * profile. 0 with `into` filled, or an errno with why in `message`. */
static int seatbelt_read (int fd, struct seatbelt_words *into, char *message, size_t room) {
  into->bytes = NULL;
  into->words = NULL;
  size_t used = 0, size = 0;
  for (;;) {
    if (used == size) {
      size_t next = size == 0 ? (size_t)64 * 1024 : size * 2;
      if (next > SEATBELT_PIPE_MAX + 1) next = SEATBELT_PIPE_MAX + 1;
      if (next == size) {
        snprintf(message, room, "the profile's pipe holds more than %zu bytes", SEATBELT_PIPE_MAX);
        seatbelt_words_free(into);
        return E2BIG;
      }
      char *grown = cosmic_realloc(into->bytes, next);
      if (grown == NULL) {
        snprintf(message, room, "the profile's pipe: no memory to read it");
        seatbelt_words_free(into);
        return ENOMEM;
      }
      into->bytes = grown;
      size = next;
    }
    ssize_t got;
    COSMIC_RETRY(got, read(fd, into->bytes + used, size - used));
    if (got < 0) {
      int failure = errno;
      snprintf(message, room, "the profile's pipe: read: %s", strerror(failure));
      seatbelt_words_free(into);
      return failure;
    }
    if (got == 0) break;
    used += (size_t)got;
  }
  unsigned long long count = 0;
  size_t at = 0;
  size_t first_length = used > 0 ? strnlen(into->bytes, used) : 0;
  bool counted = first_length < used && trampoline_number(into->bytes, &count) &&
                 count <= 2 * SEATBELT_PARAMETER_MAX && count % 2 == 0;
  if (counted) {
    into->words = cosmic_calloc((size_t)count + 2, sizeof *into->words);
    if (into->words == NULL) {
      snprintf(message, room, "the profile's pipe: no memory to read it");
      seatbelt_words_free(into);
      return ENOMEM;
    }
    at = first_length + 1;
    for (size_t i = 0; counted && i < (size_t)count + 1; i++) {
      size_t length = at < used ? strnlen(into->bytes + at, used - at) : 0;
      if (at >= used || at + length >= used) {
        counted = false;
      } else {
        into->words[i] = into->bytes + at;
        at += length + 1;
      }
    }
  }
  if (!counted || at != used || into->words == NULL || into->words[0] == NULL || into->words[0][0] == '\0') {
    snprintf(message, room, "the profile's pipe does not hold a count, a profile and that many "
             "parameter words, each ended by a NUL, at most %d names and values",
             SEATBELT_PARAMETER_MAX);
    seatbelt_words_free(into);
    return EINVAL;
  }
  into->words[count + 1] = NULL;
  return 0;
}

/* `text` as a descriptor this process holds that is a pipe: true, with
 * its number in `fd`. */
static bool seatbelt_pipe (const char *text, int *fd) {
  unsigned long long number;
  struct stat held;
  if (!trampoline_number(text, &number) || number > (unsigned long long)INT_MAX) return false;
  if (fstat((int)number, &held) != 0 || !S_ISFIFO(held.st_mode)) return false;
  *fd = (int)number;
  return true;
}

/* The watcher [`watch_parent`] leaves: it ends `program` (SIGKILL), and
 * its process group with it where `group`, once `parent` ends, and ends
 * itself once either has. It holds none of the trampoline's descriptors
 * below `below` but `ready`, to which it writes 0 once both are watched
 * or the errno that stopped it, nor its directory, and leads a session of
 * its own, so no signal sent to the program's group or terminal reaches
 * it. Of `program`'s exit and `parent`'s read together, the program's
 * wins: a program already ended may be reaped and its pid taken by
 * another; a parent's read alone leaves a moment, between that read and
 * the kill, in which the program may end and its pid be given again,
 * which needs the system to have run through every pid. It reports its
 * coverage once, as it starts to watch. Each watcher is a process of the
 * user's, which counts against kern.maxprocperuid. */
static _Noreturn void watch_parent_end (pid_t parent, pid_t program, bool group, int ready, int below) {
  for (int fd = 0; fd < below; fd++) {
    if (fd != ready) close(fd);
  }
  (void)setsid();
  (void)chdir("/");
  (void)signal(SIGPIPE, SIG_IGN);
  int failure = 0;
  cosmic_coverage_report();
  int queue = kqueue();
  if (queue < 0) failure = errno;
  struct kevent changes[2];
  EV_SET(&changes[0], (uintptr_t)parent, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
  EV_SET(&changes[1], (uintptr_t)program, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
  if (!failure && kevent(queue, changes, 2, NULL, 0, NULL) != 0) failure = errno;
  (void)cosmic_write_whole(ready, &failure, sizeof failure);
  close(ready);
  if (failure) _exit(1);
  for (;;) {
    struct kevent seen[2];
    int count = kevent(queue, NULL, 0, seen, 2, NULL);
    if (count < 0 && errno == EINTR) continue;
    if (count < 0) _exit(1);
    bool parent_ended = false;
    for (int i = 0; i < count; i++) {
      if (seen[i].ident == (uintptr_t)program) _exit(0);
      if (seen[i].ident == (uintptr_t)parent) parent_ended = true;
    }
    if (parent_ended) {
      /* The program itself too: a parent that ends before the trampoline
       * makes its session leaves no group of that number yet. */
      if (group) (void)kill(-program, SIGKILL);
      (void)kill(program, SIGKILL);
      _exit(0);
    }
  }
}

/* Leaves a watcher that ends this process, the program it executes next,
 * once `parent` ends, as Linux's PR_SET_PDEATHSIG does: Darwin has none.
 * `group`: this process leads its own group (the trampoline's session),
 * which the watcher ends with it. It is forked twice, so launchd reaps it
 * and the program never sees a child it did not start, and holds every
 * descriptor below `below` closed. 0 once it watches both, else the
 * errno: ESRCH where `parent` is not this process's parent, or has ended.
 * TODO: a descendant that leaves the program's group, or outlives the
 * program, is not ended, where a Linux sandbox's pid namespace ends with
 * its init; ending them needs a watch past the program's own end. */
static int watch_parent (pid_t parent, bool group, int below) {
  if (getppid() != parent) return ESRCH;
  pid_t program = getpid();
  int ready[2];
  if (pipe(ready) != 0) return errno;
  pid_t between = fork();
  if (between == 0) {
    close(ready[0]);
    pid_t watcher = fork();
    if (watcher == 0) watch_parent_end(parent, program, group, ready[1], below);
    if (watcher < 0) {
      int number = errno;
      (void)cosmic_write_whole(ready[1], &number, sizeof number);
    }
    _exit(0);
  }
  int failure = between < 0 ? errno : 0;
  close(ready[1]);
  if (between > 0) {
    int waited;
    while (waitpid(between, &waited, 0) < 0 && errno == EINTR) {}
    int answer = 0;
    size_t received = 0;
    while (received < sizeof answer) {
      ssize_t got = read(ready[0], (char *)&answer + received, sizeof answer - received);
      if (got > 0) { received += (size_t)got; continue; }
      if (got < 0 && errno == EINTR) continue;
      break;
    }
    if (received != sizeof answer) failure = EIO;
    else if (answer != 0) failure = answer;
    else if (getppid() != parent) failure = ESRCH;
  }
  close(ready[0]);
  return failure;
}

_Noreturn void cosmic_trampoline (int argc, char **argv) {
  cosmic_coverage_prepare();
  unsigned long long number = 0, session = 0, restore = 0, limit_count = 0;
  /* [`cosmic_trampoline_asked`] found the descriptor to be a number. */
  trampoline_number(argv[1], &number);
  int status = (int)number;
  int failure = 0;
  char message[TRAMPOLINE_MESSAGE_MAX + 1];
  message[0] = '\0';
  bool restoring = strcmp(argv[3], "-") != 0;
  bool profiled = strcmp(argv[5], "-") != 0;
  bool boot = strcmp(argv[6], "1") == 0;
  bool watching = strcmp(argv[8], "-") != 0;
  unsigned long long parent = 0;
  int profile_fd = -1;
  if (!trampoline_number(argv[2], &session) || (restoring && !trampoline_number(argv[3], &restore)) ||
      !trampoline_number(argv[4], &limit_count) || limit_count > SPAWN_RLIMIT_MAX ||
      (profiled && (!seatbelt_pipe(argv[5], &profile_fd) || profile_fd == status)) ||
      (!boot && strcmp(argv[6], "0") != 0) || (boot && !profiled) ||
      (watching && (!trampoline_number(argv[8], &parent) || parent < 2 || parent > (unsigned long long)INT_MAX)))
    failure = EINVAL;
  size_t program = TRAMPOLINE_LIMITS + 2 * (size_t)limit_count;
  if (!failure && (size_t)argc < program + 1) failure = EINVAL;
  /* Closed when the program is executed, so the parent's read of the pipe
   * ends then; any other descriptor of this process is the program's. */
  if (!failure && fcntl(status, F_SETFD, FD_CLOEXEC) != 0) failure = errno;
  /* Which step failed, in the text the parent reads with the errno. */
  const char *step = "";
  /* The profile is read first, so the parent's write of it ends before any
   * other step can fail, and it is never one of the program's descriptors.
   * A core that applies it at boot is handed the pipe instead, open across
   * the exec and named in COSMIC_SEATBELT_PROFILE, and the parent's write
   * ends once that core reads it, before any module loads; no other
   * program is handed that name. */
  struct seatbelt_words profile = { NULL, NULL };
  if (!failure && profiled && !boot) {
    step = "sandbox_init_with_parameters";
    failure = seatbelt_read(profile_fd, &profile, message, sizeof message);
  } else if (!failure && boot) {
    step = "profile pipe";
    if (fcntl(profile_fd, F_SETFD, 0) != 0 || setenv(COSMIC_SEATBELT_PROFILE, argv[5], 1) != 0)
      failure = errno;
  }
  if (!failure && !boot && unsetenv(COSMIC_SEATBELT_PROFILE) != 0) {
    step = "profile pipe";
    failure = errno;
  }
  if (profile_fd >= 0 && !boot) close(profile_fd);
  /* After the profile's read, where this process reads it; before the
   * session, which the watcher leaves for its own. Every descriptor this
   * process holds is the program's, the status pipe's or the profile
   * pipe's (POSIX_SPAWN_CLOEXEC_DEFAULT), all below `status` + 2. */
  if (!failure && watching) {
    step = "watch parent";
    failure = watch_parent((pid_t)parent, session != 0, status + 2);
  }
  /* A confined program leads a session with no terminal, so it can neither
   * open the caller's through /dev/tty nor push input into it; the session is
   * a group of its own as well. */
  if (!failure && session) {
    step = "setsid";
    if (setsid() < 0) failure = errno;
  }
  /* The terminal a program is given is acquired here, before the profile,
   * which holds no one to open it: the session leader's open of a terminal
   * without O_NOCTTY makes it the controlling one on BSD, TIOCSCTTY does
   * where that open found it another session's already, and a bare setsid
   * leaves the program with none (/dev/tty is ENXIO) however the profile
   * grants it. The descriptors 0 to 2 hold the slave already. */
  const char *terminal = argv[7];
  if (!failure && terminal[0] != '\0') {
    step = "terminal";
    /* Nonblocking, so that a path that is no terminal (a FIFO) cannot hold
     * the start; and it must be the terminal descriptor 0 holds, which the
     * caller's contract names as the controlling one. */
    int fd = open(terminal, O_RDWR | O_NONBLOCK);
    struct stat opened, standard;
    if (fd < 0) {
      failure = errno;
    } else {
      if (!isatty(fd) || fstat(fd, &opened) != 0 || fstat(0, &standard) != 0 ||
          opened.st_rdev != standard.st_rdev)
        failure = ENOTTY;
      else if (tcgetsid(fd) != getsid(0) && ioctl(fd, TIOCSCTTY, 0) != 0) failure = errno;
      close(fd);
    }
  }
  /* As a Linux child does, in this order: the descriptor limit the program
   * started with, then the limits it is held to. */
  if (!failure && restoring) {
    step = "setrlimit";
    struct rlimit limits;
    if (getrlimit(RLIMIT_NOFILE, &limits) != 0) {
      failure = errno;
    } else {
      limits.rlim_cur = (rlim_t)restore < limits.rlim_max ? (rlim_t)restore : limits.rlim_max;
      if (setrlimit(RLIMIT_NOFILE, &limits) != 0) failure = errno;
    }
  }
  for (unsigned long long i = 0; !failure && i < limit_count; i++) {
    unsigned long long resource, value;
    step = "setrlimit";
    if (!trampoline_number(argv[TRAMPOLINE_LIMITS + 2 * i], &resource) ||
        !trampoline_number(argv[TRAMPOLINE_LIMITS + 2 * i + 1], &value) ||
        resource >= TRAMPOLINE_RESOURCE_MAX) {
      failure = EINVAL;
    } else {
      struct rlimit limits = { .rlim_cur = (rlim_t)value, .rlim_max = (rlim_t)value };
      if (setrlimit((int)resource, &limits) != 0) failure = errno;
    }
  }
  /* The program reports the C it runs to a test, which the profile may
   * not let it write: so the coverage of what is run here is reported
   * before the profile, which every line of this function up to now has
   * entered, and the environment it is given carries the report's name. */
  char **given = COSMIC_ENVIRON;
  if (!failure) given = cosmic_coverage_environment(COSMIC_ENVIRON);
  cosmic_coverage_report();
  if (!failure && profiled && !boot) {
    step = "sandbox_init_with_parameters";
    failure = profile.words == NULL ? EINVAL
                                    : apply_seatbelt(profile.words[0], profile.words + 1, message, sizeof message);
  }
  seatbelt_words_free(&profile);
  if (!failure) {
    step = "execve";
    execve(argv[program], argv + program + 1, given);
    failure = errno;
  }
  if (message[0] == '\0' && step[0] != '\0') snprintf(message, sizeof message, "%s", step);
  trampoline_fail(status, failure, message[0] != '\0' ? message : NULL);
}

int cosmic_boot_seatbelt_apply (const char *fd, char *message, size_t room) {
  int pipe_fd = -1;
  if (!seatbelt_pipe(fd, &pipe_fd)) {
    snprintf(message, room, "%s names no pipe this core holds", COSMIC_SEATBELT_PROFILE);
    return EBADF;
  }
  struct seatbelt_words profile;
  int failure = seatbelt_read(pipe_fd, &profile, message, room);
  close(pipe_fd);
  if (failure != 0) return failure;
  if (profile.words == NULL || profile.words[0] == NULL) {
    seatbelt_words_free(&profile);
    snprintf(message, room, "the profile's pipe held no profile");
    return EINVAL;
  }
  failure = apply_seatbelt(profile.words[0], profile.words + 1, message, room);
  seatbelt_words_free(&profile);
  if (failure == 0) seatbelt_held = true;
  return failure;
}
#endif

#if defined(__linux__)

/* What the letters allow beneath a path on a kernel of this ABI. A right
 * the ABI lacks is left out, which the ruleset does not handle either.
 * `c` takes no device: LANDLOCK_ACCESS_FS_MAKE_CHAR and _BLOCK are
 * handled and never granted, so a sandboxed program makes no device
 * node, and a device file's ioctls (LANDLOCK_ACCESS_FS_IOCTL_DEV) are
 * refused too, whatever `w` allows of the file. */
uint64_t grant_rights (unsigned letters, long abi) {
  uint64_t rights = 0;
  if (letters & GRANT_READ) rights |= LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR;
  if (letters & GRANT_WRITE) {
    rights |= LANDLOCK_ACCESS_FS_WRITE_FILE;
    if (abi >= 3) rights |= LANDLOCK_ACCESS_FS_TRUNCATE;
  }
  if (letters & GRANT_EXECUTE) rights |= LANDLOCK_ACCESS_FS_EXECUTE;
  if (letters & GRANT_CREATE) {
    rights |= LANDLOCK_ACCESS_FS_MAKE_REG | LANDLOCK_ACCESS_FS_MAKE_DIR |
              LANDLOCK_ACCESS_FS_MAKE_SYM | LANDLOCK_ACCESS_FS_MAKE_SOCK |
              LANDLOCK_ACCESS_FS_MAKE_FIFO | LANDLOCK_ACCESS_FS_REMOVE_FILE |
              LANDLOCK_ACCESS_FS_REMOVE_DIR;
    if (abi >= 2) rights |= LANDLOCK_ACCESS_FS_REFER;
  }
  if ((letters & GRANT_UNIX) && abi >= LANDLOCK_ABI_RESOLVE_UNIX)
    rights |= LANDLOCK_ACCESS_FS_RESOLVE_UNIX;
  return rights;
}

/* Every filesystem right a kernel of this ABI knows, up to ABI 10, which
 * brings none ([`grants_net_handled`] has its UDP rights).
 * TODO: a kernel past ABI 10 has rights this does not handle, so a ruleset
 * built here leaves them allowed: add each as the ABI that brings it is
 * met (refusing a start on a newer kernel instead would break every new
 * one). */
static uint64_t grants_handled (long abi) {
  uint64_t handled = (LANDLOCK_ACCESS_FS_MAKE_SYM << 1) - 1;
  if (abi >= 2) handled |= LANDLOCK_ACCESS_FS_REFER;
  if (abi >= 3) handled |= LANDLOCK_ACCESS_FS_TRUNCATE;
  if (abi >= 5) handled |= LANDLOCK_ACCESS_FS_IOCTL_DEV;
  if (abi >= LANDLOCK_ABI_RESOLVE_UNIX) handled |= LANDLOCK_ACCESS_FS_RESOLVE_UNIX;
  return handled;
}

/* Every network right a kernel of this ABI knows, for a child that is to
 * make no inet socket: TCP's (ABI 4) and UDP's (ABI 10). Handled with no
 * rule, each is refused, so a socket the child was handed, which the
 * promises filter's refusal of socket(AF_INET) does not reach, binds no
 * port and connects or sends to none. 0 where the ABI has none. */
static uint64_t grants_net_handled (long abi) {
  uint64_t handled = 0;
  if (abi >= 4) handled |= LANDLOCK_ACCESS_NET_BIND_TCP | LANDLOCK_ACCESS_NET_CONNECT_TCP;
  if (abi >= LANDLOCK_ABI_UDP)
    handled |= LANDLOCK_ACCESS_NET_BIND_UDP | LANDLOCK_ACCESS_NET_CONNECT_SEND_UDP;
  return handled;
}

/* Whether the root a start builds from the `count` paths `resolved`
 * (each placed at `at`, or at its own name where that is NULL) shows no
 * directory and no socket file of the host's, and no descriptor the child
 * is handed leads to one: the facts a unix socket is harmless on where no
 * Landlock ABI tells one socket file from another ([`grants_ruleset`]), or
 * no ruleset holds the start at all (`nest`, in spawn).
 * What it shows is its own tmpfs (the root, and /tmp), a procfs of its own
 * pid namespace (core/sandbox_root.c's `place_proc`), and the paths bound: each a file that is
 * not a socket, which a bind shows alone. A directory bound -- /dev, a
 * parent of a socket -- shows whatever a host process put in it, and the
 * /proc of the host, which no root binds, shows the host's processes'
 * roots.
 * A descriptor handed leads to a directory when it is one, and to a socket
 * file when it was opened O_PATH: /proc/self/fd/N then opens what is
 * beneath it, or connects to it. `source` and `top` are the plan's: the
 * descriptor each of 0 to `top` is, or -1 for the parent's own where
 * that is 0 to 2 and closed above. Each is read through the descriptor the
 * parent holds, which is the child's, not by a name.
 * The paths are read by name here, and again by `build_root` (core/sandbox_root.c) once the
 * child binds them, which fails the start for one that is a directory or
 * a socket by then; so this decides, and the child enforces. */
bool root_shows_no_socket (char *const *resolved, const char *const *at, int count,
                           const int *source, int top) {
  for (int i = 0; i < count; i++) {
    /* The root's own /proc replaces this one. */
    if (at[i] == NULL && strcmp(resolved[i], "/proc") == 0) continue;
    struct stat st;
    if (stat(resolved[i], &st) != 0 || S_ISDIR(st.st_mode) || S_ISSOCK(st.st_mode)) return false;
  }
  for (int t = 0; t <= top; t++) {
    int fd = source[t] >= 0 ? source[t] : (t < 3 ? t : -1);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0) continue;
    int flags = fcntl(fd, F_GETFL);
    if (S_ISDIR(st.st_mode) || (flags >= 0 && (flags & O_PATH) != 0)) return false;
  }
  return true;
}

#ifndef SO_PROTOCOL
#define SO_PROTOCOL 38
#endif
#ifndef SO_DOMAIN
#define SO_DOMAIN 39
#endif

/* Why a process with no ruleset (a `nest` one) is not handed `fd`, which
 * is no socket, or NULL. It may open /proc/self/fd/N, which gives it the
 * file anew, for what `fd` was not opened for:
 *
 * - One opened with O_PATH was opened for nothing. isatty is false for a
 *   terminal's, so the start's refusal of terminals does not see it.
 * - A device open for less than both is opened for the rest. The null,
 *   zero, full, random and urandom devices hold nothing of anyone's, and
 *   a standard stream is often one of them open one way.
 *
 * A directory or a regular file is refused before the start
 * (cosmic/child/hold.tl's `refused_descriptor`). An end of a pipe is handed,
 * and the program may open the other end the same way, where the pipe's
 * owner may: a ruleset would not stop it, since Landlock governs no pipe
 * without a name. doc/threat_model.md says why streams are not relayed. */
static const char *reopened_for_more (int fd) {
  struct stat st;
  int flags = fcntl(fd, F_GETFL);
  if (flags < 0) return errno == EBADF ? NULL : "cannot be looked at";
  if ((flags & O_PATH) != 0) return "is opened with O_PATH";
  if (fstat(fd, &st) != 0) return "cannot be looked at";
  if ((!S_ISCHR(st.st_mode) && !S_ISBLK(st.st_mode)) || (flags & O_ACCMODE) == O_RDWR) return NULL;
  if (S_ISCHR(st.st_mode) && major(st.st_rdev) == 1) {
    unsigned int device = minor(st.st_rdev);
    if (device == 3 || device == 5 || device == 7 || device == 8 || device == 9) return NULL;
  }
  return "is a device not open for reading and writing";
}

/* 0 where descriptor `fd` (the process's `named`), handed to a process
 * held by a ruleset of Landlock ABI `abi` (0 for none), reaches no
 * address the hold does not govern; else EOPNOTSUPP, with why in
 * `message`: what a policy that asks to be held whole (`setup.whole`) is
 * refused for, and what every start that promises `nest` is refused for,
 * since no ruleset holds it (`abi` 0). The promises filter refuses a
 * socket the process makes,
 * and a network namespace of its own holds those it may make, but a
 * socket handed in is the caller's network's, and only Landlock holds
 * where it connects, binds or sends:
 *
 * - A unix stream or seqpacket socket that is connected or listening
 *   reaches no new address. An inet one may: a connect to AF_UNSPEC, or
 *   a shutdown of a listener, frees it to connect anywhere.
 * - A TCP socket is held from ABI 4 and a UDP one from ABI 10, where the
 *   ruleset handles that protocol, which it does not under `inet`, a
 *   network of the process's own. No ABI holds another inet protocol
 *   (SCTP, MPTCP, ICMP), nor a socket of another family.
 * - A unix one reaches an abstract name outside the process's domain
 *   below ABI 6, and below ABI 9 a socket file anywhere the root shows
 *   one: `unix_tmp` is a root that shows none ([`root_shows_no_socket`]).
 *
 * A descriptor that is no socket is left be, but under `nest`
 * ([`reopened_for_more`]). Below each of those ABIs the
 * rest of a hold has a stand-in -- the filter holds truncation (ABI 3),
 * device ioctls (ABI 5) and signals (ABI 6), and a `u` grant is refused
 * (ABI 9) -- so a handed socket is what a start cannot hold whole. This is
 * checked once, at the start: a connected unix socket may pass a socket
 * in later (SCM_RIGHTS), which no hold sees. */
int cosmic_whole_descriptor (int fd, int named, long abi, int inet, int unix_tmp, int nest, char *message,
                             size_t room) {
  int family = 0, type = 0, protocol = 0, listening = 0;
  socklen_t size = sizeof family;
  const char *why = NULL;
  if (getsockopt(fd, SOL_SOCKET, SO_DOMAIN, &family, &size) != 0) {
    int trouble = errno;
    struct stat st;
    /* EBADF is a closed one, or one opened with O_PATH, which leads to a
     * socket file all the same: a connect to /proc/self/fd/N reaches it. */
    bool socket_file = trouble == EBADF && fstat(fd, &st) == 0 && S_ISSOCK(st.st_mode);
    if ((trouble == ENOTSOCK || trouble == EBADF) && !socket_file) {
      const char *more = nest ? reopened_for_more(fd) : NULL;
      if (more == NULL) return 0;
      snprintf(message, room,
               "descriptor %d %s: calls \"nest\" gives Landlock up, so the program could open it again through "
               "/proc/self/fd/%d for what it was not opened for; hand it a pipe, or a device opened O_RDWR",
               named, more, named);
      return EOPNOTSUPP;
    }
    if (socket_file) {
      if (!nest && abi >= LANDLOCK_ABI_RESOLVE_UNIX) return 0;
      why = "is a socket file opened with O_PATH, whose connects Landlock holds from ABI 9";
    } else {
      why = "is a socket whose family cannot be told";
    }
  }
  size = sizeof type;
  if (why == NULL && getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) != 0)
    why = "is a socket whose type cannot be told";
  size = sizeof protocol;
  if (why == NULL && getsockopt(fd, SOL_SOCKET, SO_PROTOCOL, &protocol, &size) != 0)
    why = "is a socket whose protocol cannot be told";
  if (why == NULL && family == AF_UNIX) {
    size = sizeof listening;
    if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &listening, &size) != 0) listening = 0;
    struct sockaddr_storage peer;
    socklen_t peer_size = sizeof peer;
    bool connected = getpeername(fd, (struct sockaddr *)&peer, &peer_size) == 0;
    if ((type == SOCK_STREAM || type == SOCK_SEQPACKET) && (connected || listening)) return 0;
    if (abi < 6)
      why = "is a unix socket, whose abstract names Landlock scopes from ABI 6";
    else if (abi < LANDLOCK_ABI_RESOLVE_UNIX && !unix_tmp)
      why = "is a unix socket, whose connects to socket files Landlock holds from ABI 9, and the "
            "root shows the host's";
  } else if (why == NULL && (family == AF_INET || family == AF_INET6)) {
    if (protocol != IPPROTO_TCP && protocol != IPPROTO_UDP)
      why = "is an inet socket of a protocol no Landlock ABI holds";
    else if (inet)
      why = "is an inet socket of this network, which a program with a network of its own is not "
            "held to by Landlock";
    else if (protocol == IPPROTO_TCP && abi < 4)
      why = "is a TCP socket, which Landlock holds from ABI 4";
    else if (protocol == IPPROTO_UDP && abi < LANDLOCK_ABI_UDP)
      why = "is a UDP socket, which Landlock holds from ABI 10";
  } else if (why == NULL) {
    why = "is a socket of a family no Landlock ABI holds";
  }
  if (why == NULL) return 0;
  if (nest) {
    snprintf(message, room,
             "descriptor %d %.*s: calls \"nest\" gives Landlock up, so nothing would hold where the program "
             "connects or sends with it; hand it a pipe, or a unix stream or seqpacket socket that is "
             "connected or listening", named, (int)strcspn(why, ","), why);
    return EOPNOTSUPP;
  }
  snprintf(message, room,
           "descriptor %d %s; this kernel gives Landlock ABI %ld, so a policy held whole (setup.whole) "
           "cannot be: hand no such socket, or run a newer kernel", named, why, abi);
  return EOPNOTSUPP;
}

/* Grants by the file each names, for [`meet`]'s search. */
static int grant_file_order (const void *a, const void *b) {
  const struct grant_writer *x = a, *y = b;
  if (x->dev != y->dev) return x->dev < y->dev ? -1 : 1;
  if (x->ino != y->ino) return x->ino < y->ino ? -1 : 1;
  return 0;
}

/* Whether `uid` owns the system's files: root, or, in a user namespace
 * that maps no root (/proc/self/uid_map), the overflow uid an unmapped
 * owner reads as (/proc/sys/kernel/overflowuid, 65534 by default). Such
 * a namespace shows another unmapped user's files so too; it maps none
 * of them, so no program it holds made them. Not where the namespace
 * maps the overflow uid itself (core/cache_owner.h's `cosmic_overflow_is_system`): a process
 * run as nobody maps its own 65534, so its own files read as that uid,
 * and root's do too, and no link there is the system's by its owner but
 * root's (a sandbox's own read-only root still is, by its mount). Where
 * /proc cannot tell, root alone. */
static bool system_owner (uid_t uid) {
  if (uid == 0) return true;
  static int known = 0;
  static uid_t overflow = (uid_t)-1;
  if (!known) {
    known = 1;
    overflow = cosmic_system_overflow();
  }
  return overflow != (uid_t)-1 && uid == overflow;
}

/* Whether `target`, a link's, has a `..` name. */
static bool climbs (const char *target) {
  for (const char *at = target; *at != '\0';) {
    while (*at == '/') at++;
    size_t length = strcspn(at, "/");
    if (length == 2 && at[0] == '.' && at[1] == '.') return true;
    at += length;
  }
  return false;
}

/* Grants by path, for [`meet`]'s search by the name a walk reached. */
static int grant_name_order (const void *a, const void *b) {
  const struct grant_writer *x = a, *y = b;
  return strcmp(x->name, y->name);
}

/* Whether `path` is absolute and clean: no empty, `.` or `..` name, and
 * no slash at its end but for / itself. */
static bool clean_absolute (const char *path) {
  if (path[0] != '/') return false;
  if (path[1] == '\0') return true;
  for (const char *at = path; *at != '\0';) {
    at++;
    size_t length = strcspn(at, "/");
    if (length == 0 || (length == 1 && at[0] == '.') || (length == 2 && at[0] == '.' && at[1] == '.'))
      return false;
    at += length;
  }
  return true;
}

/* A line of /proc/self/mountinfo: its mount id, its device
 * (`major:minor`), the directory of that device it shows (`root`) and
 * where (`point`), both with their octal escapes read, and whether its
 * file system was mounted as another user's than host root (`owned`). */
struct mount_line {
  uint64_t id;
  char dev[32];
  char *root;
  char *point;
  bool owned;
};

/* Whether `options`, a file system's options as mountinfo shows them, name
 * a user but root as the owner of its root or of all it holds (`uid=`:
 * tmpfs, vfat, exfat, cifs and others). They print the host's id,
 * whatever namespace reads it; ntfs3 prints the reader's, so in a
 * namespace that maps no root one of root's names another user too. */
static bool options_owned (const char *options) {
  for (const char *at = options; *at != '\0';) {
    size_t length = strcspn(at, ",");
    if (strncmp(at, "uid=", 4) == 0 && strtoull(at + 4, NULL, 10) != 0) return true;
    at += length;
    if (*at == ',') at++;
  }
  return false;
}

/* `text` with mountinfo's octal escapes (`\040` a space) read, in place. */
static void mount_unescape (char *text) {
  char *to = text;
  for (char *at = text; *at != '\0'; at++) {
    if (at[0] == '\\' && at[1] >= '0' && at[1] <= '3' && at[2] >= '0' && at[2] <= '7' && at[3] >= '0' &&
        at[3] <= '7') {
      *to++ = (char)((at[1] - '0') * 64 + (at[2] - '0') * 8 + (at[3] - '0'));
      at += 3;
    } else {
      *to++ = *at;
    }
  }
  *to = '\0';
}

/* Whether `path` is `outer` or beneath it, both absolute and clean. */
static bool within_path (const char *path, const char *outer) {
  size_t length = strlen(outer);
  if (length == 1) return path[0] == '/';
  return strncmp(path, outer, length) == 0 && (path[length] == '\0' || path[length] == '/');
}

/* This process's mounts, read from /proc/self/mountinfo into `*lines`
 * (their text in `*text`, which the caller frees with them): how many,
 * -1 where it cannot be read, or -2 for no memory. */
static int mounts_read (struct mount_line **lines, char **text) {
  *lines = NULL;
  *text = NULL;
  FILE *file = fopen("/proc/self/mountinfo", "re");
  if (file == NULL) return -1;
  size_t used = 0, room = 16384;
  char *buffer = cosmic_malloc(room);
  while (buffer != NULL) {
    size_t got = fread(buffer + used, 1, room - used - 1, file);
    used += got;
    if (used + 1 < room) break;
    room *= 2;
    char *grown = cosmic_realloc(buffer, room);
    if (grown == NULL) cosmic_free(buffer);
    buffer = grown;
  }
  bool unread = buffer != NULL && ferror(file);
  fclose(file);
  if (buffer == NULL) return -2;
  if (unread) {
    cosmic_free(buffer);
    return -1;
  }
  buffer[used] = '\0';
  int count = 0;
  for (size_t k = 0; k < used; k++) count += buffer[k] == '\n';
  struct mount_line *out = cosmic_malloc((size_t)(count > 0 ? count : 1) * sizeof *out);
  if (out == NULL) {
    cosmic_free(buffer);
    return -2;
  }
  int found = 0;
  char *save = NULL;
  for (char *line = strtok_r(buffer, "\n", &save); line != NULL && found < count; line = strtok_r(NULL, "\n", &save)) {
    /* Past ` - ` lie the type, the source, which may be empty, and the options. */
    const char *options = strstr(line, " - ");
    if (options != NULL) options += 2;
    for (int k = 0; options != NULL && k < 2; k++) options = strchr(options + 1, ' ');
    bool owned = options != NULL && options_owned(options + 1);
    char *fields[5];
    char *word_save = NULL;
    int n = 0;
    for (char *word = strtok_r(line, " ", &word_save); word != NULL && n < 5; word = strtok_r(NULL, " ", &word_save))
      fields[n++] = word;
    if (n < 5 || strlen(fields[2]) >= sizeof out[found].dev) continue;
    out[found].id = strtoull(fields[0], NULL, 10);
    memcpy(out[found].dev, fields[2], strlen(fields[2]) + 1);
    mount_unescape(fields[3]);
    mount_unescape(fields[4]);
    out[found].root = fields[3];
    out[found].point = fields[4];
    out[found].owned = owned;
    found++;
  }
  *lines = out;
  *text = buffer;
  return found;
}

static int grant_mount_order (const void *a, const void *b) {
  const struct grant_mount *x = a, *y = b;
  return (x->id > y->id) - (x->id < y->id);
}

/* The mounts that show a directory beneath a grant of `named` (absolute,
 * clean) at another name: a bind of it, whose root on the device lies
 * beneath the directory the grant names on that device. Each grant is
 * placed on the mount its path lies in (the longest point; the later of
 * two at one point), and its directory there is that mount's root and
 * the rest of the path, its path read through its links first. A mount
 * beneath two grants is told with the one that writes, else the deeper.
 * Where no mount shows a directory other than its device's root, which
 * a bind of a subdirectory does, there is none to tell, and nothing more
 * is read. Where /proc cannot tell (no /proc, a root made by a plain
 * chroot), or the kernel gives no mount id (STATX_MNT_ID, Linux 5.8), a
 * walk meets a grant only at its root's file or path, as before; so it
 * does where a mount the list names is hidden by a later one. */
static int grant_mounts (const struct grant_writer *named, int names, struct grant_set *set) {
  set->mounts = NULL;
  set->mount_count = 0;
  if (names == 0) return 0;
  struct mount_line *lines;
  char *text;
  int count = mounts_read(&lines, &text);
  if (count == -2) return ENOMEM;
  if (count < 0) return 0;
  bool binds = false;
  for (int m = 0; m < count; m++) binds = binds || strcmp(lines[m].root, "/") != 0;
  if (!binds) {
    cosmic_free(lines);
    cosmic_free(text);
    return 0;
  }
  /* Each grant's mount and its directory on that mount's device. */
  int *mount_of_grant = cosmic_malloc((size_t)names * sizeof *mount_of_grant);
  char **grant_dir = cosmic_calloc((size_t)names, sizeof *grant_dir);
  struct grant_mount *out = cosmic_malloc((size_t)(count > 0 ? count : 1) * sizeof *out);
  int failure = mount_of_grant == NULL || grant_dir == NULL || out == NULL ? ENOMEM : 0;
  for (int g = 0; !failure && g < names; g++) {
    char real[PATH_MAX];
    const char *path = realpath(named[g].name, real) != NULL ? real : named[g].name;
    int best = -1;
    for (int m = 0; m < count; m++) {
      if (within_path(path, lines[m].point) && (best < 0 || strlen(lines[m].point) >= strlen(lines[best].point)))
        best = m;
    }
    mount_of_grant[g] = best;
    if (best < 0) continue;
    const char *point = lines[best].point, *root = lines[best].root;
    const char *rest = strcmp(point, "/") == 0 ? path : path + strlen(point);
    if (strcmp(rest, "/") == 0) rest = "";
    size_t size = strlen(root) + strlen(rest) + 2;
    grant_dir[g] = cosmic_malloc(size);
    if (grant_dir[g] == NULL) {
      failure = ENOMEM;
      break;
    }
    if (rest[0] == '\0') snprintf(grant_dir[g], size, "%s", root);
    else if (strcmp(root, "/") == 0) snprintf(grant_dir[g], size, "%s", rest);
    else snprintf(grant_dir[g], size, "%s%s", root, rest);
  }
  int found = 0;
  for (int m = 0; !failure && m < count; m++) {
    int chosen = -1;
    for (int g = 0; g < names; g++) {
      int own = mount_of_grant[g];
      if (own < 0 || grant_dir[g] == NULL || strcmp(lines[own].dev, lines[m].dev) != 0 ||
          strcmp(lines[m].root, grant_dir[g]) == 0 || !within_path(lines[m].root, grant_dir[g]))
        continue;
      if (chosen < 0 || (named[g].writes && !named[chosen].writes) ||
          (named[g].writes == named[chosen].writes && strlen(grant_dir[g]) > strlen(grant_dir[chosen])))
        chosen = g;
    }
    if (chosen >= 0)
      out[found++] = (struct grant_mount){ .id = lines[m].id, .index = named[chosen].index,
      .writes = named[chosen].writes };
  }
  if (grant_dir != NULL)
    for (int g = 0; g < names; g++) cosmic_free(grant_dir[g]);
  cosmic_free(grant_dir);
  cosmic_free(mount_of_grant);
  cosmic_free(lines);
  cosmic_free(text);
  if (failure || found == 0) {
    cosmic_free(out);
    return failure;
  }
  qsort(out, (size_t)found, sizeof *out, grant_mount_order);
  set->mounts = out;
  set->mount_count = found;
  return 0;
}

void cosmic_grant_set_free (struct grant_set *set) {
  cosmic_free(set->mounts);
  set->mounts = NULL;
  set->mount_count = 0;
  cosmic_free(set->by_index);
  set->by_index = NULL;
  cosmic_free(set->name_text);
  set->name_text = NULL;
}

/* `path`, named absolute and clean into `out` (room `room`): a relative
 * one against `cwd` (absolute, or NULL where it has none), with no
 * empty or `.` name and no slash at its end. false where it holds a
 * `..`, which a walk refuses ([`cosmic_grant_open`]), has no working
 * directory to name it against, or does not fit. */
static bool clean_name (const char *path, const char *cwd, char *out, size_t room) {
  size_t used = 0;
  if (path[0] != '/') {
    if (cwd == NULL || cwd[0] != '/') return false;
    used = strlen(cwd);
    if (used >= room) return false;
    memcpy(out, cwd, used);
    if (used == 1) used = 0;
  }
  for (const char *at = path; *at != '\0';) {
    while (*at == '/') at++;
    size_t length = strcspn(at, "/");
    if (length == 0) break;
    if (length == 2 && at[0] == '.' && at[1] == '.') return false;
    if (!(length == 1 && at[0] == '.')) {
      if (used + 1 + length >= room) return false;
      out[used++] = '/';
      memcpy(out + used, at, length);
      used += length;
    }
    at += length;
  }
  if (used == 0) out[used++] = '/';
  out[used] = '\0';
  return true;
}

/* Every grant among `count`, told in `set` from `writers`, which has
 * room for twice `count`: first sorted by the file it names, then by
 * its path, named absolute and clean (a writer's through its parent's
 * real path), sorted by that. Each is told by
 * its index and by that file (device and inode; a grant whose file
 * cannot be read is left out of the first), so a walk meets it by
 * whatever name the walk reaches it ([`cosmic_grant_open`]), and by its
 * path, so a walk meets it there too where its directory was swapped for
 * another between the stat here and the walk (a program an earlier
 * sandbox held to the directory it is in may rename it): its rule is on
 * the file the grant's own walk reaches, and what is beneath its name is
 * beneath it. A relative path is named against the working directory,
 * as its walk names it, and one not clean (`//`, `.`, a slash at its
 * end) is cleaned; one with a `..`, which its walk refuses, is met by its
 * file alone. Each grant's file is kept by its index too, so a writer's
 * own walk ends at its directory or fails.
 * And by the mounts that show a directory beneath it at another name
 * ([`grant_mounts`]): a walk that enters one is beneath the grant.
 * Returns 0, or ENOMEM; the caller frees `set` with
 * [`cosmic_grant_set_free`].
 * And by whether it writes: its `flags` hold `mask`. Under Landlock that is `c` alone: a grant that
 * gives `w` and not `c` makes, renames and removes nothing, so it plants
 * no link (a writable bind, which the kernel does not split so, is a
 * writer whatever its letters). The root does not write
 * where its flags hold `root_mask`: a grant that writes / and creates
 * there moves any file it reaches beneath a nested grant by itself, so a
 * link it plants gives it nothing. */
int cosmic_grant_writers (const char *const *paths, const unsigned *flags, unsigned mask, unsigned root_mask,
                          int count, struct grant_writer *writers, struct grant_set *set) {
  int found = 0;
  struct grant_writer *named = writers + count;
  int names = 0;
  /* Room for each path not already clean and absolute, named so. */
  char cwd_text[PATH_MAX];
  const char *cwd = NULL;
  size_t text_room = 0;
  for (int j = 0; j < count; j++) {
    /* A writer's is named again through its parent's real path. */
    if ((flags[j] & mask) != 0) text_room += PATH_MAX + strlen(paths[j]) + 2;
    if (clean_absolute(paths[j])) continue;
    if (paths[j][0] != '/' && cwd == NULL) cwd = getcwd(cwd_text, sizeof cwd_text);
    text_room += (paths[j][0] != '/' && cwd != NULL ? strlen(cwd) : 0) + strlen(paths[j]) + 2;
  }
  char *text = text_room > 0 ? cosmic_malloc(text_room) : NULL;
  struct grant_file *by_index = cosmic_calloc((size_t)(count > 0 ? count : 1), sizeof *by_index);
  if ((text_room > 0 && text == NULL) || by_index == NULL) {
    cosmic_free(text);
    cosmic_free(by_index);
    return ENOMEM;
  }
  size_t text_used = 0;
  for (int j = 0; j < count; j++) {
    bool writes = (flags[j] & mask) != 0 && !((flags[j] & root_mask) != 0 && paths[j][strspn(paths[j], "/")] == '\0');
    const char *name = NULL;
    if (clean_absolute(paths[j])) {
      name = paths[j];
    } else if (clean_name(paths[j], cwd, text + text_used, text_room - text_used)) {
      name = text + text_used;
      text_used += strlen(name) + 1;
    }
    const char *base = name != NULL ? strrchr(name, '/') : NULL;
    if (writes && base != NULL && base[1] != '\0') {
      /* A writer's last name is where a link may be swapped in for it,
       * and a walk reaches that name by the real path of its parent:
       * named so, a link above it (/home to /var/home) spells it alike. */
      char parent[PATH_MAX], real[PATH_MAX];
      size_t length = (size_t)(base - name);
      if (length < sizeof parent) {
        memcpy(parent, name, length);
        parent[length] = '\0';
      }
      if (length < sizeof parent && realpath(length == 0 ? "/" : parent, real) != NULL &&
          strlen(real) + strlen(base) < text_room - text_used) {
        char *spelled = text + text_used;
        snprintf(spelled, text_room - text_used, "%s%s", strcmp(real, "/") == 0 ? "" : real, base);
        text_used += strlen(spelled) + 1;
        name = spelled;
      }
    }
    if (name != NULL)
      named[names++] = (struct grant_writer){ .index = j, .writes = writes, .name = name };
    struct stat st;
    if (stat(paths[j], &st) != 0) continue;
    by_index[j] = (struct grant_file){ .dev = st.st_dev, .ino = st.st_ino, .known = true,
      .ends = writes && S_ISDIR(st.st_mode) };
    writers[found] = (struct grant_writer){ .index = j, .writes = writes, .dev = st.st_dev, .ino = st.st_ino,
      .name = name };
    found++;
  }
  qsort(writers, (size_t)found, sizeof *writers, grant_file_order);
  qsort(named, (size_t)names, sizeof *named, grant_name_order);
  *set = (struct grant_set){ .file = writers, .files = found, .name = named, .names = names, .by_index = by_index,
    .name_text = text };
  int failure = grant_mounts(named, names, set);
  if (failure != 0) cosmic_grant_set_free(set);
  return failure;
}

/* Meets the file `st`, reached by the real path `walked`, on a walk of
 * grant `i`: where it is the file of a grant other than `i`, or that
 * grant's path, `way` is beneath that grant, the innermost so far, and
 * held once any on the way writes. A link is bound to the innermost, and
 * so to each whose directory is above it: were it bound to the first, a grant swapped
 * for a link to a directory above would be met there, and would vouch
 * for another grant's link to that same directory. */
static void meet (struct grant_way *way, const struct grant_set *set, int i, const struct stat *st,
                  const char *walked) {
  const struct grant_writer *writers = set->file;
  int low = 0, high = set->files;
  while (low < high) {
    int middle = low + (high - low) / 2;
    const struct grant_writer *w = &writers[middle];
    if (w->dev < st->st_dev || (w->dev == st->st_dev && w->ino < st->st_ino))
      low = middle + 1;
    else
      high = middle;
  }
  int found = -1;
  bool writes = false;
  for (int k = low; k < set->files && writers[k].dev == st->st_dev && writers[k].ino == st->st_ino; k++) {
    if (writers[k].index == i) {
      way->skipped = true;
      continue;
    }
    if (found < 0 || (writers[k].writes && !writes)) {
      found = writers[k].index;
      writes = writers[k].writes;
    }
  }
  const char *name = walked[0] == '\0' ? "/" : walked;
  const struct grant_writer *named = set->name;
  low = 0;
  high = set->names;
  while (low < high) {
    int middle = low + (high - low) / 2;
    if (strcmp(named[middle].name, name) < 0)
      low = middle + 1;
    else
      high = middle;
  }
  for (int k = low; k < set->names && strcmp(named[k].name, name) == 0; k++) {
    if (named[k].index == i) {
      way->skipped = true;
      continue;
    }
    if (found < 0 || (named[k].writes && !writes)) {
      found = named[k].index;
      writes = named[k].writes;
    }
  }
  if (found < 0) return;
  way->held = way->held || writes;
  way->granted = true;
  way->index = found;
  way->dev = st->st_dev;
  way->ino = st->st_ino;
}

/* The grant other than `i` that writes and is named `name` ([`meet`]'s
 * search by path), or -1. */
static int named_writer (const struct grant_set *set, int i, const char *name) {
  const struct grant_writer *named = set->name;
  int low = 0, high = set->names;
  while (low < high) {
    int middle = low + (high - low) / 2;
    if (strcmp(named[middle].name, name) < 0)
      low = middle + 1;
    else
      high = middle;
  }
  for (int k = low; k < set->names && strcmp(named[k].name, name) == 0; k++)
    if (named[k].index != i && named[k].writes) return named[k].index;
  return -1;
}

/* Whether grant `index` is named `name` in `set`. */
static bool grant_named (const struct grant_set *set, int index, const char *name) {
  for (int k = 0; k < set->names; k++)
    if (set->name[k].index == index) return strcmp(set->name[k].name, name) == 0;
  return false;
}

/* Meets the mount `id` a walk of grant `i` entered: where it shows a
 * directory beneath another grant ([`grant_mounts`]), `way` is beneath
 * that grant, as [`meet`] holds a grant met by its file or path. */
static void meet_mount (struct grant_way *way, const struct grant_set *set, int i, uint64_t id) {
  struct grant_mount key = { .id = id };
  const struct grant_mount *found = bsearch(&key, set->mounts, (size_t)set->mount_count, sizeof key, grant_mount_order);
  if (found == NULL) return;
  if (found->index == i) {
    way->skipped = true;
    return;
  }
  /* Held stays held; a grant met already stays, unless this one writes. */
  if (way->held || (way->granted && !found->writes)) return;
  /* The way is beneath the grant's own directory, met by its file, which
   * an absolute link's target is to pass through: not the mount's root.
   * A grant whose file was not read is not met. */
  for (int k = 0; k < set->files; k++) {
    if (set->file[k].index != found->index) continue;
    way->held = found->writes;
    way->granted = true;
    way->index = found->index;
    way->dev = set->file[k].dev;
    way->ino = set->file[k].ino;
    return;
  }
}

/* The mount `fd` is on (statx's STATX_MNT_ID), or 0 where the kernel cannot tell. */
static uint64_t mount_of (int fd) {
  /* struct statx, fixed by the kernel's ABI: stx_mask at 0, stx_mnt_id at 144. */
  unsigned char x[256] = { 0 };
  if (syscall(SYS_statx, fd, "", 0x1000 /* AT_EMPTY_PATH */, 0x00001000U /* STATX_MNT_ID */, x) != 0) return 0;
  uint32_t mask;
  uint64_t id;
  memcpy(&mask, x, sizeof mask);
  memcpy(&id, x + 144, sizeof id);
  return (mask & 0x00001000U) != 0 ? id : 0;
}

/* Whether `fd` is on the mount / is: a sandbox's own root, not a bind into it. */
static bool root_mount (int fd) {
  int root = open("/", O_PATH | O_DIRECTORY | O_CLOEXEC);
  if (root < 0) return false;
  uint64_t at = mount_of(fd), top = mount_of(root);
  close(root);
  return at != 0 && at == top;
}

/* Whether `fd` is on a read-only tmpfs that is the mount / is, as a
 * sandbox's own root is once built, which holds the system's links as the
 * user that built it: not a bind into the root, since a bind of a tmpfs
 * another sandbox wrote, read-only, is not the system's. */
static bool own_root_dir (int fd) {
  struct statvfs mount;
  struct statfs system;
  return fstatvfs(fd, &mount) == 0 && (mount.f_flag & ST_RDONLY) != 0 && fstatfs(fd, &system) == 0 &&
         system.f_type == 0x01021994 /* TMPFS_MAGIC */ && root_mount(fd);
}

/* `path`'s directory, absolute and clean, into `out` (PATH_MAX bytes):
 * false where it does not fit (mountinfo names paths longer). */
static bool path_dir (const char *path, char *out) {
  const char *last = strrchr(path, '/');
  size_t length = last == NULL || last == path ? 1 : (size_t)(last - path);
  if (length >= PATH_MAX) return false;
  memcpy(out, path, length);
  out[length] = '\0';
  return true;
}

/* Whether a walk up out of the mount `here` into the mount `above` (the
 * directory `up`), by the `..` of `here`'s root, meets the directory
 * above that root on its own file system, or else no directory there
 * but its file system's root, as /proc/self/mountinfo says: `here` shows
 * its file system's root; or `above` is of the same device and shows,
 * where `here` is mounted, the directory that holds `here`'s root (a bind
 * of /usr/lib64 at /usr/lib64 beneath a bind of /usr at /usr); or `here`
 * shows a directory just beneath its file system's root, at the same name
 * there, in a sandbox's own root ([`own_root_dir`]), as a start binds the
 * host's /usr when it is on the host's root file system. False for any
 * other bind (a directory beneath a tmpfs at /tmp, whose 1777 root is
 * not walked), for an id it does not list and where it cannot be read. */
static bool mount_continues (uint64_t here, uint64_t above, int up) {
  struct mount_line *lines;
  char *text;
  int count = mounts_read(&lines, &text);
  const struct mount_line *inner = NULL, *outer = NULL;
  for (int m = 0; m < count; m++) {
    if (lines[m].id == here) inner = &lines[m];
    if (lines[m].id == above) outer = &lines[m];
  }
  bool continues = false;
  if (inner != NULL && (strcmp(inner->root, "/") == 0 ||
                        (strchr(inner->root + 1, '/') == NULL && strcmp(inner->root, inner->point) == 0 &&
                         own_root_dir(up)))) {
    continues = true;
  } else if (inner != NULL && outer != NULL && strcmp(inner->dev, outer->dev) == 0) {
    char held[PATH_MAX], at[PATH_MAX], shown[PATH_MAX];
    if (path_dir(inner->root, held) && path_dir(inner->point, at) && within_path(at, outer->point)) {
      const char *rest = strcmp(outer->point, "/") == 0 ? at : at + strlen(outer->point);
      if (strcmp(rest, "/") == 0) rest = "";
      int length = snprintf(shown, sizeof shown, "%s%s", strcmp(outer->root, "/") == 0 && rest[0] != '\0' ? "" :
                            outer->root, rest);
      continues = length > 0 && (size_t)length < sizeof shown && strcmp(shown, held) == 0;
    }
  }
  cosmic_free(lines);
  cosmic_free(text);
  return continues;
}

/* Whether the mount `id` shows a file system another user than host root
 * owns ([`options_owned`]). False for an id /proc/self/mountinfo does not
 * list and where it cannot be read. */
static bool mount_owned (uint64_t id) {
  struct mount_line *lines;
  char *text;
  int count = mounts_read(&lines, &text);
  bool owned = false;
  for (int m = 0; m < count; m++) owned = owned || (lines[m].id == id && lines[m].owned);
  cosmic_free(lines);
  cosmic_free(text);
  return owned;
}

/* Whether each directory from `dir` up to / is the system's: its owner
 * [`system_owner`], and no group or other may write it. Where the
 * system's owner is the overflow uid, a user the namespace does not map
 * reads so too: one a sandbox held as nobody (host 65534) to a writable
 * grant may have made a directory and a link there, which no namespace
 * that maps neither tells from root's by its owner. Where that grant lay
 * beneath a directory of nobody's own or one any user writes (/tmp),
 * the walk meets it. The walk also fails where it leaves a bind whose
 * `..` is not the bound directory's own on its file system
 * ([`mount_continues`]): the directories above it there are not walked;
 * and where it meets a file system mounted as another user's
 * ([`mount_owned`]), such as a tmpfs for nobody, unless that is a
 * sandbox's own root ([`own_root_dir`]). Where the kernel gives no mount id (STATX_MNT_ID, Linux 5.8), it fails
 * at the first `..`, so no overflow-owned link is the system's but in /.
 *
 * TODO: a directory the system made for host 65534 in directories only
 * root writes (one root chowned to nobody, NFS all_squash, or a file
 * system mounted uid=65534 where /proc cannot tell), which a sandbox held
 * as nobody may write, reads as the system's, and so does a link it left
 * there; and so does the root of a file system a sandbox's own root
 * binds just beneath, which is not walked. No stat in such a namespace
 * tells host 65534 from root; waits on a way to tell them apart, such as
 * an id-mapped mount of each grant. */
static bool system_ancestry (int dir) {
  struct stat root, at_st;
  if (stat("/", &root) != 0) return false;
  int at = openat(dir, ".", O_PATH | O_DIRECTORY | O_CLOEXEC);
  bool system = false;
  uint64_t told = 0; /* the last mount [`mount_owned`] was asked of */
  for (int depth = 0; at >= 0 && depth < PATH_MAX / 2; depth++) {
    if (fstat(at, &at_st) != 0) break;
    if (at_st.st_dev == root.st_dev && at_st.st_ino == root.st_ino) {
      system = true;
      break;
    }
    if (!system_owner(at_st.st_uid) || (at_st.st_mode & (S_IWGRP | S_IWOTH)) != 0) break;
    uint64_t here = mount_of(at);
    if (here != 0 && here != told && mount_owned(here) && !own_root_dir(at)) break;
    told = here;
    int up = openat(at, "..", O_PATH | O_DIRECTORY | O_CLOEXEC);
    if (up < 0) break;
    uint64_t above = mount_of(up);
    close(at);
    at = up;
    if (here == 0 || above == 0 || (here != above && !mount_continues(here, above, at))) break;
  }
  if (at >= 0) close(at);
  return system;
}

/* Whether the link `st` in the directory `dir` is the system's: root
 * owns it and the directory, which no one else may write ([`system_owner`]),
 * and where that owner is the overflow uid, so does each directory above
 * ([`system_ancestry`]); or the directory is a sandbox's own root
 * ([`own_root_dir`]). Where another may write the directory (/tmp), a
 * link moved or hard-linked there is not. */
static bool system_link (int dir, const struct stat *st) {
  struct stat parent;
  return own_root_dir(dir) ||
         (system_owner(st->st_uid) && fstat(dir, &parent) == 0 && system_owner(parent.st_uid) &&
          (parent.st_mode & (S_IWGRP | S_IWOTH)) == 0 &&
          ((st->st_uid == 0 && parent.st_uid == 0) || system_ancestry(dir)));
}

/* paths[i] opened with O_PATH, or -1 with errno, walked from / (a
 * relative path through the working directory's real path, so it meets
 * the grants above that directory too) a name at a time with
 * O_NOFOLLOW, each step held by its descriptor, so a link swapped in
 * meanwhile is met too. Past another grant's root, a grant is reached
 * through no link that leaves that grant: a program an earlier sandbox
 * held to a writable grant there may have put one, which a later policy
 * cannot know of, and by which a rule or bind would land on what the
 * link names. Grants are met by the file each is ([`cosmic_grant_writers`]),
 * whatever name the walk reaches them by, and by the path each names, the
 * walk's real path, whatever file is there now. So a link met is followed
 * where
 *
 * - it is beneath no grant: on the way to the grants, the policy's own
 *   names (a `..` in its target climbs, a name at a time, beneath no
 *   writer);
 * - or it is beneath a grant that writes nothing and it is the
 *   system's ([`system_link`]: /lib on a merged /usr, /var/run; root's,
 *   the overflow uid's in a namespace that maps no root where each
 *   directory up to / is the system's and the walk up leaves no bind
 *   whose directories above it are not walked ([`mount_continues`]), or
 *   one in a sandbox's own read-only root), whose `..` climbs so too. A
 *   sandbox that held a root program to a writable grant on a directory
 *   only root writes may have put one there: a later policy cannot tell
 *   it from the system's;
 * - or its target has no `..` and, where it is absolute, lies beneath the
 *   innermost grant it is beneath (told in `*above` where one on the way
 *   writes, else -1): the walk of the target is
 *   to pass through that grant's directory, met by the file it is, since
 *   another link on the way may spell its name otherwise. Past it the
 *   walk leaves only through links, each checked again; a second such
 *   absolute link before the first's grant is reached is refused.
 *
 * A link at the name of another grant that writes, beneath no writer, is
 * beneath that grant: that grant's directory was swapped for it since its
 * file was read, or the grant names a link. Its target, relative or
 * absolute, and each link it leads through, may climb and lead anywhere
 * until the walk reaches the file read for that grant, which it must;
 * past that file the rules above hold again. A writer whose file could
 * not be read has none to reach, so such a link is refused.
 *
 * Any other fails with ELOOP; `refused` (room for PATH_MAX, or NULL)
 * names the link, and `*above` the grant it is beneath. A grant is
 * met at its root's file or path, or as the walk enters a mount that
 * shows a directory beneath it ([`grant_mounts`]). A `..` in the
 * path itself fails so too: a policy's clean paths never hold one. A
 * walk of a writer's directory that ends at another than the one read
 * for it ([`cosmic_grant_writers`]) fails with ESTALE: the path was
 * replaced since, and the rule would land elsewhere. Other grants take
 * the file their path names now: a file replaced by a rename (an editor's
 * save) is still the one the policy names.
 * Grants in one directory share their walk to it: `cache`, where not
 * NULL, keeps the directory of the last absolute path walked with no
 * link, and the next grant in that same directory starts there.
 * Where `walked` (room for PATH_MAX) is not NULL it gets the real path the
 * walk reached by its names. That, not what the reached descriptor's
 * /proc name reads after the walk, is where it is: a program a writer
 * held may rename a directory on the way between the two, which would
 * move the name read to one it chose. */
int cosmic_grant_open (const char *const *paths, const struct grant_set *set, int i,
                       int *above, char *walked, char *refused, struct grant_walk *cache) {
  *above = -1;
  if (refused != NULL) refused[0] = '\0';
  char own_walked[PATH_MAX];
  if (walked == NULL) walked = own_walked;
  char rest[2 * PATH_MAX];
  if (snprintf(rest, sizeof rest, "%s", paths[i]) >= (int)sizeof rest) {
    errno = ENAMETOOLONG;
    return -1;
  }
  size_t walked_length = 0;
  /* The innermost grant on the way (`granted`), the directory it is, met
   * by the file, and whether one on the way writes (`held`, for which
   * `*above` tells the innermost). */
  struct grant_way way = { .held = false, .granted = false, .skipped = false, .index = -1 };
  int dir;
  /* The directory a grant is in, as the last walk left it, where this
   * grant is in the same one: grants are many, and most share theirs. */
  const char *last_slash = strrchr(paths[i], '/');
  size_t parent = last_slash != NULL ? (size_t)(last_slash - paths[i]) : 0;
  bool reused = false;
  if (cache != NULL && cache->fd >= 0 && paths[i][0] == '/' && parent > 0 && parent == cache->prefix_length &&
      memcmp(cache->prefix, paths[i], parent) == 0) {
    dir = openat(cache->fd, ".", O_PATH | O_DIRECTORY | O_CLOEXEC);
    if (dir >= 0) {
      reused = true;
      walked_length = cache->walked_length;
      memcpy(walked, cache->walked, walked_length + 1);
      way = cache->way;
      memmove(rest, rest + parent, strlen(rest + parent) + 1);
    }
  }
  /* For a relative path, where the walk is to be the working directory
   * (`anchor`, an offset in `rest`, -1 for none), and the directory that
   * is, met by the file. */
  long anchor = -1;
  struct stat here;
  if (reused) {
    /* Taken from the cache above. */
  } else {
    if (rest[0] != '/') {
      /* A relative path is walked from / through the working directory's
       * real path, so the grants above that directory are met on the way
       * as they are for an absolute one; the walk is to reach the
       * working directory itself there, or another directory renamed
       * onto its name meanwhile would take the grant. A working
       * directory removed, or outside this process's root, has no such
       * path: ENOENT. */
      int cwd_fd = open(".", O_PATH | O_DIRECTORY | O_CLOEXEC);
      if (cwd_fd < 0) return -1;
      int stated = fstat(cwd_fd, &here);
      int number = errno;
      close(cwd_fd);
      if (stated != 0) {
        errno = number;
        return -1;
      }
      char cwd[PATH_MAX];
      if (getcwd(cwd, sizeof cwd) == NULL) return -1;
      if (cwd[0] != '/') {
        errno = ENOENT;
        return -1;
      }
      bool top = cwd[1] == '\0';
      if (snprintf(rest, sizeof rest, "%s/%s", top ? "" : cwd, paths[i]) >= (int)sizeof rest) {
        errno = ENAMETOOLONG;
        return -1;
      }
      anchor = top ? 0 : (long)strlen(cwd);
    }
    dir = open("/", O_PATH | O_DIRECTORY | O_CLOEXEC);
  }
  if (dir < 0) return -1;
  walked[walked_length] = '\0';
  struct stat st;
  if (!reused && fstat(dir, &st) == 0) meet(&way, set, i, &st, walked);
  /* The mount the walk is on, where a mount may show a directory beneath
   * a grant ([`meet_mount`]): it is met as the walk enters it. */
  uint64_t on_mount = set->mount_count > 0 ? mount_of(dir) : 0;
  if (!reused && on_mount != 0) meet_mount(&way, set, i, on_mount);
  /* An absolute link's target is to lie beneath a directory, met by the
   * file it is: `pending` until the walk reaches it, and the link is
   * named in `pending_name` for a refusal. */
  bool pending = false;
  dev_t bound_dev = 0;
  ino_t bound_ino = 0;
  char pending_name[PATH_MAX];
  int pending_index = -1;
  int links = 0;
  /* Whether `rest` holds a loose link's text, whose `..` climbs. */
  bool climbing = false;
  /* Whether `pending` is a link's at a writer's name: until the writer's
   * file is reached its text, and that of each link it leads through,
   * may climb and lead anywhere, since the walk is to reach that file. */
  bool writer_pending = false;
  const char *at = rest;
  while (true) {
    if (anchor >= 0 && links == 0 && at - rest == anchor) {
      anchor = -1;
      if (fstat(dir, &st) != 0 || st.st_dev != here.st_dev || st.st_ino != here.st_ino) {
        close(dir);
        errno = ESTALE;
        return -1;
      }
    }
    while (*at == '/') at++;
    if (pending && fstat(dir, &st) == 0 && st.st_dev == bound_dev && st.st_ino == bound_ino) {
      pending = false;
      /* Past the writer's file its link's text climbs no more. */
      if (writer_pending) climbing = false;
      writer_pending = false;
    }
    if (*at == '\0') {
      if (pending) {
        if (refused != NULL) memcpy(refused, pending_name, strlen(pending_name) + 1);
        *above = pending_index;
        close(dir);
        errno = ELOOP;
        return -1;
      }
      *above = way.held ? way.index : -1;
      if (walked_length == 0) memcpy(walked, "/", 2);
      /* A writer's directory: the one [`cosmic_grant_writers`] read, or it
       * was swapped since and the rule would land on another. */
      const struct grant_file *own = &set->by_index[i];
      if (own->ends && (fstat(dir, &st) != 0 || st.st_dev != own->dev || st.st_ino != own->ino)) {
        close(dir);
        errno = ESTALE;
        return -1;
      }
      return dir;
    }
    size_t length = strcspn(at, "/");
    /* At the last name of the path as given, no link followed: the
     * directory it is in is the next grant's too, often. */
    if (cache != NULL && !reused && links == 0 && at[length] == '\0' && paths[i][0] == '/' && parent > 0 &&
        parent < sizeof cache->prefix && (size_t)(at - rest) == parent + 1) {
      if (cache->fd >= 0) close(cache->fd);
      cache->fd = openat(dir, ".", O_PATH | O_DIRECTORY | O_CLOEXEC);
      cache->prefix_length = parent;
      memcpy(cache->prefix, paths[i], parent);
      cache->walked_length = walked_length;
      memcpy(cache->walked, walked, walked_length);
      cache->walked[walked_length] = '\0';
      cache->way = way;
      /* A way that skipped the caching grant's own file is not the next's. */
      if (way.skipped) {
        close(cache->fd);
        cache->fd = -1;
      }
    }
    char name[NAME_MAX + 1];
    if (length > NAME_MAX) {
      close(dir);
      errno = ENAMETOOLONG;
      return -1;
    }
    memcpy(name, at, length);
    name[length] = '\0';
    at += length;
    if (strcmp(name, ".") == 0) continue;
    if (strcmp(name, "..") == 0) {
      /* Only a loose link's text climbs (`climbing`), beneath no writer:
       * a name at a time, `..` popping a name. */
      if (!climbing || (way.held && !writer_pending)) {
        close(dir);
        errno = ELOOP;
        return -1;
      }
      int up = openat(dir, "..", O_PATH | O_DIRECTORY | O_CLOEXEC);
      if (up < 0) {
        int number = errno;
        close(dir);
        errno = number;
        return -1;
      }
      close(dir);
      dir = up;
      if (set->mount_count > 0) on_mount = mount_of(dir);
      while (walked_length > 0 && walked[walked_length - 1] != '/') walked_length--;
      if (walked_length > 0) walked_length--;
      walked[walked_length] = '\0';
      continue;
    }
    int next = openat(dir, name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
    int number = next < 0 ? (errno != 0 ? errno : EIO) : fstat(next, &st) != 0 ? errno : 0;
    if (number != 0) {
      if (next >= 0) close(next);
      close(dir);
      errno = number;
      return -1;
    }
    if (S_ISLNK(st.st_mode)) {
      char target[PATH_MAX];
      ssize_t got = readlinkat(next, "", target, sizeof target - 1);
      int read_error = got < 0 ? errno : EIO;
      close(next);
      if (got <= 0) {
        close(dir);
        errno = read_error;
        return -1;
      }
      target[got] = '\0';
      bool absolute = target[0] == '/';
      char link_name[PATH_MAX];
      if (snprintf(link_name, sizeof link_name, "%s/%s", walked_length == 0 ? "" : walked, name) >=
          (int)sizeof link_name) {
        close(dir);
        errno = ENAMETOOLONG;
        return -1;
      }
      /* A link at the name of a grant that writes, beneath no other: that
       * grant's directory was swapped for it since [`cosmic_grant_writers`]
       * read its file, or the grant names a link. The walk is beneath
       * that grant, and its target is to lead to the file read for it. */
      int writer = way.held || pending ? -1 : named_writer(set, i, link_name);
      if (writer >= 0) {
        way.held = true;
        way.granted = true;
        way.index = writer;
        way.dev = set->by_index[writer].known ? set->by_index[writer].dev : 0;
        way.ino = set->by_index[writer].known ? set->by_index[writer].ino : 0;
      }
      /* Loose: a link on the way to the grants, beneath none, or the
       * system's beneath a grant that writes nothing. */
      bool loose = writer_pending || (!way.held && (!way.granted || system_link(dir, &st)));
      bool inside = loose || writer >= 0 || !climbs(target);
      bool second = false;
      if (inside && (absolute || writer >= 0) && !loose) {
        /* Its target is to lie beneath the grant the link is beneath:
         * met by the file it is, not by its name, which another link on
         * the way may spell otherwise. One such link at a time: a second
         * before the first's grant is reached is refused. */
        if (pending) {
          inside = false;
          second = true;
        } else {
          bound_dev = way.dev;
          bound_ino = way.ino;
          pending = true;
          pending_index = way.index;
          writer_pending = writer >= 0;
          memcpy(pending_name, link_name, strlen(link_name) + 1);
        }
      }
      char joined[2 * PATH_MAX];
      if (!inside || ++links > 40 ||
          snprintf(joined, sizeof joined, "%s/%s", target, at) >= (int)sizeof joined) {
        /* Named only where the rule refuses it: a loop is a loop. */
        /* A second link before the first's grant is reached: the first's
         * target leads out of its grant. */
        if (refused != NULL && !inside)
          memcpy(refused, second ? pending_name : link_name, strlen(second ? pending_name : link_name) + 1);
        *above = second ? pending_index : way.index;
        close(dir);
        errno = ELOOP;
        return -1;
      }
      memcpy(rest, joined, strlen(joined) + 1);
      at = rest;
      if (absolute) {
        /* From / again, and from no grant: those on the way are met again. */
        close(dir);
        dir = open("/", O_PATH | O_DIRECTORY | O_CLOEXEC);
        if (dir < 0) return -1;
        walked_length = 0;
        walked[0] = '\0';
        way = (struct grant_way){ .held = false, .granted = false, .skipped = false, .index = -1 };
        if (fstat(dir, &st) == 0) meet(&way, set, i, &st, walked);
        if (set->mount_count > 0) {
          on_mount = mount_of(dir);
          if (on_mount != 0) meet_mount(&way, set, i, on_mount);
        }
      }
      climbing = loose || writer_pending;
      continue;
    }
    close(dir);
    if (walked_length + 1 + length >= PATH_MAX) {
      close(next);
      errno = ENAMETOOLONG;
      return -1;
    }
    walked[walked_length++] = '/';
    memcpy(walked + walked_length, name, length + 1);
    walked_length += length;
    dir = next;
    meet(&way, set, i, &st, walked);
    if (set->mount_count > 0) {
      uint64_t id = mount_of(dir);
      if (id != on_mount) meet_mount(&way, set, i, id);
      on_mount = id;
    }
  }
}

/* A Landlock ruleset holding a child to `count` grants, as a descriptor,
 * or -1 with the errno in `error` and what to tell the caller in
 * `message`, which names the path or the remedy. `held` is what the
 * ruleset holds that the promises filter relies on (core/promises.h's
 * COSMIC_HELD_ bits): truncation (ABI 3), the signal scope (ABI 6),
 * and, where `unix_bound` (a root of the child's own that shows only its
 * grants) and `offline` (a network namespace of its own) too, that a unix
 * socket file is reached only by a `u` grant (ABI 9), or, below it, that
 * the root shows no socket file at all (`unix_tmp`,
 * [`root_shows_no_socket`]).
 *
 * The ruleset handles every filesystem right the kernel's ABI knows, up
 * to ABI 10 ([`grants_handled`]), so what no grant gives is refused: EACCES, and EXDEV for a rename or link
 * between grants that REFER does not allow. Beyond the filesystem it
 * scopes the child where the kernel can: no abstract unix socket and no
 * signal reaches a process outside its domain (ABI 6), and TCP (ABI 4)
 * and UDP (ABI 10) are handled with no rule, so a bind, a connect or a
 * send to an address is refused ([`grants_net_handled`]) --
 * unless `inet`, a child in a network namespace of its own with a
 * loopback it is to use, whose namespace is the hold instead.
 * Below those ABIs the ruleset holds what the kernel's does, and the
 * start does not fail for the rest, except a `u` grant, whose right
 * (ABI 9) nothing else stands in for -- unless `unix_bound`, where the
 * socket is bound into a root of the child's own, which holds no other.
 * Below ABI 3 the promises filter holds truncation instead, refusing
 * what an open's write right does not hold (COSMIC_HELD_TRUNCATE).
 * A policy that asks to be held whole (`setup.whole`) is refused instead
 * where a socket handed in is one of those the ABI leaves unheld
 * ([`cosmic_whole_descriptor`]): the filter stands in for the rest.
 *
 * Each path is opened once, followed through links, with O_PATH, and its
 * rule is added from that descriptor, so the rule is on the file the
 * path named at that moment and a link swapped in later changes nothing.
 * Beneath a grant that gives `c` no link leaving it is followed
 * ([`cosmic_grant_open`]): the start fails, since a program that grant held may
 * have planted it. One that gives `w` alone makes no link.
 * A path that cannot be opened fails the start. A file takes only the
 * rights Landlock allows on one (a directory-only right is EINVAL
 * there); a grant whose letters leave nothing for a file -- `c` on one
 * -- adds no rule.
 *
 * Built here, in the parent, not in the child: the child shares this
 * process's memory (clone with CLONE_VM) and tells the parent only an
 * errno, so a path that does not exist could not be named from it, and
 * an unveiled child resolves paths in a root of its own. It is handed
 * on as the plan's `confine`, restricted by the child in
 * `run_program` (core/sandbox_root.c) before the promises filter, which follows it.
 *
 * Where `targets` is not NULL, PATH_MAX bytes a grant, each grant's
 * target is written there: the path of its descriptor, read from
 * /proc/self/fd, which is what the rule is on, or "" where it cannot be
 * read; beneath a writable grant, the name the walk reached it by
 * ([`cosmic_grant_open`]). `spawn` returns those that differ from their names, and
 * [`cosmic.child`]'s policy start puts them on the Handle (`resolved`). */
int grants_ruleset (const char *const *paths, const unsigned *letters, char *targets, int count,
                    int inet, int unix_bound, int offline, int unix_tmp, char *message,
                    size_t room, int *error, unsigned *held) {
  *held = 0;
  long abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
  if (abi < 1) {
    *error = abi < 0 ? errno : ENOSYS;
    snprintf(message, room,
             "Landlock is not available here (%s): the kernel needs CONFIG_SECURITY_LANDLOCK and "
             "\"landlock\" among its lsm= boot parameter, and a container's seccomp profile must "
             "allow landlock_create_ruleset",
             cosmic_errno_describe(*error, NULL));
    return -1;
  }
  for (int i = 0; i < count; i++) {
    if ((letters[i] & GRANT_UNIX) && abi < LANDLOCK_ABI_RESOLVE_UNIX && !unix_bound) {
      *error = EOPNOTSUPP;
      snprintf(message, room,
               "Landlock ABI %d is needed for a `u` grant (%s); this kernel gives %ld: run a "
               "kernel that does, or give no grant to a unix socket by path",
               LANDLOCK_ABI_RESOLVE_UNIX, paths[i], abi);
      return -1;
    }
  }
  struct grants_attr attr;
  memset(&attr, 0, sizeof attr);
  attr.handled_access_fs = grants_handled(abi);
  size_t size = sizeof attr.handled_access_fs;
  if (abi >= 4 && !inet) {
    attr.handled_access_net = grants_net_handled(abi);
    size = offsetof(struct grants_attr, handled_access_net) + sizeof attr.handled_access_net;
  }
  if (abi >= 6) {
    attr.scoped = LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET | LANDLOCK_SCOPE_SIGNAL;
    size = offsetof(struct grants_attr, scoped) + sizeof attr.scoped;
  }
  if ((attr.scoped & LANDLOCK_SCOPE_SIGNAL) != 0) *held |= COSMIC_HELD_SIGNALS;
  if ((attr.handled_access_fs & LANDLOCK_ACCESS_FS_TRUNCATE) != 0) *held |= COSMIC_HELD_TRUNCATE;
  /* socket(AF_UNIX) is let through (COSMIC_HELD_UNIX) where nothing the process
   * can reach by a path is a socket it was not given. Two holds do it:
   *
   * - From ABI 9, Landlock refuses a connect to a socket file no `u` grant
   *   names, whatever the root shows ([`grants_handled`]).
   * - Below it, nothing does: Landlock does not govern a connect to a
   *   pathname socket, which asks only write permission on the file, so
   *   a read-only bind does not stop it, and a network namespace does not
   *   scope pathname sockets. The root alone holds, where it shows no
   *   socket file but the ones the process makes itself (`unix_tmp`: no
   *   directory bound, no socket file bound, no descriptor handed that
   *   opens either): its own tmpfs holds only what the process made, since
   *   a mount that lives in the child's mount namespace alone is one no
   *   host process can put a socket in by any name it can reach; a file
   *   bound shows that file alone; its procfs is its pid namespace's, so
   *   /proc/N/root is the sandbox's own root, and /proc/self/fd/N its own
   *   descriptors. Its mounts are private (core/sandbox_root.c's `build_root`), and the host's
   *   is detached from it, or beneath it (core/sandbox_root.c's
   *   `enter_root`), which no process the sandbox has
   *   keeps open: a descriptor handed is checked (above), the rest are
   *   closed.
   *
   * Both need `unix_bound` (a root of its own, not the host's:
   * unveiling, not `proc` alone) and `offline`, a network namespace of its
   * own, which holds the abstract sockets (below ABI 6 nothing else does:
   * an abstract name is the network namespace's, so a host client's is not
   * there to connect to, nor does one the process binds reach a host
   * client; from ABI 6 Landlock's scope refuses them too). The bit is set
   * only from what this start has made and checked, never from what the
   * caller says: `unix_tmp` is read from the descriptors and paths the
   * start holds, and the child enforces it, failing the start where a
   * path it binds is a directory or a socket by the time it does
   * (core/sandbox_root.c's `build_root`).
   * Left out, below ABI 9: a directory of the host bound into the root,
   * which may hold a socket a host service put there (and a `u` grant
   * beside one, which [`cosmic.child`] refuses).
   * TODO: let a root that binds a directory of the host make a unix socket
   * without a `u` grant below Landlock ABI 9, once the kernels the suite
   * runs on give ABI 9: below it nothing tells one socket file of a
   * bound directory from another, so a
   * program that connected to one a host service put there would reach it. */
  if (unix_bound && offline && (abi >= LANDLOCK_ABI_RESOLVE_UNIX || unix_tmp))
    *held |= COSMIC_HELD_UNIX;
  long made = syscall(SYS_landlock_create_ruleset, &attr, size, 0);
  if (made < 0) {
    *error = errno;
    snprintf(message, room, "landlock_create_ruleset: %s", cosmic_errno_describe(*error, NULL));
    return -1;
  }
  int ruleset = (int)made;
  struct grant_writer *writers = cosmic_malloc(2 * (size_t)(count > 0 ? count : 1) * sizeof *writers);
  if (writers == NULL) {
    close(ruleset);
    *error = ENOMEM;
    snprintf(message, room, "no memory for the grants");
    return -1;
  }
  struct grant_set set;
  if (cosmic_grant_writers(paths, letters, GRANT_CREATE, GRANT_CREATE, count, writers, &set) != 0) {
    cosmic_free(writers);
    close(ruleset);
    *error = ENOMEM;
    snprintf(message, room, "no memory for the grants");
    return -1;
  }
  struct grant_walk cache = { .fd = -1 };
  for (int i = 0; i < count; i++) {
    int above;
    char *target = targets != NULL ? targets + (size_t)i * PATH_MAX : NULL;
    char refused[PATH_MAX];
    /* The walk gives the name it reached the file by. */
    int fd = cosmic_grant_open(paths, &set, i, &above, target, refused, &cache);
    struct stat st;
    int number = 0;
    if (fd < 0 || fstat(fd, &st) != 0) {
      number = errno;
    } else {
      uint64_t rights = grant_rights(letters[i], abi);
      if (!S_ISDIR(st.st_mode)) rights &= LANDLOCK_FILE_ACCESS | LANDLOCK_ACCESS_FS_RESOLVE_UNIX;
      struct landlock_path_beneath_attr beneath = { .allowed_access = rights, .parent_fd = fd };
      if (rights != 0 &&
          syscall(SYS_landlock_add_rule, ruleset, LANDLOCK_RULE_PATH_BENEATH, &beneath, 0) != 0)
        number = errno;
    }
    if (fd >= 0) close(fd);
    if (number != 0) {
      if (cache.fd >= 0) close(cache.fd);
      close(ruleset);
      *error = number;
      if (number == ELOOP && above >= 0 && refused[0] != '\0' && grant_named(&set, above, refused))
        snprintf(message, room,
                 "grant %s: reached through link %s, at the name of grant %s, which gives c, and the link "
                 "does not lead to the directory that grant was read as: a program may have swapped it "
                 "in since; grant the real path, or start again once nothing renames it",
                 paths[i], refused, paths[above]);
      else if (number == ELOOP && above >= 0 && refused[0] != '\0' && (letters[above] & GRANT_CREATE) != 0)
        snprintf(message, room,
                 "grant %s: reached through link %s, beneath grant %s, which gives c, so a program "
                 "held to it may have put the link there; grant the real path",
                 paths[i], refused, paths[above]);
      else if (number == ELOOP && above >= 0 && refused[0] != '\0')
        snprintf(message, room,
                 "grant %s: reached through link %s, which leads out of grant %s and is not known to be the system's "
                 "(root's, in a directory only root writes, beneath no grant of c), so a program an earlier sandbox held may have "
                 "put it there; grant the real path",
                 paths[i], refused, paths[above]);
      else if (number == ESTALE)
        snprintf(message, room,
                 "grant %s: its directory was replaced while the restriction was made (%s), so its "
                 "rule would land on another; restrict again once nothing renames it",
                 paths[i], cosmic_errno_describe(number, NULL));
      else
        snprintf(message, room, "grant %s: %s", paths[i], cosmic_errno_describe(number, NULL));
      cosmic_grant_set_free(&set);
      cosmic_free(writers);
      return -1;
    }
  }
  if (cache.fd >= 0) close(cache.fd);
  cosmic_grant_set_free(&set);
  cosmic_free(writers);
  return ruleset;
}

/* The layer a cosmic child's core applies to itself at boot: the grants
 * `text` names (COSMIC_SANDBOX_LAYER, which [`cosmic.child`]'s start of a
 * policy's cosmic program sets), each "<letters> <length>:<path>\n", as a
 * Landlock ruleset, and the no-x filter (core/promises.c's `cosmic_no_x_apply`) where no
 * grant has `x`. The start held the child to the policy and its start
 * files, the core's own `rx` among them; this second layer is the policy
 * alone, so the kernel, which holds the process to both, holds it to the
 * policy: a policy with no `x` runs no program, this core included.
 * It handles every filesystem right the ABI has and no network or scope:
 * the start's layer holds those, and a scope here would cut the child off
 * from what the start set up beside it. Run before any module loads, on
 * one thread, with no_new_privs set by the start (set again here). 0, or
 * an errno with why in `message`. */
int cosmic_boot_layer_apply (const char *text, char *message, size_t room) {
  message[0] = '\0';
  size_t length = strlen(text);
  /* The grants end each with a newline: no more than that many, in arrays
   * made with the copy of the text, which `block` frees. */
  size_t most = 1;
  for (const char *at_newline = text; (at_newline = strchr(at_newline, '\n')) != NULL; at_newline++) most++;
  size_t header = most * (sizeof(char *) + sizeof(unsigned));
  char *block = cosmic_malloc(header + length + 1);
  if (block == NULL) {
    snprintf(message, room, "no memory for the grants");
    return ENOMEM;
  }
  const char **paths = (const char **)block;
  unsigned *letters = (unsigned *)(paths + most);
  char *copy = block + header;
  memcpy(copy, text, length + 1);
  int count = 0;
  bool runs = false;
  char *at = copy;
  static const char order[] = "rwxcu";
  while (*at != '\0') {
    if (count >= GRANT_MAX) {
      cosmic_free(block);
      snprintf(message, room, "more than %d grants", GRANT_MAX);
      return E2BIG;
    }
    unsigned held = 0;
    while (*at != '\0' && *at != ' ') {
      const char *letter = strchr(order, *at);
      if (letter == NULL) break;
      held |= 1u << (letter - order);
      at++;
    }
    char *end = NULL;
    unsigned long long size = 0;
    if (*at == ' ') {
      errno = 0;
      size = strtoull(at + 1, &end, 10);
      if (errno != 0) end = NULL;
    }
    if (held == 0 || end == NULL || end == at + 1 || *end != ':' || size == 0 ||
        size > (unsigned long long)(copy + length - (end + 1)) || end[1 + size] != '\n') {
      cosmic_free(block);
      snprintf(message, room, "grant %d is not \"<letters> <length>:<path>\" and a newline",
               count + 1);
      return EINVAL;
    }
    char *path = end + 1;
    path[size] = '\0';
    paths[count] = path;
    letters[count] = held;
    if (held & GRANT_EXECUTE) runs = true;
    count++;
    at = path + size + 1;
  }
  long abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
  if (abi < 1) {
    int number = abi < 0 ? errno : ENOSYS;
    cosmic_free(block);
    snprintf(message, room, "Landlock is not available here (%s)",
             cosmic_errno_describe(number, NULL));
    return number;
  }
  struct grants_attr attr;
  memset(&attr, 0, sizeof attr);
  attr.handled_access_fs = grants_handled(abi);
  long made = syscall(SYS_landlock_create_ruleset, &attr, sizeof attr.handled_access_fs, 0);
  if (made < 0) {
    int number = errno;
    cosmic_free(block);
    snprintf(message, room, "landlock_create_ruleset: %s", cosmic_errno_describe(number, NULL));
    return number;
  }
  int ruleset = (int)made;
  struct grant_writer *writers = cosmic_malloc(2 * (size_t)(count > 0 ? count : 1) * sizeof *writers);
  if (writers == NULL) {
    close(ruleset);
    cosmic_free(block);
    snprintf(message, room, "no memory for the grants");
    return ENOMEM;
  }
  struct grant_set set;
  if (cosmic_grant_writers(paths, letters, GRANT_CREATE, GRANT_CREATE, count, writers, &set) != 0) {
    cosmic_free(writers);
    close(ruleset);
    cosmic_free(block);
    snprintf(message, room, "no memory for the grants");
    return ENOMEM;
  }
  struct grant_walk cache = { .fd = -1 };
  for (int i = 0; i < count; i++) {
    int above;
    int fd = cosmic_grant_open(paths, &set, i, &above, NULL, NULL, &cache);
    struct stat st;
    int number = 0;
    if (fd < 0 || fstat(fd, &st) != 0) {
      number = errno;
      /* A grant the child cannot open (gone or replaced since the start, or beneath a
       * directory its user cannot search) gives it nothing to reach, and a
       * rule left out only narrows, so it is skipped. */
      if (number == ENOENT || number == EACCES || number == ELOOP || number == ENOTDIR || number == ESTALE) number = 0;
    } else {
      uint64_t rights = grant_rights(letters[i], abi);
      if (!S_ISDIR(st.st_mode)) rights &= LANDLOCK_FILE_ACCESS | LANDLOCK_ACCESS_FS_RESOLVE_UNIX;
      struct landlock_path_beneath_attr beneath = { .allowed_access = rights, .parent_fd = fd };
      if (rights != 0 &&
          syscall(SYS_landlock_add_rule, ruleset, LANDLOCK_RULE_PATH_BENEATH, &beneath, 0) != 0)
        number = errno;
    }
    if (fd >= 0) close(fd);
    if (number != 0) {
      if (cache.fd >= 0) close(cache.fd);
      close(ruleset);
      snprintf(message, room, "grant %s: %s", paths[i], cosmic_errno_describe(number, NULL));
      cosmic_grant_set_free(&set);
      cosmic_free(writers);
      cosmic_free(block);
      return number;
    }
  }
  if (cache.fd >= 0) close(cache.fd);
  cosmic_grant_set_free(&set);
  cosmic_free(writers);
  cosmic_free(block);
  int failure = 0;
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) failure = errno;
  if (!failure && syscall(SYS_landlock_restrict_self, ruleset, 0) != 0) failure = errno;
  close(ruleset);
  if (failure) {
    snprintf(message, room, "landlock_restrict_self: %s", cosmic_errno_describe(failure, NULL));
    return failure;
  }
  /* Where no filter is built for this architecture (ENOSYS), Landlock's
   * EXECUTE, which no rule grants, still refuses every execve of a file. */
  if (!runs) {
    failure = cosmic_no_x_apply();
    if (failure == ENOSYS) failure = 0;
    if (failure) {
      snprintf(message, room, "exec filter: %s", cosmic_errno_describe(failure, NULL));
      return failure;
    }
  }
  return 0;
}

#endif

/* The promises the list at stack index `list` names, as COSMIC_PROMISE_
 * bits: a name that is none is an error of argument `arg`, whose message
 * starts with `field`, the option's name. */
unsigned read_promises (lua_State *L, int list, int arg, const char *field) {
  unsigned bits = 0;
  lua_Integer promised = (lua_Integer)lua_rawlen(L, list);
  for (lua_Integer i = 1; i <= promised; i++) {
    lua_rawgeti(L, list, i);
    unsigned bit = lua_type(L, -1) == LUA_TSTRING ? cosmic_promise_named(lua_tostring(L, -1)) : 0;
    if (bit == 0)
      luaL_argerror(L, arg, lua_pushfstring(L, "%s: a promise is \"fork\", \"jit\", \"fattr\", \"nest\" or "
                                               "\"setid\"", field));
    bits |= bit;
    lua_pop(L, 1);
  }
  return bits;
}

/* The resources `spawn`'s `rlimits` names, by the key it takes. */
static const struct {
  const char *name;
  int resource;
} RLIMIT_NAMES[SPAWN_RLIMIT_MAX] = {
  { "nofile", RLIMIT_NOFILE }, { "fsize", RLIMIT_FSIZE }, { "cpu", RLIMIT_CPU },
  { "core", RLIMIT_CORE }, { "nproc", RLIMIT_NPROC },
};

/* The limits the table at stack index `table` names, by `RLIMIT_NAMES`,
 * into `into`, which holds SPAWN_RLIMIT_MAX: how many. A refusal is an
 * error of argument `arg` that starts with `field`. */
int read_rlimits (lua_State *L, int table, int arg, const char *field, struct spawn_rlimit *into) {
  int count = 0;
  lua_pushnil(L);
  while (lua_next(L, table) != 0) {
    const char *name = lua_type(L, -2) == LUA_TSTRING ? lua_tostring(L, -2) : "";
    int resource = -1;
    for (size_t n = 0; n < sizeof RLIMIT_NAMES / sizeof RLIMIT_NAMES[0]; n++) {
      if (strcmp(name, RLIMIT_NAMES[n].name) == 0) resource = RLIMIT_NAMES[n].resource;
    }
    if (resource < 0)
      luaL_argerror(L, arg, lua_pushfstring(L, "%s: an rlimit is \"nofile\", \"fsize\", \"cpu\", \"core\" or "
                                               "\"nproc\"", field));
    if (!lua_isinteger(L, -1))
      luaL_argerror(L, arg, lua_pushfstring(L, "%s: an rlimit is an integer", field));
    into[count].resource = resource;
    if (lua_tointeger(L, -1) < 0)
      luaL_argerror(L, arg, lua_pushfstring(L, "%s: an rlimit is not negative", field));
    into[count].value = check_limit(L, -1);
    count++;
    lua_pop(L, 1);
  }
  return count;
}

/* The grants the list at stack index `list` holds, as paths and letter
 * sets, into arrays of room for as many as the list holds, up to GRANT_MAX: how many. The strings stay alive in the
 * list, which the caller keeps on the stack. A refusal is an error of
 * argument `arg` that starts with `field`. */
int read_grants (lua_State *L, int list, int arg, const char *field, const char **paths,
                 unsigned *letters) {
  int count = 0;
  lua_Integer granted_count = (lua_Integer)lua_rawlen(L, list);
  for (lua_Integer i = 1; i <= granted_count; i++) {
    if (count >= GRANT_MAX) luaL_argerror(L, arg, lua_pushfstring(L, "%s: too many grants", field));
    lua_rawgeti(L, list, i);
    if (!lua_istable(L, -1))
      luaL_argerror(L, arg, lua_pushfstring(L, "%s: a grant is a table of path and access", field));
    lua_pushliteral(L, "path");
    lua_rawget(L, -2);
    const char *grant_path = plain_field(L, -1, arg, field, "a grant's path");
    if (grant_path[0] == '\0')
      luaL_argerror(L, arg, lua_pushfstring(L, "%s: a grant's path is empty", field));
    lua_pushliteral(L, "access");
    lua_rawget(L, -3);
    const char *access = plain_field(L, -1, arg, field, "a grant's access");
    static const char order[] = "rwxcu";
    unsigned held = 0;
    for (const char *c = access; *c != '\0'; c++) {
      const char *at = strchr(order, *c);
      if (at == NULL)
        luaL_argerror(L, arg, lua_pushfstring(L, "%s: a grant's access is letters of \"rwxcu\"", field));
      else held |= 1u << (at - order);
    }
    if (held == 0)
      luaL_argerror(L, arg, lua_pushfstring(L, "%s: a grant's access names no letter of \"rwxcu\"", field));
    paths[count] = grant_path;
    letters[count] = held;
    count++;
    lua_pop(L, 3);
  }
  return count;
}

/* The most descriptors `restrict_self` is told to keep. */
#define RESTRICT_KEEP_MAX 256

/* What lowering `resource`'s limits to at most `value`, soft and hard,
 * needs, never raising either: `target` is the limits as they are to be,
 * and `changes` whether that differs from what they are. 0, or the errno
 * of reading them. Planned before anything is changed, so a restriction
 * that fails later has set no limit. */
static int plan_limit (int resource, rlim_t value, struct rlimit *target, bool *changes) {
  struct rlimit limits;
  if (getrlimit(resource, &limits) != 0) return errno;
  *target = limits;
  if (target->rlim_cur > value) target->rlim_cur = value;
  if (target->rlim_max > value) target->rlim_max = value;
  *changes = target->rlim_cur != limits.rlim_cur || target->rlim_max != limits.rlim_max;
  return 0;
}

/* Returns `restrict_self`'s refusal: false, `what` formatted, and `number`. */
static int restrict_refused (lua_State *L, int number, const char *format, ...)
    __attribute__((format(printf, 3, 4)));
static int restrict_refused (lua_State *L, int number, const char *format, ...) {
  char message[PATH_MAX + 256];
  va_list arguments;
  va_start(arguments, format);
  vsnprintf(message, sizeof message, format, arguments);
  va_end(arguments);
  lua_pushboolean(L, 0);
  lua_pushstring(L, message);
  lua_pushinteger(L, number);
  return 3;
}

#if defined(__linux__)

/* The directories and file of this process's /proc a restriction reads,
 * held open from the first one: once Landlock holds the process, a path
 * of /proc is refused it, and a restriction made again must still count
 * the threads, descriptors and children it holds to. They are opened
 * before anything is restricted and read through descriptors, which
 * Landlock checks at open only. `inspected_by` is the process they
 * were opened by. Close-on-exec
 * and never listed as a descriptor the program holds
 * ([`unaccounted_descriptor`]). */
static struct {
  int tasks;
  int descriptors;
  int children;
  /* What each descriptor named when it was opened, to tell it from a
   * file the program closed it for and opened in its number. */
  struct stat identity[3];
} inspected = { -1, -1, -1, { { 0 } } };

pid_t inspected_by = 0;

static void inspected_close (void) {
  if (inspected.tasks >= 0) close(inspected.tasks);
  if (inspected.descriptors >= 0) close(inspected.descriptors);
  if (inspected.children >= 0) close(inspected.children);
  inspected.tasks = inspected.descriptors = inspected.children = -1;
}

/* Whether `fd` still names what `before` recorded: the same file, of the
 * kind a /proc entry is (a directory, or for the children list a regular
 * file) on a procfs, which a file the program put in its number is not. */
static bool inspected_same (int fd, const struct stat *before, bool directory) {
  struct stat now;
  struct statfs system;
  if (fd < 0 || fstat(fd, &now) != 0 || fstatfs(fd, &system) != 0) return false;
  return now.st_dev == before->st_dev && now.st_ino == before->st_ino &&
         (S_ISDIR(now.st_mode) != 0) == directory && (unsigned long)system.f_type == 0x9fa0UL; /* PROC_SUPER_MAGIC */
}

/* Gives up a handle the program replaced, without closing it: the number
 * is the program's now, and the scan of its descriptors counts it. */
static void inspected_forget (int *fd, const struct stat *before, bool directory) {
  if (!inspected_same(*fd, before, directory)) *fd = -1;
}

/* Has the /proc entries to read for this process, as `inspected`: 0, or the
 * errno, with `what` naming the one that could not be opened. A handle the
 * program closed and put another file in the place of is let go and made
 * again, which fails once Landlock holds the process: the restriction then
 * fails closed rather than trust it. A copy a fork gave is let go so too
 * before the rest are closed, so a file the program put in its number --
 * one it names in fds, as a restriction asks -- stays open. */
static int inspected_open (const char **what) {
  pid_t self = getpid();
  inspected_forget(&inspected.tasks, &inspected.identity[0], true);
  inspected_forget(&inspected.descriptors, &inspected.identity[1], true);
  inspected_forget(&inspected.children, &inspected.identity[2], false);
  if (inspected_by == self && inspected.tasks >= 0 && inspected.descriptors >= 0 &&
      inspected.children >= 0)
    return 0;
  /* What is left of the three still names what it did. */
  inspected_close();
  inspected_by = self;
  *what = "/proc/self/task";
  inspected.tasks = open(*what, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (inspected.tasks >= 0) {
    *what = "/proc/self/fd";
    inspected.descriptors = open(*what, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  }
  if (inspected.descriptors >= 0) {
    *what = "/proc/thread-self/children";
    inspected.children = open(*what, O_RDONLY | O_CLOEXEC);
  }
  int failure = 0;
  if (inspected.children < 0) failure = errno;
  else if (fstat(inspected.tasks, &inspected.identity[0]) != 0 ||
           fstat(inspected.descriptors, &inspected.identity[1]) != 0 ||
           fstat(inspected.children, &inspected.identity[2]) != 0)
    failure = errno;
  if (failure == 0) return 0;
  inspected_close();
  return failure;
}

/* A stream over the directory `directory`, held open, read from its
 * start: its own descriptor is a duplicate, which `closedir` closes. */
static DIR *inspected_listing (int directory) {
  int copy = fcntl(directory, F_DUPFD_CLOEXEC, 3);
  if (copy < 0) return NULL;
  DIR *listing = fdopendir(copy);
  if (listing == NULL) {
    close(copy);
    return NULL;
  }
  rewinddir(listing);
  return listing;
}

/* How many threads this process has, counted from /proc/self/task, or -1
 * with the errno that refused it. A restriction binds the thread that makes
 * it and the threads it starts afterwards, not the ones already running. */
static int thread_count (int *error) {
  DIR *tasks = inspected_listing(inspected.tasks);
  if (tasks == NULL) {
    *error = errno;
    return -1;
  }
  int count = 0;
  struct dirent *entry;
  while ((entry = readdir(tasks)) != NULL) {
    if (entry->d_name[0] >= '0' && entry->d_name[0] <= '9') count++;
  }
  closedir(tasks);
  return count;
}

/* The pid of a child of this thread not yet reaped, or 0 for none, or -1
 * with the errno in `error` where the list cannot be read. The list is
 * read from its start, and its first number is all that is asked. */
static long first_child (int *error) {
  char text[32];
  ssize_t got;
  COSMIC_RETRY(got, pread(inspected.children, text, sizeof text - 1, 0));
  if (got < 0) {
    *error = errno;
    return -1;
  }
  text[got] = '\0';
  char *end;
  long pid = strtol(text, &end, 10);
  return end == text ? 0 : pid;
}

/* The first descriptor above 2 that is open, is not one of the `kept`
 * the caller names and is not one the runtime keeps itself
 * (`cosmic_store_holds_descriptor`, `cosmic_profile_holds_descriptor`
 * and `inspected`), or -1 for none; -2
 * with the errno in `error` where it cannot be listed. The stream's own
 * descriptor is not counted. */
static int unaccounted_descriptor (lua_State *L, const int *kept, int kept_count, int *error) {
  DIR *open_files = inspected_listing(inspected.descriptors);
  if (open_files == NULL) {
    *error = errno;
    return -2;
  }
  int own = dirfd(open_files);
  int found = -1;
  struct dirent *entry;
  while ((entry = readdir(open_files)) != NULL) {
    if (entry->d_name[0] < '0' || entry->d_name[0] > '9') continue;
    long number = strtol(entry->d_name, NULL, 10);
    if (number <= 2 || number > INT_MAX || number == own || number == inspected.tasks ||
        number == inspected.descriptors || number == inspected.children)
      continue;
    bool accounted = false;
    for (int i = 0; i < kept_count; i++) accounted = accounted || kept[i] == number;
    if (accounted || cosmic_store_holds_descriptor(L, (int)number) ||
        cosmic_profile_holds_descriptor((int)number))
      continue;
    if (found < 0 || number < found) found = (int)number;
  }
  closedir(open_files);
  return found;
}

#endif

#if defined(__APPLE__)
/* The pid of a child of this process not yet reaped (libproc lists a
 * zombie among them), or 0 for none, or -1 with the errno in `error` where
 * they cannot be listed. Only the first is asked. */
static pid_t darwin_first_child (int *error) {
  pid_t pids[16];
  int count = proc_listchildpids(getpid(), pids, (int)sizeof pids);
  if (count < 0) {
    *error = errno;
    return -1;
  }
  return count > 0 ? pids[0] : 0;
}

/* The first descriptor above 2 that is open, is not one of the `kept` the
 * caller names and is not one the runtime keeps itself
 * (`cosmic_store_holds_descriptor`, core/store.c; its profile, core/profile.c), or -1 for none; -2 with the errno in
 * `error` where they cannot be listed. libproc lists them, into a buffer a
 * guard on the stack holds, since the store's check calls into Lua; the
 * list is asked again, a few times, while it fills the room it is given. */
static int darwin_unaccounted_descriptor (lua_State *L, const int *kept, int kept_count,
                                          int *error) {
  struct cosmic_guard *guard = cosmic_guard_push(L, cosmic_free);
  pid_t self = getpid();
  for (int tries = 0; tries < 4; tries++) {
    int estimate = proc_pidinfo(self, PROC_PIDLISTFDS, 0, NULL, 0);
    if (estimate < 0) {
      *error = errno;
      return -2;
    }
    size_t room = (size_t)estimate + 32 * sizeof(struct proc_fdinfo);
    if (room > INT_MAX) room = INT_MAX;
    void *buffer = cosmic_realloc(guard->resource, room);
    if (buffer == NULL) {
      *error = ENOMEM;
      return -2;
    }
    guard->resource = buffer;
    int got = proc_pidinfo(self, PROC_PIDLISTFDS, 0, buffer, (int)room);
    if (got < 0) {
      *error = errno;
      return -2;
    }
    if ((size_t)got >= room) continue;
    const struct proc_fdinfo *listed = buffer;
    int found = -1;
    for (size_t i = 0; i < (size_t)got / sizeof *listed; i++) {
      int fd = listed[i].proc_fd;
      if (fd <= 2 || (found >= 0 && fd >= found)) continue;
      bool accounted = false;
      for (int k = 0; k < kept_count; k++) accounted = accounted || kept[k] == fd;
      if (!accounted && !cosmic_store_holds_descriptor(L, fd) && !cosmic_profile_holds_descriptor(fd))
        found = fd;
    }
    cosmic_guard_release(guard);
    return found;
  }
  *error = EAGAIN;
  return -2;
}
#endif

COSMIC_SYSCALL(restrict_self, 2) {
  luaL_checktype(L, 1, LUA_TTABLE);
  int kept[RESTRICT_KEEP_MAX];
  int kept_count = 0;
  if (!lua_isnoneornil(L, 2)) {
    luaL_checktype(L, 2, LUA_TTABLE);
    lua_Integer listed = (lua_Integer)lua_rawlen(L, 2);
    for (lua_Integer i = 1; i <= listed; i++) {
      if (kept_count >= RESTRICT_KEEP_MAX) return luaL_argerror(L, 2, "too many descriptors");
      lua_rawgeti(L, 2, i);
      if (!lua_isinteger(L, -1)) return luaL_argerror(L, 2, "a descriptor is an integer");
      lua_Integer fd = lua_tointeger(L, -1);
      if (fd < 0 || fd > INT_MAX) return luaL_argerror(L, 2, "descriptor is out of range");
      cosmic_argfd(L, 2, fd);
      kept[kept_count++] = (int)fd;
      lua_pop(L, 1);
    }
  }
  unsigned promise_bits = 0;
  struct spawn_rlimit rlimits[SPAWN_RLIMIT_MAX];
  int rlimit_count = 0;
  const char **grant_paths;
  unsigned *grant_letters;
  int grant_count = 0;
  lua_pushliteral(L, "promises");
  lua_rawget(L, 1);
  if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "promises must be a list");
  promise_bits = read_promises(L, lua_gettop(L), 1, "promises");
  if (promise_bits & COSMIC_PROMISE_NEST)
    return luaL_argerror(L, 1, "the \"nest\" promise is a child's: it needs a root and pid "
                         "namespace of its own, which a running process is not in");
  lua_pop(L, 1);
  /* `sockets` and `pids` leave sockets, and the calls that name another
   * process by pid, to the hold the process is under already, which the
   * caller has checked (internal/build/test_hold.tl): the filter allows unix and
   * inet sockets and the ruleset handles no TCP or UDP right, and the filter
   * lets getpgid, getsid, setpgid and capget take any pid. Filters and
   * rulesets stack, so what the earlier hold refuses stays refused. */
  lua_pushliteral(L, "sockets");
  lua_rawget(L, 1);
  bool sockets_kept = lua_toboolean(L, -1);
  lua_pop(L, 1);
  /* `unix_sockets` leaves unix sockets alone so: a `u` grant's process
   * needs no inet socket, and its ruleset still handles TCP. */
  lua_pushliteral(L, "unix_sockets");
  lua_rawget(L, 1);
  bool unix_kept = lua_toboolean(L, -1);
  lua_pop(L, 1);
  lua_pushliteral(L, "pids");
  lua_rawget(L, 1);
  bool pids_kept = lua_toboolean(L, -1);
  lua_pop(L, 1);
  /* `whole`: a descriptor kept that this hold cannot govern refuses the
   * restriction ([`cosmic_whole_descriptor`]). */
  lua_pushliteral(L, "whole");
  lua_rawget(L, 1);
  bool whole = lua_toboolean(L, -1);
  lua_pop(L, 1);
#if !defined(__linux__)
  /* Seatbelt holds a socket by its profile, which needs no check here. */
  (void)whole;
#endif
  lua_pushliteral(L, "rlimits");
  lua_rawget(L, 1);
  if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "rlimits must be a table");
  rlimit_count = read_rlimits(L, lua_gettop(L), 1, "rlimits", rlimits);
  lua_pop(L, 1);
  lua_pushliteral(L, "grants");
  lua_rawget(L, 1);
  if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "grants must be a list");
  lua_Integer granted = (lua_Integer)lua_rawlen(L, -1);
  if (granted > GRANT_MAX) return luaL_argerror(L, 1, "too many grants");
  /* Room for them in a userdata above the list, which Lua frees. */
  size_t grant_room = (size_t)granted + 1;
  char *grant_block = lua_newuserdatauv(L, grant_room * (sizeof(char *) + sizeof(unsigned)), 0);
  grant_paths = (const char **)grant_block;
  grant_letters = (unsigned *)(grant_paths + grant_room);
  grant_count = read_grants(L, lua_gettop(L) - 1, 1, "grants", grant_paths, grant_letters);
  /* The grants stay on the stack: their strings are what the paths point at. */
  lua_pushliteral(L, "seatbelt");
  lua_rawget(L, 1);
#if defined(__APPLE__)
  /* On Darwin the profile is the restriction: its text holds the paths and
   * what the promises allow, so `grants` and `promises` name nothing of
   * their own. The profile, its parameters and their strings stay on the
   * stack, as the grants do. */
  if (!lua_istable(L, -1))
    return luaL_argerror(L, 1, "seatbelt must be a table of a profile and its parameters: on "
                         "macOS a restriction is a Seatbelt profile");
  if (grant_count > 0 || promise_bits != 0)
    return luaL_argerror(L, 1, "grants and promises are the seatbelt profile's on macOS");
  if (sockets_kept || unix_kept || pids_kept)
    return luaL_argerror(L, 1, "sockets and pids defer to a Linux start's namespaces; on macOS "
                         "the seatbelt profile holds both");
  int seatbelt = lua_gettop(L);
  lua_pushliteral(L, "profile");
  lua_rawget(L, seatbelt);
  const char *profile = plain_string(L, -1, 1, "a seatbelt profile");
  if (profile[0] == '\0') return luaL_argerror(L, 1, "a seatbelt profile is empty");
  /* The names and values, alternating, then NULL: in a userdata the
   * stack holds, beneath the parameters' table, sized to them. */
  static const char *no_parameters[1] = { NULL };
  const char **parameters = no_parameters;
  int parameter_count = 0;
  lua_pushliteral(L, "parameters");
  lua_rawget(L, seatbelt);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1))
      return luaL_argerror(L, 1, "a seatbelt's parameters are a table of names and values");
    size_t given = 0;
    lua_pushnil(L);
    while (lua_next(L, -2) != 0) {
      lua_pop(L, 1);
      if (++given > SEATBELT_PARAMETER_MAX) return luaL_argerror(L, 1, "too many seatbelt parameters");
    }
    parameters = lua_newuserdatauv(L, (2 * given + 1) * sizeof *parameters, 0);
    lua_insert(L, -2);
    lua_pushnil(L);
    while (lua_next(L, -2) != 0) {
      if (lua_type(L, -2) != LUA_TSTRING)
        return luaL_argerror(L, 1, "a seatbelt parameter's name must be a string");
      if ((size_t)parameter_count >= 2 * given) return luaL_argerror(L, 1, "too many seatbelt parameters");
      parameters[parameter_count++] = plain_string(L, -2, 1, "a seatbelt parameter's name");
      parameters[parameter_count++] = plain_string(L, -1, 1, "a seatbelt parameter's value");
      lua_pop(L, 1);
    }
  }
  if (parameter_count > 0) parameters[parameter_count] = NULL;
#else
  if (!lua_isnil(L, -1))
    return luaL_argerror(L, 1, "seatbelt is macOS's: this system holds a process by Landlock "
                         "and seccomp");
  lua_pop(L, 1);
#endif
  for (int i = 0; i < kept_count; i++) {
    if (fcntl(kept[i], F_GETFD) < 0)
      return restrict_refused(L, errno, "descriptor %d, which fds names, is not open", kept[i]);
  }
#if defined(__linux__)
  int error = 0;
  const char *unreadable = "";
  error = inspected_open(&unreadable);
  if (error != 0)
    return restrict_refused(L, error, "this process cannot be inspected (%s: %s): a process "
                            "restricted already reads no /proc, and one forked from it "
                            "cannot be counted",
                            unreadable, cosmic_errno_describe(error, NULL));
  long child = first_child(&error);
  if (child < 0)
    return restrict_refused(L, error, "the children of this process cannot be listed "
                            "(/proc/thread-self/children: %s)", cosmic_errno_describe(error, NULL));
  if (child > 0)
    return restrict_refused(L, ECHILD, "this process has a child, pid %ld, not waited for: end "
                            "it and wait for it first, since a restriction holds what a process "
                            "starts after it, not what it started", child);
  int threads = thread_count(&error);
  if (threads < 0)
    return restrict_refused(L, error, "the threads of this process cannot be counted "
                            "(/proc/self/task: %s)", cosmic_errno_describe(error, NULL));
  if (threads > 1)
    return restrict_refused(L, EBUSY, "this process has %d threads: a restriction holds the "
                            "thread that makes it, not the others", threads);
  int open_fd = unaccounted_descriptor(L, kept, kept_count, &error);
  if (open_fd == -2)
    return restrict_refused(L, error, "the descriptors of this process cannot be listed "
                            "(/proc/self/fd: %s)", cosmic_errno_describe(error, NULL));
  if (open_fd >= 0)
    return restrict_refused(L, EBADF, "descriptor %d is open and not named in fds: close it, or "
                            "name it to keep it", open_fd);
  struct {
    struct rlimit target;
    bool changes;
  } planned[SPAWN_RLIMIT_MAX] = {0};
  for (int i = 0; i < rlimit_count; i++) {
    error = plan_limit(rlimits[i].resource, rlimits[i].value, &planned[i].target,
                       &planned[i].changes);
    if (error != 0)
      return restrict_refused(L, error, "getrlimit: %s", cosmic_errno_describe(error, NULL));
  }
  char message[PATH_MAX + 512];
  unsigned held = 0;
  int ruleset = grants_ruleset(grant_paths, grant_letters, NULL, grant_count, sockets_kept, 0, 0, 0,
                               message, sizeof message, &error, &held);
  if (ruleset < 0) return restrict_refused(L, error, "%s", message);
  /* Once Landlock is known to be here, so a kernel with none says so. */
  if (whole) {
    long abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
    for (int i = 0; i < 3 + kept_count; i++) {
      int fd = i < 3 ? i : kept[i - 3];
      error = cosmic_whole_descriptor(fd, fd, abi < 0 ? 0 : abi, sockets_kept, 0, 0, message, sizeof message);
      if (error != 0) {
        close(ruleset);
        return restrict_refused(L, error, "%s", message);
      }
    }
  }
  /* Whether the process will be held from running its own core: no grant
   * that gives `x` is its file or above it, or its file cannot be told,
   * the safe way to be wrong. Asked before it is held: what it finds
   * names no path the ruleset changes. */
  bool keeps = true;
  char self[PATH_MAX];
  if (cosmic_executable_path(self, sizeof self)) {
    for (int i = 0; i < grant_count; i++) {
      if ((grant_letters[i] & GRANT_EXECUTE) != 0 && path_beneath(self, grant_paths[i])) keeps = false;
    }
  }
  /* Limits first, since the filter refuses setrlimit. A limit that is
   * already at least as low asks for no call, so a restriction repeated
   * with the limits it first set passes under the filter it made. */
  bool nofile_moved = false;
  bool limits_moved = false;
  static const char partly[] = "; the process is now partly restricted";
  for (int i = 0; i < rlimit_count; i++) {
    if (!planned[i].changes) continue;
    if (setrlimit(rlimits[i].resource, &planned[i].target) != 0) {
      error = errno;
      close(ruleset);
      return restrict_refused(L, error, "setrlimit: %s%s", cosmic_errno_describe(error, NULL),
                              limits_moved ? partly : "");
    }
    limits_moved = true;
    if (rlimits[i].resource == RLIMIT_NOFILE) nofile_moved = true;
  }
  /* A limit the program set is the one its children get. */
  if (nofile_moved) descriptor_limit_raised = false;
  error = enforce_ruleset(ruleset);
  close(ruleset);
  if (error != 0)
    return restrict_refused(L, error, "landlock_restrict_self: %s%s",
                            cosmic_errno_describe(error, NULL), limits_moved ? partly : "");
  /* A process with no `jit` is held by MDWE (Linux 6.3) too, as a child
   * spawn starts with none is (core/exec_mdwe.c): it owns its address
   * space here, so no helper is needed. The kernel then refuses
   * PROT_EXEC to a mapping that was not executable, which the filter's
   * rule cannot tell from a loader's on aarch64 (core/promises.c), and
   * keeps it across fork and exec. A kernel with none (EINVAL) leaves the
   * filter alone; one that holds it already asks for nothing. Before the
   * filter, whose prctl rule a later restriction would meet. */
  if ((promise_bits & COSMIC_PROMISE_JIT) == 0) {
    int bits = prctl(66 /* PR_GET_MDWE */, 0, 0, 0, 0);
    if (bits >= 0 && (bits & 1 /* PR_MDWE_REFUSE_EXEC_GAIN */) == 0 &&
        prctl(65 /* PR_SET_MDWE */, 1, 0, 0, 0) != 0) {
      error = errno;
      return restrict_refused(L, error, "PR_SET_MDWE: %s%s", cosmic_errno_describe(error, NULL), partly);
    }
  }
  /* Last, as in a child: the filter allows Landlock and the filter's own
   * installation, so a later restriction narrows both. */
  if (pids_kept) held |= COSMIC_HELD_PIDS;
  error = cosmic_promises_apply(promise_bits,
                                sockets_kept ? COSMIC_SOCKETS_UNIX | COSMIC_SOCKETS_INET
                                             : unix_kept ? COSMIC_SOCKETS_UNIX : 0, held);
  if (error != 0)
    return restrict_refused(L, error, "seccomp filter: %s%s", cosmic_errno_describe(error, NULL),
                            partly);
  /* A process that can no longer run its core hands its artifact to no
   * child and is undumpable, so nothing it starts reaches the artifact
   * through its /proc ([`keep_artifact`]). */
  if (keeps) {
    error = keep_artifact();
    if (error != 0)
      return restrict_refused(L, error, "PR_SET_DUMPABLE: %s%s", cosmic_errno_describe(error, NULL),
                              partly);
  }
  /* Grants that give `x` nowhere run no program: Landlock refuses the
   * file, and a filter of its own refuses execve and execveat first, a
   * second layer that holds where the ruleset does not reach. */
  bool runs = false;
  for (int i = 0; i < grant_count; i++) runs = runs || (grant_letters[i] & GRANT_EXECUTE) != 0;
  if (!runs) {
    error = cosmic_no_x_apply();
    if (error != 0)
      return restrict_refused(L, error, "exec filter: %s%s", cosmic_errno_describe(error, NULL),
                              partly);
  }
  return cosmic_ok(L);
#elif defined(__APPLE__)
  /* A profile holds the whole process, every thread of it, so unlike
   * Landlock's ruleset no other thread refuses it; a child started before
   * it and a descriptor open before it are what it does not hold. */
  int error = 0;
  int holding = seatbelt_holding(&error);
  if (holding < 0)
    return restrict_refused(L, error, "whether a Seatbelt profile holds this process cannot be "
                            "told (sandbox_check: %s)", cosmic_errno_describe(error, NULL));
  if (holding > 0)
    return restrict_refused(L, EPERM, "this process is held by a Seatbelt profile already, "
                            "one it applied or was started under: macOS applies one profile "
                            "to a process and refuses a second");
  pid_t child = darwin_first_child(&error);
  if (child < 0)
    return restrict_refused(L, error, "the children of this process cannot be listed "
                            "(proc_listchildpids: %s)", cosmic_errno_describe(error, NULL));
  if (child > 0)
    return restrict_refused(L, ECHILD, "this process has a child, pid %ld, not waited for: end "
                            "it and wait for it first, since a restriction holds what a process "
                            "starts after it, not what it started", (long)child);
  int open_fd = darwin_unaccounted_descriptor(L, kept, kept_count, &error);
  if (open_fd == -2)
    return restrict_refused(L, error, "the descriptors of this process cannot be listed "
                            "(proc_pidinfo: %s)", cosmic_errno_describe(error, NULL));
  if (open_fd >= 0)
    return restrict_refused(L, EBADF, "descriptor %d is open and not named in fds: close it, or "
                            "name it to keep it", open_fd);
  struct {
    struct rlimit target;
    bool changes;
  } planned[SPAWN_RLIMIT_MAX] = {0};
  for (int i = 0; i < rlimit_count; i++) {
    error = plan_limit(rlimits[i].resource, rlimits[i].value, &planned[i].target,
                       &planned[i].changes);
    if (error != 0)
      return restrict_refused(L, error, "getrlimit: %s", cosmic_errno_describe(error, NULL));
  }
  bool limits_moved = false;
  for (int i = 0; i < rlimit_count; i++) {
    if (!planned[i].changes) continue;
    if (setrlimit(rlimits[i].resource, &planned[i].target) != 0) {
      error = errno;
      return restrict_refused(L, error, "setrlimit: %s%s", cosmic_errno_describe(error, NULL),
                              limits_moved ? "; the process is now partly restricted" : "");
    }
    limits_moved = true;
    if (rlimits[i].resource == RLIMIT_NOFILE) descriptor_limit_raised = false;
  }
  char message[PATH_MAX + 256];
  error = apply_seatbelt(profile, parameters, message, sizeof message);
  if (error != 0)
    return restrict_refused(L, error, "%s%s", message,
                            limits_moved ? "; the process is now partly restricted" : "");
  seatbelt_held = true;
  return cosmic_ok(L);
#else
  (void)promise_bits;
  (void)rlimits;
  (void)rlimit_count;
  (void)grant_paths;
  (void)grant_letters;
  (void)grant_count;
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

#if defined(__linux__)
/* Whether the list of ranges `text` holds, as /proc/<pid>/uid_map and
 * gid_map write them -- a line each of the first id inside, the first
 * outside and how many -- maps `id` inside. */
static bool id_mapped (const char *text, size_t used, uint64_t id) {
  for (size_t at = 0; at < used;) {
    uint64_t field[3] = { 0, 0, 0 };
    int fields = 0;
    while (at < used && text[at] != '\n') {
      if (text[at] < '0' || text[at] > '9') {
        at++;
        continue;
      }
      /* Held below 2^40, past every id and count, so it cannot wrap. */
      uint64_t value = 0;
      while (at < used && text[at] >= '0' && text[at] <= '9') {
        if (value < ((uint64_t)1 << 40)) value = value * 10 + (uint64_t)(text[at] - '0');
        at++;
      }
      if (fields < 3) field[fields] = value;
      fields++;
    }
    at++;
    if (fields == 3 && id >= field[0] && id - field[0] < field[2]) return true;
  }
  return false;
}
#endif

COSMIC_SYSCALL(maps_id, 1) {
  lua_Integer id = luaL_checkinteger(L, 1);
  luaL_argcheck(L, id >= 0 && id < (lua_Integer)UINT32_MAX, 1, "not an id");
#if defined(__linux__)
  static const char *const maps[] = { "/proc/self/uid_map", "/proc/self/gid_map" };
  for (int m = 0; m < 2; m++) {
    char *text;
    size_t used;
    int failure = cosmic_read_whole(maps[m], &text, &used);
    if (failure != 0) return cosmic_fail_effect(L, failure);
    bool mapped = id_mapped(text, used, (uint64_t)id);
    cosmic_free(text);
    /* The errno setuid fails with for an id this namespace does not map. */
    if (!mapped) return cosmic_fail_effect(L, EINVAL);
  }
  return cosmic_ok(L);
#else
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

COSMIC_SYSCALL(may_map_ids, 1) {
  luaL_checktype(L, 1, LUA_TBOOLEAN);
#if defined(__linux__)
  bool namespace = lua_toboolean(L, 1);
  if (geteuid() != 0) return cosmic_fail_effect(L, EPERM);
  struct __user_cap_header_struct header = { _LINUX_CAPABILITY_VERSION_3, 0 };
  struct __user_cap_data_struct data[2];
  if (syscall(SYS_capget, &header, data) != 0) return cosmic_fail_effect(L, errno);
  uint32_t needed = (1u << CAP_SETGID) | (1u << CAP_SETUID) | (namespace ? 1u << CAP_SETFCAP : 0);
  if ((data[0].effective & needed) != needed) return cosmic_fail_effect(L, EPERM);
  return cosmic_ok(L);
#else
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

#if defined(__linux__)
/* The stack each of `own_proc`'s two children runs on, above a guard
 * page of its own. */
#define OWN_PROC_STACK_SIZE (64 * 1024)

/* What `own_proc`'s first child is handed: the ids it maps, whether it
 * may be left unmapped, as `spawn` decides for an unveiled child, and
 * the stack its own child runs on. */
struct own_proc_probe {
  const char *uid_map;
  const char *gid_map;
  int unmap_root;
  char *mounter_stack;
};

/* `own_proc`'s second child, pid 1 of the first's pid namespace: mounts
 * a procfs of it as `place_proc` (core/sandbox_root.c) does, on the /proc of a mount
 * namespace made private first, so neither mount reaches the parent's.
 * It exits 0, or with the errno that refused it. */
static _Noreturn int mount_own_proc (void *unused) {
  (void)unused;
  if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0) _exit(errno & 0xff);
  if (mount("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, "subset=pid") != 0)
    _exit(errno & 0xff);
  _exit(0);
}

/* `own_proc`'s first child, on the parent's memory with every signal
 * blocked, as `start_child` (core/spawn.c)'s is: makes its namespaces as
 * `start_unveiled` (core/sandbox_root.c) does -- through unshare, which a container's
 * seccomp profile lets through where it refuses clone's namespace
 * flags -- maps its ids as `map_ids` (core/sandbox_root.c) does for such a child, and starts
 * [`mount_own_proc`] in them. It exits with what that one exited with,
 * or the errno that refused a step before it. */
static _Noreturn int try_own_proc (void *argument) {
  const struct own_proc_probe *probe = argument;
  if (syscall(SYS_unshare, CLONE_NEWUSER | CLONE_NEWPID | CLONE_NEWNS) != 0) _exit(errno & 0xff);
  int mapped;
  int failure = map_ids(probe->unmap_root, probe->uid_map, probe->gid_map, &mapped);
  if (failure) _exit(failure & 0xff);
  pid_t mounter = clone(mount_own_proc, probe->mounter_stack, CLONE_VM | CLONE_VFORK | SIGCHLD,
                        NULL);
  if (mounter < 0) _exit(errno & 0xff);
  int status = 0;
  pid_t reaped;
  COSMIC_RETRY(reaped, waitpid(mounter, &status, 0));
  if (reaped < 0) _exit(errno & 0xff);
  _exit(WIFEXITED(status) ? WEXITSTATUS(status) : ECHILD);
}
#endif

COSMIC_SYSCALL(own_proc, 0) {
#if defined(__linux__)
  char uid_map[64], gid_map[64];
  snprintf(uid_map, sizeof uid_map, "%lu %lu 1\n", (unsigned long)geteuid(),
           (unsigned long)geteuid());
  snprintf(gid_map, sizeof gid_map, "%lu %lu 1\n", (unsigned long)getegid(),
           (unsigned long)getegid());
  long page = sysconf(_SC_PAGESIZE);
  if (page <= 0) page = 4096;
  size_t each = OWN_PROC_STACK_SIZE + (size_t)page, size = 2 * each;
  char *stack = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (stack == MAP_FAILED) return cosmic_fail_effect(L, errno);
  int failure = 0;
  for (int s = 0; !failure && s < 2; s++) {
    if (mprotect(stack + each * (size_t)s, (size_t)page, PROT_NONE) != 0) failure = errno;
  }
  struct own_proc_probe probe = {
    uid_map, gid_map, cosmic_userns_here() == COSMIC_USERNS_YES && geteuid() == 0, stack + 2 * each,
  };
  sigset_t every, before;
  sigfillset(&every);
  if (!failure && sigprocmask(SIG_SETMASK, &every, &before) != 0) failure = errno;
  pid_t child = -1;
  if (!failure) {
    child = clone(try_own_proc, stack + each, CLONE_VM | CLONE_VFORK | SIGCHLD, &probe);
    if (child < 0) failure = errno;
    sigprocmask(SIG_SETMASK, &before, NULL);
  }
  munmap(stack, size);
  if (failure) return cosmic_fail_effect(L, failure);
  int status = 0;
  pid_t reaped;
  COSMIC_RETRY(reaped, waitpid(child, &status, 0));
  if (reaped < 0) return cosmic_fail_effect(L, errno);
  if (!WIFEXITED(status)) return cosmic_fail_effect(L, ECHILD);
  if (WEXITSTATUS(status) != 0) return cosmic_fail_effect(L, WEXITSTATUS(status));
  return cosmic_ok(L);
#else
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

#if defined(__APPLE__)
/* sandbox_check's filter of a Mach service by its name, and its flag to log nothing of the ask
 * (libsandbox's SANDBOX_CHECK_NO_REPORT, read from it where it is
 * exported, so a refusal is never logged as a violation). */
enum { SEATBELT_FILTER_GLOBAL_NAME = 2, SEATBELT_NO_REPORT = 0x40000000 };

static int seatbelt_no_report (void) {
  const int *exported = seatbelt_symbol("SANDBOX_CHECK_NO_REPORT");
  return exported != NULL ? *exported : SEATBELT_NO_REPORT;
}

/* Whether the process `pid` is one of `uid`'s, not this process, alive
 * (no zombie: a killed one stays listed until it is reaped), and held by
 * a profile that lets it look up the service `mark` and not `none`, a
 * name no profile allows by itself: a process whose every lookup is
 * allowed, as one no profile holds is, is not marked. None runs as
 * another user: a held process executes no setuid program, which the
 * kernel refuses it whatever its profile (forbidden-exec-sugid). */
static bool seatbelt_marks (seatbelt_check_function check, pid_t pid, uid_t uid, const char *mark,
                            const char *none) {
  if (pid <= 0 || pid == getpid()) return false;
  struct proc_bsdshortinfo info;
  if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, (int)sizeof info) != (int)sizeof info) return false;
  if (info.pbsi_uid != uid || info.pbsi_status == SZOMB) return false;
  int type = SEATBELT_FILTER_GLOBAL_NAME | seatbelt_no_report();
  return check(pid, "mach-lookup", type, mark) == 0 && check(pid, "mach-lookup", type, none) == 1;
}

/* Every pid there is, into `*pids` (a block of the guard's), and how
 * many; -1 and the errno where they cannot be listed. */
static int seatbelt_all_pids (struct cosmic_guard *guard, pid_t **pids, int *error) {
  errno = 0;
  int room = proc_listallpids(NULL, 0);
  if (room <= 0) {
    *error = errno != 0 ? errno : EIO;
    return -1;
  }
  size_t size = ((size_t)room + 256) * sizeof(pid_t);
  cosmic_free(guard->resource);
  guard->resource = NULL;
  pid_t *block = cosmic_malloc(size);
  if (block == NULL) {
    *error = ENOMEM;
    return -1;
  }
  guard->resource = block;
  errno = 0;
  int count = proc_listallpids(block, (int)size);
  if (count < 0) {
    *error = errno != 0 ? errno : EIO;
    return -1;
  }
  /* A full block may have left the oldest out: ask again, with room for
   * those started since. */
  if ((size_t)count >= (size_t)room + 256) {
    *error = EAGAIN;
    return -2;
  }
  *pids = block;
  return count;
}
#endif

COSMIC_SYSCALL(seatbelt_end_marked, 1) {
  const char *mark = luaL_checkstring(L, 1);
#if defined(__APPLE__)
  const char *none = lua_pushfstring(L, "%s.none", mark);
  void *symbol = seatbelt_symbol("sandbox_check");
  seatbelt_check_function check = NULL;
  memcpy(&check, &symbol, sizeof check);
  if (check == NULL) return cosmic_fail(L, ENOSYS);
  struct cosmic_guard *guard = cosmic_guard_push(L, cosmic_free);
  uid_t uid = getuid();
  lua_Integer ended = 0;
  /* Each round stops every marked process first, so none can start
   * another or be told the others are going, then kills each one still
   * marked once stopped (a pid let go meanwhile names another process).
   * A process started between the listing and the stop is found by the
   * next round, which ends the run once one finds none. */
  for (int round = 0; round < 64; round++) {
    pid_t *pids = NULL;
    int error = 0;
    int count = seatbelt_all_pids(guard, &pids, &error);
    if (count == -2) continue;
    if (count < 0) return cosmic_fail(L, error);
    int stopped = 0;
    int refused = 0;
    for (int i = 0; i < count; i++) {
      if (!seatbelt_marks(check, pids[i], uid, mark, none)) continue;
      if (kill(pids[i], SIGSTOP) == 0) pids[stopped++] = pids[i];
      else if (errno != ESRCH) refused = errno;
    }
    if (stopped == 0 && refused != 0) return cosmic_fail(L, refused);
    if (stopped == 0) {
      lua_pushinteger(L, ended);
      return 1;
    }
    for (int i = 0; i < stopped; i++) {
      /* One no longer marked is a pid let go and taken by another process
       * of this user since the search: it goes on. */
      if (!seatbelt_marks(check, pids[i], uid, mark, none)) kill(pids[i], SIGCONT);
      else if (kill(pids[i], SIGKILL) == 0) ended++;
    }
    /* Those stopped are killed first, so a refusal leaves none stopped. */
    if (refused != 0) return cosmic_fail(L, refused);
    /* A killed process is listed, and may still be marked, until it has
     * gone: the next round gives it a moment. */
    struct timespec pause = {0, 10 * 1000 * 1000};
    nanosleep(&pause, NULL);
  }
  return cosmic_fail(L, EAGAIN);
#else
  (void)mark;
  return cosmic_fail(L, ENOSYS);
#endif
}

COSMIC_SYSCALL(sandbox_platform, 0) {
#if defined(__linux__)
  return cosmic_ok(L);
#else
  return cosmic_fail_effect(L, ENOSYS);
#endif
}
