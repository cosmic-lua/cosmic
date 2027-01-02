/* Starting and owning children: the plan a start is made from, the
 * child it starts (by clone on Linux, posix_spawn on Darwin), `spawn`,
 * waiting, `kill`, `relaunch`, `fork` and the subreaper. Its options are
 * read in core/spawn_options.c, a sandbox's root is made ready in
 * core/spawn_root.c, and signals are watched in core/signals.c. */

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
#include "sqlite.h"
#include "startup.h"
#include "store.h"

#include "sandbox.h"
#include "spawn_options.h"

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
   * start refuses instead (`read_seatbelt`).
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
 * program has been, and `init` once the init has. `abandoned` is a start
 * that failed with the program alive past [`REAP_NS`]: its caller got no
 * pid to wait for, so [`end_sandbox_inits`] reaps the program too. */
struct sandbox_pair {
  pid_t init;
  pid_t program;
  bool abandoned;
};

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

/* Forgets the pair at `at`, whose init is reaped. */
static void forget_pair (size_t at) {
  pairs[at] = pairs[--pair_count];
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
 * second was not enough for ([`end_sandbox_init`]), after its program
 * where the start that made it was abandoned. */
static void end_sandbox_inits (void) {
  for (size_t at = 0; at < pair_count;) {
    int ignored;
    if (pairs[at].abandoned && pairs[at].program > 0 &&
        waitpid(pairs[at].program, &ignored, WNOHANG) != 0) pairs[at].program = -1;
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

int cosmic_read_exec_fds (lua_State *L, int slot, struct exec_fds *fds) {
  fds->top = -1;
  fds->given = !lua_isnoneornil(L, slot);
  for (int i = 0; i <= CHILD_FD_MAX; i++) {
    fds->source[i] = fds->pinned[i] = fds->before[i] = -1;
    fds->changed[i] = false;
  }
  if (!fds->given) return 0;
  luaL_checktype(L, slot, LUA_TTABLE);
  lua_pushnil(L);
  while (lua_next(L, slot) != 0) {
    if (!lua_isinteger(L, -2) || !lua_isinteger(L, -1))
      return luaL_argerror(L, slot, "descriptors must map integers to integers");
    lua_Integer target = lua_tointeger(L, -2);
    lua_Integer value = lua_tointeger(L, -1);
    if (target < 0 || target > CHILD_FD_MAX)
      return luaL_argerror(L, slot, "a descriptor of the program must be 0 to 255");
    if (value < 0 || value > INT_MAX) return luaL_argerror(L, slot, "descriptor is out of range");
    if (!handed_on(L, target, value)) cosmic_argfd(L, slot, value);
    fds->source[target] = (int)value;
    if (target > fds->top) fds->top = (int)target;
    lua_pop(L, 1);
  }
  return 0;
}

/* Marks every descriptor from `from` up closed on exec. */
static void mark_closed_on_exec (int from) {
#if defined(SYS_close_range)
  /* CLOSE_RANGE_CLOEXEC, whose header is not in every libc. */
  if (syscall(SYS_close_range, (unsigned)from, ~0u, 1u << 2) == 0) return;
#endif
  /* A limit of the system's own holds an unlimited one below this. */
  long limit = sysconf(_SC_OPEN_MAX);
  if (limit < 0 || limit > 1 << 20) limit = 1 << 20;
  for (int fd = from; fd < limit; fd++) {
    int flags = fcntl(fd, F_GETFD);
    if (flags >= 0 && !(flags & FD_CLOEXEC)) (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
  }
}

int cosmic_place_exec_fds (struct exec_fds *fds) {
  int failure = 0;
  /* First, because a copy below may take the number of a source that is not open. */
  for (int t = 0; t <= fds->top; t++)
    if (fds->source[t] >= 0 && fcntl(fds->source[t], F_GETFD) < 0) return errno;
  /* Every copy is above `top`, so no dup2 below overwrites one. */
  for (int t = 0; !failure && t <= fds->top; t++) {
    if (fds->source[t] < 0) continue;
    struct stat st;
    /* The dup2 closes `t`, which would end a lock this process keeps if the exec fails. */
    if (fstat(t, &st) == 0 && cosmic_unix_holds(&st)) {
      failure = EBUSY;
      break;
    }
    fds->pinned[t] = fcntl(fds->source[t], F_DUPFD_CLOEXEC, fds->top + 1);
    if (fds->pinned[t] < 0) {
      failure = errno;
      break;
    }
    fds->flags[t] = fcntl(t, F_GETFD);
    if (fds->flags[t] < 0) continue;
    fds->before[t] = fcntl(t, F_DUPFD_CLOEXEC, fds->top + 1);
    if (fds->before[t] < 0) failure = errno;
  }
  if (!failure && fds->given) mark_closed_on_exec(3);
  for (int t = 0; !failure && t <= fds->top; t++) {
    if (fds->pinned[t] < 0) continue;
    int made;
    COSMIC_RETRY(made, dup2(fds->pinned[t], t));
    if (made < 0) failure = errno;
    else fds->changed[t] = true;
  }
  if (failure) cosmic_unplace_exec_fds(fds);
  return failure;
}

void cosmic_unplace_exec_fds (struct exec_fds *fds) {
  for (int t = 0; t <= fds->top; t++) {
    if (fds->changed[t]) {
      if (fds->before[t] >= 0) {
        int made;
        COSMIC_RETRY(made, dup2(fds->before[t], t));
        if (made >= 0) (void)fcntl(t, F_SETFD, fds->flags[t]);
      } else {
        close(t);
      }
    }
    if (fds->pinned[t] >= 0) close(fds->pinned[t]);
    if (fds->before[t] >= 0) close(fds->before[t]);
    fds->pinned[t] = fds->before[t] = -1;
    fds->changed[t] = false;
  }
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
 * it wrote one, closes `status_read` and removes the root's directory.
 * `pid` is the child running the program (an unveiled start's
 * program), or -1. */
static int spawn_answer (lua_State *L, int status_read, pid_t pid, struct spawn_root *root,
                         const struct spawn_options *o, const char *idmap_path) {
#if !defined(__linux__)
  (void)idmap_path;
#endif
  int child_error = 0;
  ssize_t received = cosmic_read_full(status_read, &child_error, sizeof child_error);
  int read_error = received < 0 ? errno : 0;
  bool answered = received == (ssize_t)sizeof child_error;
#if defined(__APPLE__)
  /* A trampoline that was refused says why after the errno
   * (core/sandbox_rules.c's `trampoline_fail`), and ends: its text is read to the end. */
  char detail[TRAMPOLINE_MESSAGE_MAX + 1];
  ssize_t detail_length = 0;
  if (answered && child_error != 0)
    detail_length = cosmic_read_full(status_read, detail, TRAMPOLINE_MESSAGE_MAX);
#endif
  close(status_read);
  remove_root_dir(root);
  if (received != 0 || pid < 0) {
    if (pid > 0) cosmic_reap(pid);
#if defined(__linux__)
    if (pid > 0) sandbox_reaped(pid);
#endif
    int number = answered ? child_error : (read_error != 0 ? read_error : EIO);
#if defined(__linux__)
    int stage = number >> STAGE_SHIFT;
    number &= (1 << STAGE_SHIFT) - 1;
    if (stage != 0) {
      char message[PATH_MAX + 1024];
      staged_message(stage, number, idmap_path[0] != '\0' ? idmap_path : NULL,
                     message, sizeof message);
      lua_pushnil(L);
      lua_pushstring(L, message);
      lua_pushinteger(L, number);
      lua_pushstring(L, stage_name(stage));
      return 4;
    }
#endif
#if defined(__APPLE__)
    if (detail_length > 0) {
      lua_pushnil(L);
      lua_pushlstring(L, detail, (size_t)detail_length);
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
  cosmic_files_shared();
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
  o.cgroup = -1;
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
  if (o.unveiling || o.offline || o.credentials || o.granting || o.cgroup >= 0) return cosmic_fail(L, ENOSYS);
#else
  if (o.unveiling && !sandbox_room()) return cosmic_fail(L, errno);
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
   * what it names but for this and a file of reads (below). */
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

  /* A held child that is this program's core cannot open the file its test
   * has it tell its reads in, so it is handed a descriptor of the file, at
   * the lowest number the start names nothing at. The child closes it
   * before any of its Lua runs (core/coverage.c's `open_loads`). */
  bool vouched = cosmic_coverage_vouched(envp);
  struct cosmic_told told = { .at = -1 };
#if defined(__linux__)
  if (!unheld && !vouched && cosmic_coverage_gathered() && runs_own_core(path)) {
    int at = 3;
    while (at <= CHILD_FD_MAX && source[at] >= 0) at++;
    if (at <= CHILD_FD_MAX) told.at = at;
    if (told.at > top) top = told.at;
  }
#endif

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
  root.root_fd = -1;
  root.resolved = NULL;
  root.link_places = root.link_targets = NULL;
  root.link_text = NULL;
  root.link_count = 0;
#if defined(__linux__)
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
#endif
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
   *   no socket, and its own tmpfs and procfs. The root it was built from is
   *   detached, or beneath this one where a `nest` program started it
   *   (core/sandbox_root.c's `enter_root`), and no descriptor leads to it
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
   * A descriptor handed that is a connected unix stream reaches what it was
   * connected to, as it would from any start: the caller handed it. Any
   * socket that could reach another address is refused (below). */
  int nesting = (o.promise_bits & COSMIC_PROMISE_NEST) != 0;
  int unix_tmp = (o.granting || nesting) && o.unveiling && !o.proc_only && o.offline &&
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
      unix_guard = o.unveiling && !o.proc_only && o.offline && version < LANDLOCK_ABI_RESOLVE_UNIX &&
                   (unix_tmp || (o.sockets & COSMIC_SOCKETS_UNIX) != 0);
      confine = grants_ruleset(o.grant_paths, o.grant_letters, o.grant_targets, o.grant_count,
                               (o.sockets & COSMIC_SOCKETS_INET) != 0, o.unveiling && !o.proc_only,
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
   * `cosmic_whole_descriptor`), and so is every start that promises `nest`,
   * where no ruleset holds one: a socket stays in the network namespace it
   * was made in, so neither the child's own nor its filter, which refuses
   * the making of one, keeps it from the host's abstract names.
   *
   * A Landlock domain that only scopes (LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET
   * and _SIGNAL, no file right handled) would hold it too, and refuses no
   * mount. It is not used: under it, a sandbox the child starts of its own,
   * held by a ruleset for files, could rename or link nothing from one
   * directory to another (EXDEV). The kernel denies LANDLOCK_ACCESS_FS_REFER
   * in each layer that has no rule for it, handled or not, and a layer that
   * has one refuses every mount. */
  if (grant_error == 0 && (o.whole || nesting)) {
    long abi = o.granting && !nesting ? syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION) : 0;
    for (int t = 0; grant_error == 0 && t <= top; t++) {
      int fd = source[t] >= 0 ? source[t] : (t < 3 ? t : -1);
      if (fd >= 0)
        grant_error = cosmic_whole_descriptor(fd, t, abi < 0 ? 0 : abi,
                                              !nesting && (o.sockets & COSMIC_SOCKETS_INET) != 0,
                                              unix_tmp, nesting, grant_message, sizeof grant_message);
    }
  }
  /* The namespaces the child makes itself (`start_unveiled` (core/sandbox_root.c), `go_offline` (core/sandbox_root.c)):
   * a user namespace, whose capabilities the kernel does not take for the
   * initial one's, so it cannot raise a hard limit, nor for those of the
   * owner of a network namespace it did not make, so it cannot change
   * one; and for an unveiled child a pid namespace of its own, and, but
   * where only its /proc is its own, a root that shows what it was given
   * alone. */
  if (o.unveiling || o.offline) held |= COSMIC_HELD_LIMITS | COSMIC_HELD_NETWORK;
  if (o.unveiling) held |= COSMIC_HELD_PIDS;
  if (o.unveiling && !o.proc_only) held |= COSMIC_HELD_NAMES;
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
    remove_root_dir(&root);
    if (envp != COSMIC_ENVIRON) cosmic_free(envp);
    cosmic_free(argv);
    free_root(&root);
    lua_pushnil(L);
    lua_pushstring(L, grant_message);
    lua_pushinteger(L, grant_error);
    return 3;
  }
  char **given = cosmic_coverage_environment(envp, &told);
  if (told.at >= 0) source[told.at] = told.fd;
  struct spawn_plan plan = {
    .path = path, .argv = argv, .envp = given, .cwd = cwd, .source = source, .top = top,
    .status_read = status_read, .status_write = status_write,
    .descriptor_limit = descriptor_limit, .process_group = process_group, .terminal = terminal,
    .ends_with_parent = ends_with_parent,
    .credentials = o.credentials, .user = o.credential_user, .group = o.credential_group,
    .cgroup = o.cgroup, .confine = confine,
    .promising = o.promising, .promises = o.promise_bits, .held = held,
    .rlimit_count = o.rlimit_count, .rlimits = o.rlimits,
#if defined(__APPLE__)
    .seatbelt_profile = o.seatbelt_profile, .seatbelt_parameters = o.seatbelt_words,
    .seatbelt_parameter_count = o.seatbelt_count, .seatbelt_boot = o.seatbelt_boot,
    .terminal_path = terminal_path,
#endif
    .unveiling = o.unveiling, .offline = o.offline,
    .relay_channel = o.relay_channel, .relay_ports = { o.relay_ports[0], o.relay_ports[1] },
    .proc_only = o.proc_only, .tmp_bytes = o.tmp_bytes, .tmp_exec = o.tmp_exec, .unix_guard = unix_guard,
    .unveiled_unix = unveiled_unix,
    .sockets = o.sockets,
    .unveiled_noexec = o.unveiled_noexec, .unveiled_over = o.unveiled_over, .root_dir = root.root_dir,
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
   * put back once the child has exec'd. 2, which only the kernel sets
   * (fs.suid_dumpable), is put back as 0: no process may set 2, and 1 would
   * let more trace this one than before. */
#if defined(__linux__)
  int dumpable = o.dropping ? prctl(PR_GET_DUMPABLE, 0, 0, 0, 0) : -1;
  if (dumpable == 2) dumpable = 0;
#endif
  /* Told before the start where a test gathers it, so that this process,
   * killed once it has started the program, has told of it. A path not there
   * starts nothing, but one in the start's own directory or root may be
   * there for the child alone. */
  bool elsewhere = o.unveiling || (cwd != NULL && path[0] != '/');
  if (!vouched && cosmic_coverage_gathered() && (elsewhere || access(path, F_OK) == 0))
    cosmic_observe_started(L, path);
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
  /* The checked core's fault point "restore_dumpable" stands for a kernel
   * that refuses to put it back, in any start, so that a test with no
   * user to give a child reaches what ends one; "abandon_start" stands
   * for that and for a sandbox that outlasts [`REAP_NS`] too. */
  bool outlasts = COSMIC_FAULT("abandon_start");
  if (outlasts || COSMIC_FAULT("restore_dumpable")) {
    restore_error = EPERM;
  } else if (dumpable >= 0) {
    int current = prctl(PR_GET_DUMPABLE, 0, 0, 0, 0);
    if (current < 0) restore_error = errno;
    else if (current != dumpable && prctl(PR_SET_DUMPABLE, dumpable, 0, 0, 0) != 0) restore_error = errno;
  }
#endif
  close(status_write);
  if (told.fd >= 0) close(told.fd);
  if (given != envp) free(given);
  if (envp != COSMIC_ENVIRON) cosmic_free(envp);
  cosmic_free(argv);
  if (idmap_failed >= 0 && idmap_failed < o.unveil_count)
    snprintf(idmap_path, sizeof idmap_path, "%s", resolved_paths[idmap_failed]);
  free_root(&root);
#if defined(__linux__)
  if (restore_error != 0) {
    /* Exec may already have succeeded. Keep ownership until the child
     * and its owned group are ended, even though no pid is returned. An
     * unveiled child has ended by itself; what it started ends with its
     * init, recorded for [`end_sandbox_inits`] where that outlasts
     * [`REAP_NS`]. */
    if (o.unveiling) {
      if (pid > 0) cosmic_reap(pid);
      bool ended = init <= 0;
      if (!ended && outlasts) {
        kill(init, SIGKILL);
      } else if (!ended) {
        int ignored;
        ended = end_sandbox(init, program, monotonic_ns() + REAP_NS);
        if (!ended && program > 0 && waitpid(program, &ignored, WNOHANG) != 0) program = -1;
      }
      if (!ended && sandbox_room()) pairs[pair_count++] = (struct sandbox_pair){ init, program, true };
      remove_root_dir(&root);
    } else if (pid > 0) {
      if (process_group) kill(-pid, SIGKILL);
      kill(pid, SIGKILL);
      cosmic_reap(pid);
    }
    if (told.path[0] != '\0') (void)unlink(told.path);
    close(status_read);
    /* Named, so that it is not read as the program's own refusal. */
    lua_pushnil(L);
    lua_pushfstring(L, "this process's dumpable flag could not be put back: %s", cosmic_errno_describe(restore_error, NULL));
    lua_pushinteger(L, restore_error);
    return 3;
  }
#endif
  if (pid < 0) {
    if (told.path[0] != '\0') (void)unlink(told.path);
    close(status_read);
    remove_root_dir(&root);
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
      pairs[pair_count++] = (struct sandbox_pair){ init, program, false };
      if (program < 0) end_sandbox_init(pair_count - 1);
    } else if (init > 0) {
      (void)end_sandbox(init, program, monotonic_ns() + REAP_NS);
      /* A program that never started has said why, which spawn_answer
       * reports. */
      if (program > 0) {
        remove_root_dir(&root);
        close(status_read);
        return cosmic_fail(L, ENOMEM);
      }
    }
#endif
  }

  int answered = spawn_answer(L, status_read, pid, &root, &o, idmap_path);
  bool started = !lua_isnil(L, -answered);
  if (!started && told.path[0] != '\0') (void)unlink(told.path);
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
#endif
  lua_pushinteger(L, answer);
  lua_rawset(L, -5);
  lua_pushinteger(L, answer > 0 && WIFEXITED(status) ? WEXITSTATUS(status) : -1);
  lua_rawset(L, -4);
  lua_pushinteger(L, answer > 0 && WIFSIGNALED(status) ? WTERMSIG(status) : -1);
  lua_rawset(L, -3);
  return 1;
}

COSMIC_SYSCALL(exit_watch, 1) {
  lua_Integer value = luaL_checkinteger(L, 1);
  if (value <= 0 || value > INT_MAX) return luaL_argerror(L, 1, "pid is out of range");
#if defined(__linux__)
  /* pidfd_open sets close-on-exec itself. */
  int watch = (int)syscall(SYS_pidfd_open, (pid_t)value, 0);
  if (watch < 0) return cosmic_fail(L, errno);
#else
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
#else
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

_Atomic pid_t cosmic_own_pid;

COSMIC_SYSCALL(fork, 1) {
  cosmic_files_shared();
  int scoped = lua_toboolean(L, 1);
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
  if (cosmic_signals_held()) return cosmic_fail(L, EBUSY);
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
  if (pid == 0) cosmic_unix_copied();
  /* Before a Landlock ruleset holds it, which could refuse the file. */
  cosmic_profile_forked(pid);
#if defined(__linux__)
  if (pid == 0) {
    /* The pairs are the parent's children, not this process's: a wait
     * here ends none of them. */
    pair_count = 0;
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
}

/* The thread [`with_thread`] starts: it waits on the read end of a pipe
 * until its write end is closed, every signal blocked, so each still
 * reaches the Lua thread. */
static void *waiting_thread (void *arg) {
  int fd = (int)(intptr_t)arg;
  char byte;
  (void)cosmic_read_full(fd, &byte, 1);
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
