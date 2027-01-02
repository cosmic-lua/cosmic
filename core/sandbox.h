/* What the files of a start and a sandbox share: core/syscalls.c,
 * core/spawn.c, core/sandbox_root.c and core/sandbox_rules.c. */
#ifndef COSMIC_SANDBOX_H
#define COSMIC_SANDBOX_H

#if defined(__linux__)
/* Fixed by the kernel's ABI; a libc or a header older than them may not
 * name them. */
#ifndef O_PATH
#define O_PATH 010000000
#endif
#ifndef LANDLOCK_ACCESS_FS_IOCTL_DEV
#define LANDLOCK_ACCESS_FS_IOCTL_DEV (1ULL << 15)
#endif

/* What a rule beneath a file, not a directory, may allow. */
#define LANDLOCK_FILE_ACCESS                                                \
  (LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_WRITE_FILE |             \
   LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_TRUNCATE |             \
   LANDLOCK_ACCESS_FS_IOCTL_DEV)
#endif

/* One resource limit a child is held to: `resource` is an RLIMIT_ constant
 * and `value` both its soft and its hard limit. */
struct spawn_rlimit {
  int resource;
  rlim_t value;
};

/* The file an unveiled path named when `spawn` resolved it (core/spawn_root.c's
 * `resolve_unveiled`), by device and inode, and so the one file its bind
 * may show (core/sandbox_root.c's `build_root`), where `checked`: a path
 * beneath a grant that gives `w` or `c`, which a program held to it may
 * change, or one a bind's `fd` holds. Elsewhere only a host process
 * changes what a path holds, and an inode of procfs or FUSE may be
 * another by the time the child looks without the file being so. */
struct sandbox_file_id {
  dev_t dev;
  ino_t ino;
  int checked;
  /* Whether the path is there already at the name it is bound at, in a
   * bind of a directory above it (core/spawn_root.c's `settle_names`), which so
   * shows the host's directory the path was resolved in. */
  bool shown;
  /* The path placed at its nearest directory above, or -1; whether the
   * directories between the two are mount points of their own; and whether
   * this path is above one so held (core/spawn_root.c's `settle_names`,
   * core/sandbox_root.c's `hold_way`). */
  int by;
  bool held;
  bool holds;
};

/* Everything a spawned child reads between starting and exec, made ready
 * by the parent: the child shares the parent's memory on Linux
 * (core/sandbox_root.c's [`spawn_child`]), so it allocates nothing and writes nothing of the
 * parent's but the one thing it means to -- the coverage flags of the
 * functions it enters, and on the checked core UBSan's own state -- and
 * reads only this, which the parent holds, unchanged, until the child
 * has exec'd or ended. On Darwin the parent hands it to posix_spawn
 * (core/spawn.c's `spawn_program`). */
