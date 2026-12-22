/* Starting and owning children: the plan a start is made from, the
 * child it starts (by clone on Linux, posix_spawn on Darwin), `spawn`,
 * waiting, signals, `relaunch`, `fork`, the subreaper and the guard of
 * child signals. */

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
#include <pthread.h>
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
 * on this process's memory ([`start_child`]). */
extern long syscall (long, ...);
extern int clone (int (*)(void *), void *, int, void *, ...);
#endif
#if defined(__APPLE__)
#include <spawn.h>
#include <dlfcn.h>
#include <libproc.h>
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

#include "check.h"
#include "testing.h"
#include "coverage.h"
#include "fail.h"
#include "fault.h"
#include "guard.h"
#include "lauxlib.h"
#include "executable.h"
#include "memory.h"
#include "crypto.h"
#include "environment.h"
#include "cache_owner.h"
#include "profile.h"
#include "syscalls.h"
#include "portable.h"
#include "process.h"
#include "rand.h"
#include "read.h"
#include "retry.h"
#include "startup.h"
#include "store.h"

#include "sandbox.h"

/* Whether `name` is absolute with no empty, `.` or `..` component, so it
 * names the same place under another root as under this one. */
static bool plain_name (const char *name) {
  if (name[0] != '/') return false;
  for (const char *at = name; *at != '\0'; at++) {
    if (*at != '/') continue;
    const char *next = at + 1;
    if (*next == '/') return false;
    if (next[0] == '.' && (next[1] == '/' || next[1] == '\0')) return false;
    if (next[0] == '.' && next[1] == '.' && (next[2] == '/' || next[2] == '\0')) return false;
  }
  return true;
}

#if defined(__linux__)
/* core/exec_mdwe.c's program for this core's architecture, which build.zig
 * builds beside each Linux core and names COSMIC_EXEC_MDWE for
 * (`execMdwe`); a build that is no core's (the analyzer's) carries none,
 * and starts no child with it. */
#if defined(COSMIC_EXEC_MDWE)
extern const unsigned char cosmic_exec_mdwe_program[];
extern const size_t cosmic_exec_mdwe_size;
#define EXEC_MDWE_PROGRAM cosmic_exec_mdwe_program
#define EXEC_MDWE_SIZE cosmic_exec_mdwe_size
#else
#define EXEC_MDWE_PROGRAM ((const unsigned char *)"")
#define EXEC_MDWE_SIZE ((size_t)0)
#endif

#ifndef PR_GET_MDWE
#define PR_GET_MDWE 66
#endif
/* memfd and its seals, which _XOPEN_SOURCE leaves out of <fcntl.h> and
 * <sys/mman.h>: the values of linux/memfd.h and linux/fcntl.h. */
#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 0x0001U
#define MFD_ALLOW_SEALING 0x0002U
#endif
#ifndef MFD_EXEC
#define MFD_EXEC 0x0010U
#endif
#ifndef F_ADD_SEALS
#define F_ADD_SEALS 1033
#define F_SEAL_SEAL 0x0001
#define F_SEAL_SHRINK 0x0002
#define F_SEAL_GROW 0x0004
#define F_SEAL_WRITE 0x0008
#endif

/* Whether a child with no `jit` is to run core/exec_mdwe.c's program
 * first: the kernel has PR_SET_MDWE (Linux 6.3; EINVAL before) and this
 * process is not held by it already, where every child it starts is, as
 * the kernel keeps it across fork and exec. A no is kept; a yes is asked
 * again, since this process may hold itself to MDWE later
 * (core/sandbox_rules.c's `restrict_self`). */
static bool exec_mdwe_wanted (void) {
  static atomic_int answer = -1;
  int known = atomic_load(&answer);
  if (known != 0) {
    known = EXEC_MDWE_SIZE > 0 && prctl(PR_GET_MDWE, 0, 0, 0, 0) == 0;
    atomic_store(&answer, known);
  }
  return known != 0;
}

/* A memfd holding core/exec_mdwe.c's program, sealed against every change
 * and closed on exec (an execveat of it still runs it, since the kernel
 * holds the file it opened): its descriptor, or -1 with errno.
 * MFD_EXEC is asked for, as a kernel whose vm.memfd_noexec is 1 seals a
 * memfd against execution otherwise. One whose sysctl is 2 refuses it
 * (EACCES), and so does this process's own promises filter, which allows
 * only a memfd execveat cannot run (EPERM; a process held to it
 * with `jit` is not held by MDWE, so it asks). */
static int exec_mdwe_open (void) {
  int fd = (int)syscall(SYS_memfd_create, "cosmic-exec-mdwe",
                        MFD_CLOEXEC | MFD_ALLOW_SEALING | MFD_EXEC);
  if (fd < 0) return -1;
  int number = cosmic_write_whole(fd, EXEC_MDWE_PROGRAM, EXEC_MDWE_SIZE);
  if (number == 0 &&
      fcntl(fd, F_ADD_SEALS, F_SEAL_SEAL | F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_WRITE) != 0)
    number = errno;
  if (number != 0) {
    close(fd);
    errno = number;
    return -1;
  }
  return fd;
}

int report_child_error (int fd, int number) {
  return cosmic_write_whole(fd, &number, sizeof number) == 0 ? 0 : -1;
}

/* Close every descriptor from `from` up to `limit`. Cosmic-opened
 * descriptors are CLOEXEC already; this also closes foreign descriptors
 * that are not. Where the kernel closes no range, the loop walks up to
 * the soft limit, which the start's raise bounds
 * (core/syscalls.c's `DESCRIPTOR_LIMIT_RAISED`). */
void close_child_descriptors (int from, long limit) {
#if defined(SYS_close_range)
  if (syscall(SYS_close_range, (unsigned)from, ~0u, 0u) == 0) return;
#endif
  for (int fd = from; fd < limit; fd++) close(fd);
}
#endif

#if !defined(__linux__)
/* Darwin's start ([`start_child`]): posix_spawn, given as its attributes
 * and file actions what Linux's child does itself before exec
 * (core/sandbox_root.c's `spawn_child`), less the sandbox Darwin has none of -- its process
 * group, its directory, its descriptors, the parent's mask, SIGPIPE
 * at its default where cosmic ignored it, and SIGINT and SIGTERM at
 * their default always (a parent started in the background has SIGINT
 * ignored, which its child must not inherit); a signal the parent catches
 * the exec itself sets back to its default. Every descriptor not handed
 * on is closed at exec (POSIX_SPAWN_CLOEXEC_DEFAULT): an inherited
 * stdio one is handed on as it is, a closed one staying closed. Each
 * source is copied above `top` first, as Linux's child pins it, so no
 * dup2 overwrites a source a later one reads, and a source that is its
 * own target is moved from a copy, as a dup2 onto itself may leave
 * CLOEXEC set. The kernel takes these steps in the child, which shares nothing
 * of this process's memory, and returns an exec's failure as
 * posix_spawn's own, so the status pipe is never written -- but for a
 * start that needs a step posix_spawn has none for: limits, a Seatbelt
 * profile, a terminal to acquire, or an end with this process. That one starts this program as
 * a trampoline instead (core/sandbox_rules.c's `cosmic_trampoline`), handed the status pipe,
 * which executes the program last and reports there what stopped it; a
 * profile's or a terminal's start leads a session, which replaces the process group. The child's
 * pid, or -1 and the errno in `error`. */
/* Whether a start whose profile the program applies at boot runs this
 * program's own core, `core`, by `path`: the trampoline applies none, so
 * a program that is no cosmic core would run unconfined. */
static bool boot_core_matches (const char *core, const char *path) {
  struct stat ran, own;
  if (stat(path, &ran) != 0 || stat(core, &own) != 0) return false;
  return ran.st_dev == own.st_dev && ran.st_ino == own.st_ino;
}

/* The bytes the profile pipe carries (core/sandbox_rules.c's
 * `seatbelt_read`), made with `cosmic_malloc`: the count of parameter
 * words in decimal, the profile's text, then each parameter's name and
 * value, each word ended by a NUL. NULL where there is no memory for them,
 * with their length in `length` otherwise. */
static char *seatbelt_payload (const struct spawn_plan *plan, size_t *length) {
  char count[24];
  snprintf(count, sizeof count, "%d", plan->seatbelt_parameter_count);
  size_t total = strlen(count) + 1 + strlen(plan->seatbelt_profile) + 1;
  for (int i = 0; i < plan->seatbelt_parameter_count; i++)
    total += strlen(plan->seatbelt_parameters[i]) + 1;
  char *bytes = cosmic_malloc(total);
  if (bytes == NULL) return NULL;
  size_t at = 0;
  const char *first[2] = { count, plan->seatbelt_profile };
  for (int i = 0; i < 2 + plan->seatbelt_parameter_count; i++) {
    const char *word = i < 2 ? first[i] : plan->seatbelt_parameters[i - 2];
    size_t size = strlen(word) + 1;
    memcpy(bytes + at, word, size);
    at += size;
  }
  *length = total;
  return bytes;
}

static pid_t spawn_program (const struct spawn_plan *plan, int *error) {
  /* Darwin has neither Landlock nor seccomp. */
  if (plan->confine >= 0 || plan->promising) {
    *error = ENOSYS;
    return -1;
  }
  bool terminal = plan->terminal_path != NULL;
  /* A terminal is acquired by the session leader that opens it, so its
   * start leads a session whatever the profile. */
  bool leads_session = plan->seatbelt_profile != NULL || terminal;
  /* A process a profile holds runs no trampoline for `ends_with_parent`
   * alone: its profile may grant the core no `x`, and its watcher could
   * signal no one but itself. Its child outlives it, as without the ask;
   * so does one where sandbox_check cannot tell (-1), which a policy's
   * start refuses instead ([`read_seatbelt`]).
   * TODO: end it with its parent too, which needs a watcher outside the
   * profile (the relay, or the start's own starter). */
  int unknown = 0;
  bool watched = plan->ends_with_parent && seatbelt_holding(&unknown) == 0;
  bool trampolined = plan->rlimit_count > 0 || leads_session || watched;
  /* A profile is applied by the system's own call, found before the child
   * starts so that a system without it fails the start here, ENOSYS. */
  if (plan->seatbelt_profile != NULL && seatbelt_init() == NULL) {
    *error = ENOSYS;
    return -1;
  }
  /* Given a directory to change to, macOS's posix_spawn can start a
   * program a relative path names and still fail with ENOENT, so the path
   * is made absolute first, from where the child resolves it. One longer
   * than PATH_MAX that way is refused, ENAMETOOLONG, though its parts
   * fit; and with a relative directory too, one whose start getcwd
   * cannot name (a directory removed, or one past PATH_MAX) is refused
   * with getcwd's errno, where a child that changed directory first
   * could have run it. */
  const char *path = plan->path;
  char absolute[PATH_MAX];
  if (plan->cwd != NULL && path[0] != '/') {
    char here[PATH_MAX];
    int length = -1;
    if (plan->cwd[0] == '/') {
      length = snprintf(absolute, sizeof absolute, "%s/%s", plan->cwd, path);
    } else if (getcwd(here, sizeof here) == NULL) {
      *error = errno;
      return -1;
    } else {
      length = snprintf(absolute, sizeof absolute, "%s/%s/%s", here, plan->cwd, path);
    }
    if (length < 0 || (size_t)length >= sizeof absolute) {
      *error = ENAMETOOLONG;
      return -1;
    }
    path = absolute;
  }
  int top = plan->top;
  int pinned[CHILD_FD_MAX + 1];
  int failure = 0;
  for (int t = 0; t <= top; t++) {
    pinned[t] = -1;
    if (!failure && plan->source[t] >= 0) {
      pinned[t] = fcntl(plan->source[t], F_DUPFD_CLOEXEC, top + 2);
      if (pinned[t] < 0) failure = errno;
    }
  }
  /* A trampoline start runs this program's core, as the system has it
   * (the launcher a script or artifact names is none), with the arguments
   * `cosmic_trampoline` (core/sandbox_rules.c) reads, and each is made here, where this process
   * may allocate: a number of its own for the descriptor, the limit to
   * give the program back, and each limit. */
  const char *launch = path;
  char *const *launch_argv = plan->argv;
  char **words = NULL;
  char core[PATH_MAX];
  char numbers[6 + 2 * SPAWN_RLIMIT_MAX][24];
  /* The profile and its parameters go over a pipe of their own, the
   * descriptor above the status pipe's in the child, both ends of it above
   * `top` + 2 here so no dup2 of the start's overwrites one; the parent
   * writes it once the child is started, the trampoline reading it first.
   * A core that applies it at boot reads it there instead, so a profile
   * past the pipe's buffer holds this call until that core has started. */
  bool profiled = plan->seatbelt_profile != NULL;
  char *payload = NULL;
  size_t payload_length = 0;
  int profile_pipe[2] = { -1, -1 };
  if (!failure && profiled) {
    int made[2];
    payload = seatbelt_payload(plan, &payload_length);
    if (payload == NULL) {
      failure = ENOMEM;
    } else if (payload_length > SEATBELT_PIPE_MAX) {
      failure = E2BIG;
    } else if (plan->seatbelt_boot && strcmp(plan->argv[0], COSMIC_TRAMPOLINE) == 0) {
      /* The core would take itself for a trampoline before its boot
       * reads the profile, and run what its arguments name unheld. */
      failure = EINVAL;
    } else if (pipe(made) != 0) {
      failure = errno;
    } else {
      for (int end = 0; end < 2; end++) {
        profile_pipe[end] = fcntl(made[end], F_DUPFD_CLOEXEC, top + 3);
        if (profile_pipe[end] < 0 && !failure) failure = errno;
        close(made[end]);
      }
      /* The trampoline that fails before it reads the pipe ends, and the
       * write then fails EPIPE, never raising SIGPIPE here. */
      if (!failure && fcntl(profile_pipe[1], F_SETNOSIGPIPE, 1) != 0) failure = errno;
    }
  }
  if (!failure && trampolined) {
    size_t count = 0;
    while (plan->argv[count] != NULL) count++;
    size_t room = TRAMPOLINE_LIMITS + 2 * (size_t)plan->rlimit_count + 1 + count + 1;
    errno = 0;
    words = cosmic_calloc(room, sizeof *words);
    if (words == NULL) {
      failure = ENOMEM;
    } else if (!cosmic_executable_path(core, sizeof core)) {
      failure = errno != 0 ? errno : ENAMETOOLONG;
    } else if (plan->seatbelt_boot && !boot_core_matches(core, path)) {
      failure = EINVAL;
    } else {
      /* The limit the program started with comes back to it, as its
       * limit would be where `restore_descriptor_limit` (core/syscalls.c) lowers this
       * process's own for a start that has no trampoline. */
      struct rlimit restored;
      bool restoring = restored_descriptor_limit((rlim_t)top + 1, &restored);
      snprintf(numbers[0], sizeof numbers[0], "%d", top + 1);
      if (restoring)
        snprintf(numbers[1], sizeof numbers[1], "%llu", (unsigned long long)restored.rlim_cur);
      snprintf(numbers[2], sizeof numbers[2], "%d", plan->rlimit_count);
      snprintf(numbers[3], sizeof numbers[3], "%d", top + 2);
      snprintf(numbers[4], sizeof numbers[4], "%ld", (long)getpid());
      size_t at = 0;
      words[at++] = (char *)COSMIC_TRAMPOLINE;
      words[at++] = numbers[0];
      words[at++] = (char *)(leads_session ? "1" : "0");
      words[at++] = restoring ? numbers[1] : (char *)"-";
      words[at++] = numbers[2];
      words[at++] = profiled ? numbers[3] : (char *)"-";
      words[at++] = (char *)(plan->seatbelt_boot ? "1" : "0");
      words[at++] = (char *)(terminal ? plan->terminal_path : "");
      words[at++] = watched ? numbers[4] : (char *)"-";
      for (int i = 0; i < plan->rlimit_count; i++) {
        char *resource = numbers[5 + 2 * i], *value = numbers[6 + 2 * i];
        snprintf(resource, sizeof numbers[0], "%d", plan->rlimits[i].resource);
        snprintf(value, sizeof numbers[0], "%llu", (unsigned long long)plan->rlimits[i].value);
        words[at++] = resource;
        words[at++] = value;
      }
      words[at++] = (char *)path;
      for (size_t i = 0; i < count; i++) words[at++] = plan->argv[i];
      launch = core;
      launch_argv = words;
    }
  }
  pid_t pid = -1;
  posix_spawn_file_actions_t actions;
  posix_spawnattr_t attributes;
  if (!failure) failure = posix_spawn_file_actions_init(&actions);
  if (!failure) {
    failure = posix_spawnattr_init(&attributes);
    if (!failure) {
      int flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK;
      if (plan->process_group && !leads_session) flags |= POSIX_SPAWN_SETPGROUP;
      flags |= POSIX_SPAWN_SETSIGDEF;
      sigset_t defaults;
      sigemptyset(&defaults);
      if (sigpipe_ignored_here) sigaddset(&defaults, SIGPIPE);
      sigaddset(&defaults, SIGINT);
      sigaddset(&defaults, SIGTERM);
      failure = posix_spawnattr_setflags(&attributes, (short)flags);
      if (!failure) failure = posix_spawnattr_setsigmask(&attributes, &plan->mask);
      if (!failure) failure = posix_spawnattr_setsigdefault(&attributes, &defaults);
      /* TODO: posix_spawn_file_actions_addchdir, which macOS 26 adds and
       * deprecates this for, once the build's macOS deployment target
       * is 26 or later. */
      if (!failure && plan->cwd != NULL)
        failure = posix_spawn_file_actions_addchdir_np(&actions, plan->cwd);
      for (int t = 0; !failure && t <= top; t++) {
        if (pinned[t] >= 0) {
          /* Apple's libc refuses a copy at OPEN_MAX (10240) or past it,
           * EBADF: one lands there only where every number from `top` + 2
           * to it is open, under a soft limit set past 10240. */
          failure = posix_spawn_file_actions_adddup2(&actions, pinned[t], t);
        } else if (t < 3) {
          if (fcntl(t, F_GETFD) >= 0) failure = posix_spawn_file_actions_addinherit_np(&actions, t);
          else if (errno != EBADF) failure = errno;
        }
      }
      /* A trampoline holds the status pipe, above the program's own
       * descriptors where the program has none (core/sandbox_rules.c's `cosmic_trampoline`). */
      if (!failure && trampolined)
        failure = posix_spawn_file_actions_adddup2(&actions, plan->status_write, top + 1);
      if (!failure && profiled)
        failure = posix_spawn_file_actions_adddup2(&actions, profile_pipe[0], top + 2);
      /* posix_spawn has no step for a limit: the child inherits this
       * process's, lowered for the call alone, across which this one
       * thread opens nothing. The kernel's dup2 refuses a target at or
       * past the child's limit, so where the user's is no higher than
       * `top` the child's is `top` + 1, the least that holds what it is
       * handed -- and a child that is this program records that as the
       * limit it started with, which its own host programs get, not the
       * user's: the user's would refuse it the descriptor it is handed.
       * A raise back that is refused leaves this process at the lowered
       * limit, which its children then get as it is. A trampoline is
       * handed the limit to lower itself to instead, before it applies
       * the profile, whose own work opens files. */
      if (!failure && trampolined) {
        failure = posix_spawn(&pid, launch, &actions, &attributes, launch_argv, plan->envp);
      } else if (!failure) {
        struct rlimit raised;
        bool lowered = getrlimit(RLIMIT_NOFILE, &raised) == 0 &&
                       restore_descriptor_limit((rlim_t)top + 1);
        failure = posix_spawn(&pid, launch, &actions, &attributes, launch_argv, plan->envp);
        if (lowered && setrlimit(RLIMIT_NOFILE, &raised) != 0) descriptor_limit_raised = false;
      }
      posix_spawnattr_destroy(&attributes);
    }
    posix_spawn_file_actions_destroy(&actions);
  }
  cosmic_free(words);
  for (int t = 0; t <= top; t++) {
    if (pinned[t] >= 0) close(pinned[t]);
  }
  /* The child holds the read end now, or never started. A write that
   * fails leaves the trampoline a pipe cut short, which it refuses and
   * reports on the status pipe, or one that ended already. */
  if (profile_pipe[0] >= 0) close(profile_pipe[0]);
  if (profile_pipe[1] >= 0) {
    if (!failure) (void)cosmic_write_whole(profile_pipe[1], payload, payload_length);
    close(profile_pipe[1]);
  }
  cosmic_free(payload);
  if (failure) {
    *error = failure;
    return -1;
  }
  return pid;
}
#endif

/* The stack a Linux child runs `spawn_child` (core/sandbox_root.c) on, above a guard page:
 * the most it needs is `build_root` (core/sandbox_root.c)'s paths and a libc's formatting, well
 * under this, and only the pages it touches are ever made. */
#define SPAWN_STACK_SIZE (256 * 1024)

/* Starts the child `plan` describes, with every signal blocked across
 * its start, so no handler of the parent's runs in the child, which
 * shares its memory on Linux: the child's pid, or -1 and the errno in
 * `error`.
 * Not fork, whose copy of a large parent's page tables costs more than
 * the rest of a start together (4.4 ms of the test runner's 8.2 ms per
 * test at 150 MB). On Linux, clone(CLONE_VM | CLONE_VFORK): not
 * posix_spawn, which has no step for a namespace, a pivoted root,
 * Landlock or a seccomp filter, and not vfork: the child runs on a
 * stack of its own, so nothing it calls can overwrite a frame the
 * parent returns to, and the static analyzer has no vfork to refuse.
 * On Darwin, which has no sandbox to set up, posix_spawn
 * ([`spawn_program`]), which covers every step a child takes there.
 * Every signal is blocked across the whole start, not only its first
 * steps, so a child hung in setup -- a chdir or an unveiled path on a
 * FUSE or NFS mount that stopped responding -- holds a SIGTERM sent it
 * pending for as long as it hangs, and only SIGKILL ends it. */