struct spawn_plan {
  const char *path;
  char **argv;
  char **envp;
  const char *cwd;
  /* source[t] is the parent descriptor the child sees as t, or -1: for
   * 0..2 that means inherit, above that it means closed. */
  const int *source;
  int top;
  int status_read;
  int status_write;
  long descriptor_limit;
  int process_group;
  /* Whether the child is ended (SIGKILL) when the thread that started it
   * ends: PR_SET_PDEATHSIG, set after its credentials, on Linux; on Darwin,
   * when this process ends, a watcher the trampoline leaves behind. */
  int ends_with_parent;
  int terminal;
  int credentials;
  uid_t user;
  gid_t group;
  /* The cgroup.procs of the cgroup the child joins first, or -1. */
  int cgroup;
  /* The Landlock ruleset `grants` made to restrict the child to, or -1. */
  int confine;
  /* Whether the child is held to the promises filter (core/promises.c),
   * and to which promises: COSMIC_PROMISE_ bits. */
  int promising;
  unsigned promises;
  /* What else holds the child, as COSMIC_HELD_ bits (core/promises.h): the
   * signal scope of `confine` (core/sandbox_rules.c's [`grants_ruleset`]), and what the child's
   * namespaces make of the calls the filter cannot read. */
  unsigned held;
  /* The socket families it may make (COSMIC_SOCKETS_ bits). */
  unsigned sockets;
#if defined(__linux__)
  /* For a promising child with no `jit` where the kernel has PR_SET_MDWE:
   * a sealed memfd of core/exec_mdwe.c's program, which the child
   * executes in place of `path`, handing it `exec_mdwe_argv` (the status
   * descriptor's number, `path`, and `argv`), so MDWE holds the program's
   * own address space; or -1. The child pins its copy above its own
   * descriptors at `exec_mdwe_pinned`, a slot of the parent's it writes. */
  int exec_mdwe;
  char **exec_mdwe_argv;
  int *exec_mdwe_pinned;
#endif
  /* The limits to set, last but the filter: `rlimit_count` of them. */
  int rlimit_count;
  const struct spawn_rlimit *rlimits;
#if defined(__APPLE__)
  /* The Seatbelt profile the child is held to, or NULL for none, and its
   * parameters as `parameter_count` names and values, alternating. */
  const char *seatbelt_profile;
  const char *const *seatbelt_parameters;
  int seatbelt_parameter_count;
  /* Whether the program is a cosmic core that applies the profile itself
   * at boot (core/main.c), handed the pipe that carries it: the trampoline
   * then applies none, as macOS applies no second one. */
  bool seatbelt_boot;
  /* The path of the terminal slave the child is given as its controlling
   * terminal, which its trampoline opens (core/sandbox_rules.c's `cosmic_trampoline`), or NULL. */
  const char *terminal_path;
#endif
  int unveiling;
  int offline;
  /* With `offline`, the relay's channel (a parent descriptor, or -1 for
   * no relay) and the two ports its listeners are bound at
   * (core/sandbox_root.c's `relay_listeners`). */
  int relay_channel;
  int relay_ports[2];
  /* An unveiled child that builds no root: a pid namespace and a procfs
   * of its own over the host's filesystem (core/sandbox_root.c's `mount_proc_only`). */
  int proc_only;
  /* The size of the /tmp of the root's own, or 0 for none. */
  unsigned long tmp_bytes;
  int tmp_exec;
  /* Whether a unix socket is allowed below Landlock ABI 9 on the strength
   * of the root alone (core/sandbox_rules.c's [`grants_ruleset`], a `u` grant): `build_root` (core/sandbox_root.c) then
   * fails the start for a path it binds that is a directory, or a socket
   * `unveiled_unix` (a flag each path has) does not name. */
  int unix_guard;
  const int *unveiled_unix;
  const char *root_dir;
  char *const *resolved_paths;
  char *const *given_names;
  /* The links the root makes so each given name resolves there as on the
   * host (core/spawn_root.c's `host_links`): `link_count` places, each with
   * where it leads. */
  char *const *link_places;
  char *const *link_targets;
  int link_count;
  const char *const *bound_at;
  const int *unveiled_writable;
  const int *unveiled_noexec;
  /* Whether each path is bound from what the root shows at its name
   * already, not from the host's path (a bind's `over`). */
  const int *unveiled_over;
  /* With `dropping`: whether each path is mounted idmapped, so the user
   * the child runs as owns what the path's owner does (core/sandbox_root.c's `idmapped_tree`);
   * and, where the child makes each mount, its descriptor, which it
   * places before its namespaces and `build_root` (core/sandbox_root.c) moves into the
   * root, or -1. `idmap_failed` is the index of the path whose mount
   * the child could not make, written by the child, which shares this
   * memory. */
  const int *unveiled_idmap;
  int *idmap_fds;
  int *idmap_failed;
  /* Each path's file as `spawn` resolved it, in `resolved_paths`' order:
   * a bind opens the path again and mounts what it opened only where it is
   * this file (core/sandbox_root.c's `build_root`). */
  const struct sandbox_file_id *resolved_ids;
  int unveil_count;
  const char *uid_map;
  const char *gid_map;
  /* Whether the child is root in a user namespace not the host's, which
   * may not map root into one of its own. */
  int unmap_root;
  /* With `user`: whether an unveiled child gives root up for `drop_uid`
   * and `drop_gid` (core/sandbox_root.c's `start_program`), and the maps a process of this
   * one's writes of its namespace from outside (core/sandbox_root.c's `map_from_outside`),
   * root's and theirs; `uid_map` and `gid_map` then map theirs alone,
   * for the namespace it makes as that user. */
  int dropping;
  uid_t drop_uid;
  gid_t drop_gid;
  const char *outer_uid_map;
  const char *outer_gid_map;
#if defined(__linux__)
  /* For an unveiled child: the tops of the stacks its init and its
   * program start on (core/sandbox_root.c's `start_unveiled`), and where it writes their
   * pids, the one thing of the parent's it writes besides its coverage
   * flags. */
  char *init_stack;
  char *program_stack;
  /* And, for one that gives root up, the top of the stack the process
   * that maps it from outside runs on (core/sandbox_root.c's `map_from_outside`). */
  char *helper_stack;
  pid_t *init;
  pid_t *program;
#endif
  /* The parent's signal mask from before it blocked every signal to
   * start the child, which the program is to start with. */
  sigset_t mask;
};

/* The highest descriptor number a child may be handed besides stdio. */
#define CHILD_FD_MAX 255

/* The descriptors `execve` gives the next program, by the number it sees
 * them as, and what puts this process's own back if the exec fails. */
struct exec_fds {
  bool given; /* whether there is a table: every number above 2 that it leaves out is closed */
  int top; /* the highest number, or -1 if none is given */
  int source[CHILD_FD_MAX + 1]; /* this process's, or -1 */
  int pinned[CHILD_FD_MAX + 1]; /* a copy of it above `top` */
  int before[CHILD_FD_MAX + 1]; /* a copy of what the number named, or -1 if it was closed */
  int flags[CHILD_FD_MAX + 1]; /* that one's own flags (F_GETFD) */
  bool changed[CHILD_FD_MAX + 1];
};

/* Reads the table at `slot` of `execve`'s arguments, whose environment is
 * at slot 3. Returns 0 always: it raises on a table that is wrong, before
 * anything is opened. */
int cosmic_read_exec_fds (lua_State *L, int slot, struct exec_fds *fds);

/* Has each number name what it is given, and every other above 2 closed on
 * exec, which a failure does not undo. Returns 0, or an errno with
 * every number put back. */
int cosmic_place_exec_fds (struct exec_fds *fds);

/* Puts back what each number named. */
void cosmic_unplace_exec_fds (struct exec_fds *fds);

/* The most grants one `spawn` takes: as many as a sandbox has paths
 * (`UNVEIL_MAX`), since a policy's start under `isolate` file binds each
 * grant into its root as an unveiled path (cosmic.child's `MAX_GRANTS`).
 * With their letters they are 12 bytes each of a frame that already holds
 * several times what these arrays come to, so they are not worth an
 * allocation a failure path would have to free. */
#define GRANT_MAX UNVEIL_MAX

/* The most limits one `spawn` takes: one for each resource its
 * `rlimits` names, in core/sandbox_rules.c's `RLIMIT_NAMES`. */
#define SPAWN_RLIMIT_MAX 5

#if defined(__linux__)
/* Where in building a sandbox a child failed, which its errno alone
 * does not say: the status pipe carries the stage above the errno's
 * bits, for any start with a sandbox, and `spawn` reads both back: it
 * names the stage beside the errno, and the remedy. A failure of the program's own exec, or of
 * a path the start opened before it forked, has no stage. */