static pid_t start_child (struct spawn_plan *plan, int *error) {
  sigset_t every;
  sigfillset(&every);
  if (sigprocmask(SIG_SETMASK, &every, &plan->mask) != 0) {
    *error = errno;
    return -1;
  }
  pid_t pid = -1;
#if defined(__linux__)
  long page = sysconf(_SC_PAGESIZE);
  if (page <= 0) page = 4096;
  /* One stack, or, for an unveiled child, three: its own, its init's and
   * its program's (core/sandbox_root.c's `start_unveiled`) -- and a fourth for the process
   * that maps one that gives root up (core/sandbox_root.c's `map_from_outside`) -- each above a
   * guard page of its own. */
  size_t each = SPAWN_STACK_SIZE + (size_t)page;
  int stacks = plan->unveiling ? (plan->dropping ? 4 : 3) : 1;
  size_t size = each * (size_t)stacks;
  char *stack = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  int guarded = stack != MAP_FAILED;
  for (int s = 0; guarded && s < stacks; s++) {
    guarded = mprotect(stack + each * (size_t)s, (size_t)page, PROT_NONE) == 0;
  }
  if (stack == MAP_FAILED) {
    *error = errno;
  } else if (!guarded) {
    *error = errno;
    munmap(stack, size);
  } else {
    if (plan->unveiling) {
      plan->init_stack = stack + each * 2;
      plan->program_stack = stack + each * 3;
      if (plan->dropping) plan->helper_stack = stack + each * 4;
    }
    pid = clone(spawn_child, stack + each, CLONE_VM | CLONE_VFORK | SIGCHLD, plan);
    if (pid < 0) *error = errno;
    /* The child has exec'd or ended, and an unveiled one has waited for
     * its init's exec and its program's: every stack is done with. */
    munmap(stack, size);
  }
#else
  pid = spawn_program(plan, error);
#endif
  sigprocmask(SIG_SETMASK, &plan->mask, NULL);
  return pid;
}

#if defined(__linux__)
/* An unveiled child's init and program, each this process's own child
 * (core/sandbox_root.c's `start_unveiled`), until the init is reaped: `program` is -1 once the
 * program has been, and `init` once the init has. */
struct sandbox_pair {
  pid_t init;
  pid_t program;
  /* The directory an unmapped child's root is built on, which holds its
   * root's mount points and what it wrote to its /tmp, or NULL. */
  struct root_directory *root;
};

/* A directory an unmapped child's root was built on: its absolute path,
 * the device and inode it had when made, and how many directories
 * [`hoist`] has named in it. libc's, as the table of pairs is. */
struct root_directory {
  struct root_directory *next;
  dev_t dev;
  ino_t ino;
  unsigned hoisted;
  char path[];
};

/* The root directories of children that have ended, still to be removed
 * ([`remove_roots`]). */
static struct root_directory *left_roots;

/* Every such pair this process has not seen the end of, in `pairs`,
 * `pair_count` of them in room for `pair_room`. Room is made before a
 * child starts ([`sandbox_room`]), so recording one never fails. */
static struct sandbox_pair *pairs;
static size_t pair_count, pair_room;

/* Room for one more pair: true, or false with errno ENOMEM. */
static bool sandbox_room (void) {
  if (pair_count < pair_room) return true;
  size_t room = pair_room == 0 ? 16 : pair_room * 2;
  /* libc's: the table lives as long as the process and is never freed,
   * so on the checked core's counted heap it would read as a leak in any
   * test that measures the heap across a first unveiled spawn. */
  struct sandbox_pair *grown = realloc(pairs, room * sizeof *grown);
  if (grown == NULL) {
    errno = ENOMEM;
    return false;
  }
  pairs = grown;
  pair_room = room;
  return true;
}

/* This moment on the monotonic clock, in nanoseconds. */
static int64_t monotonic_ns (void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

/* How long a killed sandbox's processes are waited for: one that
 * outlasts it is stuck in an uninterruptible wait, which the kernel
 * cannot end. */
#define REAP_NS 1000000000

/* Reaps `pid`, a child that was sent SIGKILL or ends with one that was,
 * waiting until `deadline` ([`monotonic_ns`]) at most: whether it was
 * reaped, by this or before it. */
static bool reap_by (pid_t pid, int64_t deadline) {
  /* Its end is waited for on a pidfd where the kernel gives one, and
   * looked for every tenth of a millisecond where not, until the
   * deadline, however often a signal breaks the wait. */
  int watched = (int)syscall(SYS_pidfd_open, pid, 0);
  bool reaped = false;
  for (;;) {
    int ignored;
    pid_t answer = waitpid(pid, &ignored, WNOHANG);
    if (answer == pid || (answer < 0 && errno == ECHILD)) {
      reaped = true;
      break;
    }
    int64_t left = deadline - monotonic_ns();
    if (left <= 0) break;
    if (watched >= 0) {
      struct pollfd ended = { watched, POLLIN, 0 };
      int milliseconds = (int)((left + 999999) / 1000000);
      if (poll(&ended, 1, milliseconds) < 0 && errno != EINTR) break;
    } else {
      struct timespec pause = { 0, left < 100000 ? (long)left : 100000 };
      nanosleep(&pause, NULL);
    }
  }
  if (watched >= 0) close(watched);
  return reaped;
}

/* Ends the sandbox of `init`, an unveiled child's init this process has
 * not reaped, whose pid is so still its own: SIGKILL ends every process
 * left in its namespace before the init itself ends. `program` is its
 * program, or -1 where that is reaped or never started, and is reaped
 * first: the init waits for every process of its namespace to be reaped
 * before it ends, and the program is this process's child. Whether the
 * init was reaped by `deadline`. */
static bool end_sandbox (pid_t init, pid_t program, int64_t deadline) {
  kill(init, SIGKILL);
  if (program > 0) (void)reap_by(program, deadline);
  return reap_by(init, deadline);
}

/* What a removal of root directories may still take before it stops:
 * `steps`, and the time until `deadline` ([`monotonic_ns`]), after which
 * `steps` is 0. Another sandbox given the directory above a root may write
 * there as fast as it is removed, so nothing else ends every removal. */
struct root_budget {
  size_t steps;
  int64_t deadline;
};

/* A removal of a root directory under way: the directory, what it may
 * still take, and whether this pass over it has changed anything. */
struct root_removal {
  int top;
  unsigned *hoisted;
  struct root_budget *budget;
  bool moved;
};

/* Takes one step of `removal`, one entry looked at or one name tried:
 * whether it may be taken. */
static bool may_step (struct root_removal *removal) {
  struct root_budget *budget = removal->budget;
  if (budget->steps > 0 && monotonic_ns() >= budget->deadline) budget->steps = 0;
  if (budget->steps == 0) return false;
  budget->steps--;
  return true;
}

/* The directory `name` in the one `parent` holds, opened through no link
 * and made one its owner, whom the child ran as, may list and empty,
 * whatever mode the child gave it. A process held to promises without
 * `fattr` is refused the change, and so may be left the directory. The
 * descriptor, or -1 with errno. */
static int open_to_empty (int parent, const char *name) {
  const int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
  int fd = openat(parent, name, flags);
  if (fd < 0 && errno == EACCES && fchmodat(parent, name, 0700, AT_SYMLINK_NOFOLLOW) == 0)
    fd = openat(parent, name, flags);
  struct stat st;
  if (fd >= 0 && fstat(fd, &st) == 0 && (st.st_mode & 0700) != 0700) (void)fchmod(fd, 0700);
  return fd;
}

/* The listing of the directory `fd` holds, which it takes, -1 where it
 * was not opened; NULL where there is none. */
static DIR *listing (int fd) {
  DIR *dir = fd >= 0 ? fdopendir(fd) : NULL;
  if (dir == NULL && fd >= 0) close(fd);
  return dir;
}

/* The name [`hoist`] gives the `number`th directory it moves. */
static void hoisted_name (char *name, size_t room, unsigned number) {
  snprintf(name, room, "hoisted-%u", number);
}

/* Moves the directory `name`, in the one `fd` holds, to the top of the
 * root, under the next name nothing there has. */
static void hoist (struct root_removal *removal, int fd, const char *name) {
  /* A directory moved to another parent has its `..` written, so it must
   * be writable itself. */
  int moving = open_to_empty(fd, name);
  if (moving >= 0) close(moving);
  int refused = EEXIST;
  while ((refused == EEXIST || refused == ENOTEMPTY || refused == ENOTDIR) && may_step(removal)) {
    char to[32];
    hoisted_name(to, sizeof to, (*removal->hoisted)++);
    refused = renameat(fd, name, removal->top, to) == 0 ? 0 : errno;
  }
  if (refused == 0) removal->moved = true;
}

/* Empties the directory `name` at the top of the root, moving each
 * directory in it that is not empty to the top too, and removes it: so
 * no walk goes deeper than this, however deep a tree the child made. */
static void remove_directory (struct root_removal *removal, const char *name) {
  int fd = open_to_empty(removal->top, name);
  DIR *dir = listing(fd);
  if (dir == NULL) return;
  struct dirent *entry;
  while ((entry = readdir(dir)) != NULL) {
    if (cosmic_dot_entry(entry->d_name)) continue;
    if (!may_step(removal)) break;
    if (unlinkat(fd, entry->d_name, 0) == 0 || unlinkat(fd, entry->d_name, AT_REMOVEDIR) == 0)
      removal->moved = true;
    else if (errno == ENOTEMPTY || errno == EEXIST)
      hoist(removal, fd, entry->d_name);
  }
  closedir(dir);
  if (unlinkat(removal->top, name, AT_REMOVEDIR) == 0) removal->moved = true;
}

/* One pass over the top of the root: removes each entry there, and each
 * directory the pass moved there. */
static void remove_top (struct root_removal *removal) {
  unsigned next = *removal->hoisted;
  int fd = openat(removal->top, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  DIR *dir = listing(fd);
  if (dir == NULL) return;
  struct dirent *entry;
  while ((entry = readdir(dir)) != NULL) {
    if (cosmic_dot_entry(entry->d_name)) continue;
    if (!may_step(removal)) break;
    if (unlinkat(fd, entry->d_name, 0) == 0 || unlinkat(fd, entry->d_name, AT_REMOVEDIR) == 0)
      removal->moved = true;
    else if (errno == ENOTEMPTY || errno == EEXIST)
      remove_directory(removal, entry->d_name);
  }
  closedir(dir);
  for (; next != *removal->hoisted && may_step(removal); next++) {
    char name[32];
    hoisted_name(name, sizeof name, next);
    remove_directory(removal, name);
  }
}

/* What came of a call to remove a root: it is gone, or another directory
 * is in its place; its budget ran out; or something refused, which may
 * pass, as a lack of descriptors does, a process that writes there still,
 * or a mode a child gave the directory above it. */
enum root_outcome { ROOT_GONE, ROOT_UNFINISHED, ROOT_REFUSED };

/* What the refusal `number`, met on the way to a root, makes of it. */
static enum root_outcome refused_root (int number) {
  return number == ENOENT || number == ENOTDIR || number == ELOOP ? ROOT_GONE : ROOT_REFUSED;
}

/* Removes `root`, the root of an unveiled child whose init is reaped, and
 * all of it, where its absolute path still leads to the directory that was
 * made for it. The path is resolved again here, and a child given a grant
 * above it could have swapped a directory the path passes through for a
 * link: so the walk starts from a descriptor of the directory, opened
 * through no link and known by its inode. An entry that cannot be removed
 * is passed over, and the rest removed. `budget` is less on return by what
 * it took ([`may_step`]). A directory put in the root's place between the
 * look at it and its opening may be given its owner's modes
 * ([`open_to_empty`]), and an empty one put there later is removed; no
 * other is changed. A root whose name was given to something else when it
 * was looked for is not looked for again. */
static enum root_outcome remove_root (struct root_directory *root, struct root_budget *budget) {
  const char *slash = strrchr(root->path, '/');
  if (slash == NULL || slash[1] == '\0') return ROOT_GONE;
  char parent[PATH_MAX];
  size_t length = slash == root->path ? 1 : (size_t)(slash - root->path);
  if (length >= sizeof parent) return ROOT_GONE;
  memcpy(parent, root->path, length);
  parent[length] = '\0';
  /* The checked core's fault point "remove_root" stands for a process
   * with no descriptor left. */
  int above = COSMIC_FAULT("remove_root") ? (errno = EMFILE, -1) : open(parent, O_PATH | O_DIRECTORY | O_CLOEXEC);
  if (above < 0) return refused_root(errno);
  struct stat found;
  int top = -1;
  if (fstatat(above, slash + 1, &found, AT_SYMLINK_NOFOLLOW) == 0) {
    if (found.st_dev == root->dev && found.st_ino == root->ino) top = open_to_empty(above, slash + 1);
    else errno = ENOENT;
  }
  enum root_outcome outcome = top < 0 ? refused_root(errno) : ROOT_REFUSED;
  if (top >= 0 && (fstat(top, &found) != 0 || found.st_dev != root->dev || found.st_ino != root->ino)) {
    close(top);
    top = -1;
    outcome = ROOT_GONE;
  }
  struct root_removal removal = { top, &root->hoisted, budget, true };
  /* Again while a pass changes something: a directory's listing may pass
   * over an entry while others are removed. */
  while (top >= 0 && removal.moved) {
    if (unlinkat(above, slash + 1, AT_REMOVEDIR) == 0) {
      outcome = ROOT_GONE;
      break;
    }
    removal.moved = false;
    remove_top(&removal);
    if (budget->steps == 0) {
      outcome = ROOT_UNFINISHED;
      break;
    }
  }
  if (top >= 0) close(top);
  close(above);
  return outcome;
}

/* The steps each root is given in the first round of a removal of them
 * all, twice as many in each round after it. */
#define ROOT_ROUND_STEPS 256

/* Removes the roots of children that have ended, in up to `steps` steps
 * and `nanoseconds`, in rounds that give each root as much, so one that
 * another process keeps filling does not keep the others. What is left
 * then is left for the next call. */
static void remove_roots (size_t steps, int64_t nanoseconds) {
  int64_t deadline = monotonic_ns() + nanoseconds;
  struct root_directory *refused = NULL;
  for (size_t round = ROOT_ROUND_STEPS; left_roots != NULL && steps > 0 && monotonic_ns() < deadline;
       round = round > SIZE_MAX / 2 ? round : round * 2) {
    for (struct root_directory **at = &left_roots; *at != NULL && steps > 0;) {
      struct root_directory *root = *at;
      size_t given = round < steps ? round : steps;
      struct root_budget budget = { given, deadline };
      enum root_outcome outcome = remove_root(root, &budget);
      steps -= given - budget.steps;
      if (outcome == ROOT_UNFINISHED) {
        at = &root->next;
        continue;
      }
      *at = root->next;
      if (outcome == ROOT_GONE) {
        free(root);
      } else {
        root->next = refused;
        refused = root;
      }
    }
  }
  struct root_directory **end = &left_roots;
  while (*end != NULL) end = &(*end)->next;
  *end = refused;
}

/* Leaves `root` to be removed ([`remove_roots`]). */
static void leave_root (struct root_directory *root) {
  root->next = left_roots;
  left_roots = root;
}

/* How long the removal of ended children's roots holds a wait or a start, and this
 * process's exit or exec, which is the last to try and so takes longer. */
#define ROOT_START_NS 1000000000
#define ROOT_LAST_NS INT64_C(10000000000)

void cosmic_remove_left_roots (void) {
  remove_roots(SIZE_MAX, ROOT_LAST_NS);
}

/* The most steps one wait takes to remove ended children's roots, so it
 * takes no longer for a child that wrote many: the next start of an
 * unveiled child, or this process's exit or exec, removes what is left.
 * TODO: remove the roots a process left that a signal ended before that,
 * or that exec'd with such a child running, which waits on a sweep, by a
 * later start, of the root directories in TMPDIR no process holds. */
#define ROOT_STEPS_A_WAIT 1024

/* Forgets the pair at `at`, whose init is reaped, leaving its root's
 * directory to be removed ([`remove_roots`]): no process of the
 * child's namespaces is left then to write to it. */
static void forget_pair (size_t at) {
  struct root_directory *root = pairs[at].root;
  if (root != NULL) leave_root(root);
  pairs[at] = pairs[--pair_count];
}

/* At this process's exit ([`keep_root`] asks for it, and [`sys.exit`], which
 * runs no exit handler, calls it): ends each sandbox whose root is a directory
 * here, which the kernel would end with this process anyway
 * (core/sandbox_root.c's `cosmic_sandbox_init`), and removes every such
 * directory. One whose processes outlast [`REAP_NS`], for all of them
 * together, keeps its directory, as does one not removed in
 * [`ROOT_LAST_NS`]. */
void cosmic_end_sandboxes (void) {
  int64_t deadline = monotonic_ns() + REAP_NS;
  for (size_t at = 0; at < pair_count;) {
    if (pairs[at].root != NULL && end_sandbox(pairs[at].init, pairs[at].program, deadline)) forget_pair(at);
    else at++;
  }
  cosmic_remove_left_roots();
}

/* The record of the directory `path`, made with `dev` and `ino`, which
 * is removed at this process's exit at the latest; NULL where there is no
 * memory for it, which leaves the directory behind. */
static struct root_directory *keep_root (const char *path, dev_t dev, ino_t ino) {
  size_t length = strlen(path) + 1;
  struct root_directory *root = malloc(sizeof *root + length);
  if (root == NULL) return NULL;
  root->next = NULL;
  root->dev = dev;
  root->ino = ino;
  root->hoisted = 0;
  memcpy(root->path, path, length);
  static bool asked;
  if (!asked) asked = atexit(cosmic_end_sandboxes) == 0;
  return root;
}

/* Ends the sandbox of the pair at `at`, whose program is gone
 * ([`end_sandbox`]). A pair whose init is reaped is forgotten; one whose
 * init outlasts the second is kept, for [`end_sandbox_inits`] to reap
 * later. */
static void end_sandbox_init (size_t at) {
  pairs[at].program = -1;
  if (end_sandbox(pairs[at].init, -1, monotonic_ns() + REAP_NS)) forget_pair(at);
}

/* Reaps, without waiting, every init whose program is gone and that a
 * second was not enough for ([`end_sandbox_init`]). */
static void end_sandbox_inits (void) {
  for (size_t at = 0; at < pair_count;) {
    int ignored;
    if (pairs[at].program < 0 && waitpid(pairs[at].init, &ignored, WNOHANG) != 0) {
      forget_pair(at);
    } else {
      at++;
    }
  }
}

/* What a wait that reaped `pid` means for the pairs: a program's reaping
 * ends its init ([`end_sandbox_init`]), and an init's forgets its pair. */
static void sandbox_reaped (pid_t pid) {
  for (size_t at = 0; at < pair_count; at++) {
    if (pairs[at].program == pid) {
      end_sandbox_init(at);
      return;
    }
    if (pairs[at].init == pid) {
      forget_pair(at);
      return;
    }
  }
}
#endif

COSMIC_SYSCALL(sandbox_inits, 0) {
#if defined(__linux__)
  if (pair_count > (size_t)INT_MAX) return luaL_error(L, "too many sandboxes");
  lua_createtable(L, (int)pair_count, 0);
  for (size_t at = 0; at < pair_count; at++) {
    lua_pushinteger(L, (lua_Integer)pairs[at].init);
    lua_rawseti(L, -2, (lua_Integer)at + 1);
  }
#else
  lua_newtable(L);
#endif
  return 1;
}

/* The fields of `spawn`'s options, its one argument, in the order its
 * start reads them: [`unpack_options`] places field k at stack slot k + 1,
 * and every refusal names the field, as argument 1. */
static const char *const SPAWN_FIELDS[] = {
  "path", "argv", "environment", "cwd", "stdin", "stdout", "stderr", "process_group", "fds",
  "sandbox", "credentials", "terminal", "ends_with_parent",
};
enum { SPAWN_FIELD_COUNT = sizeof SPAWN_FIELDS / sizeof SPAWN_FIELDS[0] };

/* Raises, naming `what` and the key, for a key of the table at `table`
 * that `known` does not list, whole, NUL and all: a misspelled sandbox
 * field passed over would start the child without the hold its caller
 * asked for. A table with a metatable raises too, since its fields are
 * read raw and one its metatable answers for would be passed over. */
static void refuse_unknown_keys (lua_State *L, int table, const char *const *known, size_t count,
                                 const char *what) {
  table = lua_absindex(L, table);
  if (lua_getmetatable(L, table))
    luaL_argerror(L, 1, lua_pushfstring(L, "%s: must be a plain table, with no metatable", what));
  lua_pushnil(L);
  while (lua_next(L, table) != 0) {
    lua_pop(L, 1);
    bool listed = false;
    if (lua_type(L, -1) == LUA_TSTRING) {
      size_t length;
      const char *key = lua_tolstring(L, -1, &length);
      for (size_t i = 0; i < count && !listed; i++)
        listed = strlen(known[i]) == length && memcmp(key, known[i], length) == 0;
      if (!listed)
        luaL_argerror(L, 1, lua_pushfstring(L, "%s: %s is not one of its fields", what, key));
    } else {
      luaL_argerror(L, 1, lua_pushfstring(L, "%s: a key of type %s is not one of its fields", what,
                                          luaL_typename(L, -1)));
    }
  }
}

/* `spawn`'s options, argument 1, checked for keys it does not take and
 * read into stack slots 1 to SPAWN_FIELD_COUNT in the order of
 * `SPAWN_FIELDS`, nil for a field left out, so each part of the start
 * reads its field by its slot. The options table is left above them. */
static void unpack_options (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  /* A C function is promised LUA_MINSTACK free slots beyond its
   * arguments, and the start after this pushes as many as it did when
   * its fields came as arguments: room for the fields comes first. */
  luaL_checkstack(L, SPAWN_FIELD_COUNT + LUA_MINSTACK, "spawn's options");
  refuse_unknown_keys(L, 1, SPAWN_FIELDS, SPAWN_FIELD_COUNT, "options");
  lua_settop(L, 1);
  for (int i = 0; i < SPAWN_FIELD_COUNT; i++) {
    lua_pushstring(L, SPAWN_FIELDS[i]);
    lua_rawget(L, 1);
  }
  lua_rotate(L, 1, -1);
}

/* `spawn`'s standard stream field at slot `arg`: the descriptor the
 * child has in that stream's place, or -1 to inherit it. */
static int stream_source (lua_State *L, int arg) {
  if (lua_isnoneornil(L, arg)) return -1;
  if (!lua_isinteger(L, arg))
    return luaL_argerror(L, 1, lua_pushfstring(L, "%s: descriptor must be an integer", SPAWN_FIELDS[arg - 1]));
  lua_Integer value = lua_tointeger(L, arg);
  if (value < 0 || value > INT_MAX)
    return luaL_argerror(L, 1, lua_pushfstring(L, "%s: descriptor is out of range", SPAWN_FIELDS[arg - 1]));
  cosmic_argfd(L, 1, value);
  return (int)value;
}

/* Whether `spawn`'s descriptor map hands the artifact descriptor on as
 * [`Proc.relaunch`] does: the retained descriptor, as the descriptor the
 * child's environment (slot 3) names its artifact's, from a process
 * that can still run its own core. A child that is this core -- started
 * directly, through a `#!` line naming it, or through a program that
 * runs it (`setsid`) -- adopts it as its own artifact and refuses it to
 * its Lua in turn (core/check.h's `cosmic_checkfd`). Any other program
 * could read the database through it; the hand-on cannot tell which
 * runs, so it holds only where running this program is allowed at all,
 * and so what it carries is a declared input (a `tool`'s): a process
 * held from running its core (`artifact_kept`) is refused it, and so is
 * a map that hands it on as anything but the child's artifact. */
static bool handed_on (lua_State *L, lua_Integer target, lua_Integer fd) {
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
  if (artifact_kept || artifact == NULL || fd != (lua_Integer)artifact->fd ||
      artifact->host || !lua_istable(L, 3))
    return false;
  lua_getfield(L, 3, COSMIC_PORTABLE_ENV_ARTIFACT_FD);
  int exact = 0;
  lua_Integer named = lua_type(L, -1) == LUA_TSTRING ? lua_tointegerx(L, -1, &exact) : 0;
  lua_pop(L, 1);
  return exact && named == target;
}

/* The value of the variable `name` in `envp`, NULL where it has none. */
static const char *entry_value (char **envp, const char *name) {
  size_t length = strlen(name);
  for (size_t i = 0; envp[i] != NULL; i++) {
    if (strncmp(envp[i], name, length) == 0 && envp[i][length] == '=') return envp[i] + length + 1;
  }
  return NULL;
}

/* Whether a child given `envp` takes this process's relay
 * (core/profile.h's `cosmic_profile_relay`): it names no COSMIC_PROFILE,
 * not even an empty one, which opts it out, and no COSMIC_PROFILE_FD but
 * the one this process was given. */
static bool relay_wanted (char **envp) {
  if (entry_value(envp, "COSMIC_PROFILE") != NULL) return false;
  const char *named = entry_value(envp, "COSMIC_PROFILE_FD");
  const char *own = getenv("COSMIC_PROFILE_FD");
  return named == NULL || (own != NULL && strcmp(named, own) == 0);
}

/* Whether `path` is the file this process's core runs from; false for a
 * NULL `path`, which a start that hands nothing passes, so that every
 * start enters it. */
static bool runs_own_core (const char *path) {
  if (path == NULL) return false;
  char core[PATH_MAX];
  struct stat ran, running;
  if (!cosmic_executable_path(core, sizeof core)) return false;
  if (stat(path, &ran) != 0 || stat(core, &running) != 0) return false;
  return ran.st_dev == running.st_dev && ran.st_ino == running.st_ino;
}

/* Tells that a program at `path` was started which is not this one, by its
 * core or its file: it does not tell what it reads, and may read this
 * program's file (`cat`, `unzip`) or start this program without the name
 * of where to tell (`env -i`). A `path` this process does not find is
 * none it knows. */
void cosmic_observe_started (lua_State *L, const char *path) {
  if (runs_own_core(path)) return;
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
  struct stat ran;
  if (artifact != NULL && stat(path, &ran) == 0 && (uint64_t)ran.st_dev == artifact->device &&
      (uint64_t)ran.st_ino == artifact->inode)
    return;
  const char *name = strrchr(path, '/');
  char why[96];
  snprintf(why, sizeof why, "it started %s, which tells nothing of what it reads", name != NULL ? name + 1 : path);
  cosmic_store_observe_all(why);
}

/* What `spawn`'s descriptor arguments ask: the standard streams
 * (slots 5 to 7) and the map of the rest (slot 9). `source[t]`
 * is the parent descriptor the child sees as t, or -1: for 0..2 that
 * means inherit, above that it means closed. `*top` is the highest child
 * descriptor named, at least 2. Raises for a malformed argument; returns
 * 0, or the errno of a descriptor named that is not open. */
static int read_descriptors (lua_State *L, int *source, int *top) {
  for (int i = 0; i <= CHILD_FD_MAX; i++) source[i] = -1;
  source[0] = stream_source(L, 5);
  source[1] = stream_source(L, 6);
  source[2] = stream_source(L, 7);
  *top = 2;
  if (!lua_isnoneornil(L, 9)) {
    if (!lua_istable(L, 9)) return luaL_argerror(L, 1, "fds: must be a table of descriptors");
    lua_pushnil(L);
    while (lua_next(L, 9) != 0) {
      if (!lua_isinteger(L, -2) || !lua_isinteger(L, -1))
        return luaL_argerror(L, 1, "fds: descriptors must map integers to integers");
      lua_Integer target = lua_tointeger(L, -2);
      lua_Integer value = lua_tointeger(L, -1);
      if (target < 3 || target > CHILD_FD_MAX)
        return luaL_argerror(L, 1, "fds: a child descriptor must be 3 to 255");
      if (value < 0 || value > INT_MAX)
        return luaL_argerror(L, 1, "fds: descriptor is out of range");
      if (!handed_on(L, target, value)) cosmic_argfd(L, 1, value);
      source[target] = (int)value;
      if (target > *top) *top = (int)target;
      lua_pop(L, 1);
    }
  }
  for (int t = 0; t <= *top; t++) {
    if (source[t] >= 0 && fcntl(source[t], F_GETFD) < 0) return errno;
  }
  return 0;
}

/* What `spawn`'s sandbox (slot 10) and credentials (slot 11)
 * ask, read and checked before anything is made for the child. The
 * strings it points at are those of the tables given, which stay on the
 * stack for the call. */
struct spawn_options {
  int promising;
  unsigned promise_bits;
  /* The socket families the child may make (COSMIC_SOCKETS_ bits). */
  unsigned sockets;
  struct spawn_rlimit rlimits[SPAWN_RLIMIT_MAX];
  int rlimit_count;
  int granting;
  int grant_count;
  /* The grants, in arrays of the room made for them, in Lua userdata the
   * stack slots `grants_anchor` and `unveil_anchor` hold. */
  const char **grant_paths;
  unsigned *grant_letters;
  /* Each grant's target, PATH_MAX bytes a grant: the path of the file its
   * descriptor opened, which `grants_ruleset` writes, or "" for none. */
  char *grant_targets;
  int grants_anchor;
  /* Each unveiled path, the name it is bound at instead of its own or
   * NULL, and what is said of it: `unveil_room` entries of each. */
  int unveiling;
  int unveil_count;
  int unveil_room;
  int unveil_anchor;
  const char **unveiled;
  const char **unveiled_at;
  int *unveiled_writable;
  int *unveiled_noexec;
  int *unveiled_idmap;
  /* Each path's descriptor, which the root binds in place of the path
   * resolved again, or -1 (a bind's `fd`). */
  int *unveiled_fd;
  int idmapping;
  int offline;
  int online;
  int noexec_scratch;
  /* Whether a handed socket the hold cannot govern refuses the start
   * (`setup.whole`). */
  int whole;
  /* The relay's channel, or -1 for none, and its two ports. */
  int relay_channel;
  int relay_ports[2];
#if defined(__APPLE__)
  /* Where the profile's text and its parameters, names and values
   * alternating, are: in the strings of the tables given. */
  const char *seatbelt_profile;
  const char **seatbelt_words;
  int seatbelt_count;
  /* The stack slot that holds `seatbelt_words`, a userdata. */
  int seatbelt_anchor;
  bool seatbelt_boot;
#endif
  int strict;
  int proc_only;
  unsigned long tmp_bytes;
  int tmp_exec;
  /* Whether an unveiling sandbox that is not strict may show the host's
   * /proc, read-only, where the kernel refuses a procfs of its own
   * (unveil's `host_proc`). */
  int host_proc;
  /* The user and group an unveiled child gives root up for. */
  int dropping;
  uid_t drop_uid;
  gid_t drop_gid;
  /* The user and group a child that is not sandboxed runs as. */
  int credentials;
  uid_t credential_user;
  gid_t credential_group;
};

/* The name an unveiled path is bound at, the string at -1 (`what`
 * names it in an error): absolute, plain, not /, beneath no /.old (the
 * root's own, where the old root is put aside as it pivots). That no
 * other path is bound at it too is [`refuse_shared_names`]'s, once
 * every name is read. */
static const char *bound_name (lua_State *L, const char *what,
                               const char *refused, const char *old_refused) {
  const char *name = plain_field(L, -1, 1, "sandbox", what);
  size_t length = strlen(name);
  if (!plain_name(name) || length < 2 || name[length - 1] == '/')
    luaL_argerror(L, 1, lua_pushfstring(L, "sandbox: %s", refused));
  if (strcmp(name, "/.old") == 0 || strncmp(name, "/.old/", 6) == 0)
    luaL_argerror(L, 1, lua_pushfstring(L, "sandbox: %s", old_refused));
  return name;
}

/* An unveiled path by a key it sorts on (the name it is bound at, or
 * its path), with its path and where it was given. */
struct keyed_path {
  const char *key;
  const char *path;
  int index;
};

/* By key, then by path. */
static int compare_keyed (const void *a, const void *b) {
  const struct keyed_path *x = a, *y = b;
  int by_key = strcmp(x->key, y->key);
  return by_key != 0 ? by_key : strcmp(x->path, y->path);
}

/* Raises where two of the unveiled paths `o` holds are bound at one
 * name, but for one path given more than once that one entry of `at`
 * names (`from_at`, NULL for none), which binds them all there: the
 * names sorted once, in memory Lua owns, and each beside the next
 * compared, so thousands of binds are not compared pair by pair. */
static void refuse_shared_names (lua_State *L, const struct spawn_options *o, const char *from_at) {
  struct keyed_path *bound = lua_newuserdatauv(L, ((size_t)o->unveil_count + 1) * sizeof *bound, 0);
  size_t count = 0;
  for (int i = 0; i < o->unveil_count; i++) {
    if (o->unveiled_at[i] != NULL)
      bound[count++] = (struct keyed_path){ o->unveiled_at[i], o->unveiled[i], i };
  }
  qsort(bound, count, sizeof *bound, compare_keyed);
  for (size_t i = 1; i < count; i++) {
    const struct keyed_path *a = &bound[i - 1], *b = &bound[i];
    if (strcmp(a->key, b->key) != 0) continue;
    if (from_at != NULL && from_at[a->index] && from_at[b->index] && strcmp(a->path, b->path) == 0) continue;
    luaL_argerror(L, 1, "sandbox: two paths are bound at one name");
  }
  lua_pop(L, 1);
}

/* Reads the sandbox's `unveil`, the table on top, into `o`. Raises for a
 * malformed one. */
static void read_unveil (lua_State *L, struct spawn_options *o) {
  static const char *const known[] = { "reads", "writes", "at", "binds", "tmp", "tmp_exec", "host_proc" };
  refuse_unknown_keys(L, -1, known, sizeof known / sizeof known[0], "sandbox: unveil");
  o->unveiling = 1;
  /* Room for each path of `reads`, `writes` and `binds`, made once from
   * their lengths: Lua owns it, so an error below frees it. */
  lua_Integer wanted = 0;
  static const char *const lists[] = { "reads", "writes", "binds" };
  for (int l = 0; l < 3; l++) {
    lua_pushstring(L, lists[l]);
    lua_rawget(L, -2);
    if (lua_istable(L, -1)) wanted += (lua_Integer)lua_rawlen(L, -1);
    lua_pop(L, 1);
  }
  if (wanted > UNVEIL_MAX) luaL_argerror(L, 1, "sandbox: too many unveiled paths");
  size_t room = (size_t)wanted + 1;
  char *block = lua_newuserdatauv(L, room * (2 * sizeof(char *) + 4 * sizeof(int)), 0);
  lua_replace(L, o->unveil_anchor);
  o->unveiled = (const char **)block;
  o->unveiled_at = o->unveiled + room;
  o->unveiled_writable = (int *)(o->unveiled_at + room);
  o->unveiled_noexec = o->unveiled_writable + room;
  o->unveiled_idmap = o->unveiled_noexec + room;
  o->unveiled_fd = o->unveiled_idmap + room;
  o->unveil_room = (int)room;
  for (int w = 0; w < 2; w++) {
    lua_pushstring(L, w == 0 ? "reads" : "writes");
    lua_rawget(L, -2);
    if (!lua_isnil(L, -1)) {
      if (!lua_istable(L, -1)) luaL_argerror(L, 1, "sandbox: unveiled paths must be a list");
      lua_Integer n = (lua_Integer)lua_rawlen(L, -1);
      for (lua_Integer i = 1; i <= n; i++) {
        lua_rawgeti(L, -1, i);
        const char *unveil_path = plain_field(L, -1, 1, "sandbox", "an unveiled path");
        if (unveil_path[0] != '/') luaL_argerror(L, 1, "sandbox: an unveiled path must be absolute");
        if (o->unveil_count >= o->unveil_room) luaL_argerror(L, 1, "sandbox: too many unveiled paths");
        o->unveiled[o->unveil_count] = unveil_path;
        o->unveiled_at[o->unveil_count] = NULL;
        o->unveiled_writable[o->unveil_count] = w;
        o->unveiled_noexec[o->unveil_count] = 0;
        o->unveiled_idmap[o->unveil_count] = 0;
        o->unveiled_fd[o->unveil_count] = -1;
        o->unveil_count++;
        lua_pop(L, 1);
      }
    }
    lua_pop(L, 1);
  }
  /* Paths with more said of each than `reads` and `writes` can: where
   * it is bound, and whether it may not execute. */
  lua_pushliteral(L, "binds");
  lua_rawget(L, -2);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) luaL_argerror(L, 1, "sandbox: unveil's binds must be a list");
    lua_Integer n = (lua_Integer)lua_rawlen(L, -1);
    for (lua_Integer i = 1; i <= n; i++) {
      lua_rawgeti(L, -1, i);
      if (!lua_istable(L, -1)) luaL_argerror(L, 1, "sandbox: a bind is a table");
      static const char *const bind_known[] = { "path", "at", "writable", "noexec", "fd", "idmap" };
      refuse_unknown_keys(L, -1, bind_known, sizeof bind_known / sizeof bind_known[0], "sandbox: a bind");
      if (o->unveil_count >= o->unveil_room) luaL_argerror(L, 1, "sandbox: too many unveiled paths");
      lua_pushliteral(L, "path");
      lua_rawget(L, -2);
      const char *bind_path = plain_field(L, -1, 1, "sandbox", "a bind's path");
      if (bind_path[0] != '/') luaL_argerror(L, 1, "sandbox: a bind's path must be absolute");
      lua_pushliteral(L, "at");
      lua_rawget(L, -3);
      const char *bind_at = NULL;
      if (!lua_isnil(L, -1))
        bind_at = bound_name(L, "the name a bind is at",
                             "a bind is at an absolute name, plain, and not /",
                             "a bind is at no name beneath /.old");
      int at = o->unveil_count;
      lua_pushliteral(L, "writable");
      lua_rawget(L, -4);
      o->unveiled_writable[at] = lua_toboolean(L, -1);
      lua_pushliteral(L, "noexec");
      lua_rawget(L, -5);
      o->unveiled_noexec[at] = lua_toboolean(L, -1);
      lua_pushliteral(L, "idmap");
      lua_rawget(L, -6);
      o->unveiled_idmap[at] = lua_toboolean(L, -1);
      if (o->unveiled_idmap[at]) o->idmapping = 1;
      /* A descriptor this process holds on the file: the root binds the
       * file it holds, which this process may have checked, and fails
       * the start where the path names another by the time the child
       * binds it ([`resolve_unveiled`]). */
      lua_pushliteral(L, "fd");
      lua_rawget(L, -7);
      o->unveiled_fd[at] = -1;
      if (!lua_isnil(L, -1)) {
        if (!lua_isinteger(L, -1)) luaL_argerror(L, 1, "sandbox: a bind's fd must be a descriptor");
        lua_Integer given = lua_tointeger(L, -1);
        if (given < 0 || given > INT_MAX) luaL_argerror(L, 1, "sandbox: a bind's fd must be a descriptor");
        cosmic_argfd(L, 1, given);
        int bind_fd = (int)given;
        if (fcntl(bind_fd, F_GETFD) < 0) luaL_argerror(L, 1, "sandbox: a bind's fd must be open");
        if (o->unveiled_idmap[at]) luaL_argerror(L, 1, "sandbox: a bind with an fd cannot be idmapped");
#if !defined(__linux__)
        luaL_argerror(L, 1, "sandbox: a bind's fd is Linux's alone");
#endif
        o->unveiled_fd[at] = bind_fd;
      }
      o->unveiled[at] = bind_path;
      o->unveiled_at[at] = bind_at;
      o->unveil_count++;
      lua_pop(L, 7);
    }
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "tmp");
  lua_rawget(L, -2);
  if (!lua_isnil(L, -1)) {
    if (!lua_isinteger(L, -1) || lua_tointeger(L, -1) < 1)
      luaL_argerror(L, 1, "sandbox: unveil's tmp is a size in bytes, at least 1");
    o->tmp_bytes = (unsigned long)lua_tointeger(L, -1);
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "tmp_exec");
  lua_rawget(L, -2);
  if (!lua_isnil(L, -1)) {
    if (!lua_isboolean(L, -1)) luaL_argerror(L, 1, "sandbox: unveil's tmp_exec must be a boolean");
    o->tmp_exec = lua_toboolean(L, -1);
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "host_proc");
  lua_rawget(L, -2);
  if (!lua_isnil(L, -1)) {
    if (!lua_isboolean(L, -1)) luaL_argerror(L, 1, "sandbox: unveil's host_proc must be a boolean");
    o->host_proc = lua_toboolean(L, -1);
  }
  lua_pop(L, 1);
  /* The name each path given is bound at instead of its own. */
  lua_pushliteral(L, "at");
  lua_rawget(L, -2);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) luaL_argerror(L, 1, "sandbox: unveil's at must be a table");
    /* The paths by name, sorted once, in memory Lua owns: each path `at`
     * names is a search, and every path it names takes the name. */
    int count = o->unveil_count;
    struct keyed_path *sorted = lua_newuserdatauv(L, ((size_t)count + 1) * (sizeof *sorted + 1), 0);
    char *from_at = (char *)(sorted + count + 1);
    for (int i = 0; i < count; i++) {
      sorted[i] = (struct keyed_path){ o->unveiled[i], o->unveiled[i], i };
      from_at[i] = 0;
    }
    qsort(sorted, (size_t)count, sizeof *sorted, compare_keyed);
    lua_pushnil(L);
    while (lua_next(L, -3) != 0) {
      const char *given = plain_field(L, -2, 1, "sandbox", "a path unveil's at names");
      const char *name = bound_name(L, "the name a path is bound at",
                                    "a path is bound at an absolute name, plain, and not /",
                                    "a path is bound at no name beneath /.old");
      size_t low = 0, high = (size_t)count;
      while (low < high) {
        size_t middle = low + (high - low) / 2;
        if (strcmp(sorted[middle].key, given) < 0) low = middle + 1;
        else high = middle;
      }
      int found = 0;
      for (size_t i = low; i < (size_t)count && strcmp(sorted[i].key, given) == 0; i++) {
        o->unveiled_at[sorted[i].index] = name;
        from_at[sorted[i].index] = 1;
        found = 1;
      }
      if (!found) luaL_argerror(L, 1, "sandbox: unveil's at names a path not unveiled");
      lua_pop(L, 1);
    }
    refuse_shared_names(L, o, from_at);
    lua_pop(L, 1);
    lua_pop(L, 1);
    return;
  }
  lua_pop(L, 1);
  refuse_shared_names(L, o, NULL);
}

/* Reads the sandbox's `relay`, the table on top, into `o`. Raises for a
 * malformed one; returns 0, or the errno of a channel that is not open. */
static int read_relay (lua_State *L, struct spawn_options *o) {
  static const char *const known[] = { "fd", "ports" };
  refuse_unknown_keys(L, -1, known, sizeof known / sizeof known[0], "sandbox: relay");
  lua_pushliteral(L, "fd");
  lua_rawget(L, -2);
  if (!lua_isinteger(L, -1)) return luaL_argerror(L, 1, "sandbox: relay's fd must be a descriptor");
  lua_Integer channel = lua_tointeger(L, -1);
  /* Below 3 it would be a stdio descriptor the child may leave inherited. */
  if (channel < 3 || channel > INT_MAX)
    return luaL_argerror(L, 1, "sandbox: relay's fd is out of range: 3 or more");
  cosmic_argfd(L, 1, channel);
  o->relay_channel = (int)channel;
  lua_pop(L, 1);
  lua_pushliteral(L, "ports");
  lua_rawget(L, -2);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1) || lua_rawlen(L, -1) != 2)
      return luaL_argerror(L, 1, "sandbox: relay's ports are two ports");
    for (int i = 0; i < 2; i++) {
      lua_rawgeti(L, -1, i + 1);
      if (!lua_isinteger(L, -1)) return luaL_argerror(L, 1, "sandbox: a relay port is an integer");
      lua_Integer port = lua_tointeger(L, -1);
      if (port < 1 || port > 65535) return luaL_argerror(L, 1, "sandbox: a relay port is 1 to 65535");
      o->relay_ports[i] = (int)port;
      lua_pop(L, 1);
    }
    if (o->relay_ports[0] == o->relay_ports[1])
      return luaL_argerror(L, 1, "sandbox: a relay's two ports differ");
  }
  lua_pop(L, 1);
  if (!o->offline)
    return luaL_argerror(L, 1, "sandbox: relay requires offline: its listeners are bound in the "
                         "network namespace of the child's own");
  if (fcntl(o->relay_channel, F_GETFD) < 0) return errno;
  return 0;
}