enum {
  STAGE_NAMESPACE = 1, /* a user, pid, mount or network namespace, or mapping its ids */
  STAGE_PROC,          /* a procfs of its own */
  STAGE_ROOT,          /* the root's mounts */
  STAGE_IDMAP,         /* an idmapped mount of a path, which the plan's `idmap_failed` names */
  STAGE_KIND,          /* a path bound that is a directory or socket the start did not see */
  STAGE_RELAY,         /* the relay's listeners: made, bound, or handed over the channel */
  STAGE_SHIFT = 16,
};

/* A grant's letters, in the order the plan lists them: "rwxcu". A start's
 * own grant may have "n" too: the path is a real one, reached through no
 * link, or the start fails. */
enum { GRANT_READ = 1, GRANT_WRITE = 2, GRANT_EXECUTE = 4, GRANT_CREATE = 8, GRANT_UNIX = 16, GRANT_NAMED = 32 };
#endif

rlim_t check_limit (lua_State *L, int index);

/* The string at `index`, raising unless it is a string with no NUL byte:
 * an error of argument `arg` that says "`field`: `what` must be a
 * string" (or "contains a NUL byte"), without the field's name where
 * `field` is NULL. */
const char *plain_field (lua_State *L, int index, int arg, const char *field, const char *what);

/* [`plain_field`] with no field's name. */
const char *plain_string (lua_State *L, int index, int arg, const char *what);

size_t checked_argv (lua_State *L, int index, int arg);

/* Builds execve's NULL-ended `argv`, from the `argc` strings
 * [`checked_argv`] passed at `argv_index`, and `envp`, of "NAME=value"
 * entries from the table at `env_index`, raising as an error of
 * argument `env_arg` at a name or value that is not a plain string or a
 * name that is empty or holds '='. Leaves the table of entries, which
 * keeps their bytes alive, on the stack. `envp` is NULL where the
 * environment is nil. Returns 0, or ENOMEM with both arrays NULL; the
 * caller frees both with cosmic_free. */
int exec_arrays (lua_State *L, int argv_index, size_t argc, int env_index, int env_arg,
                 char ***argv, char ***envp);

bool restored_descriptor_limit (rlim_t least, struct rlimit *limits);

bool restore_descriptor_limit (rlim_t least);

unsigned read_promises (lua_State *L, int list, int arg, const char *field);

int read_rlimits (lua_State *L, int table, int arg, const char *field, struct spawn_rlimit *into);

int read_grants (lua_State *L, int list, int arg, const char *field, const char **paths,
                 unsigned *letters);

extern bool descriptor_limit_raised;

extern int sigpipe_ignored_here;

extern bool artifact_kept;

#if defined(__linux__)
#ifndef SYS_pidfd_open
#define SYS_pidfd_open 434
#endif

#ifndef LANDLOCK_ACCESS_FS_RESOLVE_UNIX
#define LANDLOCK_ACCESS_FS_RESOLVE_UNIX (1ULL << 16)
#endif
#define LANDLOCK_ABI_RESOLVE_UNIX 9
/* The headers this core builds with may predate these (ABI 4, 6 and 10),
 * each as linux/landlock.h numbers it (the pinned zig's has ABI 10's). */
#ifndef LANDLOCK_ACCESS_NET_BIND_TCP
#define LANDLOCK_ACCESS_NET_BIND_TCP (1ULL << 0)
#define LANDLOCK_ACCESS_NET_CONNECT_TCP (1ULL << 1)
#endif
#ifndef LANDLOCK_ACCESS_NET_BIND_UDP
#define LANDLOCK_ACCESS_NET_BIND_UDP (1ULL << 2)
#define LANDLOCK_ACCESS_NET_CONNECT_SEND_UDP (1ULL << 3)
#endif
#define LANDLOCK_ABI_UDP 10
#ifndef LANDLOCK_SCOPE_SIGNAL
#define LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET (1ULL << 0)
#define LANDLOCK_SCOPE_SIGNAL (1ULL << 1)
#endif

/* `struct landlock_ruleset_attr` as the newest kernel has it, so a
 * header older than a field does not leave it out; a kernel older than
 * a field is handed the struct only up to the one it knows. */