/* The boolean `key` of the sandbox, false where it is nil. Raises for
 * any other value. */
static int sandbox_flag (lua_State *L, const char *key, const char *refused) {
  lua_pushstring(L, key);
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1) && !lua_isboolean(L, -1)) luaL_argerror(L, 1, lua_pushfstring(L, "sandbox: %s", refused));
  int value = lua_toboolean(L, -1);
  lua_pop(L, 1);
  return value;
}

#if defined(__APPLE__)
/* Reads the sandbox's `seatbelt`, the table on top, into `o`. Raises for
 * a malformed one; returns 0, or the results it pushed where this
 * process cannot give a child a profile of its own. */
static int read_seatbelt (lua_State *L, struct spawn_options *o) {
  if (!lua_istable(L, -1))
    return luaL_argerror(L, 1, "sandbox: seatbelt must be a table of a profile and its parameters");
  static const char *const known[] = { "profile", "parameters", "boot" };
  refuse_unknown_keys(L, -1, known, sizeof known / sizeof known[0], "sandbox: seatbelt");
  lua_pushliteral(L, "profile");
  lua_rawget(L, -2);
  o->seatbelt_profile = plain_field(L, -1, 1, "sandbox", "a seatbelt profile");
  if (o->seatbelt_profile[0] == '\0') return luaL_argerror(L, 1, "sandbox: a seatbelt profile is empty");
  /* Before anything is made for the child: the trampoline's profile
   * would be a second one in a process this one's profile holds. */
  int unknown = 0;
  int holding = seatbelt_holding(&unknown);
  if (holding != 0) {
    lua_pushnil(L);
    if (holding > 0)
      lua_pushliteral(L, "this process is held by a Seatbelt profile, one it applied "
                      "(Sandbox.restrict) or was started under, and macOS applies no "
                      "second profile to a child of it: start the child without a "
                      "policy, held by this process's own profile");
    else
      lua_pushfstring(L, "whether a Seatbelt profile holds this process cannot be told "
                      "(sandbox_check: %s), and a child's profile would be a second one "
                      "where one does", cosmic_errno_describe(unknown, NULL));
    lua_pushinteger(L, holding > 0 ? EPERM : unknown);
    return 3;
  }
  lua_pushliteral(L, "boot");
  lua_rawget(L, -3);
  o->seatbelt_boot = lua_toboolean(L, -1);
  lua_pop(L, 1);
  lua_pushliteral(L, "parameters");
  lua_rawget(L, -3);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1))
      return luaL_argerror(L, 1, "sandbox: a seatbelt's parameters are a table of names and values");
    size_t given = 0;
    lua_pushnil(L);
    while (lua_next(L, -2) != 0) {
      lua_pop(L, 1);
      if (++given > SEATBELT_PARAMETER_MAX)
        return luaL_argerror(L, 1, "sandbox: too many seatbelt parameters");
    }
    o->seatbelt_words = lua_newuserdatauv(L, (2 * given + 1) * sizeof *o->seatbelt_words, 0);
    lua_replace(L, o->seatbelt_anchor);
    lua_pushnil(L);
    while (lua_next(L, -2) != 0) {
      if (lua_type(L, -2) != LUA_TSTRING)
        return luaL_argerror(L, 1, "sandbox: a seatbelt parameter's name must be a string");
      if ((size_t)o->seatbelt_count >= 2 * given)
        return luaL_argerror(L, 1, "sandbox: too many seatbelt parameters");
      o->seatbelt_words[o->seatbelt_count++] = plain_field(L, -2, 1, "sandbox", "a seatbelt parameter's name");
      o->seatbelt_words[o->seatbelt_count++] = plain_field(L, -1, 1, "sandbox", "a seatbelt parameter's value");
      lua_pop(L, 1);
    }
  }
  lua_pop(L, 2);
  return 0;
}
#endif

/* Reads `spawn`'s sandbox, slot 10, into `o`, and checks the options
 * against each other. Raises for a malformed or contradictory one;
 * returns 0, or the results it pushed for a start refused. */
static int read_sandbox (lua_State *L, struct spawn_options *o) {
  if (!lua_istable(L, 10)) return luaL_argerror(L, 1, "sandbox: must be a table");
  /* Options a caller once had, refused rather than passed over: a child
   * started without the hold its caller asked for would run unconfined. */
  static const char *const gone[] = { "ruleset", "pledge" };
  for (size_t i = 0; i < sizeof gone / sizeof gone[0]; i++) {
    lua_pushstring(L, gone[i]);
    int given = lua_rawget(L, 10) != LUA_TNIL;
    lua_pop(L, 1);
    if (given)
      return luaL_argerror(L, 1, "sandbox: a sandbox's `ruleset` and `pledge` are gone: hold the child "
                                  "with `grants` and `promises`");
  }
  static const char *const known[] = {
    "grants", "resolved", "rlimits", "unveil", "noexec_scratch", "strict", "proc", "sockets",
    "offline", "online", "relay", "user", "group", "promises", "seatbelt", "whole",
  };
  refuse_unknown_keys(L, 10, known, sizeof known / sizeof known[0], "sandbox");
  lua_pushliteral(L, "promises");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: promises must be a list");
    o->promising = 1;
    o->promise_bits = read_promises(L, lua_gettop(L), 1, "sandbox: promises");
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "sockets");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: sockets must be a list");
    if (!o->promising) return luaL_argerror(L, 1, "sandbox: sockets require promises");
    lua_Integer families = (lua_Integer)lua_rawlen(L, -1);
    for (lua_Integer i = 1; i <= families; i++) {
      lua_rawgeti(L, -1, i);
      const char *family = lua_isstring(L, -1) ? lua_tostring(L, -1) : "";
      if (strcmp(family, "unix") == 0) o->sockets |= COSMIC_SOCKETS_UNIX;
      else if (strcmp(family, "inet") == 0) o->sockets |= COSMIC_SOCKETS_INET;
      else return luaL_argerror(L, 1, "sandbox: a socket family is \"unix\" or \"inet\"");
      lua_pop(L, 1);
    }
  }
  lua_pop(L, 1);
  o->strict = sandbox_flag(L, "strict", "strict must be a boolean");
  o->proc_only = sandbox_flag(L, "proc", "proc must be a boolean");
  lua_pushliteral(L, "rlimits");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: rlimits must be a table");
    o->rlimit_count = read_rlimits(L, lua_gettop(L), 1, "sandbox: rlimits", o->rlimits);
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "seatbelt");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
#if defined(__APPLE__)
    int refused = read_seatbelt(L, o);
    if (refused != 0) return refused;
#else
    return luaL_argerror(L, 1, "sandbox: seatbelt is macOS's: this system holds a child by Landlock "
                         "and seccomp");
#endif
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "grants");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: grants must be a list");
    o->granting = 1;
    lua_Integer given = (lua_Integer)lua_rawlen(L, -1);
    if (given > GRANT_MAX) return luaL_argerror(L, 1, "sandbox: too many grants");
    size_t room = (size_t)given + 1;
    char *block = lua_newuserdatauv(L, room * (sizeof(char *) + sizeof(unsigned) + PATH_MAX), 0);
    lua_replace(L, o->grants_anchor);
    o->grant_paths = (const char **)block;
    o->grant_letters = (unsigned *)(o->grant_paths + room);
    o->grant_targets = (char *)(o->grant_letters + room);
    for (size_t i = 0; i < room; i++) o->grant_targets[i * PATH_MAX] = '\0';
    o->grant_count = read_grants(L, lua_gettop(L), 1, "sandbox: grants", o->grant_paths, o->grant_letters);
  }
  lua_pop(L, 1);
  /* Landlock holds paths, and from ABI 6 a connect to an abstract unix
   * name, but not a bind and listen at one: only the filter's `socket`
   * rule keeps a child that shares the host's network namespace from
   * serving a name a host client reaches (a D-Bus or X11 impersonation). */
  if (o->granting && !o->promising)
    return luaL_argerror(L, 1, "sandbox: grants need promises: a child Landlock alone holds has no "
                         "seccomp filter, and may listen on an abstract unix name a host client "
                         "reaches; give `promises = {}` for the basics alone");
  lua_pushliteral(L, "unveil");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: unveil must be a table");
    read_unveil(L, o);
  }
  lua_pop(L, 1);
  o->noexec_scratch = sandbox_flag(L, "noexec_scratch", "noexec_scratch must be a boolean");
  if (o->noexec_scratch && !o->unveiling)
    return luaL_argerror(L, 1, "sandbox: noexec_scratch requires unveil");
  lua_pushliteral(L, "offline");
  lua_rawget(L, 10);
  o->offline = lua_toboolean(L, -1);
  lua_pop(L, 1);
  o->online = sandbox_flag(L, "online", "online must be a boolean");
  o->whole = sandbox_flag(L, "whole", "whole must be a boolean");
  lua_pushliteral(L, "relay");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -1)) {
    if (!lua_istable(L, -1)) return luaL_argerror(L, 1, "sandbox: relay must be a table");
    int error = read_relay(L, o);
    if (error != 0) return cosmic_fail(L, error);
  }
  lua_pop(L, 1);
  lua_pushliteral(L, "user");
  lua_rawget(L, 10);
  lua_pushliteral(L, "group");
  lua_rawget(L, 10);
  if (!lua_isnil(L, -2) || !lua_isnil(L, -1)) {
    if (!lua_isinteger(L, -2) || !lua_isinteger(L, -1))
      return luaL_argerror(L, 1, "sandbox: a user and its group are integers, each with the other");
    lua_Integer user = lua_tointeger(L, -2), group = lua_tointeger(L, -1);
    if (user <= 0 || user >= (lua_Integer)UINT32_MAX || group <= 0 ||
        group >= (lua_Integer)UINT32_MAX)
      return luaL_argerror(L, 1, "sandbox: a user and its group are 1 to 4294967294");
    if (!o->unveiling && !o->proc_only)
      return luaL_argerror(L, 1, "sandbox: a user is given with unveil or proc");
    o->dropping = 1;
    o->drop_uid = (uid_t)user;
    o->drop_gid = (gid_t)group;
  }
  lua_pop(L, 2);
  if (o->idmapping && !o->dropping) return luaL_argerror(L, 1, "sandbox: a bind's idmap requires a user");
  if (o->proc_only && o->unveiling) return luaL_argerror(L, 1, "sandbox: proc and unveil exclude each other");
  if (o->tmp_bytes != 0 && !o->unveiling) return luaL_argerror(L, 1, "sandbox: unveil's tmp requires unveil");
  if (o->tmp_bytes != 0 && !o->strict) return luaL_argerror(L, 1, "sandbox: unveil's tmp requires strict");
  if (o->tmp_exec && o->tmp_bytes == 0) return luaL_argerror(L, 1, "sandbox: unveil's tmp_exec requires tmp");
  if (o->online && o->offline) return luaL_argerror(L, 1, "sandbox: online and offline exclude each other");
  if (o->online && o->sockets != COSMIC_SOCKETS_INET)
    return luaL_argerror(L, 1, "sandbox: online needs sockets of \"inet\" alone: it is what it gives");
  if (o->sockets != 0 && !o->offline && !o->online)
    return luaL_argerror(L, 1, "sandbox: sockets require offline, the network namespace that holds them, "
                         "or online, which says nothing does");
  /* What `nest` leaves to the child's own root and pid namespace: its files, which Landlock
   * would hold but for the mounts it refuses, and its signals, which the filter lets reach
   * any pid. */
  if ((o->promise_bits & COSMIC_PROMISE_NEST) && !(o->strict && o->unveiling))
    return luaL_argerror(L, 1, "sandbox: the \"nest\" promise needs strict and unveil: the root and "
                         "pid namespace of its own that hold its files and signals");
  /* A pid namespace and a procfs of its own are an unveiled child's, with no paths to bind. */
  if (o->proc_only) o->unveiling = 1;
  return 0;
}

/* Reads `spawn`'s credentials, slot 11, into `o`. Raises for
 * malformed ones, or ones a sandbox excludes. */
static void read_credentials (lua_State *L, struct spawn_options *o) {
  if (!lua_istable(L, 11)) luaL_argerror(L, 1, "credentials: must be a table of user and group");
  static const char *const known[] = { "user", "group" };
  refuse_unknown_keys(L, 11, known, sizeof known / sizeof known[0], "credentials");
  lua_pushliteral(L, "user");
  lua_rawget(L, 11);
  lua_pushliteral(L, "group");
  lua_rawget(L, 11);
  if (!lua_isinteger(L, -2) || !lua_isinteger(L, -1))
    luaL_argerror(L, 1, "credentials: need integer user and group");
  lua_Integer user = lua_tointeger(L, -2), group = lua_tointeger(L, -1);
  if (user <= 0 || user >= (lua_Integer)UINT32_MAX || group <= 0 ||
      group >= (lua_Integer)UINT32_MAX)
    luaL_argerror(L, 1, "credentials: user and group are 1 to 4294967294");
  if (o->unveiling || o->offline || o->dropping)
    luaL_argerror(L, 1, "credentials: exclude sandbox unveil, offline, user and group");
  o->credentials = 1;
  o->credential_user = (uid_t)user;
  o->credential_group = (gid_t)group;
  lua_pop(L, 2);
}

/* Where an unveiled or offline child's root is made, and what is put
 * in it: the buffers `struct spawn_plan` points into, which last
 * until the child has started or failed to. */
struct spawn_root {
  char root_dir[PATH_MAX];
  /* The directory `root_dir` names as mkdtemp made it, before any
   * child could move what its path passes through. */
  dev_t root_dev;
  ino_t root_ino;
  char *resolved;
  char **resolved_paths;
  struct sandbox_file_id *resolved_ids;
  char **given_names;
  /* The links the root makes, as the host has them ([`host_links`]):
   * `link_count` places, each with where it leads, in one block of their
   * own (`link_text`), NULL where there are none. */
  char **link_places;
  char **link_targets;
  char *link_text;
  int link_count;
  char path_abs[PATH_MAX];
  char cwd_abs[PATH_MAX];
};

static int compare_names (const void *a, const void *b) {
  return strcmp(*(const char *const *)a, *(const char *const *)b);
}

/* The links [`host_links`] gathers: each place and where it leads, as
 * offsets into one growing block of text. */
struct link_list {
  char *text;
  size_t used, room;
  size_t *at;
  int count, slots;
};

/* Adds the link `place` -> `target` to `list`, growing it. Returns 0 or
 * ENOMEM. */
static int add_link (struct link_list *list, const char *place, const char *target) {
  size_t place_length = strlen(place), target_length = strlen(target);
  size_t need = place_length + target_length + 2;
  if (list->text == NULL || list->used + need > list->room) {
    size_t room = list->room == 0 ? 1024 : list->room;
    while (list->used + need > room) room *= 2;
    char *grown = cosmic_realloc(list->text, room);
    if (grown == NULL) return ENOMEM;
    list->text = grown;
    list->room = room;
  }
  if (list->at == NULL || list->count == list->slots) {
    int more = list->slots == 0 ? 16 : list->slots * 2;
    size_t *grown = cosmic_realloc(list->at, (size_t)more * 2 * sizeof *grown);
    if (grown == NULL) return ENOMEM;
    list->at = grown;
    list->slots = more;
  }
  list->at[2 * list->count] = list->used;
  memcpy(list->text + list->used, place, place_length + 1);
  list->used += place_length + 1;
  list->at[2 * list->count + 1] = list->used;
  memcpy(list->text + list->used, target, target_length + 1);
  list->used += target_length + 1;
  list->count++;
  return 0;
}

/* The first of `names`, `count` of them sorted, that is `name` or sorts
 * after it: its index, or `count`. */
static size_t first_from (const char *const *names, size_t count, const char *name) {
  size_t low = 0, high = count;
  while (low < high) {
    size_t middle = low + (high - low) / 2;
    if (strcmp(names[middle], name) < 0) low = middle + 1;
    else high = middle;
  }
  return low;
}

/* Whether an unveiled path placed at a name of its own (`at`), one of
 * `names`, `count` of them sorted, is at `place` or beneath it, where the
 * root makes a directory for that bind and so can make no link. */
static bool holds_an_at (const char *const *names, size_t count, const char *place) {
  size_t found = first_from(names, count, place);
  if (found < count && strcmp(names[found], place) == 0) return true;
  /* Names beneath it need not follow it at once: `/a!` sorts between
   * `/a` and `/a/b`. */
  char beneath[PATH_MAX + 1];
  size_t length = strlen(place);
  if (length >= PATH_MAX) return false;
  memcpy(beneath, place, length);
  memcpy(beneath + length, "/", 2);
  found = first_from(names, count, beneath);
  return found < count && strncmp(names[found], beneath, length + 1) == 0;
}

/* Whether `place` is a link the root does not mirror: one at a name the
 * root makes of its own (/tmp, /noexec, /dev's links into /proc), or in
 * procfs, whose links lead to the parent's processes. */
static int unmirrored (const char *place) {
  static const char *const own[] = { "/tmp", "/noexec", "/dev/fd", "/dev/stdin", "/dev/stdout", "/dev/stderr", "/proc" };
  for (size_t i = 0; i < sizeof own / sizeof own[0]; i++)
    if (strcmp(place, own[i]) == 0) return 1;
  return strncmp(place, "/proc/", 6) == 0;
}

/* Orders two links' places, by name (`r->link_places` sorted along with
 * where each leads). */
static int compare_links (const void *a, const void *b) {
  const char *const *x = a, *const *y = b;
  return strcmp(x[0], y[0]);
}

/* The links the root makes so each name an unveiled path was given
 * resolves there as it does on the host: each link the name passes
 * through, at the place the host has it, to where it leads (resolved, so
 * a link made later in the chain, or one the host swaps, does not move
 * it). A lookup of any name beneath a link goes through it as on the
 * host, so a program that refuses a link where it expects a directory (a
 * portable launcher's cache, named through a link above it) finds the
 * directory. A link the root does not mirror ([`unmirrored`]), one where
 * a bind at a name of its own (`at`) is or is beneath, or a chain past 40
 * links, is not mirrored: the name as far as it was followed is linked
 * whole to the path's resolution (past 40, through a link made already,
 * which `make_link` then skips: the name is not served, as before). Each place is a name with no
 * link above it, so no link is made through another; one place many
 * names pass is made once, the links sorted by place. Returns 0, or the
 * errno it failed with. */
static int host_links (const struct spawn_options *o, struct spawn_root *r) {
  struct link_list list = { NULL, 0, 0, NULL, 0, 0 };
  int failure = 0;
  char current[PATH_MAX], place[PATH_MAX], led[PATH_MAX], next[PATH_MAX];
  /* The names binds are placed at (`at`), sorted once, so a start with
   * thousands of grants does not compare every link with every one. */
  size_t at_count = 0;
  const char **at_names = cosmic_malloc((size_t)o->unveil_count * sizeof *at_names);
  if (at_names == NULL) return ENOMEM;
  for (int i = 0; i < o->unveil_count; i++) {
    if (o->unveiled_at[i] != NULL) at_names[at_count++] = o->unveiled_at[i];
  }
  qsort(at_names, at_count, sizeof *at_names, compare_names);
  for (int i = 0; !failure && i < o->unveil_count; i++) {
    const char *given = r->given_names[i];
    if (given == NULL) continue;
    snprintf(current, sizeof current, "%s", given);
    int whole = 1;
    for (int hops = 0; !failure && hops < 40; hops++) {
      size_t length = strlen(current);
      memcpy(place, current, length + 1);
      size_t n = 1;
      int found = 0;
      for (; n <= length; n++) {
        if (current[n] != '/' && current[n] != '\0') continue;
        place[n] = '\0';
        struct stat st;
        if (lstat(place, &st) == 0 && S_ISLNK(st.st_mode)) {
          found = 1;
          break;
        }
        place[n] = current[n];
      }
      if (!found) {
        /* No link left: the name is the path's resolution, which the root places. */
        whole = strcmp(current, r->resolved_paths[i]) != 0;
        break;
      }
      /* The root makes its own /tmp and /noexec, its own /dev links into
       * /proc, and a directory for a bind at a name of its own: no link
       * can stand there. A link into procfs (/proc/self, /dev/fd) leads to
       * the parent's pid, which the child's own procfs does not have. */
      if (unmirrored(place) || holds_an_at(at_names, at_count, place)) break;
      if (realpath(place, led) == NULL) {
        failure = errno;
        break;
      }
      failure = add_link(&list, place, led);
      const char *rest = current + n;
      int made = snprintf(next, sizeof next, "%s%s", strcmp(led, "/") == 0 && rest[0] != '\0' ? "" : led, rest);
      if (!failure && (made < 0 || (size_t)made >= sizeof next)) failure = ENAMETOOLONG;
      if (!failure) memcpy(current, next, strlen(next) + 1);
    }
    if (!failure && whole) failure = add_link(&list, current, r->resolved_paths[i]);
  }
  cosmic_free(at_names);
  /* Each pair is a place and where it leads, side by side, so a sort by
   * place keeps them together. */
  char **linked = NULL;
  if (!failure && list.count > 0 && list.at != NULL && list.text != NULL) {
    linked = cosmic_malloc((size_t)list.count * 2 * sizeof *linked);
    if (linked == NULL) failure = ENOMEM;
  }
  if (!failure && linked != NULL) {
    for (int i = 0; i < list.count; i++) {
      linked[2 * i] = list.text + list.at[2 * i];
      linked[2 * i + 1] = list.text + list.at[2 * i + 1];
    }
    qsort(linked, (size_t)list.count, 2 * sizeof *linked, compare_links);
    r->link_places = cosmic_malloc((size_t)list.count * 2 * sizeof *r->link_places);
    if (r->link_places == NULL) failure = ENOMEM;
  }
  if (!failure && linked != NULL && r->link_places != NULL) {
    r->link_targets = r->link_places + list.count;
    int kept = 0;
    for (int i = 0; i < list.count; i++) {
      if (kept > 0 && strcmp(r->link_places[kept - 1], linked[2 * i]) == 0) continue;
      r->link_places[kept] = linked[2 * i];
      r->link_targets[kept] = linked[2 * i + 1];
      kept++;
    }
    r->link_count = kept;
  }
  cosmic_free(linked);
  cosmic_free(list.at);
  r->link_text = list.text;
  return failure;
}