struct grants_attr {
  uint64_t handled_access_fs;
  uint64_t handled_access_net;
  uint64_t scoped;
};

int report_child_error (int fd, int number);

void close_child_descriptors (int from, long limit);

void staged_message (int stage, int number, const char *path, char *message,
                     size_t room);

int map_ids (int unmap_root, const char *uid_map, const char *gid_map, int *mapped);

int enforce_ruleset (int ruleset);

_Noreturn int spawn_child (void *argument);

int cosmic_whole_descriptor (int fd, int named, long abi, int inet, int unix_tmp, int nest, char *message, size_t room);

bool root_shows_no_socket (char *const *resolved, const char *const *at, int count,
                           const int *source, int top);

/* A grant: its index, the file it names, and whether it writes: under
 * Landlock, gives `c`; as a bind, is writable ([`cosmic_grant_writers`]). */
struct grant_writer {
  int index;
  bool writes;
  dev_t dev;
  ino_t ino;
  /* The grant's path, absolute and clean, else NULL: a relative one is
   * named against the working directory, a writer's through its parent's
   * real path ([`cosmic_grant_writers`]). */
  const char *name;
};

/* The file a grant named when [`cosmic_grant_writers`] read it: `known`
 * where it could be read; `ends` where it is a writer's directory, which
 * the grant's own walk is to end at. */
struct grant_file {
  dev_t dev;
  ino_t ino;
  bool known;
  bool ends;
};

/* A mount whose root is a directory beneath grant `index` (or its file). */
struct grant_mount {
  uint64_t id;
  int index;
  bool writes;
};

/* The grants of a policy as [`cosmic_grant_open`] meets them on a walk:
 * `file` sorted by the file each names, `name` (each path, absolute and
 * clean, where it can be named so) sorted by that path. Both point into the caller's
 * array ([`cosmic_grant_writers`]). */
struct grant_set {
  const struct grant_writer *file;
  int files;
  const struct grant_writer *name;
  int names;
  /* The mounts that show a directory beneath a grant at another name (a
   * bind of it), by mount id, sorted: each with the grant it is beneath.
   * Owned: [`cosmic_grant_set_free`] frees it. */
  struct grant_mount *mounts;
  int mount_count;
  /* Each grant's file, by its index. Owned. */
  struct grant_file *by_index;
  /* The text of the names cleaned for `name`. Owned. */
  char *name_text;
};

void cosmic_grant_set_free (struct grant_set *set);

/* Where a walk of a grant is ([`cosmic_grant_open`]): beneath a grant
 * (`granted`), one of those on the way writing (`held`), and of the
 * grant a link is bound to, the index and the directory it is. */
struct grant_way {
  bool held;
  bool granted;
  /* Whether the walk met the walked grant's own file, which it skips. */
  bool skipped;
  int index;
  dev_t dev;
  ino_t ino;
};

int cosmic_grant_writers (const char *const *paths, const unsigned *flags, unsigned mask, unsigned root_mask,
                          int count, struct grant_writer *writers, struct grant_set *set);

/* The directory the last grant walked was in, which [`cosmic_grant_open`]
 * starts the next grant in that same directory from: `fd` -1 for none.
 * The caller closes `fd` once done. */
struct grant_walk {
  /* `prefix` is a directory name shorter than PATH_MAX; a longer one is
   * not cached. */
  int fd;
  size_t prefix_length;
  char prefix[PATH_MAX];
  size_t walked_length;
  char walked[PATH_MAX];
  struct grant_way way;
};

int cosmic_grant_open (const char *const *paths, const struct grant_set *set, int i,
                       int *above, char *walked, char *refused, struct grant_walk *cache);

int grants_ruleset (const char *const *paths, const unsigned *letters, char *targets, int count,
                    int inet, int unix_bound, int offline, int unix_tmp, char *message,
                    size_t room, int *error, unsigned *held);

uint64_t grant_rights (unsigned letters, long abi);