/* A name a path is placed at in the root, and which path: the order
 * they are placed in. */
struct placed_name {
  const char *name;
  int index;
};

/* By name, and one placed at another's name after it, which covers it. */
static int compare_placed_names (const void *a, const void *b) {
  const struct placed_name *x = a, *y = b;
  int order = strcmp(x->name, y->name);
  return order != 0 ? order : (x->index > y->index) - (x->index < y->index);
}

/* The path placed at the directory `name`, among `placed`, `count` of
 * them sorted: the last placed there, or -1. */
static int placed_at (const struct placed_name *placed, int count, const char *name) {
  int low = 0, high = count;
  while (low < high) {
    int middle = low + (high - low) / 2;
    if (strcmp(placed[middle].name, name) <= 0) low = middle + 1;
    else high = middle;
  }
  return low > 0 && strcmp(placed[low - 1].name, name) == 0 ? placed[low - 1].index : -1;
}

/* The placed path that shows the directory `name` is in: the one placed
 * at its nearest directory above, or, with `itself`, at `name`; -1 where
 * the root's own directories hold it. */
static int shown_by (const struct placed_name *placed, int count, const char *name, bool itself) {
  char prefix[PATH_MAX];
  size_t length = strlen(name);
  if (length >= sizeof prefix) return -1;
  memcpy(prefix, name, length + 1);
  int found = itself ? placed_at(placed, count, prefix) : -1;
  for (size_t n = length; found < 0 && n-- > 1;) {
    if (prefix[n] != '/') continue;
    prefix[n] = '\0';
    found = placed_at(placed, count, prefix);
  }
  return found < 0 && length > 1 ? placed_at(placed, count, "/") : found;
}

/* Whether the path `from`, bound at `at`, shows `path` at `name`, a name
 * beneath `at`: whether the rest of each is the same. */
static bool shows (const char *from, const char *at, const char *path, const char *name) {
  /* `/` ends in the slash that parts it from what is beneath it. */
  size_t above = strcmp(from, "/") == 0 ? 0 : strlen(from);
  size_t over = strcmp(at, "/") == 0 ? 0 : strlen(at);
  return strncmp(path, from, above) == 0 && path[above] == '/' && strcmp(path + above, name + over) == 0;
}

/* What the placed paths, whose names are sorted once here so a start
 * with thousands of grants does not compare every name with every path,
 * say of the names among them. A link whose place one holds -- the path
 * itself, or a directory above it (`/` holds every name) -- is dropped:
 * the path shows the host's own there already (core/sandbox_root.c's
 * `build_root`). And a path whose name another placed above it shows it at
 * already ([`shows`]) is marked (core/sandbox.h's `shown`). Returns 0 or ENOMEM. */
static int settle_names (const struct spawn_options *o, struct spawn_root *r) {
  struct placed_name *placed = cosmic_malloc((size_t)o->unveil_count * sizeof *placed);
  if (placed == NULL) return ENOMEM;
  for (int i = 0; i < o->unveil_count; i++) {
    placed[i].name = o->unveiled_at[i] != NULL ? o->unveiled_at[i] : r->resolved_paths[i];
    placed[i].index = i;
  }
  qsort(placed, (size_t)o->unveil_count, sizeof *placed, compare_placed_names);
  for (int i = 0; i < o->unveil_count; i++) {
    const char *name = o->unveiled_at[i] != NULL ? o->unveiled_at[i] : r->resolved_paths[i];
    int by = shown_by(placed, o->unveil_count, name, false);
    r->resolved_ids[i].shown =
      by >= 0 && shows(r->resolved_paths[by],
                       o->unveiled_at[by] != NULL ? o->unveiled_at[by] : r->resolved_paths[by],
                       r->resolved_paths[i], name);
  }
  int kept = 0;
  for (int i = 0; i < r->link_count; i++) {
    if (shown_by(placed, o->unveil_count, r->link_places[i], true) >= 0) continue;
    r->link_places[kept] = r->link_places[i];
    r->link_targets[kept] = r->link_targets[i];
    kept++;
  }
  r->link_count = kept;
  cosmic_free(placed);
  return 0;
}

/* Frees what [`resolve_root`] made of `r`. */
static void free_root (struct spawn_root *r) {
  cosmic_free(r->resolved);
  r->resolved = NULL;
  cosmic_free(r->link_places);
  r->link_places = r->link_targets = NULL;
  cosmic_free(r->link_text);
  r->link_text = NULL;
  r->link_count = 0;
}

/* One unveiled path's place in the root: the name it is placed at (its
 * `at`, or its resolution) and that name's length, and where it was
 * given, so a sort by length keeps the given order among equals. */
struct placed_order {
  size_t length;
  int index;
};

static int compare_placed (const void *a, const void *b) {
  const struct placed_order *x = a, *y = b;
  if (x->length != y->length) return x->length < y->length ? -1 : 1;
  return (x->index > y->index) - (x->index < y->index);
}

/* Moves the `count` elements of `size` bytes at `items` to the order
 * `order` gives, through `scratch`, which holds them all. */
static void permute (void *items, size_t size, const struct placed_order *order, int count, void *scratch) {
  char *from = items, *to = scratch;
  for (int i = 0; i < count; i++) memcpy(to + (size_t)i * size, from + (size_t)order[i].index * size, size);
  memcpy(items, scratch, (size_t)count * size);
}

/* Each unveiled path with no link or `..` left in it, and the name it was
 * given where that differs (less a trailing slash), in one block of their
 * own lengths (`r->resolved`); then every path in the order it is placed,
 * a shorter first, so one placed inside another lands on top of it. Each
 * path is resolved once, and the order is a sort of cached lengths, so a
 * start with thousands of grants does neither for every pair. Returns 0,
 * or the errno it failed with. */
static int resolve_unveiled (struct spawn_options *o, struct spawn_root *r) {
  int count = o->unveil_count;
  size_t used = 0, room = (size_t)count * 64;
  size_t *at = cosmic_malloc((size_t)count * 2 * sizeof *at);
  char *block = cosmic_malloc(room);
  if (at == NULL || block == NULL) {
    cosmic_free(at);
    cosmic_free(block);
    return ENOMEM;
  }
  r->resolved = block;
  /* A path is reached by no link that leaves the directory it is in, nor
   * by any link that leaves a writable grant it is beneath
   * (core/sandbox_rules.c's `cosmic_grant_open`): a program held to one,
   * now or by an earlier start, may have planted it, and the bind would
   * show what it names. One with a descriptor is bound from that. Linux
   * alone builds a root. */
#if defined(__linux__)
  struct grant_writer *writers = cosmic_malloc(2 * (size_t)(count > 0 ? count : 1) * sizeof *writers);
  if (writers == NULL) {
    cosmic_free(at);
    return ENOMEM;
  }
  struct grant_set set;
  if (cosmic_grant_writers(o->unveiled, (const unsigned *)o->unveiled_writable, 1, 1, count, writers, &set) != 0) {
    cosmic_free(writers);
    cosmic_free(at);
    return ENOMEM;
  }
  struct grant_walk *cache = cosmic_malloc(sizeof *cache);
  if (cache == NULL) {
    cosmic_grant_set_free(&set);
    cosmic_free(writers);
    cosmic_free(at);
    return ENOMEM;
  }
  cache->fd = -1;
#endif
  int failure = 0;
  for (int i = 0; !failure && i < count; i++) {
    char real[PATH_MAX];
    ssize_t got = -1;
#if defined(__linux__)
    int above;
    int held = o->unveiled_fd[i] >= 0 ? -1 : cosmic_grant_open(o->unveiled, &set, i, &above, real, NULL, cache);
    if (held < 0 && o->unveiled_fd[i] < 0) {
      failure = errno != 0 ? errno : EIO;
      break;
    }
    /* The real path is the one the walk reached by its names
     * (`cosmic_grant_open`), not resolved again by name, nor read from
     * the reached descriptor's /proc name after the walk: a program a
     * writer held may rename a directory on the way between the two,
     * which would place the bind where it chose -- over another grant's
     * name, say. And the file it reached, which the bind at that name must
     * still show (core/sandbox_root.c's `build_root`): the walked one's,
     * or the file a given descriptor holds. */
    struct stat reached;
    if (fstat(held >= 0 ? held : o->unveiled_fd[i], &reached) != 0) {
      failure = errno;
      if (held >= 0) close(held);
      break;
    }
    r->resolved_ids[i].dev = reached.st_dev;
    r->resolved_ids[i].ino = reached.st_ino;
    r->resolved_ids[i].checked = 1;
    if (held >= 0) {
      close(held);
      got = (ssize_t)strlen(real);
    }
#endif
    if (got > 0 && (size_t)got < sizeof real) {
      real[got] = '\0';
    } else if (realpath(o->unveiled[i], real) == NULL) {
      failure = errno != 0 ? errno : EIO;
      break;
    }
    size_t real_length = strlen(real);
    size_t n = strlen(o->unveiled[i]);
    while (n > 1 && o->unveiled[i][n - 1] == '/') n--;
    if (n >= PATH_MAX) {
      failure = ENAMETOOLONG;
      break;
    }
    if (used + real_length + n + 2 > room) {
      while (used + real_length + n + 2 > room) room *= 2;
      char *grown = cosmic_realloc(r->resolved, room);
      if (grown == NULL) {
        failure = ENOMEM;
        break;
      }
      r->resolved = grown;
    }
    at[2 * i] = used;
    memcpy(r->resolved + used, real, real_length + 1);
    used += real_length + 1;
    at[2 * i + 1] = used;
    memcpy(r->resolved + used, o->unveiled[i], n);
    r->resolved[used + n] = '\0';
    used += n + 1;
  }
#if defined(__linux__)
  if (cache->fd >= 0) close(cache->fd);
  cosmic_free(cache);
  cosmic_grant_set_free(&set);
  cosmic_free(writers);
#endif
  if (failure) {
    cosmic_free(at);
    return failure;
  }
  for (int i = 0; i < count; i++) {
    r->resolved_paths[i] = r->resolved + at[2 * i];
    char *name = r->resolved + at[2 * i + 1];
    r->given_names[i] = o->unveiled_at[i] == NULL && plain_name(name) && strcmp(name, r->resolved_paths[i]) != 0
                          ? name : NULL;
  }
  cosmic_free(at);
  struct placed_order *order = cosmic_malloc((size_t)count * sizeof *order);
  void *scratch = cosmic_malloc((size_t)count * (sizeof(char *) > sizeof(struct sandbox_file_id)
                                             ? sizeof(char *) : sizeof(struct sandbox_file_id)));
  if (order == NULL || scratch == NULL) {
    cosmic_free(order);
    cosmic_free(scratch);
    return ENOMEM;
  }
  for (int i = 0; i < count; i++) {
    order[i].length = strlen(o->unveiled_at[i] != NULL ? o->unveiled_at[i] : r->resolved_paths[i]);
    order[i].index = i;
  }
  qsort(order, (size_t)count, sizeof *order, compare_placed);
  permute(r->resolved_paths, sizeof *r->resolved_paths, order, count, scratch);
  permute(r->given_names, sizeof *r->given_names, order, count, scratch);
  permute(r->resolved_ids, sizeof *r->resolved_ids, order, count, scratch);
  permute(o->unveiled_at, sizeof *o->unveiled_at, order, count, scratch);
  permute(o->unveiled_writable, sizeof *o->unveiled_writable, order, count, scratch);
  permute(o->unveiled_noexec, sizeof *o->unveiled_noexec, order, count, scratch);
  permute(o->unveiled_idmap, sizeof *o->unveiled_idmap, order, count, scratch);
  permute(o->unveiled_fd, sizeof *o->unveiled_fd, order, count, scratch);
  cosmic_free(order);
  cosmic_free(scratch);
  return 0;
}

#if defined(__linux__)
/* Marks in `marks` each unveiled path (resolved, `resolved_paths`) that a
 * `u` grant names once resolved: the socket a bind may show. Each `u`
 * grant is resolved once and the resolutions sorted, so the marking is a
 * lookup per path, not a resolution per pair. A grant that does not
 * resolve marks nothing. Returns 0 or ENOMEM. */
static int mark_unix_binds (const struct spawn_options *o, char *const *resolved_paths, int *marks) {
  int found = 0;
  for (int j = 0; j < o->grant_count; j++) found += (o->grant_letters[j] & GRANT_UNIX) != 0;
  if (found == 0 || o->unveil_count == 0) return 0;
  char **reals = cosmic_calloc((size_t)found, sizeof *reals);
  if (reals == NULL) return ENOMEM;
  int count = 0, failure = 0;
  for (int j = 0; !failure && j < o->grant_count; j++) {
    char real[PATH_MAX];
    if (!(o->grant_letters[j] & GRANT_UNIX) || realpath(o->grant_paths[j], real) == NULL) continue;
    size_t length = strlen(real) + 1;
    reals[count] = cosmic_malloc(length);
    if (reals[count] == NULL) {
      failure = ENOMEM;
    } else {
      memcpy(reals[count], real, length);
      count++;
    }
  }
  if (!failure) {
    qsort(reals, (size_t)count, sizeof *reals, compare_names);
    for (int i = 0; i < o->unveil_count; i++) {
      const char *key = resolved_paths[i];
      if (count > 0 && bsearch(&key, reals, (size_t)count, sizeof *reals, compare_names) != NULL) marks[i] = 1;
    }
  }
  for (int i = 0; i < count; i++) cosmic_free(reals[i]);
  cosmic_free(reals);
  return failure;
}
#endif

/* What an unveiled child resolves in a root of its own is resolved here
 * first, while this process's filesystem is still the one its names
 * mean: each unveiled path with no link or `..` left in it, a shorter
 * before a longer so one inside another lands on top of it; the directory
 * to run in made absolute from this one's, and the program from that directory; and an
 * empty directory to build the root on. Made last, after everything
 * that can fail. Returns 0, or the errno it failed with, having freed
 * what it made (`r->root_dir` is then empty). `*path_given` and
 * `*cwd_given` are pointed at `r`'s copies where they are made absolute. */
static int resolve_root (const char **path_given, const char **cwd_given, struct spawn_options *o,
                         struct spawn_root *r) {
  const char *path = *path_given, *cwd = *cwd_given;
  int prepare_error = 0;
  char here[PATH_MAX];
  if (getcwd(here, sizeof here) == NULL) prepare_error = errno;
  if (!prepare_error && (cwd == NULL || cwd[0] != '/')) {
    int length = snprintf(r->cwd_abs, sizeof r->cwd_abs, "%s/%s", here, cwd == NULL ? "." : cwd);
    if (length < 0 || (size_t)length >= sizeof r->cwd_abs) prepare_error = ENAMETOOLONG;
    cwd = r->cwd_abs;
  }
  /* A relative program is the child's: it starts in `cwd`, so a name there is
   * from `cwd`, not from where this process is. */
  if (!prepare_error && path[0] != '/') {
    int length = snprintf(r->path_abs, sizeof r->path_abs, "%s/%s", cwd, path);
    if (length < 0 || (size_t)length >= sizeof r->path_abs) prepare_error = ENAMETOOLONG;
    path = r->path_abs;
  }
  /* Each path is resolved once here, to a name with no link on it, and
   * the file it reached (or the file a bind's `fd` holds, which a
   * policy's database is) is the one its bind shows: `build_root`
   * (core/sandbox_root.c) opens that name again through no link, mounts
   * from that descriptor, and fails the start (ESTALE) where it is
   * another file. So a program writing beneath a grant while the root
   * is built -- one of the same policy's -- cannot swap a link in on a
   * path's way between this walk and its bind.
   * TODO: `grants_ruleset` (core/sandbox_rules.c) resolves each grant
   * again for its Landlock rule; checking its descriptor against
   * `resolved_ids` would make the rule, the bind and the report one
   * resolution. A swap between the two fails closed meanwhile: the rule
   * is on another file, so Landlock refuses what the bind shows. */
  if (!prepare_error && o->unveil_count > 0) prepare_error = resolve_unveiled(o, r);
  if (!prepare_error && o->noexec_scratch) {
    for (int i = 0; i < o->unveil_count; i++) {
      const char *placed = o->unveiled_at[i] != NULL ? o->unveiled_at[i] : r->resolved_paths[i];
      const char *name = r->given_names[i];
      if (strcmp(placed, "/") == 0 || strcmp(placed, "/noexec") == 0 ||
          strncmp(placed, "/noexec/", 8) == 0 ||
          (name != NULL && (strcmp(name, "/noexec") == 0 ||
                           strncmp(name, "/noexec/", 8) == 0))) {
        prepare_error = EINVAL;
        break;
      }
    }
  }
  if (!prepare_error && o->unveil_count > 0) prepare_error = host_links(o, r);
  if (!prepare_error && o->unveil_count > 0) prepare_error = settle_names(o, r);
  if (!prepare_error && o->unveiling && !o->proc_only) {
    const char *base = getenv("TMPDIR");
    if (base == NULL || base[0] != '/') base = "/tmp";
    int length = snprintf(r->root_dir, sizeof r->root_dir, "%s/cosmic-root-XXXXXX", base);
    if (length < 0 || (size_t)length >= sizeof r->root_dir) prepare_error = ENAMETOOLONG;
    else if (mkdtemp(r->root_dir) == NULL) prepare_error = errno;
    struct stat made;
    if (!prepare_error && lstat(r->root_dir, &made) != 0) {
      prepare_error = errno;
      rmdir(r->root_dir);
    }
    if (!prepare_error) {
      r->root_dev = made.st_dev;
      r->root_ino = made.st_ino;
    }
    if (prepare_error) r->root_dir[0] = '\0';
  }
  *path_given = path;
  *cwd_given = cwd;
  if (prepare_error) free_root(r);
  return prepare_error;
}

#if defined(__linux__)
/* The name `spawn` gives a stage (core/sandbox.h's STAGE_*) of building a
 * sandbox, as its fourth result. */
static const char *stage_name (int stage) {
  switch (stage) {
    case STAGE_NAMESPACE: return "namespace";
    case STAGE_PROC: return "proc";
    case STAGE_ROOT: return "root";
    case STAGE_IDMAP: return "idmap";
    case STAGE_KIND: return "kind";
    case STAGE_RELAY: return "relay";
    default: return "unknown";
  }
}
#endif

/* What `spawn` returns once the child has started or failed to: it
 * reads the errno the child wrote to `status_read` before its exec, if
 * it wrote one, closes `status_read` and removes the empty `root_dir`.
 * `pid` is the child running the program (an unveiled start's
 * program), or -1. */
static int spawn_answer (lua_State *L, int status_read, pid_t pid, const char *root_dir,
                         const struct spawn_options *o, const char *idmap_path) {
#if !defined(__linux__)
  (void)idmap_path;
#endif
  int child_error = 0;
  size_t received = 0;
  int read_error = 0;
  while (received < sizeof child_error) {
    ssize_t got = read(status_read, (char *)&child_error + received,
                       sizeof child_error - received);
    if (got > 0) { received += (size_t)got; continue; }
    if (got == 0) break;
    if (errno == EINTR) continue;
    read_error = errno;
    break;
  }
#if defined(__APPLE__)
  /* A trampoline that was refused says why after the errno
   * (core/sandbox_rules.c's `trampoline_fail`), and ends: its text is read to the end. */
  char detail[TRAMPOLINE_MESSAGE_MAX + 1];
  size_t detail_length = 0;
  while (received == sizeof child_error && child_error != 0 && detail_length < TRAMPOLINE_MESSAGE_MAX) {
    ssize_t got = read(status_read, detail + detail_length, TRAMPOLINE_MESSAGE_MAX - detail_length);
    if (got > 0) { detail_length += (size_t)got; continue; }
    if (got < 0 && errno == EINTR) continue;
    break;
  }
#endif
  close(status_read);
  if (root_dir[0] != '\0') rmdir(root_dir);
  if (received != 0 || read_error != 0 || pid < 0) {
    if (pid > 0) cosmic_reap(pid);
#if defined(__linux__)
    if (pid > 0) sandbox_reaped(pid);
    /* A start that failed leaves no root to the next, where it can. */
    remove_roots(SIZE_MAX, ROOT_START_NS);
#endif
    int number = received == sizeof child_error ? child_error : (read_error != 0 ? read_error : EIO);
#if defined(__linux__)
    int stage = number >> STAGE_SHIFT;
    number &= (1 << STAGE_SHIFT) - 1;
    if ((o->strict || stage == STAGE_RELAY || stage == STAGE_PROC) && stage != 0) {
      char message[PATH_MAX + 512];
      staged_message(stage, number, idmap_path[0] != '\0' ? idmap_path : NULL,
                     message, sizeof message);
      lua_pushnil(L);
      lua_pushstring(L, message);
      lua_pushinteger(L, number);
      lua_pushstring(L, stage_name(stage));
      return 4;
    }
    if (stage != 0) {
      cosmic_fail(L, number);
      lua_pushstring(L, stage_name(stage));
      return 4;
    }
#endif
#if defined(__APPLE__)
    if (detail_length > 0) {
      lua_pushnil(L);
      lua_pushlstring(L, detail, detail_length);
      lua_pushinteger(L, number);
      return 3;
    }
#endif
    if (o->granting && number == EACCES) {
      /* The likeliest cause: the program, or the loader or interpreter
       * it names, was not granted `rx`. */
      lua_pushnil(L);
      lua_pushfstring(L, "%s: a child held to `grants` needs an `rx` grant for its program, and "
                      "for the interpreter or loader that program names", cosmic_errno_describe(number, NULL));
      lua_pushinteger(L, number);
      return 3;
    }
    return cosmic_fail(L, number);
  }
  lua_pushinteger(L, (lua_Integer)pid);
  if (!o->granting || !lua_istable(L, 10)) return 1;
  /* Each grant whose target is not its name -- a link, `..` or a doubled
   * slash on the way, which the rule holds to where it led -- into the
   * sandbox's `resolved` table, where it gives one. */
  lua_pushliteral(L, "resolved");
  lua_rawget(L, 10);
  if (lua_istable(L, -1)) {
    for (int i = 0; i < o->grant_count; i++) {
      const char *target = o->grant_targets + (size_t)i * PATH_MAX;
      if (target[0] == '\0' || strcmp(target, o->grant_paths[i]) == 0) continue;
      /* Raw: a metamethod raising here would lose a child already started. */
      lua_pushstring(L, o->grant_paths[i]);
      lua_pushstring(L, target);
      lua_rawset(L, -3);
    }
  }
  lua_pop(L, 1);
  return 1;
}