/* The process that opened the /proc handles a restriction reads
 * (core/sandbox_rules.c's `inspected`), or 0 for none. A copy a fork gave
 * another process names its parent's /proc, so the next restriction there
 * closes it and opens its own. A fork's child sets this to 0, so its copy
 * is closed even where a later process has the pid the parent had. */
extern pid_t inspected_by;
#endif

#if defined(__APPLE__)
/* Why Darwin's start has a trampoline. Seatbelt holds the process that
 * applies a profile (sandbox_init_with_parameters), from that call on, and
 * everything it execs; a limit and a session are made by the
 * process they are for as well. posix_spawn runs none of our code between
 * its fork and the exec, and fork would: but once a process has had threads
 * only async-signal-safe calls are allowed in its child, and compiling a
 * profile allocates, reads the system's files and talks to its daemons.
 * So the parent posix_spawns this very program under the name
 * COSMIC_TRAMPOLINE (core/spawn.c's `spawn_program`), which `main` recognizes before it
 * does anything else (core/sandbox_rules.c's `cosmic_trampoline_asked`); it is a process of its
 * own, free to do all that, and it executes the child's program last,
 * having applied the profile to itself: the program, and what it starts,
 * is held by it, and the profile is never applied to the parent. It
 * also leaves the watcher that ends a program with its parent
 * (`ends_with_parent`), which posix_spawn has no step for either. The
 * start's status pipe is handed to it, and a failure of any step -- the
 * profile refused above all -- is written there, so the start fails and
 * the program is never run unconfined.
 *
 * Its arguments carry all but the profile, and the environment is the
 * program's own. The profile and its parameters, the real paths a policy
 * grants, come over a pipe of their own, the descriptor above the status
 * pipe's (core/sandbox_rules.c's `seatbelt_read`): an argv would show
 * them in the process table for the moment before the exec, and would
 * hold no more than macOS's 1 MiB of argv and environment. The
 * trampoline reads and closes the pipe before any other step, or, where
 * the program applies the profile itself at boot, leaves it open across
 * the exec and names it to the program in COSMIC_SEATBELT_PROFILE.
 *   0  COSMIC_TRAMPOLINE
 *   1  the status pipe's descriptor, which is the one above the program's
 *   2  "1" to lead a session of its own (setsid), which the program then
 *      has no controlling terminal in unless 7 names one, else "0"
 *   3  the soft RLIMIT_NOFILE to give the program back, or "-" for none
 *   4  how many limits follow
 *   5  the profile pipe's descriptor, the one above the status pipe's, or
 *      "-" for no profile
 *   6  "1" where the program is a cosmic core that applies the profile
 *      itself at boot, else "0"
 *   7  the path of the terminal slave to acquire as the controlling
 *      terminal after the session is made, or "" for none
 *   8  the pid of the parent whose end ends the program (SIGKILL), or "-"
 *      for none: `ends_with_parent`, which a watcher the trampoline
 *      leaves behind carries out (core/sandbox_rules.c's `watch_parent`)
 *   then each limit as its resource and its value, the program's path and
 *   its own arguments. */
#define TRAMPOLINE_LIMITS 9

/* The most bytes a profile pipe carries: every parameter a whole path
 * and its name, and the profile's text beside them. A start that would
 * write more is refused, E2BIG, before the child starts. */
#define SEATBELT_PIPE_MAX ((size_t)2 * SEATBELT_PARAMETER_MAX * (PATH_MAX + 1) + ((size_t)16 << 20))
#define TRAMPOLINE_LEAST 11

/* The most of a refusal's text the status pipe carries. */
#define TRAMPOLINE_MESSAGE_MAX 480

/* libsystem_sandbox's private sandbox_init_with_parameters. */
typedef int (*seatbelt_init_function) (const char *profile, uint64_t flags,
                                       const char *const parameters[], char **error);

seatbelt_init_function seatbelt_init (void);

int seatbelt_holding (int *error);
#endif

#endif