#if defined(__linux__)
/* Whether the kernel closes a range of descriptors, as [`close_child_descriptors`] (core/spawn.c)
 * does before it falls back on a loop up to the soft limit, which leaves
 * open a descriptor above it: one the child inherited that opens a directory
 * would then stay, so a root is shown to hold no directory only where this holds. */
static bool close_range_works (void) {
#if defined(SYS_close_range)
  return syscall(SYS_close_range, ~0u, ~0u, 0u) == 0;
#else
  return false;
#endif
}
#endif

COSMIC_SYSCALL(spawn, 1) {
  unpack_options(L);
  const char *path = plain_string(L, 1, 1, "path");
  if (!lua_istable(L, 2)) return luaL_argerror(L, 1, "argv: must be a list of strings");
  if (!lua_isnil(L, 3) && !lua_istable(L, 3))
    return luaL_argerror(L, 1, "environment: must be a table of names and values");
  const char *cwd = lua_isnoneornil(L, 4) ? NULL : plain_string(L, 4, 1, "cwd");
  int process_group = lua_toboolean(L, 8);
  if (!lua_isnoneornil(L, 12) && lua_type(L, 12) != LUA_TBOOLEAN && lua_type(L, 12) != LUA_TSTRING)
    return luaL_argerror(L, 1, "terminal: must be a boolean or the slave's path");
  int terminal = lua_toboolean(L, 12);
  int ends_with_parent = lua_toboolean(L, 13);
#if defined(__APPLE__)
  /* Darwin's trampoline opens the terminal by its path to acquire it as the
   * controlling terminal (core/sandbox_rules.c's `cosmic_trampoline`): fd 0 does not name it. */
  const char *terminal_path = NULL;
  if (terminal) {
    if (lua_type(L, 12) != LUA_TSTRING)
      return luaL_argerror(L, 1, "terminal: a terminal on macOS needs the slave's path");
    terminal_path = plain_string(L, 12, 1, "the terminal's path");
    if (terminal_path[0] == '\0') return luaL_argerror(L, 1, "terminal: the terminal's path is empty");
  }
#endif
  int source[CHILD_FD_MAX + 1];
  int top;
  int descriptor_error = read_descriptors(L, source, &top);
  if (descriptor_error != 0) return cosmic_fail(L, descriptor_error);
  struct spawn_options o;
  memset(&o, 0, sizeof o);
  /* Stack slots that hold what is made for the grants, the unveiled paths
   * and the rest of the start as userdata, so an error frees it. They sit
   * past the fields' slots; the options table above them goes, the
   * fields' values staying held in their slots. */
  lua_settop(L, SPAWN_FIELD_COUNT);
  lua_pushnil(L);
  o.grants_anchor = lua_gettop(L);
  lua_pushnil(L);
  o.unveil_anchor = lua_gettop(L);
  lua_pushnil(L);
  int tail_anchor = lua_gettop(L);
#if defined(__APPLE__)
  lua_pushnil(L);
  o.seatbelt_anchor = lua_gettop(L);
#endif
  o.relay_channel = -1;
  o.relay_ports[0] = 3128;
  o.relay_ports[1] = 1080;
  if (!lua_isnoneornil(L, 10)) {
    int refused = read_sandbox(L, &o);
    if (refused != 0) return refused;
  }
  if (!lua_isnoneornil(L, 11)) read_credentials(L, &o);
  /* What each unveiled path needs of the start itself. */
  size_t unveiled_room = (size_t)o.unveil_count + 1;
  char *tail = lua_newuserdatauv(L, unveiled_room * (sizeof(struct sandbox_file_id) +
                                                     2 * sizeof(char *) + 2 * sizeof(int)), 0);
  lua_replace(L, tail_anchor);
  struct sandbox_file_id *tail_ids = (struct sandbox_file_id *)tail;
  memset(tail_ids, 0, unveiled_room * sizeof *tail_ids);
  char **tail_resolved = (char **)(tail_ids + unveiled_room);
  char **tail_given = tail_resolved + unveiled_room;
  int *idmap_fds = (int *)(tail_given + unveiled_room);
  int *unveiled_unix = idmap_fds + unveiled_room;
  /* The Landlock ruleset `grants` make, built below, or -1. */
  int confine = -1;
  /* An idmapped bind's mount descriptors, and the index of the path whose
   * mount the child could not make, as `struct spawn_plan` has them. */
  int idmap_failed = -1;
  char idmap_path[PATH_MAX];
  idmap_path[0] = '\0';
#if defined(__linux__)
  int credential_dumpable = -1;
  if (o.credentials) {
    credential_dumpable = prctl(PR_GET_DUMPABLE, 0, 0, 0, 0);
    if (credential_dumpable < 0) return cosmic_fail(L, errno);
    if (credential_dumpable != 0 && credential_dumpable != 1) return cosmic_fail(L, ENOTSUP);
  }
#endif
#if !defined(__linux__)
  if (o.unveiling || o.offline || o.credentials || o.granting) return cosmic_fail(L, ENOSYS);
#else
  if (o.unveiling && !sandbox_room()) return cosmic_fail(L, errno);
  /* What the waits left of ended children's roots goes before another is
   * made, so they do not add up. */
  if (o.unveiling) remove_roots(SIZE_MAX, ROOT_START_NS);
  /* A test worker a Landlock ruleset holds is started with
   * COSMIC_TEST_HELD naming its module (internal/build/confine.tl's
   * `held_variable`), and every process it starts inherits the hold. The
   * kernel refuses such a process every mount, so a root of its own fails
   * there with EPERM, which a caller takes for a kernel that cannot
   * confine and passes over. It is refused here instead, naming what lets
   * the worker nest, with no setup step, so nothing falls back. */
  const char *held_by = getenv("COSMIC_TEST_HELD");
  if (o.unveiling && held_by != NULL && held_by[0] != '\0') {
    lua_pushnil(L);
    lua_pushfstring(L, "%s cannot start in a root of its own: %s's worker is held by a Landlock ruleset, "
                       "under which the kernel refuses every mount; declare the grant "
                       "{ calls = \"nest\" } in its Test.policy", path, held_by);
    lua_pushinteger(L, EPERM);
    return 3;
  }
#endif
  /* The child maps its own ids, or, giving root up, the user and group
   * it runs as; its namespace is mapped from outside then, with root's
   * beside them (core/sandbox_root.c's `map_from_outside`). */
  unsigned long own_uid = (unsigned long)geteuid(), own_gid = (unsigned long)getegid();
  unsigned long child_uid = o.dropping ? (unsigned long)o.drop_uid : own_uid;
  unsigned long child_gid = o.dropping ? (unsigned long)o.drop_gid : own_gid;
  char uid_map[64], gid_map[64], outer_uid_map[96], outer_gid_map[96];
  snprintf(uid_map, sizeof uid_map, "%lu %lu 1\n", child_uid, child_uid);
  snprintf(gid_map, sizeof gid_map, "%lu %lu 1\n", child_gid, child_gid);
  snprintf(outer_uid_map, sizeof outer_uid_map, "%lu %lu 1\n%lu %lu 1\n", own_uid, own_uid,
           child_uid, child_uid);
  snprintf(outer_gid_map, sizeof outer_gid_map, "%lu %lu 1\n%lu %lu 1\n", own_gid, own_gid,
           child_gid, child_gid);
  long descriptor_limit = sysconf(_SC_OPEN_MAX);
  if (descriptor_limit < 0) descriptor_limit = 1024;

  if (lua_rawlen(L, 2) == 0) {
    return luaL_argerror(L, 1, "argv: is empty");
  }
  /* Validate everything that can raise before allocating native memory. */
  size_t argc = checked_argv(L, 2, 1);

  /* `envp` holds pointers into the table of entries exec_arrays leaves
   * on the stack, which keeps their bytes alive past the start. */
  char **argv, **envp;
  int failed = exec_arrays(L, 2, argc, 3, 1, &argv, &envp);
  if (failed != 0) return cosmic_fail(L, failed);
  if (envp == NULL) envp = COSMIC_ENVIRON;

  /* A relayed profile's descriptor is handed on at its own number to a
   * child that is this program's core, started unheld, whose environment
   * names the relay as this process's (core/coverage.c adds it where the
   * start's leaves it out) and names no profile directory of its own,
   * where the start names nothing at that number: the child relays its
   * own profile on it. Any other program, a held one, or one given a
   * directory or another relay is handed nothing, as a start hands only
   * what it names. */
  int relay = cosmic_profile_relay();
  bool unheld = !o.unveiling && !o.granting && !o.promising && !o.offline && !o.credentials;
#if defined(__APPLE__)
  unheld = unheld && o.seatbelt_profile == NULL;
#endif
  /* Each check is made for every start, cheap ones first, so a run with
   * no relay enters each. */
  bool handing = relay > 2 && relay <= CHILD_FD_MAX && source[relay] < 0 && unheld;
  handing = relay_wanted(envp) && handing;
  if (runs_own_core(handing ? path : NULL)) {
    source[relay] = relay;
    if (relay > top) top = relay;
  }

  int status_pipe[2];
  if (pipe(status_pipe) != 0) {
    int number = errno; if (envp != COSMIC_ENVIRON) cosmic_free(envp); cosmic_free(argv);
    return cosmic_fail(L, number);
  }
  /* Move both ends clear of every descriptor the child is handed, so
   * closed parent stdio cannot make a pipe end collide with the
   * remapping below. These ends, and the descriptors the child moves
   * above its own (the pinned and confining ones -- on Darwin this
   * process copies the pinned ones -- and `raise_descriptor` (core/sandbox_root.c)'s), go
   * to `top` + 2 and up -- 257 and up for a relaunch, which hands the
   * child 255 (cosmic/proc.tl's CORE_FD) -- which F_DUPFD refuses past
   * RLIMIT_NOFILE's soft limit: EINVAL at it, EMFILE just under it;
   * SPAWN_PLACED_ABOVE (core/process.h) counts them. A start raises
   * that limit past macOS's default of 256
   * (core/syscalls.c's `cosmic_raise_descriptor_limit`); a hard limit that low still
   * refuses a relaunch, which cosmic.child's `start` says. Darwin's
   * start writes the pipe only from a trampoline ([`spawn_program`]), and
   * otherwise its read ends at once there; it is made all the same, so a
   * start meets the limit where it does on Linux and the count holds on
   * both. */
  int promote_error = 0;
  int status_read = fcntl(status_pipe[0], F_DUPFD_CLOEXEC, top + 2);
  if (status_read < 0) promote_error = errno;
  int status_write = fcntl(status_pipe[1], F_DUPFD_CLOEXEC, top + 2);
  if (status_write < 0 && promote_error == 0) promote_error = errno;
  close(status_pipe[0]);
  close(status_pipe[1]);
  if (status_read < 0 || status_write < 0) {
    if (status_read >= 0) close(status_read);
    if (status_write >= 0) close(status_write);
    if (envp != COSMIC_ENVIRON) cosmic_free(envp);
    cosmic_free(argv);
    return cosmic_fail(L, promote_error);
  }
  struct spawn_root root;
  root.resolved_paths = tail_resolved;
  root.resolved_ids = tail_ids;
  root.given_names = tail_given;
  root.root_dir[0] = '\0';
  root.resolved = NULL;
  root.link_places = root.link_targets = NULL;
  root.link_text = NULL;
  root.link_count = 0;
  if (o.unveiling || o.offline) {
    int prepare_error = resolve_root(&path, &cwd, &o, &root);
    if (prepare_error) {
      close(status_read);
      close(status_write);
      if (envp != COSMIC_ENVIRON) cosmic_free(envp);
      cosmic_free(argv);
      return cosmic_fail(L, prepare_error);
    }
  }
  char *root_dir = root.root_dir;
  char **resolved_paths = root.resolved_paths, **given_names = root.given_names;
  int unmap_root = 0;
#if defined(__linux__)
  unmap_root = (o.unveiling || o.offline) && cosmic_userns_here() == COSMIC_USERNS_YES && geteuid() == 0;
#endif
  /* Built last of what can fail, so the one cleanup below serves it: a
   * ruleset to close is the only thing past here that is not the
   * environment's. */
  int grant_error = 0;
  /* What else holds the child (core/promises.h's COSMIC_HELD_ bits): what
   * the ruleset made from `grants` handles (core/sandbox_rules.c's `grants_ruleset`). */
  unsigned held = 0;
  char grant_message[PATH_MAX + 512];
  int unix_guard = 0;
  memset(unveiled_unix, 0, unveiled_room * sizeof *unveiled_unix);
#if defined(__linux__)
  /* A start that promises `nest` has no ruleset ([`cosmic.child`] gives it no
   * grants), so the root alone holds its unix sockets, at any Landlock ABI: it
   * gets COSMIC_HELD_UNIX where `root_shows_no_socket` (core/sandbox_rules.c) holds, and the child
   * checks that (`build_root` (core/sandbox_root.c)'s `unix_guard`), as for a ruleset below ABI 9.
   * It may build roots and mount, and none reaches a socket the host has:
   * - Its mount namespace holds what this start bound, each a file that is
   *   no socket, and its own tmpfs and procfs. The host's root was detached
   *   by pivot_root (core/sandbox_root.c's `build_root`), and no descriptor leads to it
   *   (core/sandbox_rules.c's `root_shows_no_socket`). Mounts it makes, in a mount namespace or a
   *   user namespace of its own, copy that and add what the kernel lets a
   *   user namespace's root mount (tmpfs, procfs, overlay of what it sees,
   *   mqueue, devpts): none shows a socket file of the host's. The
   *   mounts it copies are locked, so none is unmounted to show what is
   *   beneath. A sysfs, which the filter cannot refuse by its type, needs
   *   one already visible, as the kernel's `fs_fully_visible` asks, and
   *   holds no socket file in any case.
   * - Its procfs is of its own pid namespace, which an unveiled start
   *   always makes (core/sandbox_root.c's `start_unveiled`): /proc/N/root, cwd and fd/N are
   *   the sandbox's own, not a host process's. A procfs it mounts shows
   *   that namespace or one it made, and it holds no descriptor of another
   *   (setns is refused, and it was handed none that leads to one).
   * - open_by_handle_at and name_to_handle_at are not in the filter, and
   *   its capabilities are over its own user namespace alone, so it cannot
   *   decode a handle of a host file.
   * - Abstract sockets are the network namespace's, which `offline` makes
   *   and the filter's refusal of setns keeps it in: a namespace it
   *   makes beside it is another of its own, never the host's.
   * A descriptor handed that is a connected socket reaches what it was
   * connected to, as it would from any start: the caller handed it. */
  int nesting = (o.promise_bits & COSMIC_PROMISE_NEST) != 0;
  int unix_tmp = (o.granting || nesting) && o.strict && o.unveiling && !o.proc_only && o.offline &&
                 close_range_works() &&
                 root_shows_no_socket(resolved_paths, o.unveiled_at, o.unveil_count, source, top);
  if (o.granting) {
    /* A `u` grant's socket is the one a bind may show: each such grant
     * resolved once, and each bind looked up among them. */
    if (mark_unix_binds(&o, resolved_paths, unveiled_unix) != 0) {
      grant_error = ENOMEM;
      snprintf(grant_message, sizeof grant_message, "no memory to match the `u` grants to the root's binds");
    } else {
      long version = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
      unix_guard = o.strict && o.unveiling && !o.proc_only && o.offline && version < LANDLOCK_ABI_RESOLVE_UNIX &&
                   (unix_tmp || (o.sockets & COSMIC_SOCKETS_UNIX) != 0);
      confine = grants_ruleset(o.grant_paths, o.grant_letters, o.grant_targets, o.grant_count,
                               (o.sockets & COSMIC_SOCKETS_INET) != 0, o.strict && o.unveiling && !o.proc_only,
                               o.offline, unix_tmp, grant_message, sizeof grant_message, &grant_error,
                               &held);
    }
  }
  if (nesting && unix_tmp) {
    held |= COSMIC_HELD_UNIX;
    unix_guard = 1;
  }
  /* A start held whole (`setup.whole`) is refused a socket handed in
   * that its hold does not govern on this kernel (core/sandbox_rules.c's
   * `cosmic_whole_descriptor`): under `nest` no ruleset holds one. */
  if (grant_error == 0 && o.whole) {
    long abi = o.granting ? syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION) : 0;
    for (int t = 0; grant_error == 0 && t <= top; t++) {
      int fd = source[t] >= 0 ? source[t] : (t < 3 ? t : -1);
      if (fd >= 0)
        grant_error = cosmic_whole_descriptor(fd, t, abi < 0 ? 0 : abi, (o.sockets & COSMIC_SOCKETS_INET) != 0,
                                              unix_tmp, grant_message, sizeof grant_message);
    }
  }
  /* The namespaces the child makes itself (`start_unveiled` (core/sandbox_root.c), `go_offline` (core/sandbox_root.c)):
   * a user namespace, whose capabilities the kernel does not take for the
   * initial one's, so it cannot raise a hard limit, nor for those of the
   * owner of a network namespace it did not make, so it cannot change
   * one; and for an unveiled child a pid namespace of its own. */
  if (o.unveiling || o.offline) held |= COSMIC_HELD_LIMITS | COSMIC_HELD_NETWORK;
  if (o.unveiling) held |= COSMIC_HELD_PIDS;
  /* A promising child with no `jit` runs core/exec_mdwe.c's program first,
   * so PR_SET_MDWE holds its program's address space: a mapping it wrote
   * to never turns executable, which the filter cannot see on aarch64,
   * where it lets PROT_EXEC | PROT_BTI through for glibc's loader
   * (core/promises.c's RULE_MPROTECT); a file it maps twice still may be
   * both (core/exec_mdwe.c). The status descriptor is top + 1
   * in the child (core/sandbox_root.c's `spawn_child`). */
  int exec_mdwe = -1;
  int exec_mdwe_pinned = -1;
  char **exec_mdwe_argv = NULL;
  char exec_mdwe_status[16];
  if (grant_error == 0 && o.promising && (o.promise_bits & COSMIC_PROMISE_JIT) == 0 &&
      exec_mdwe_wanted()) {
    snprintf(exec_mdwe_status, sizeof exec_mdwe_status, "%d", top + 1);
    exec_mdwe_argv = cosmic_calloc(argc + 3, sizeof *exec_mdwe_argv);
    if (exec_mdwe_argv == NULL) {
      grant_error = ENOMEM;
    } else {
      exec_mdwe_argv[0] = exec_mdwe_status;
      exec_mdwe_argv[1] = (char *)path;
      for (size_t i = 0; i < argc; i++) exec_mdwe_argv[i + 2] = argv[i];
      exec_mdwe = exec_mdwe_open();
      if (exec_mdwe < 0) grant_error = errno;
    }
    /* Where no executable memfd may be made here (above), the child
     * starts as one did before MDWE: held by its filter and ruleset
     * alone, as on a kernel with no MDWE.
     * TODO: start such a child from core/exec_mdwe.c's program another
     * way, once a process held to a promises filter can execute one it
     * may not make a memfd of. */
    if (grant_error == EPERM || grant_error == EACCES) {
      grant_error = 0;
      cosmic_free(exec_mdwe_argv);
      exec_mdwe_argv = NULL;
    } else if (grant_error != 0) {
      snprintf(grant_message, sizeof grant_message,
               "the memfd a child with no `jit` starts from, to hold it to PR_SET_MDWE: %s",
               cosmic_errno_describe(grant_error, NULL));
    }
  }
#endif
  if (grant_error != 0) {
#if defined(__linux__)
    if (exec_mdwe >= 0) close(exec_mdwe);
    cosmic_free(exec_mdwe_argv);
    /* A failure after the ruleset was made: the memfd's. */
    if (confine >= 0) close(confine);
#endif
    close(status_read);
    close(status_write);
    if (root_dir[0] != '\0') rmdir(root_dir);
    if (envp != COSMIC_ENVIRON) cosmic_free(envp);
    cosmic_free(argv);
    free_root(&root);
    lua_pushnil(L);
    lua_pushstring(L, grant_message);
    lua_pushinteger(L, grant_error);
    return 3;
  }
  bool vouched = cosmic_coverage_vouched(envp);
  char **given = cosmic_coverage_environment(envp);
  char told_in[COSMIC_LOADS_PATH];
  cosmic_coverage_told_in(envp, given, told_in);
  struct spawn_plan plan = {
    .path = path, .argv = argv, .envp = given, .cwd = cwd, .source = source, .top = top,
    .status_read = status_read, .status_write = status_write,
    .descriptor_limit = descriptor_limit, .process_group = process_group, .terminal = terminal,
    .ends_with_parent = ends_with_parent,
    .credentials = o.credentials, .user = o.credential_user, .group = o.credential_group,
    .confine = confine,
    .promising = o.promising, .promises = o.promise_bits, .held = held,
    .rlimit_count = o.rlimit_count, .rlimits = o.rlimits,
#if defined(__APPLE__)
    .seatbelt_profile = o.seatbelt_profile, .seatbelt_parameters = o.seatbelt_words,
    .seatbelt_parameter_count = o.seatbelt_count, .seatbelt_boot = o.seatbelt_boot,
    .terminal_path = terminal_path,
#endif
    .unveiling = o.unveiling, .offline = o.offline, .noexec_scratch = o.noexec_scratch,
    .relay_channel = o.relay_channel, .relay_ports = { o.relay_ports[0], o.relay_ports[1] },
    .strict = o.strict, .proc_only = o.proc_only, .tmp_bytes = o.tmp_bytes, .tmp_exec = o.tmp_exec, .host_proc = o.host_proc, .unix_guard = unix_guard,
    .unveiled_unix = unveiled_unix,
    .sockets = o.sockets,
    .unveiled_noexec = o.unveiled_noexec, .root_dir = root_dir,
    .resolved_paths = resolved_paths, .given_names = given_names, .link_places = root.link_places,
    .link_targets = root.link_targets, .link_count = root.link_count, .bound_at = o.unveiled_at,
    .unveiled_writable = o.unveiled_writable, .unveil_count = o.unveil_count,
    .unveiled_idmap = o.idmapping ? o.unveiled_idmap : NULL, .idmap_fds = o.idmapping ? idmap_fds : NULL,
    .idmap_failed = &idmap_failed,
    .resolved_ids = root.resolved_ids,
    .uid_map = uid_map, .gid_map = gid_map, .unmap_root = unmap_root,
    .dropping = o.dropping, .drop_uid = o.drop_uid, .drop_gid = o.drop_gid,
    .outer_uid_map = outer_uid_map, .outer_gid_map = outer_gid_map,
#if defined(__linux__)
    .exec_mdwe = exec_mdwe, .exec_mdwe_argv = exec_mdwe_argv, .exec_mdwe_pinned = &exec_mdwe_pinned,
#endif
  };
  pid_t program = -1;
#if defined(__linux__)
  pid_t init = -1;
  plan.init = &init;
  plan.program = &program;
  end_sandbox_inits();
#endif
  int fork_error = 0;
  /* A child that gives root up shares this process's memory while its
   * ids change, which makes that memory dumpable or not as the kernel
   * and the child set it (core/sandbox_root.c's `start_program`): whatever it was here, it is
   * put back once the child has exec'd. */
#if defined(__linux__)
  int dumpable = o.dropping ? prctl(PR_GET_DUMPABLE, 0, 0, 0, 0) : -1;
#endif
  pid_t pid = start_child(&plan, &fork_error);
  /* The child has its own copy of the ruleset's descriptor from its
   * start, or never started; so too the memfd's. */
  if (o.granting) close(confine);
#if defined(__linux__)
  if (exec_mdwe >= 0) close(exec_mdwe);
  cosmic_free(exec_mdwe_argv);
#endif
#if defined(__linux__)
  int restore_error = 0;
  if (o.credentials) {
    int current = prctl(PR_GET_DUMPABLE, 0, 0, 0, 0);
    if (current < 0) restore_error = errno;
    else if (current != credential_dumpable &&
             prctl(PR_SET_DUMPABLE, credential_dumpable, 0, 0, 0) != 0) restore_error = errno;
  }
  /* TODO: check namespace-drop restoration too, with cleanup retaining
   * ownership of its intermediate child, init and program on failure. */
  if ((dumpable == 0 || dumpable == 1) && prctl(PR_GET_DUMPABLE, 0, 0, 0, 0) != dumpable)
    prctl(PR_SET_DUMPABLE, dumpable, 0, 0, 0);
#endif
  close(status_write);
  if (given != envp) free(given);
  if (envp != COSMIC_ENVIRON) cosmic_free(envp);
  cosmic_free(argv);
  if (idmap_failed >= 0 && idmap_failed < o.unveil_count)
    snprintf(idmap_path, sizeof idmap_path, "%s", resolved_paths[idmap_failed]);
  free_root(&root);
#if defined(__linux__)
  if (restore_error != 0) {
    /* Exec may already have succeeded. Keep ownership until the child
     * and its owned group are ended, even though no pid is returned. */
    if (pid > 0) {
      if (process_group) kill(-pid, SIGKILL);
      kill(pid, SIGKILL);
      cosmic_reap(pid);
    }
    close(status_read);
    return cosmic_fail(L, restore_error);
  }
#endif
  if (pid < 0) {
    if (told_in[0] != '\0') (void)unlink(told_in);
    close(status_read);
    if (root_dir[0] != '\0') rmdir(root_dir);
    return cosmic_fail(L, fork_error);
  }
  /* An unveiled child has ended once it started its program, which is
   * this process's child in its place (core/sandbox_root.c's `start_unveiled`), or failed to. */
  if (o.unveiling) {
    cosmic_reap(pid);
    pid = program;
#if defined(__linux__)
    /* Room was made before the child started, but a finalizer the Lua
     * calls since then ran could have spawned into it: where there is
     * none left and no more to be had, the start fails, its init and
     * program ended and reaped ([`end_sandbox`]) rather than left
     * unrecorded, where nothing would ever reap the init. One that
     * outlasts [`REAP_NS`] is left, as there is no room to record it. The
     * checked core's fault point "spawn_pair_room" stands for the lack of
     * room. */
    bool room = init > 0 && !COSMIC_FAULT("spawn_pair_room") &&
                (pair_count < pair_room || sandbox_room());
    if (room) {
      /* A mapped child's root is a tmpfs of its own namespace, so the
       * directory under it is empty here and goes now; an unmapped
       * one's is the directory itself, kept until its init is reaped. */
      struct root_directory *kept = NULL;
      if (root_dir[0] != '\0' && rmdir(root_dir) != 0 && (errno == ENOTEMPTY || errno == EEXIST))
        kept = keep_root(root_dir, root.root_dev, root.root_ino);
      root_dir[0] = '\0';
      pairs[pair_count++] = (struct sandbox_pair){ init, program, kept };
      if (program < 0) end_sandbox_init(pair_count - 1);
    } else if (init > 0) {
      bool reaped = end_sandbox(init, program, monotonic_ns() + REAP_NS);
      struct root_directory *left =
        reaped && root_dir[0] != '\0' ? keep_root(root_dir, root.root_dev, root.root_ino) : NULL;
      if (left != NULL) {
        leave_root(left);
        remove_roots(SIZE_MAX, ROOT_START_NS);
      }
      /* A program that never started has said why, which spawn_answer
       * reports. */
      if (program > 0) {
        close(status_read);
        return cosmic_fail(L, ENOMEM);
      }
    }
#endif
  }

  int answered = spawn_answer(L, status_read, pid, root_dir, &o, idmap_path);
  bool started = !lua_isnil(L, -answered);
  if (!started && told_in[0] != '\0') (void)unlink(told_in);
  if (started && !vouched) cosmic_observe_started(L, path);
  return answered;
}

COSMIC_SYSCALL(waitpid, 2) {
  lua_Integer value = luaL_checkinteger(L, 1);
  if (value == 0 || value < -INT_MAX || value > INT_MAX)
    return luaL_argerror(L, 1, "pid is out of range");
  pid_t pid = (pid_t)value;
  int nohang = lua_toboolean(L, 2);
  /* The result and its keys are made before the wait, and filling a
   * table sized for them allocates nothing: a child the wait reaped
   * cannot be reaped again, so a raise after it would lose its status. */
  lua_createtable(L, 0, 3);
  lua_pushliteral(L, "signal");
  lua_pushliteral(L, "code");
  lua_pushliteral(L, "pid");
  int status;
  pid_t answer;
  COSMIC_RETRY(answer, waitpid(pid, &status, nohang ? WNOHANG : 0));
  if (answer < 0) return cosmic_fail(L, errno);
#if defined(__linux__)
  if (answer > 0) sandbox_reaped(answer);
  end_sandbox_inits();
  if (answer > 0) remove_roots(ROOT_STEPS_A_WAIT, ROOT_START_NS);
#endif
  lua_pushinteger(L, answer);
  lua_rawset(L, -5);
  lua_pushinteger(L, answer > 0 && WIFEXITED(status) ? WEXITSTATUS(status) : -1);
  lua_rawset(L, -4);
  lua_pushinteger(L, answer > 0 && WIFSIGNALED(status) ? WTERMSIG(status) : -1);
  lua_rawset(L, -3);
  return 1;
}

COSMIC_SYSCALL(has_child, 0) {
  siginfo_t info;
  int answer;
  COSMIC_RETRY(answer, waitid(P_ALL, 0, &info, WEXITED | WNOHANG | WNOWAIT));
  lua_pushboolean(L, answer == 0 || errno != ECHILD);
  return 1;
}

COSMIC_SYSCALL(exit_watch, 1) {
  lua_Integer value = luaL_checkinteger(L, 1);
  if (value <= 0 || value > INT_MAX) return luaL_argerror(L, 1, "pid is out of range");
#if defined(__linux__)
  /* pidfd_open sets close-on-exec itself. */
  int watch = (int)syscall(SYS_pidfd_open, (pid_t)value, 0);
  if (watch < 0) return cosmic_fail(L, errno);
#elif defined(__APPLE__)
  int watch = kqueue();
  if (watch < 0) return cosmic_fail(L, errno);
  /* A kqueue is not inherited across fork, but may be across a spawn's
   * exec: it is closed there. One thread and no fork before the flag is
   * set, so no child can take it meanwhile. The exit, once it comes,
   * stays queued, as nothing reads the queue, and so the queue stays
   * readable. XNU's proc_exit posts NOTE_EXIT before it marks the
   * process a zombie, as its source reads, so the queue can be readable
   * a moment before waitpid can reap the child: a wait in cosmic.child
   * that finds the watch readable and no status waits for the status
   * (cosmic/child/init.tl's `exited`), the exit being underway. */
  struct kevent change;
  EV_SET(&change, (uintptr_t)value, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
  if (fcntl(watch, F_SETFD, FD_CLOEXEC) != 0 || kevent(watch, &change, 1, NULL, 0, NULL) != 0) {
    int number = errno;
    close(watch);
    return cosmic_fail(L, number);
  }
#else
  return cosmic_fail(L, ENOSYS);
#endif
  /* Nothing between the open and its push can raise: pushing an integer
   * allocates nothing. */
  lua_pushinteger(L, watch);
  return 1;
}

COSMIC_SYSCALL(kill, 2) {
  lua_Integer pid_value = luaL_checkinteger(L, 1);
  lua_Integer signal_value = luaL_checkinteger(L, 2);
  if (pid_value == 0 || pid_value < -INT_MAX || pid_value > INT_MAX)
    return luaL_argerror(L, 1, "pid is out of range");
  if (signal_value < 0 || signal_value > INT_MAX)
    return luaL_argerror(L, 2, "signal is out of range");
  pid_t pid = (pid_t)pid_value;
  int signal = (int)signal_value;
  if (kill(pid, signal) != 0) return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
}

/* What [`cosmic_process_entered`] recorded: the working directory, ""
 * where it could not be read. */
static char entered_directory[PATH_MAX];

void cosmic_process_entered (void) {
  if (getcwd(entered_directory, sizeof entered_directory) == NULL) entered_directory[0] = '\0';
}

/* Sets field `cwd` of the table on top to the directory this process
 * started in, where it was read. */
static void set_cwd (lua_State *L) {
  if (entered_directory[0] == '\0') return;
  lua_pushstring(L, entered_directory);
  lua_setfield(L, -2, "cwd");
}

static void set_decimal (lua_State *L, const char *name, uint64_t value) {
  char text[32];
  snprintf(text, sizeof text, "%llu", (unsigned long long)value);
  lua_pushstring(L, text);
  lua_setfield(L, -2, name);
}

COSMIC_SYSCALL(relaunch, 2) {
  lua_Integer artifact_to = luaL_checkinteger(L, 1);
  lua_Integer core_to = luaL_checkinteger(L, 2);
  if (artifact_to < 3 || artifact_to > 255 || core_to < 3 || core_to > 255 ||
      artifact_to == core_to)
    return luaL_argerror(L, 1, "the child descriptors must differ, from 3 to 255");
  const struct cosmic_artifact *artifact = cosmic_store_artifact(L);
  if (artifact == NULL) return cosmic_fail(L, ENOSYS);
  char physical[PATH_MAX];
  errno = 0; /* as for executable */
  if (!cosmic_executable_path(physical, sizeof physical)) {
    int number = errno;
    return cosmic_fail(L, number == 0 ? ENAMETOOLONG : number);
  }
  if (artifact->split) {
    /* A core run against a database starts again as it was: the core and
     * the database's absolute path, and the descriptor this process reads
     * the database through, which the child reads in place of opening the
     * path again (core/startup.c's `cosmic_startup_database`). */
    lua_createtable(L, 0, 4);
    lua_pushstring(L, physical);
    lua_setfield(L, -2, "path");
    lua_pushstring(L, artifact->logical_path);
    lua_setfield(L, -2, "database");
    if (artifact->database_held) {
      lua_pushinteger(L, artifact->database_fd);
      lua_setfield(L, -2, "database_fd");
    }
    set_cwd(L);
    return 1;
  }
  if (artifact->host) {
    /* A host program is its own launcher: executing it again is enough. */
    lua_createtable(L, 0, 3);
    lua_pushstring(L, physical);
    lua_setfield(L, -2, "path");
    lua_pushboolean(L, 1);
    lua_setfield(L, -2, "host");
    set_cwd(L);
    return 1;
  }
  const struct cosmic_portable_entry *selected = &artifact->portable.selected;
  lua_createtable(L, 0, 6);
  lua_pushstring(L, physical);
  lua_setfield(L, -2, "path");
  set_cwd(L);
  lua_pushstring(L, artifact->logical_path);
  lua_setfield(L, -2, "artifact");
  lua_pushinteger(L, artifact->fd);
  lua_setfield(L, -2, "artifact_fd");
  lua_createtable(L, 0, 7);
  set_decimal(L, COSMIC_PORTABLE_ENV_ARTIFACT_FD, (uint64_t)artifact_to);
  set_decimal(L, COSMIC_PORTABLE_ENV_CORE_FD, (uint64_t)core_to);
  set_decimal(L, COSMIC_PORTABLE_ENV_TARGET_ID, selected->target_id);
  set_decimal(L, COSMIC_PORTABLE_ENV_CONFIGURATION_ID, selected->configuration_id);
  /* The offset is where the stored bytes lie, which startup compares with
   * the launcher's; the length and digest are the raw core's, which it
   * compares with the executing file. A compressed core's two differ. */
  set_decimal(L, COSMIC_PORTABLE_ENV_CORE_OFFSET, selected->offset);
  set_decimal(L, COSMIC_PORTABLE_ENV_CORE_LENGTH, selected->length);
  char digest[COSMIC_PORTABLE_SHA256_LENGTH * 2 + 1];
  cosmic_hex(digest, selected->sha256, COSMIC_PORTABLE_SHA256_LENGTH);
  lua_pushstring(L, digest);
  lua_setfield(L, -2, COSMIC_PORTABLE_ENV_CORE_SHA256);
  lua_setfield(L, -2, "environment");
  /* The descriptor is opened last, into a slot the table already has
   * room for, so no raise can come between it and the result. */
  lua_pushliteral(L, "core_fd");
  int core_fd = cosmic_executable_fd();
  if (core_fd < 0) return cosmic_fail(L, errno);
  lua_pushinteger(L, core_fd);
  lua_rawset(L, -3);
  return 1;
}

COSMIC_SYSCALL(subreaper, 0) {
#if defined(__linux__) && defined(PR_SET_CHILD_SUBREAPER)
  if (prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0)
    return cosmic_fail_effect(L, errno);
  return cosmic_ok(L);
#else
  return cosmic_fail_effect(L, ENOSYS);
#endif
}

COSMIC_SYSCALL(children, 0) {
#if defined(__linux__)
  /* The list is read whole into a C block before anything is pushed;
   * the block is the guard's from then on. */
  struct cosmic_guard *guard = cosmic_guard_push(L, cosmic_free);
  char *text;
  size_t used;
  int failure = cosmic_read_whole("/proc/thread-self/children", &text, &used);
  if (failure != 0) return cosmic_fail(L, failure);
  guard->resource = text;
  lua_newtable(L);
  lua_Integer count = 0;
  for (size_t at = 0; at < used;) {
    if (text[at] < '0' || text[at] > '9') {
      at++;
      continue;
    }
    /* A number past any pid names no process, and is skipped. */
    lua_Integer pid = 0;
    bool fits = true;
    while (at < used && text[at] >= '0' && text[at] <= '9') {
      if (fits) pid = pid * 10 + (text[at] - '0');
      if (pid > INT_MAX) fits = false;
      at++;
    }
    if (!fits) continue;
    lua_pushinteger(L, pid);
    lua_rawseti(L, -2, ++count);
  }
  return 1;
#elif defined(__APPLE__)
  /* libproc does not say how many children there are before it is asked.
   * So the block starts zeroed, every pid in it is a child, and one in its
   * last place asks again with a larger block. */
  struct cosmic_guard *guard = cosmic_guard_push(L, cosmic_free);
  size_t room = 64;
  pid_t *pids;
  for (;;) {
    pids = cosmic_realloc(guard->resource, room * sizeof *pids);
    if (pids == NULL) return cosmic_fail(L, ENOMEM);
    guard->resource = pids;
    memset(pids, 0, room * sizeof *pids);
    /* proc_listchildpids refuses by returning no children with errno
     * set, so errno is cleared first. */
    errno = 0;
    int got = proc_listchildpids(getpid(), pids, (int)(room * sizeof *pids));
    if (got <= 0 && errno != 0) return cosmic_fail(L, errno);
    if (pids[room - 1] == 0) break;
    if (room >= ((size_t)1 << 20)) return cosmic_fail(L, EOVERFLOW);
    room *= 4;
  }
  lua_newtable(L);
  lua_Integer count = 0;
  for (size_t at = 0; at < room; at++) {
    if (pids[at] <= 0) continue;
    lua_pushinteger(L, (lua_Integer)pids[at]);
    lua_rawseti(L, -2, ++count);
  }
  return 1;
#else
  return cosmic_fail(L, ENOSYS);
#endif
}

#if defined(__linux__)
/* How many threads this process has, as /proc/thread-self/status says
 * ("Threads:"), or -1 with the errno that refused the read in `error`,
 * EIO for a status with no such line. Read through thread-self, as
 * `children` is, so a sandbox whose /proc is the host's still names this
 * process. */
static int status_threads (int *error) {
  char *text;
  size_t used;
  *error = cosmic_read_whole("/proc/thread-self/status", &text, &used);
  if (*error != 0) return -1;
  static const char field[] = "\nThreads:";
  int count = -1;
  for (size_t at = 0; at + sizeof field - 1 < used; at++) {
    if (memcmp(text + at, field, sizeof field - 1) != 0) continue;
    for (at += sizeof field - 1; at < used && text[at] != '\n'; at++) {
      if (text[at] < '0' || text[at] > '9') continue;
      if (count < 0) count = 0;
      if (count < INT_MAX / 10) count = count * 10 + (text[at] - '0');
    }
    break;
  }
  cosmic_free(text);
  if (count < 0) *error = EIO;
  return count;
}
#elif defined(__APPLE__)
/* How many threads this process has, as the kernel counts its task's
 * (proc_pidinfo's PROC_PIDTASKINFO), the ones libdispatch started for the
 * C library among them, or -1 with the errno that refused the call in
 * `error`, EIO for a result cut short. */
static int task_thread_count (int *error) {
  struct proc_taskinfo info;
  int got = proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, (int)sizeof info);
  if (got == (int)sizeof info) return (int)info.pti_threadnum;
  *error = got <= 0 ? errno : EIO;
  return -1;
}
#endif

/* How many signal guards are open (`guard_child_signals`), which a
 * fork refuses while any is. */
static int child_guard_depth;
/* How many signal watches are open (`watch_signal`), of every signal:
 * the first opens the watches' wake pipe, the last closes it, and a fork
 * refuses while any is. */
static int watches_open;

_Atomic pid_t cosmic_own_pid;

COSMIC_SYSCALL(fork, 1) {
  int scoped = lua_toboolean(L, 1);
#if defined(__linux__) || defined(__APPLE__)
#if defined(__APPLE__)
  /* Nothing here holds a child to its own signals, as Landlock's scope
   * does: refused whatever else would refuse it. */
  if (scoped) return cosmic_fail(L, ENOSYS);
#endif
  int error = 0;
#if defined(__APPLE__)
  int threads = task_thread_count(&error);
#else
  int threads = status_threads(&error);
#endif
  if (threads < 0) return cosmic_fail(L, error);
  if (threads != 1) return cosmic_fail(L, EBUSY);
  /* A copy would share a guard's or a watch's wake pipe, and take the
   * bytes that tell this process of its signals. */
  if (child_guard_depth > 0 || watches_open > 0) return cosmic_fail(L, EBUSY);
  int ruleset = -1;
#if defined(__linux__)
  if (scoped) {
    long abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (abi < 1) return cosmic_fail(L, abi < 0 ? errno : ENOSYS);
    if (abi < 6) return cosmic_fail(L, EOPNOTSUPP);
    /* Every ruleset refuses a move or a link between two directories that
     * no rule of its own allows (LANDLOCK_ACCESS_FS_REFER), handled or
     * not: so this one handles it, and allows it beneath the root, which
     * leaves each such move to the rulesets that hold the process
     * already and handle it, as every one this core makes does. */
    struct grants_attr attr;
    memset(&attr, 0, sizeof attr);
    attr.handled_access_fs = LANDLOCK_ACCESS_FS_REFER;
    attr.scoped = LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET | LANDLOCK_SCOPE_SIGNAL;
    long made = syscall(SYS_landlock_create_ruleset, &attr, sizeof attr, 0);
    if (made < 0) return cosmic_fail(L, errno);
    ruleset = (int)made;
    int root = open("/", O_PATH | O_CLOEXEC);
    struct landlock_path_beneath_attr beneath = {
      .allowed_access = LANDLOCK_ACCESS_FS_REFER,
      .parent_fd = root,
    };
    if (root < 0 ||
        syscall(SYS_landlock_add_rule, ruleset, LANDLOCK_RULE_PATH_BENEATH, &beneath, 0) != 0)
      error = errno;
    if (root >= 0) close(root);
    if (error != 0) {
      close(ruleset);
      return cosmic_fail(L, error);
    }
  }
#endif
  fflush(NULL);
  cosmic_coverage_before_fork();
  pid_t pid = fork();
  error = errno;
  cosmic_coverage_forked(pid);
  /* The child's id is not the one `getpid` kept. */
  if (pid == 0) atomic_store(&cosmic_own_pid, 0);
  /* Before a Landlock ruleset holds it, which could refuse the file. */
  cosmic_profile_forked(pid);
#if defined(__linux__)
  if (pid == 0) {
    /* The pairs are the parent's children, not this process's, and so are
     * the roots of those that ended: a wait or an exit here ends and
     * removes none of them. */
    pair_count = 0;
    left_roots = NULL;
    /* Nor are the parent's /proc handles its own. */
    inspected_by = 0;
    if (scoped && (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 ||
                   syscall(SYS_landlock_restrict_self, ruleset, 0) != 0)) {
      /* Unheld, it would run the caller's code where the caller was
       * promised it could not reach its parent: it runs none. */
      static const char said[] = "cosmic: fork: the child could not be held to its own signals\n";
      ssize_t ignored = write(2, said, sizeof said - 1);
      (void)ignored;
      _exit(125);
    }
  }
#endif
  if (ruleset >= 0) close(ruleset);
  if (pid < 0) return cosmic_fail(L, error);
  lua_pushinteger(L, (lua_Integer)pid);
  return 1;
#else
  (void)scoped;
  return cosmic_fail(L, ENOSYS);
#endif
}

/* The signals the guards have caught, as one stamp: how many, times
 * SIGNAL_STAMP_UNIT, plus the number of the last. One word, so a reader
 * sees a count with the signal that goes with it, and the handler moves
 * it without a lock. It is never reset: a guard asks whether it moved
 * since the stamp that guard last read. It wraps only past 2^57
 * signals. */
static _Atomic long long child_signal_stamp;
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2,
               "a signal handler may move only a lock-free atomic");
_Static_assert(SIGHUP < SIGNAL_STAMP_UNIT && SIGINT < SIGNAL_STAMP_UNIT &&
                   SIGTERM < SIGNAL_STAMP_UNIT,
               "a stamp holds the last signal's number below its unit");
/* The wake pipe's write end while a guard is open, and -1 otherwise:
 * the handler writes a byte there for a task of cosmic.poll that
 * waits on the read end. */
static volatile sig_atomic_t child_signal_wake = -1;
static int child_signal_read_end = -1;
/* Whether a SIGHUP has been counted since a guard last opened: a
 * terminal's one hangup can reach a process twice (from the kernel, and
 * again from its shell), and a holder that ends work harder at a second
 * signal must not take the repeat for one. Each open clears it, with the
 * guarded signals blocked, so a guard opened after a hangup sees the
 * next. */
static volatile sig_atomic_t child_hangup_counted;
/* `child_guard_depth`, above, counts the open guards: the first installs
 * the handler, and the last restores what the first found. */
/* The stamp the innermost guard last read, which [`cosmic_signal_caught`]
 * asks after. */
static long long child_signal_read_to;
/* The signals a guard holds, and for each what the first guard found
 * and whether it caught it: one this process ignored stays ignored, as a
 * shell's `&`, `nohup` or `trap '' INT` asked. */
static const int guarded_signals[] = { SIGHUP, SIGINT, SIGTERM };
#define GUARDED_COUNT ((int)(sizeof guarded_signals / sizeof guarded_signals[0]))
static struct sigaction previous_guarded[GUARDED_COUNT];
static bool guarded_caught[GUARDED_COUNT];

/* The last signal delivered wins: a SIGTERM after a Ctrl-C a supervised
   child handled must not be lost to the earlier one. Two pending
   together arrive in the kernel's order, not the sender's. A full pipe
   is readable already, so the byte it refuses is not missed. Only the
   first SIGHUP since the innermost guard opened is counted
   (`child_hangup_counted`). */
static void catch_child_cancel (int number) {
  int saved = errno;
  if (number == SIGHUP) {
    if (child_hangup_counted) {
      errno = saved;
      return;
    }
    child_hangup_counted = 1;
  }
  long long seen = atomic_load(&child_signal_stamp);
  long long next;
  do {
    next = (seen / SIGNAL_STAMP_UNIT + 1) * SIGNAL_STAMP_UNIT + number;
  } while (!atomic_compare_exchange_weak(&child_signal_stamp, &seen, next));
  int wake = child_signal_wake;
  if (wake >= 0) {
    ssize_t wrote = write(wake, "", 1);
    (void)wrote;
  }
  errno = saved;
}

bool cosmic_signal_caught (void) {
  return child_guard_depth > 0 &&
         atomic_load(&child_signal_stamp) != child_signal_read_to;
}

/* Milliseconds on the monotonic clock. */
static int64_t cosmic_now_ms (void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

int64_t cosmic_deadline_ms (int64_t timeout) {
  if (timeout < 0) return -1;
  int64_t now = cosmic_now_ms();
  /* A timeout of 0 is a deadline already come. Any other is put one
   * millisecond on: now is counted down, so up to a millisecond of the
   * current one has gone, and a deadline of `now + timeout` would pass
   * before `timeout` had. */
  int64_t extra = timeout > 0;
  if (timeout > INT64_MAX - now - extra) return INT64_MAX;
  return now + extra + timeout;
}

int cosmic_wait_slice (int64_t deadline) {
  if (deadline < 0) return COSMIC_WAIT_SLICE_MS;
  int64_t remaining = deadline - cosmic_now_ms();
  if (remaining <= 0) return 0;
  return remaining < COSMIC_WAIT_SLICE_MS ? (int)remaining : COSMIC_WAIT_SLICE_MS;
}

int cosmic_paused (int64_t deadline, int64_t *pause) {
  if (cosmic_signal_caught()) return EINTR;
  int most = cosmic_wait_slice(deadline);
  if (most == 0) return ETIMEDOUT;
  int64_t ms = *pause < most ? *pause : most;
  *pause = *pause * 2 < COSMIC_WAIT_SLICE_MS ? *pause * 2 : COSMIC_WAIT_SLICE_MS;
  struct timespec ts = { (time_t)(ms / 1000), (long)(ms % 1000) * 1000000L };
  nanosleep(&ts, NULL);
  return cosmic_signal_caught() ? EINTR : 0;
}

static void child_signal_set (sigset_t *set) {
  sigemptyset(set);
  for (int i = 0; i < GUARDED_COUNT; i++) sigaddset(set, guarded_signals[i]);
}

/* The wake pipe, both ends close-on-exec and non-blocking, so the
 * handler never blocks on a full one: 0, or the errno that refused it.
 * One thread and no fork between these calls, so setting CLOEXEC after
 * the fact cannot leak an end into a child. */
static int open_wake_pipe (int ends[2]) {
  if (pipe(ends) != 0) return errno;
  for (int i = 0; i < 2; i++) {
    int flags = fcntl(ends[i], F_GETFL);
    if (flags < 0 || fcntl(ends[i], F_SETFD, FD_CLOEXEC) != 0 ||
        fcntl(ends[i], F_SETFL, flags | O_NONBLOCK) != 0) {
      int number = errno;
      close(ends[0]);
      close(ends[1]);
      return number;
    }
  }
  return 0;
}

/* The first guard's opening, with the guarded signals blocked: the wake pipe,
 * then the handler for each signal this process does not ignore. 0, or
 * the errno that refused it, with nothing left changed. */
static int install_child_guard (void) {
  int ends[2];
  int failure = open_wake_pipe(ends);
  if (failure != 0) return failure;
  struct sigaction action;
  memset(&action, 0, sizeof action);
  action.sa_handler = catch_child_cancel;
  child_signal_set(&action.sa_mask);
  for (int i = 0; failure == 0 && i < GUARDED_COUNT; i++) {
    if (sigaction(guarded_signals[i], NULL, &previous_guarded[i]) != 0) failure = errno;
    else guarded_caught[i] = previous_guarded[i].sa_handler != SIG_IGN;
  }
  if (failure == 0) {
    child_signal_wake = ends[1];
    int set = 0;
    for (; set < GUARDED_COUNT; set++) {
      if (guarded_caught[set] && sigaction(guarded_signals[set], &action, NULL) != 0) {
        failure = errno;
        break;
      }
    }
    /* Those set before the one refused go back as they were found. */
    for (int i = 0; failure != 0 && i < set; i++)
      if (guarded_caught[i]) sigaction(guarded_signals[i], &previous_guarded[i], NULL);
  }
  if (failure != 0) {
    child_signal_wake = -1;
    close(ends[0]);
    close(ends[1]);
    return failure;
  }
  child_signal_read_end = ends[0];
  return 0;
}

/* The last guard's closing, with the guarded signals blocked: the dispositions
 * the first found, and the wake pipe closed. 0, or the errno of the
 * first disposition that could not be restored. */
static int uninstall_child_guard (void) {
  int first = 0;
  for (int i = 0; i < GUARDED_COUNT; i++) {
    if (guarded_caught[i] && sigaction(guarded_signals[i], &previous_guarded[i], NULL) != 0 &&
        first == 0)
      first = errno;
  }
  int wake = child_signal_wake;
  child_signal_wake = -1;
  close(wake);
  close(child_signal_read_end);
  child_signal_read_end = -1;
  return first;
}

COSMIC_SYSCALL(guard_child_signals, 0) {
  sigset_t blocked, previous_mask;
  child_signal_set(&blocked);
  if (sigprocmask(SIG_BLOCK, &blocked, &previous_mask) != 0)
    return cosmic_fail(L, errno);
  int failure = child_guard_depth == 0 ? install_child_guard() : 0;
  long long outer_read_to = child_signal_read_to;
  if (failure == 0) {
    child_guard_depth++;
    child_signal_read_to = atomic_load(&child_signal_stamp);
    child_hangup_counted = 0;
  }
  if (sigprocmask(SIG_SETMASK, &previous_mask, NULL) != 0 && failure == 0) {
    failure = errno;
    child_guard_depth--;
    child_signal_read_to = outer_read_to;
    if (child_guard_depth == 0) uninstall_child_guard();
  }
  if (failure != 0) return cosmic_fail(L, failure);
  lua_pushinteger(L, child_signal_read_to);
  return 1;
}

COSMIC_SYSCALL(unguard_child_signals, 1) {
  lua_Integer read_to = luaL_checkinteger(L, 1);
  sigset_t blocked, previous_mask;
  child_signal_set(&blocked);
  if (sigprocmask(SIG_BLOCK, &blocked, &previous_mask) != 0)
    return cosmic_fail(L, errno);
  long long stamp = atomic_load(&child_signal_stamp);
  int first = 0;
  if (child_guard_depth > 0) {
    child_guard_depth--;
    if (child_guard_depth == 0) first = uninstall_child_guard();
    else child_signal_read_to = read_to;
  }
  if (sigprocmask(SIG_SETMASK, &previous_mask, NULL) != 0 && first == 0)
    first = errno;
  if (first != 0) return cosmic_fail(L, first);
  lua_pushinteger(L, stamp);
  return 1;
}

/* The signals `disposition` sets: those a program may want to ignore or
 * take back, none of which the core keeps a handler of its own for but
 * through a guard (SIGHUP, SIGINT, SIGTERM), which it refuses to change while one
 * is open. SIGPIPE is `ignore_sigpipe`'s, which a child's start reads. */
static bool settable_signal (int number) {
  return number == SIGHUP || number == SIGINT || number == SIGQUIT ||
         number == SIGTERM || number == SIGUSR1 || number == SIGUSR2;
}

COSMIC_SYSCALL(disposition, 2) {
  lua_Integer signal_value = luaL_checkinteger(L, 1);
  int to = -1; /* -1 asks only; 0 the default; 1 ignore */
  if (!lua_isnoneornil(L, 2)) {
    const char *name = luaL_checkstring(L, 2);
    if (strcmp(name, "default") == 0) to = 0;
    else if (strcmp(name, "ignore") == 0) to = 1;
    else return luaL_argerror(L, 2, "is neither \"default\" nor \"ignore\"");
  }
  if (signal_value < 1 || signal_value > INT_MAX || !settable_signal((int)signal_value))
    return cosmic_fail(L, EINVAL);
  int number = (int)signal_value;
  struct sigaction previous;
  if (sigaction(number, NULL, &previous) != 0) return cosmic_fail(L, errno);
  /* The profiler's SIGTERM handler stands in for the default. */
  bool profiler = number == SIGTERM && cosmic_profile_holds_term(previous.sa_handler);
  const char *was = previous.sa_handler == SIG_DFL || profiler ? "default"
                  : previous.sa_handler == SIG_IGN ? "ignore" : "caught";
  if (to >= 0) {
    /* A handler is the core's (a guard's), whose own close restores what
     * it found: replacing it would leave that close restoring over this. */
    if ((number == SIGHUP || number == SIGINT || number == SIGTERM) && child_guard_depth > 0)
      return cosmic_fail(L, EBUSY);
    if (previous.sa_handler != SIG_DFL && previous.sa_handler != SIG_IGN && !profiler)
      return cosmic_fail(L, EBUSY);
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_handler = to == 1 ? SIG_IGN : SIG_DFL;
    sigemptyset(&action.sa_mask);
    if (sigaction(number, &action, NULL) != 0) return cosmic_fail(L, errno);
  }
  lua_pushstring(L, was);
  return 1;
}

COSMIC_SYSCALL(child_signal_read, 1) {
  luaL_checktype(L, 1, LUA_TBOOLEAN);
  long long stamp = atomic_load(&child_signal_stamp);
  if (lua_toboolean(L, 1)) child_signal_read_to = stamp;
  lua_pushinteger(L, stamp);
  return 1;
}

COSMIC_SYSCALL(child_signal_fd, 0) {
  lua_pushinteger(L, child_signal_read_end);
  return 1;
}

COSMIC_SYSCALL(child_signal_caught, 0) {
  lua_pushboolean(L, cosmic_signal_caught());
  return 1;
}

/* The signals a watch of cosmic.signal counts ([`Signal.watch`]): ones
 * that end nothing, so a caught one only moves its count and wakes the
 * watch's pipe, and the call it lands in goes on (SA_RESTART). */
static const int watched_signals[] = { SIGWINCH, SIGUSR1, SIGUSR2 };
#define WATCHED_COUNT ((int)(sizeof watched_signals / sizeof watched_signals[0]))
/* How many of each signal were caught while a watch was open. Never
 * reset: a watch counts from what it read as it opened. */
static _Atomic long long watched_caught[WATCHED_COUNT];
/* The open watches of each signal, the first of which installs its
 * handler and the last restores what the first found. */
static int watched_open[WATCHED_COUNT];
static struct sigaction previous_watched[WATCHED_COUNT];
static volatile sig_atomic_t watch_wake = -1;
static int watch_read_end = -1;

/* `number`'s place in `watched_signals`, or -1. */
static int watched_index (int number) {
  for (int i = 0; i < WATCHED_COUNT; i++)
    if (watched_signals[i] == number) return i;
  return -1;
}

static void catch_watched (int number) {
  int saved = errno;
  int i = watched_index(number);
  if (i >= 0) atomic_fetch_add(&watched_caught[i], 1);
  int wake = watch_wake;
  if (wake >= 0) {
    ssize_t wrote = write(wake, "", 1);
    (void)wrote;
  }
  errno = saved;
}

/* `number`, blocked: the mask to restore in `previous`. */
static int block_one (int number, sigset_t *previous) {
  sigset_t blocked;
  sigemptyset(&blocked);
  sigaddset(&blocked, number);
  return sigprocmask(SIG_BLOCK, &blocked, previous) != 0 ? errno : 0;
}

/* The watch's opening with its signal blocked: the pipe for the first
 * watch of any signal, the handler for the first of this one. 0, or the
 * errno that refused it, with nothing left changed. */
static int open_watch (int i) {
  int ends[2] = { -1, -1 };
  if (watches_open == 0) {
    int failure = open_wake_pipe(ends);
    if (failure != 0) return failure;
  }
  int failure = 0;
  if (watched_open[i] == 0) {
    struct sigaction found;
    if (sigaction(watched_signals[i], NULL, &found) != 0) {
      failure = errno;
    } else if (found.sa_handler != SIG_DFL && found.sa_handler != SIG_IGN &&
               found.sa_handler != catch_watched) {
      /* A handler not a watch's is someone else's, whose restore this
       * would undo. A watch's own is one a failed restore left: what
       * that restore did not put back stays the disposition to put. */
      failure = EBUSY;
    } else if (found.sa_handler != catch_watched) {
      /* (Where it is the watch's own, `previous_watched` still holds
       * what the first watch found, and nothing is installed.) */
      struct sigaction action;
      memset(&action, 0, sizeof action);
      action.sa_handler = catch_watched;
      action.sa_flags = SA_RESTART;
      sigemptyset(&action.sa_mask);
      if (sigaction(watched_signals[i], &action, NULL) != 0) failure = errno;
      else previous_watched[i] = found;
    }
  }
  if (failure != 0) {
    if (ends[0] >= 0) {
      close(ends[0]);
      close(ends[1]);
    }
    return failure;
  }
  if (watches_open == 0) {
    watch_read_end = ends[0];
    watch_wake = ends[1];
  }
  watched_open[i]++;
  watches_open++;
  return 0;
}

/* The watch's closing with its signal blocked: the disposition the first
 * watch of this signal found, for its last, and the pipe closed after
 * the last of any. 0, or the errno of a disposition not restored. */
static int close_watch (int i) {
  int failure = 0;
  watched_open[i]--;
  if (watched_open[i] == 0 && sigaction(watched_signals[i], &previous_watched[i], NULL) != 0)
    failure = errno;
  watches_open--;
  if (watches_open == 0) {
    int wake = watch_wake;
    watch_wake = -1;
    close(wake);
    close(watch_read_end);
    watch_read_end = -1;
  }
  return failure;
}

COSMIC_SYSCALL(watch_signal, 1) {
  lua_Integer value = luaL_checkinteger(L, 1);
  int i = value >= 1 && value <= INT_MAX ? watched_index((int)value) : -1;
  if (i < 0) return cosmic_fail(L, EINVAL);
  sigset_t previous_mask;
  int failure = block_one(watched_signals[i], &previous_mask);
  if (failure != 0) return cosmic_fail(L, failure);
  failure = open_watch(i);
  long long count = atomic_load(&watched_caught[i]);
  if (sigprocmask(SIG_SETMASK, &previous_mask, NULL) != 0 && failure == 0) {
    failure = errno;
    close_watch(i);
  }
  if (failure != 0) return cosmic_fail(L, failure);
  lua_pushinteger(L, (lua_Integer)count);
  return 1;
}

COSMIC_SYSCALL(unwatch_signal, 1) {
  lua_Integer value = luaL_checkinteger(L, 1);
  int i = value >= 1 && value <= INT_MAX ? watched_index((int)value) : -1;
  if (i < 0) return cosmic_fail(L, EINVAL);
  if (watched_open[i] == 0) return cosmic_fail(L, EINVAL);
  sigset_t previous_mask;
  int failure = block_one(watched_signals[i], &previous_mask);
  if (failure != 0) return cosmic_fail(L, failure);
  failure = close_watch(i);
  long long count = atomic_load(&watched_caught[i]);
  if (sigprocmask(SIG_SETMASK, &previous_mask, NULL) != 0 && failure == 0) failure = errno;
  if (failure != 0) return cosmic_fail(L, failure);
  lua_pushinteger(L, (lua_Integer)count);
  return 1;
}

COSMIC_SYSCALL(watched_signal_count, 1) {
  lua_Integer value = luaL_checkinteger(L, 1);
  int i = value >= 1 && value <= INT_MAX ? watched_index((int)value) : -1;
  if (i < 0) return luaL_argerror(L, 1, "is not a signal a watch counts");
  lua_pushinteger(L, (lua_Integer)atomic_load(&watched_caught[i]));
  return 1;
}

COSMIC_SYSCALL(watch_signal_fd, 0) {
  lua_pushinteger(L, watch_read_end);
  return 1;
}

/* The thread [`with_thread`] starts: it waits on the read end of a pipe
 * until its write end is closed, every signal blocked, so each still
 * reaches the Lua thread. */
static void *waiting_thread (void *arg) {
  int fd = (int)(intptr_t)arg;
  char byte;
  while (read(fd, &byte, 1) < 0 && errno == EINTR) {
  }
  return NULL;
}

/* testing.with_thread(f): f's results, called while this process has a
 * second thread, which has ended by the time this returns or raises. */
static int with_thread (lua_State *L) {
  luaL_checktype(L, 1, LUA_TFUNCTION);
  lua_settop(L, 1);
  luaL_checkstack(L, 2, NULL); /* nothing below allocates once it starts */
  int ends[2];
  if (pipe(ends) != 0)
    return luaL_error(L, "with_thread: %s", cosmic_errno_describe(errno, NULL));
  sigset_t all, was;
  sigfillset(&all);
  pthread_sigmask(SIG_BLOCK, &all, &was);
  pthread_t thread;
  int started = pthread_create(&thread, NULL, waiting_thread, (void *)(intptr_t)ends[0]);
  pthread_sigmask(SIG_SETMASK, &was, NULL);
  if (started != 0) {
    close(ends[0]);
    close(ends[1]);
    return luaL_error(L, "with_thread: %s", cosmic_errno_describe(started, NULL));
  }
  lua_pushvalue(L, 1);
  int status = lua_pcall(L, 0, LUA_MULTRET, 0);
  close(ends[1]);
  pthread_join(thread, NULL);
  close(ends[0]);
  if (status != LUA_OK) return lua_error(L);
  return lua_gettop(L) - 1;
}

void cosmic_add_test_thread (lua_State *L) {
  lua_pushcfunction(L, with_thread);
  lua_setfield(L, -2, "with_thread");
}
