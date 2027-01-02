/*
 * The process table: the calls that start, feed and reap a child, hold a
 * process to a sandbox, watch signals, look up accounts and relaunch.
 * Registered as the raw [`internal.cosmic.process`] module, which only
 * cosmic's own tree is handed (doc/design.md says who requires it): none
 * of it is public. A public `waitpid(-1)` would reap a child a `Child`
 * handle owns in an adopting process, and a public spawn would start one
 * no handle owns.
 *
 * The grammar and the two shapes are core/syscalls.h's: each entry is a
 * LuaCATS annotation block followed by COSMIC_SYSCALL naming it, which
 * [`internal/build/gen_syscalls.tl`] turns into the declaration of
 * [`internal.cosmic.process`]. The functions themselves live in
 * core/syscalls.c and core/spawn.c, with the sandbox setup in
 * core/sandbox_root.c and core/sandbox_rules.c.
 */

#ifndef COSMIC_PROCESS_H
#define COSMIC_PROCESS_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

#include "lua.h"
#include "promises.h"
#include "syscalls.h"

/* The most paths a sandbox unveils (`Unveil`): a test worker's
 * (internal/build/test_sandbox.tl) is given each file of its module's import
 * closure by name, and a supervised test process's policy
 * (cosmic.child's `start`) a grant of each, which `isolate` file unveils
 * and one more path, /proc, is added to. It is also the most grants one
 * `spawn` takes (`GRANT_MAX`). A start makes room for the paths it is given,
 * so the most is a cap against a mistake and not the size of an array: the
 * kernel limits neither a Landlock ruleset's rules nor the bind mounts of a
 * root (one each, far below `fs.mount-max`). The largest closure of the tree
 * held 476 paths when this was raised from 512 to 4096. macOS holds a
 * policy's grants by Seatbelt parameters instead, [`SEATBELT_PARAMETER_MAX`],
 * at most one a grant, which a pipe of their own carries, so the most is the
 * same. */
#define UNVEIL_MAX 4096

/* The most parameters a Seatbelt profile takes (`Seatbelt`'s
 * `parameters`): a grant's path is at most one each, and a start hands them
 * to the child over a pipe of their own ([`cosmic_trampoline`]), so none is
 * bounded by argv. It is [`UNVEIL_MAX`], the most grants a start takes, and
 * 8 more for what the profile adds beside them: ROOT, the terminal's TTY,
 * the temporary directory's TMP and the run's MARK. */
#define SEATBELT_PARAMETER_MAX (UNVEIL_MAX + 8)

/* How many descriptors `spawn` places above the highest it hands a
 * child (`top` + 2 and up), besides a copy of each it hands: the status
 * pipe's two ends; the ruleset; and, for an unveiled child, /proc/self
 * and the mapping pipe's two ends for one that gives root up, this
 * program, and the started and ready pipes' four ends
 * (core/sandbox_root.c's `start_unveiled`); and the relay's channel
 * (`Sandbox`'s `relay`); and, for a child with no `jit`, the memfd of
 * core/exec_mdwe.c's program (core/spawn.c's `exec_mdwe_open`); and, on
 * macOS, for a child held by a Seatbelt profile, the two ends of the pipe
 * that carries it (core/spawn.c's `spawn_program`). F_DUPFD refuses them past
 * RLIMIT_NOFILE's soft limit; cosmic.child's `start` says so where the
 * limit leaves too few. A descriptor placed there besides counts here. */
#if defined(__APPLE__)
#define SPAWN_PLACED_ABOVE 15
#else
#define SPAWN_PLACED_ABOVE 13
#endif

/* What a signal stamp counts each caught signal as: the stamp is their
 * count times this, plus the last one's number, which is below it. */
#define SIGNAL_STAMP_UNIT 64

/* Raises RLIMIT_NOFILE's soft limit toward the hard one, as far as
 * 10240 (macOS's OPEN_MAX) or kern.maxfilesperproc where that is lower,
 * as a Go program's runtime does at its start:
 * a spawn places descriptors above the highest it hands a child, 257
 * and up for a relaunch, past a soft limit as low as macOS's default.
 * A program this process execs is given the soft limit it started with
 * back, unless it set RLIMIT_NOFILE itself (`setrlimit`). A refusal leaves the
 * limit as it was. `main` calls it before anything starts a child. */
void cosmic_raise_descriptor_limit (void);

/* This process's id as `getpid` last asked it, or 0 until it asks:
 * `fork` sets it to 0 in the child, which has an id of its own. */
extern _Atomic pid_t cosmic_own_pid;

/* Opens the table as the raw [`internal.cosmic.process`] module. */
int cosmic_open_process (lua_State *L);

/* Tells a test that started this process, where the program at `path`,
 * started now or about to replace this one, is not this program, that what
 * it reads is not known (core/store.h's `cosmic_store_observe_all`). */
void cosmic_observe_started (lua_State *L, const char *path);

/* Removes what `fd` holds by the name it has now: [`cosmic.sys`]'s
 * `remove_held` (core/syscalls_fs.c). 0, or an errno. */
int cosmic_remove_held (int fd, const char *path);

/* Records the working directory the runtime was entered in, for
 * `relaunch`'s `cwd`. */
void cosmic_process_entered (void);

/* Whether the innermost open [`Signal.guard`] has yet to read a
 * SIGHUP, SIGINT or SIGTERM caught since it opened or last read (`child_signal_read`):
 * a wait asks it each round, so a signal ends one that nothing else
 * would. It reads the signal without taking
 * it, so the guard's holder still sees it. */
bool cosmic_signal_caught (void);

/* Whether a guard or a watch of a signal is open, whose wake pipe a fork
 * would share. */
bool cosmic_signals_held (void);

/* The longest a wait sleeps before it asks again whether a guard caught
 * a signal. A signal that lands between that question and the sleep
 * only sets the guard's flag, so a sleep with no bound could outlast
 * it forever; each slice bounds how late it is seen, as cosmic.child's do. */
#define COSMIC_WAIT_SLICE_MS 100

/* The deadline, on the monotonic clock in milliseconds, of a wait of `timeout`
 * milliseconds begun now, or -1 for a `timeout` of -1 (no limit). A
 * `timeout` above 0 ends up to a millisecond late, never early, as a clock
 * read in milliseconds (which rounds down) reaches it only once
 * `timeout` has passed; 0 is now, already come. */
int64_t cosmic_deadline_ms (int64_t timeout);

/* How long a wait for `deadline` (on the monotonic clock in milliseconds, -1 for
 * no limit) may sleep now: a slice at most, 0 once it has passed. */
int cosmic_wait_slice (int64_t deadline);

/* Sleeps `*pause` milliseconds, doubling it up to a slice for the next
 * time, before a call that failed with EAGAIN is asked again: 0 to ask
 * again, ETIMEDOUT once `deadline` has passed, EINTR once a guard has
 * caught a signal. */
int cosmic_paused (int64_t deadline, int64_t *pause);

#if defined(__linux__)
#include <stdbool.h>

/* The name an unveiled child's init runs this program under, as its
 * argv[0] and nothing else (core/sandbox_root.c's `start_init`). */
#define COSMIC_SANDBOX_INIT "cosmic sandbox init"

/* The name it goes by (/proc/<pid>/comm), for a reader of `ps`. */
#define COSMIC_SANDBOX_INIT_COMM "cosmic-init"

/* Whether this start is an unveiled child's init: argv is
 * COSMIC_SANDBOX_INIT alone, this is pid 1 of its pid namespace, its
 * environment is empty, and 0, 1 and 2 are the pipes `start_init`
 * hands it -- so a pid 1 started under that name by anything else, as
 * `exec -a` can, is not taken for one. `main` asks before anything of a
 * start. */
bool cosmic_sandbox_init_asked (int argc, char **argv);

/* Pid 1 of an unveiled child's pid namespace (core/sandbox_root.c). */
_Noreturn void cosmic_sandbox_init (void);

/* The variable a policy's start hands a cosmic child the layer its core
 * applies at boot in ([`cosmic_boot_layer_apply`]). */
#define COSMIC_SANDBOX_LAYER "COSMIC_SANDBOX_LAYER"

/* Holds this process to the grants `text` names, each
 * "<letters> <length>:<path>\n", and to the no-x filter where none has
 * `x` (core/sandbox_rules.c). 0, or an errno with why in `message`. */
int cosmic_boot_layer_apply (const char *text, char *message, size_t room);
#endif

#if defined(__APPLE__)
#include <stdbool.h>

/* The name Darwin's child start runs this program under, as its argv[0],
 * to give a child what posix_spawn has no step for before its own exec
 * (core/spawn.c's `spawn_program`). */
#define COSMIC_TRAMPOLINE "cosmic trampoline"

/* Whether this start is a child's trampoline: argv[0] is
 * COSMIC_TRAMPOLINE, the arguments are as `spawn_program` makes them, and
 * the status descriptor they name is a pipe. `main` asks before anything of
 * a start. */
bool cosmic_trampoline_asked (int argc, char **argv);

/* Gives the child its own session and terminal, its limits and its
 * Seatbelt profile, then executes the program the arguments name, with
 * this process's environment: it is that program's, which no step of the
 * start touched. A failure, and a profile's refusal above all, is
 * reported over the status descriptor and ends this process, never
 * the program (core/sandbox_rules.c). */
_Noreturn void cosmic_trampoline (int argc, char **argv);

/* The variable a policy's start hands a cosmic child on macOS whose core
 * applies the Seatbelt profile itself at boot, in place of the
 * trampoline: the number of the descriptor that carries the profile and
 * its parameters (core/sandbox_rules.c's `seatbelt_read`), which the
 * trampoline leaves open across its exec. */
#define COSMIC_SEATBELT_PROFILE "COSMIC_SEATBELT_PROFILE"

/* Holds this process to the Seatbelt profile and parameters read from
 * the descriptor `fd` names (core/sandbox_rules.c), which it closes. 0, or
 * an errno with why in `message`. */
int cosmic_boot_seatbelt_apply (const char *fd, char *message, size_t room);
#endif

#endif

/* Entries, as core/syscalls.h's are: X-macros core/syscalls.c expands
 * again into the table the module is opened with. */
#ifndef COSMIC_SYSCALL
#define COSMIC_SYSCALL(name, arity) int cosmic_sys_##name(lua_State *L)
#endif
#ifndef COSMIC_CONSTANT
#define COSMIC_CONSTANT(name)
#endif

/*
 * --- The numeric identity and the home of a named account.
 * ---@class User
 * ---@field uid integer the user identifier
 * ---@field gid integer the primary group identifier
 * ---@field home string|nil the home directory the account service names, whatever HOME says; nil where it names none
 */

/*
 * --- Looks up a nonempty name without NUL bytes through getpwnam_r in this process. Only uid, gid and the home are copied. The caller buffer grows up to 1 MiB; this bounds neither libc's own allocation nor directory-service latency. Missing is nil with an empty reason and errno 0; malformed names raise.
 * ---@param name string the account name
 * ---@return User|nil user the identity and home, or nil when missing or lookup failed
 * ---@return string error what went wrong, empty when missing
 * ---@return integer errno the error number, 0 when missing
 */
COSMIC_SYSCALL(user, 1);

/*
 * --- Makes a private unix stream socketpair, such as the channel a sandbox's relay is handed its listeners over (`Relay`). Both descriptors are close-on-exec and the caller must close both. No child is started.
 * ---@return {integer}|nil pair two owned unix stream descriptors, or nil on failure
 * ---@return string error what went wrong, when pair is nil
 * ---@return integer errno the error number, when pair is nil
 */
COSMIC_SYSCALL(stream_pair, 0);

/*
 * --- The root a sandboxed child is given: the paths it holds, at most `UNVEIL_MAX`, and its /tmp.
 * ---@class Unveil
 * ---@field binds {Bind} the files and directories the child has
 * ---@field tmp integer|nil the size in bytes of a /tmp of the root's own: a tmpfs, noexec unless `tmp_exec`, which `grants` are given read, write and create beneath, unless /tmp or / is among the binds; nil for no /tmp
 * ---@field tmp_exec boolean|nil with `tmp`, whether what is made in that /tmp may execute: the tmpfs is not mounted noexec and `grants` are given execute beneath it too, as a grant `rwxc` is; nil or false for a /tmp that cannot run what it holds. Needs `tmp`, or it raises
 * ---@field above string|nil the absolute path of the directory the empty directory the root is built on is made in; nil for TMPDIR, or /tmp where that names none. The start removes what it made
 */

/*
 * --- Where a sandbox's relay listeners are made and where they go (`Sandbox`'s `relay`).
 * ---@class Relay
 * ---@field fd integer this process's end of a stream socketpair, which `recvfds` reads two listening descriptors from once `spawn` has returned (the start waits for the child to exec or fail, so they are there): the first at `ports[1]`, the second at `ports[2]`. The child's copy is closed once it has sent them; this process closes its own, which must be 3 or more. After a start that failed it closes the channel and trusts no pair read from it: a failed start may have sent both before failing later, and what it holds is not a relay
 * ---@field ports {integer}|nil the two ports, 1 to 65535 and differing (a port twice raises), or nil for 3128 (HTTP CONNECT) and 1080 (SOCKS5)
 */

/*
 * --- One path an unveiled root holds, as the `binds` of `Unveil` list them.
 * ---@class Bind
 * ---@field path string the host's file or directory, absolute, resolved when the child starts
 * ---@field at string|nil the absolute name it is bound at in the child's root instead of its own: not /, and not a name another bind is at, and no link to it is made there, so a tree given at /tree is there alone, wherever the host has it; nil for its own, with a link there for a name it was given through
 * ---@field writable boolean|nil whether the child may change it; read-only otherwise
 * ---@field noexec boolean|nil whether the mount is noexec, so nothing there executes, nor maps executable, through any alias of it
 * ---@field fd integer|nil a descriptor this process holds on the file, which the root binds in place of the file `path` names when the child starts, so what the child sees there is what this process opened (and may have checked), whatever the path names by then; `path` still says where it is placed. Not with `idmap`. The child copies it above its own descriptors, closed on exec, as it does each it hands
 * ---@field movable boolean|nil whether the directories above it, up to a writable bind, may be renamed and removed though it gives less than that bind: a file the start needs and no policy names. Otherwise each is a mount point, which may not
 * ---@field over boolean|nil whether it is bound from what the binds before it show at its name, not from `path`, which must name the same file: it is mapped as the bind it is over, and `writable` and `noexec` take away from that one. Not with `idmap` or `fd`
 * ---@field idmap boolean with `Sandbox`'s `user`, whether the mount is idmapped: the user and group that own the path -- and no other -- are the user and group the child runs as, so it reads and writes what only the owner may, and what it creates the owner owns on the host. Made by this process before the child's namespaces, so it needs CAP_SYS_ADMIN where the file system is mounted, Linux 5.12 and a file system that supports idmapped mounts (ext4, xfs, btrfs, tmpfs); a start that fails to make one fails with a message naming the path
 */

/*
 * --- One path a child is granted, and what it may do there (`Sandbox`'s `grants`).
 * ---@class Grant
 * ---@field path string the file or directory, as this process sees it: a relative one from its working directory, resolved once, through links, when the child starts; it must exist, or the start fails naming it
 * ---@field access string letters of "rwxcu", in any order: `r` reads files and lists directories; `w` writes and truncates files (a truncation that opens no descriptor to write -- truncate(2), O_TRUNC beside O_RDONLY -- needs Landlock ABI 3: below it the child's filter refuses it); `x` runs files; `c` creates and removes files, directories, links, fifos and sockets (never a device node), and renames and links between granted paths (Landlock ABI 2 and up; EXDEV where no grant allows the move); `u` connects to the unix socket at the path (Landlock ABI 9: below it the start fails, EOPNOTSUPP, naming the ABI the kernel gives, unless the child has an `unveil`: Landlock then cannot tell one socket from another, so the caller must bind no socket but this one into the root -- `cosmic.child`'s policy start refuses a `u` grant below ABI 9 beside any directory or other socket grant). A grant on a directory reaches what is beneath it; on a file, what a file takes -- `c` on one grants nothing. `n` beside another letter holds the grant to its name: the path is a real path, and the start fails (ESTALE) where a link is on it by then
 */

/*
 * --- What `spawn` holds a child to from its exec on, with every process it starts.
 * ---@class Sandbox
 * ---@field grants {Grant}|nil the paths the child may reach and how, or nil for no such hold; given only with `promises` (it raises without them: Landlock holds no bind or listen at an abstract unix name, so a child no filter held could serve one a host client reaches): a Landlock ruleset built in this process, from each path opened once with O_PATH, that handles every filesystem right the kernel's ABI knows, up to ABI 9's (a newer kernel's rights are left allowed), so anything no grant gives is refused with EACCES (or EXDEV, for a rename or link REFER does not allow) -- the child's own program too, which needs `rx` -- and device files' ioctls are never given. Where the kernel has them it holds the child further: ABI 6 scopes it, so it reaches no abstract unix socket and signals no process outside its own domain, and ABI 4 refuses it TCP, bind and connect alike, there being no way to grant either. A kernel below an ABI loses that part and the start goes on, except for a `u` grant. `grants = {}` grants nothing, which is a start that fails unless the program itself is granted: a child needs `rx` on its program and on the loader or interpreter it names (EACCES, the message says so). It holds last before the promises filter, and has Landlock's limits: stat and the like are not held, a descriptor handed in is as open as it was. The promises filter refuses what it leaves open beyond them where the child has no root of its own (`unveil`): an inotify watch fails with ENOSYS, and reading extended attributes by path with EOPNOTSUPP. With `unveil` it reaches what the child's root is built of -- its own /tmp, the directories above an unveiled path, / itself and its own /proc: the start gives the ruleset rules for its own /proc and /tmp. Linux; ENOSYS elsewhere, and, where there is no Landlock (not built in, turned off, or refused by a filter) the start fails with the reason and what to enable
 * ---@field resolved {string:string}|nil with `grants`, a table this call fills once the start has succeeded: each grant whose target differs from its path as given -- a link, `..` or a doubled slash on the way -- by that path, the path the grant's descriptor opened, which its Landlock rule is on (one resolution makes the rule and the report); a target that cannot be read is left out. Set raw, past any metatable
 * ---@field rlimits {string:integer}|nil limits the child is held to, soft and hard together so it cannot raise one: by resource, `nofile` (RLIMIT_NOFILE, descriptors it may hold open), `fsize` (RLIMIT_FSIZE, the most bytes of a file it may write), `cpu` (RLIMIT_CPU, CPU seconds before SIGKILL: soft and hard are the same, so no SIGXCPU comes first), `core` (RLIMIT_CORE, 0 for no core dump) or `nproc` (RLIMIT_NPROC: with a user namespace of the child's own, whose user is its alone -- `unveil`, `proc` -- the kernel counts every process and thread of the whole sandbox, Linux 5.17 on, against it; without one, every process of this process's user); math.maxinteger for none, and a negative one raises. Set in the child after its descriptors are placed, so a `nofile` below the descriptors it is handed leaves those open and refuses more; a limit above the parent's hard one fails the start with EPERM. Linux and macOS, where a process of this program sets them just before the profile and the exec; ENOSYS elsewhere
 * ---@field unveil Unveil|nil what alone the child has of the filesystem, or nil for all of it: a root of its own, in namespaces of its own -- a pid namespace among them, of which it is pid 2, beneath an init of its own at pid 1 that ends when it does, ending whatever it left running there, and ends when this process does, so it sees and signals only the processes it starts, while its pid, status and signals here are any child's; and a session of its own, and so a process group of its own whatever `process_group` says, with no controlling terminal -- and System V IPC of its own, holding those paths at the names they resolve to, or each at the name `at` gives it, and, for each given through a link, that link there too -- and, with /proc among them and no /dev given whole, /dev/fd and /dev/stdin, /dev/stdout and /dev/stderr as links into it, and, with `Unveil`'s `tmp`, a /tmp of its own that its own children share, empty but for the paths given beneath the host's -- and nothing else, so a path outside them is not there to stat any more than to open. A ruleset from `grants` with it reaches the unveiled paths alone: a rule on a directory above one does not reach into it, since each is a mount of its own, so name the unveiled paths themselves. /proc given is a procfs of its pid namespace, holding that namespace's processes and nothing of the host's (no /proc/sys and the like; a path beneath /proc given besides it is not there), and writable, so the child can map its own child's ids and confine one of its own in turn: what it can write there is its own processes' and its own session's. Where the kernel refuses one -- a container's runtime masking parts of its /proc, as Docker's does without --security-opt systempaths=unconfined, where a user namespace may not mount a procfs -- the start fails (stage "proc"): it never shows the host's instead. The root is built on a tmpfs, which takes no file from a user its namespace does not map: so a root inside another sandbox, which has given up the CAP_SETFCAP that mapping root takes, starts none (EPERM, stage "root"). Linux, where unprivileged user namespaces are allowed; ENOSYS elsewhere, and EPERM or the like where they are not
 * ---@field proc boolean|nil a pid namespace and a procfs of its own over the host's /proc, in a mount namespace of its own, the host's filesystem otherwise and not a root of its own: the child is pid 2 beneath an init, as with `unveil`, whose other namespaces and session it shares; no fallback to the host's /proc, a refusal fails the start. Not with `unveil`
 * ---@field sockets {string}|nil with `promises`, the socket families the child may make with socket(): "unix" (AF_UNIX) and "inet" (AF_INET and AF_INET6, and the NETLINK_ROUTE socket the interfaces of its network namespace are listed over); any other netlink socket and packet sockets never. With `grants`, "inet" leaves TCP unhandled (below Landlock ABI 4 it always was), the network namespace being what holds it: give it with `offline`, or with `online`, which says nothing holds it; `sockets` requires one of the two
 * ---@field offline boolean|nil a network namespace of its own, with nothing but a loopback, which is up: a connection to 127.0.0.1 reaches a listener of the child's own processes, or is refused
 * ---@field whole boolean|nil on Linux, refuse the start, EOPNOTSUPP, where a descriptor handed is a socket this kernel's Landlock ABI does not let the hold govern: a TCP socket below ABI 4 or a UDP one below ABI 10, either with `sockets` of "inet", an inet socket of another protocol, a socket of another family, and a unix one that is not a connected or listening stream below ABI 6, or below ABI 9 where the root shows the host's socket files (default false). A start that promises `nest`, which no ruleset holds, is refused every socket but a connected or listening unix stream or seqpacket one, whatever this says
 * ---@field online boolean|nil with `sockets` of "inet" alone, and never with `offline`: the child makes inet sockets in this process's own network, and nothing holds what it connects to or listens at but the program itself. For a trusted program that checks every address itself, such as the sandbox's relay
 * ---@field relay Relay|nil with `offline`: the child binds TCP listeners on 127.0.0.1 in its network namespace, as the one thing it does there before any Landlock ruleset or filter holds it, and sends both descriptors, listening, in one message over `relay`'s channel, so this process accepts what a program in the sandbox connects to those ports. A failure of the sockets, a bind, a listen or the send fails the start before exec with a message naming the relay's listeners; the child inherits this process's seccomp filter, so a parent whose promises name no \"inet\" socket cannot make them (EPERM, reported as a relay failure). Raises without `offline`
 * ---@field user integer|nil with `unveil` or `proc` and `group`, the user the child runs as in place of this process's root, which must hold CAP_SETUID, CAP_SETGID and CAP_SETFCAP where that user and group are mapped (root, most often), or nil to run as this process's own: its namespace maps root and that user beside it, written from outside by a process of this one's, and its root is built by root there, with what it makes owned by that user, as an unprivileged caller's child's is; then it gives root up for that user and group, with no supplementary group, and, where its /proc is its own, makes a user namespace mapping that user and group alone, as such a caller's child has -- so, as that one can, it confines one of its own at any depth. Neither 0 nor -1. EPERM where this process may not map them
 * ---@field group integer|nil the group the child runs as with `user`, which needs one
 * ---@field promises {string}|nil the promises the child is held to, or nil for no filter, which `grants` refuse: a seccomp allow list (core/promises.c), which fails every call the basics and these do not name with EPERM. The basics are what every program has: memory, time, signals to itself, threads, descriptors, the file calls Landlock holds the paths of (never making a file setuid or setgid), executable mappings of files, execve, a unix stream or seqpacket socketpair and read-only terminal queries. `"fork"` adds fork, vfork and clone without a namespace flag; `"jit"` adds executable memory that is not a file's; `"fattr"` adds changing a file's mode, times, owner and extended attributes (never with a setuid or setgid bit); `"nest"` adds what a program needs to build a sandbox of its own -- unshare of the user, mount, pid, IPC and network namespaces, mount, chroot, open_tree and move_mount with the flags a start gives them, mount_setattr, setrlimit, prctl's PR_CAPBSET_DROP and PR_CAP_AMBIENT, and, beside `"fork"`, clone into those namespaces and with CLONE_PARENT -- and is for a program no Landlock ruleset holds, since the kernel refuses a mount to one; `"setid"` lets a mode carry the setuid or setgid bit in the calls that set one and are allowed already (open and mknod creating a file, and beside `"fattr"` chmod). `clone3` and `openat2` fail with ENOSYS, a refused ioctl with ENOTTY, and socket() is refused unless `sockets` names its family or the child is in a root of its own (`unveil`), a network namespace of its own (`offline`) and either a Landlock ruleset that handles unix sockets by path (ABI 9) or, below it, a root that shows no directory of the host's and no socket file (the start checks the paths and descriptors, and fails if a bound path changes kind), which lets it make a unix socket. A child in a user namespace of its own (`unveil` or `offline`), or whose capabilities lack CAP_SYS_RESOURCE, may set its own limits with setrlimit and prlimit64, which the kernel allows lowering and refuses raising a hard limit; a child in a pid namespace of its own (`unveil`) may name any pid to getpgid, getsid and setpgid. It is built in the child, after Landlock and just before exec, and holds every process the child starts. The signal calls (kill, tkill, tgkill, pidfd_send_signal and the queueing ones) take any pid where the child is held to `grants`, whose ruleset scopes signals (ABI 6): the kernel then refuses a signal to a process outside the child's domain, with EPERM, so a process it forks can signal its own and the child's. Otherwise -- a kernel below ABI 6, or no `grants` -- they take only the pid the child had when it was built, so a process it forks, which has another, cannot signal itself, and its abort() ends by SIGSEGV rather than SIGABRT. `jit` is no boundary against a program that can write a file it can also map (one file mapped shared writable and executable) or against a write through /proc/self/mem. On aarch64 an mprotect adding PROT_EXEC is allowed only with PROT_BTI and without PROT_WRITE, as glibc's loader makes it Linux on x86_64 and aarch64; ENOSYS elsewhere
 * ---@field page string|nil what the host of a web page holds the child to, as [`cosmic.sandbox.page`] writes it, alone in the table: the host refuses the child, and all that it starts, what the text does not grant. The wasm core only, where every other field is refused with ENOSYS; raises elsewhere
 * ---@field cgroup integer|nil a descriptor open for writing on the cgroup.procs of a cgroup of version 2, which the child joins before anything else of its start, so every process of the sandbox, its init among them, is in it from its first instruction; the kernel's refusal (EACCES where this process may not write the cgroup.procs of the cgroup above both, EOPNOTSUPP where that one takes no process) fails the start. The caller keeps the descriptor, and the child gets none. Linux; ENOSYS elsewhere
 * ---@field seatbelt Seatbelt|nil the Seatbelt profile the child is held to, or nil for none: applied by a process of this program that executes the child's program as its last step, so it holds the program and everything it starts, and a refusal of the profile fails the start with its text, never running the program unconfined. Where its `boot` is true the program is a cosmic core, which the trampoline executes with no profile and which applies the profile itself before any module loads, or ends. macOS only; raises elsewhere, and ENOSYS where the system has no `sandbox_init_with_parameters`
 */

/*
 * --- A compiled Seatbelt profile (cosmic.sandbox.seatbelt's `Profile`), as `Sandbox`'s `seatbelt` holds it.
 * ---@class Seatbelt
 * ---@field profile string the profile's SBPL text, with no NUL
 * ---@field parameters {string:string} the profile's parameters, by name: values the text names with `(param "NAME")`, so none is part of the text. At most `SEATBELT_PARAMETER_MAX`
 * ---@field boot boolean|nil true where the program is a cosmic core that applies the profile itself at boot, handed it over the pipe that carries it, whose descriptor COSMIC_SEATBELT_PROFILE names: the trampoline then applies none, as macOS applies no second profile. The start still refuses where a profile holds this process
 */

/*
 * --- An ordinary-filesystem credential transition, supported on Linux.
 * ---@class Credentials
 * ---@field user integer the real, effective and saved user ID, 1 to 4294967294
 * ---@field group integer the real, effective and saved group ID, 1 to 4294967294
 */

/*
 * --- What `spawn` starts: one child with explicit arguments, environment, directory and
 * --- standard descriptors. A field this record does not name raises.
 * ---@class SpawnOptions
 * ---@field path string the executable path
 * ---@field argv {string} the arguments, the program's own name first
 * ---@field environment {string:string}|nil the exact environment, or nil to inherit
 * ---@field cwd string|nil the child's working directory, or nil to inherit
 * ---@field stdin integer|nil the child's fd 0 source, or nil to inherit fd 0
 * ---@field stdout integer|nil the child's fd 1 source, or nil to inherit fd 1
 * ---@field stderr integer|nil the child's fd 2 source, or nil to inherit fd 2
 * ---@field process_group boolean|nil put the child in a new process group, or not when nil
 * ---@field fds {integer:integer}|nil more descriptors the child gets, each child descriptor from 3 to 255 by the descriptor it copies; every other one above 2 is closed. The artifact descriptor a portable start retains raises here, as in `stdin`, `stdout`, `stderr` and every other descriptor field, but as `relaunch` hands it on: at the child descriptor the child's environment names its artifact's, from a process that may still run its own core
 * ---@field sandbox Sandbox|nil what the child, and every process it starts, is held to from its exec on
 * ---@field credentials Credentials|nil clear supplementary groups and effective, permitted, inheritable and ambient capabilities, set all IDs, and set no_new_privs before cwd and exec. Excludes sandbox unveil, offline, user and group. Inherited cwd and descriptors remain grants. The capability bounding set is unchanged. ENOSYS off Linux. Child setup failure prevents exec; parent dumpability restoration failure can follow exec and ends the owned child before returning failure
 * ---@field terminal (boolean|string)? make fd 0 the controlling terminal of a new session before confinement and exec. It must be a terminal slave; failure prevents exec. Internal relay starts only; cosmic.child continues to refuse terminal stdio with a policy except for the pty it opens itself. On macOS the slave's path is given instead of `true`, which the child's trampoline opens as the session's leader to acquire the terminal, before any `seatbelt` profile applies, and a start with a terminal goes through the trampoline whatever the profile
 * ---@field ends_with_parent boolean|nil end the child, by SIGKILL, when this process ends, killed or not (PR_SET_PDEATHSIG, set after its credentials, so only a program that gains privilege at exec clears it). A parent already gone when it is set fails the start. Linux; on Darwin a watcher process the start leaves ends it (SIGKILL), with its group where it leads one, once this process ends, unless it gained privilege at exec, and not where a Seatbelt profile holds this process
 */

/*
 * --- Starts one child with explicit arguments, environment, directory and
 * --- standard descriptors. The child is reported only after exec succeeds.
 * ---@param options SpawnOptions what to start and how
 * ---@return integer|nil pid the child process id, or nil when setup or exec failed
 * ---@return string error what went wrong, when pid is nil
 * ---@return integer errno the error number, when pid is nil
 * ---@return string|nil stage where the start failed in building a sandbox (Linux), by name: "namespace" (a user, pid, mount or network namespace, or mapping its ids), "proc" (a procfs of its own), "root" (the root's mounts), "idmap", "kind" or "relay"; nil for a failure of anything else -- a path the start opened before it forked, the exec of the program -- and for a start that built no sandbox. A child's errno is the same either way, and the message of a failure with a stage names the remedy -- unprivileged user namespaces (user.max_user_namespaces, kernel.unprivileged_userns_clone, kernel.apparmor_restrict_unprivileged_userns), or the container option a procfs needs (--security-opt systempaths=unconfined)
 */
COSMIC_SYSCALL(spawn, 1);

/*
 * --- The Landlock ABI version this kernel gives, 1 and up, which says which rights a ruleset can hold (`spawn`'s `grants` needs 9 for `u`).
 * ---@return integer|nil abi the version, or nil where there is no Landlock to be had: not built in, turned off, or refused by a filter
 * ---@return string error what went wrong, when abi is nil
 * ---@return integer errno the error number, when abi is nil: ENOSYS where there is none at all
 */
COSMIC_SYSCALL(landlock_abi, 0);

/*
 * --- Ends every process of this user, but this one, that a Seatbelt profile holds and lets look up the Mach service `mark`, and not every one: the processes one run's profiles hold where each allows that name (cosmic.sandbox's `Setup.mark`), those that left the run's process group and session among them, which nothing else on macOS finds. Each round stops all it finds (SIGSTOP), then kills (SIGKILL) each one still marked, and lets one no longer marked (a pid taken by another process meanwhile) go on (SIGCONT); rounds go on until one finds none, and at most 64. The count is of the kills sent: one not yet gone at the next round is counted again. A process another user owns, or not held by a profile (whose every lookup is allowed), is never one of them. macOS only: ENOSYS elsewhere and where the system has no `sandbox_check`; EAGAIN where processes are still found after 64 rounds, and the error of a stop refused (EPERM) where one is.
 * ---@param mark string the name of a service the run's profiles let their processes look up, and no other's do
 * ---@return integer|nil ended how many processes were killed, or nil on failure
 * ---@return string error what went wrong, when ended is nil
 * ---@return integer errno the error number, when ended is nil
 */
COSMIC_SYSCALL(seatbelt_end_marked, 1);

/*
 * --- The memory-deny-write-execute setting this process is held to (PR_GET_MDWE): 0 for none, or its bits, 1 (PR_MDWE_REFUSE_EXEC_GAIN) among them, as `spawn` sets for a child with `promises` and no `jit`. Once set it is kept across fork and exec and never cleared.
 * ---@return integer|nil bits the setting, or nil where the kernel has none
 * ---@return string error what went wrong, when bits is nil
 * ---@return integer errno the error number, when bits is nil: EINVAL from a kernel before Linux 6.3, ENOSYS off Linux
 */
COSMIC_SYSCALL(mdwe, 0);

/*
 * ---@class ChildStatus
 * ---@field pid integer zero when a nonblocking wait found no finished child
 * ---@field code integer exit status, or -1 when the child was signaled or unfinished
 * ---@field signal integer terminating signal, or -1 when it exited or is unfinished
 */

/*
 * --- Reaps a child, optionally returning immediately while it is running. A sandbox's program (`spawn`'s `unveil`) reaped, its init is ended and reaped too, waiting at most a second, so nothing of the sandbox runs once this returns.
 * ---@param pid integer the child process id, -1 for any child, or a negated process group for any child in it
 * ---@param nohang boolean true to poll instead of block
 * ---@return ChildStatus|nil status the child's status, or nil on failure
 * ---@return string error what went wrong, when status is nil
 * ---@return integer errno the error number, when status is nil
 */
COSMIC_SYSCALL(waitpid, 2);

/*
 * --- A descriptor that polls readable once the child `pid` has exited, and stays readable while it is open -- on Darwin, at least until the child is reaped: a pidfd on Linux, a kqueue watching the exit on Darwin. It is closed on exec, and the caller's to close. It reaps nothing, which `waitpid` still does; and it is opened before anything can reap the child, whose pid, once reaped, may name another process. ENOSYS where there is neither, as on a Linux before 5.3; EPERM or the like where a filter refuses it; and ESRCH where the process is gone: reaped, or, on Darwin, exited.
 * ---@param pid integer the child's process id
 * ---@return integer|nil fd the descriptor, or nil on failure
 * ---@return string error what went wrong, when fd is nil
 * ---@return integer errno the error number, when fd is nil
 */
COSMIC_SYSCALL(exit_watch, 1);

/*
 * --- How to start this same program again without its launcher: the physical core, given the private startup contract the launcher would give it.
 * ---@class Relaunch
 * ---@field path string the running core's own path, to execute
 * ---@field host boolean|nil true for a host program, which needs nothing but its path; the fields below are then absent
 * ---@field database string|nil the absolute path of the database a core started with `--database` runs against, which with `path` and `database_fd` is all that is needed; the fields below are then absent
 * ---@field database_fd integer|nil with `database`, this process's descriptor on that database, which it checked and reads through: hand it to the child as its database descriptor (COSMIC_PORTABLE_DATABASE_FD), so the child reads that file and never opens the path again
 * ---@field artifact string|nil the artifact's logical path, the core's `--artifact` argument
 * ---@field artifact_fd integer|nil this process's retained artifact descriptor, for the child's artifact descriptor
 * ---@field core_fd integer|nil a new descriptor on the running core, closed on exec, for the child's core descriptor
 * ---@field environment {string:string}|nil the private startup contract, naming the two child descriptors
 * ---@field cwd string|nil the working directory this process started in, to start the child in; nil where it could not be read then
 */

/*
 * --- Describes starting this program again exactly: the same core, artifact and database, bypassing the launcher.
 * ---@param artifact_fd integer the descriptor the child sees the artifact as, 3 to 255
 * ---@param core_fd integer the descriptor the child sees its core as, 3 to 255
 * ---@return Relaunch|nil relaunch how to start it, or nil when this process has no portable artifact
 * ---@return string error what went wrong, when relaunch is nil
 * ---@return integer errno the error number, ENOSYS for a start without an artifact
 */
COSMIC_SYSCALL(relaunch, 2);

/*
 * --- Makes this process adopt the orphaned descendants of its children, so it can reap them; Linux only.
 * ---@return boolean ok false on failure, with ENOSYS where there is no such thing
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(subreaper, 0);

/*
 * --- The inits of the sandboxes this process started (`spawn`'s `unveil`) that are still its children: each pid 1 of an unveiled child's pid namespace, which `spawn` starts as this process's child beside the program, and which `waitpid` ends and reaps once it reaps the program. No stray to end: ending one ends the program it was started for. Empty where there are none, and on a system with no sandbox.
 * ---@return {integer} pids their process ids
 */
COSMIC_SYSCALL(sandbox_inits, 0);

/*
 * --- The children of the calling thread, which starts every child, that are not yet reaped, orphans it adopted as a subreaper among them. They are read from Linux's /proc/thread-self/children, named so rather than by `getpid()`, which in a sandbox whose /proc is the host's names another process. On macOS they are the processes whose parent is this one, one this process traces among them, as libproc lists them (`proc_listchildpids`), in no order it promises; nothing there adopts an orphan, so a child's own children are never among them, and a Seatbelt profile that does not allow the listing refuses it. Where the list cannot be read, it fails with the error that refused it (ENOENT from a Linux kernel built without it).
 * ---@return {integer}|nil pids their process ids, in the kernel's order on Linux, or nil on failure
 * ---@return string error what went wrong, when pids is nil
 * ---@return integer errno the error number, when pids is nil
 */
COSMIC_SYSCALL(children, 0);

/*
 * --- Forks this process: the child is a copy of it, running on from this call, with its memory, its open descriptors and its Lua state as they are; nothing is executed. For the test runner's worker, which loads a test module once and runs each test in a copy ([`internal.build.test_worker`]); a program starts a child with `spawn`. Refused, EBUSY, while this process has another thread, which a copy would lack, and whatever lock that thread held would stay held in it, or while a signal guard (`guard_child_signals`) or a signal watch (`watch_signal`) is open, whose wake pipe a copy would share; and with the error that refused the count where the threads cannot be counted: Linux reads /proc/thread-self/status, and macOS asks the kernel for its task's (`proc_pidinfo`), which counts every thread there is, one the system's libraries started for work of their own among them, for as long as it lives. A thread that has ended refuses nothing, and macOS's libraries do not serve a copy as they served its parent once they have had one: a copy of a process that has looked up a name (`http`, through the system's resolver configuration) looks up none, and may be ended by the system where it tries. The C library's buffered output is written out first, so no copy writes it again. The child has no sandbox of this process's to end: the inits `sandbox_inits` lists are its parent's. On macOS a kqueue is not the child's (the descriptor `exit_watch` returns is one): its number is closed there, and names whatever the child opens next, so a child closes no such descriptor it was handed; and a Seatbelt profile that holds this process holds the child, and refuses the fork itself unless it allows one (`spawn`'s `fork` promise). With `scoped`, on Linux, the child is first held by a Landlock ruleset of its own that scopes signals and abstract unix sockets and refuses no file access of its own (ABI 6; it allows a move or a link between any two directories, which a ruleset that named none would refuse, so each is left to the rulesets that hold the process already): it and what it starts can signal no process but each other, this process, its parent, included, and connect to no abstract socket made outside them, and no_new_privs is set, so a setuid program they run gains nothing. It lifts no hold the process is under already: a promises filter that holds signals to the pid it was made for (`spawn`'s `promises`, without Landlock's signal scope) holds the child to that pid, its parent's; a scoped fork is refused, EOPNOTSUPP, where the kernel's Landlock is older, before any child is made, and a child the kernel then refuses the ruleset says why on its standard error and ends with status 125, having run nothing of the caller's. Linux and, unscoped, macOS, where a scoped fork is refused, ENOSYS, before anything else is asked: nothing there scopes a child's signals.
 * ---@param scoped boolean true to hold the child to signalling itself and its descendants alone
 * ---@return integer|nil pid the child's process id in the parent, 0 in the child, or nil on failure
 * ---@return string error what went wrong, when pid is nil
 * ---@return integer errno the error number, when pid is nil
 */
COSMIC_SYSCALL(fork, 1);

/*
 * --- What a process holds itself to (`restrict_self`), in the fields `spawn`'s `sandbox` holds a child to.
 * ---@class Restriction
 * ---@field grants {Grant} the paths it may reach and how, as `spawn`'s `grants`: a Landlock ruleset of its own, which may be empty. A `u` grant needs ABI 9
 * ---@field promises {string} the promises, as `spawn`'s `promises`: always a filter, which may be empty
 * ---@field rlimits {string:integer} the limits, as `spawn`'s `rlimits`, soft and hard together but never raised: a limit already as low is left as it is, and one that must be lowered asks for setrlimit, which an earlier restriction's filter refuses where the process holds CAP_SYS_RESOURCE (it allows it to a process that does not: the kernel then refuses a raised hard limit)
 * ---@field sockets boolean|nil whether the restriction leaves sockets to a hold the process is under already, a policy's start that gave it a network namespace of its own: its filter allows unix and inet sockets, and its ruleset handles no TCP right. The caller checks that hold (internal/build/test_hold.tl); filters and rulesets stack, so what that hold refuses stays refused (default false)
 * ---@field unix_sockets boolean|nil as `sockets`, for unix sockets alone: its filter allows unix sockets and no inet one, and its ruleset still handles TCP. For a `u` grant, whose socket files the ruleset holds from ABI 9 (default false)
 * ---@field pids boolean|nil whether the restriction leaves the calls that name another process by pid to a hold the process is under already, a pid namespace of its own: its filter lets getpgid, getsid, setpgid and capget take any pid, as a start's does there. The caller checks that hold (default false)
 * ---@field seatbelt Seatbelt|nil on macOS, the profile the process is held to, which holds its paths and what its promises allow, so `grants` and `promises` are empty there; required on macOS, and raises elsewhere
 * ---@field whole boolean|nil on Linux, refuse the restriction, EOPNOTSUPP, where descriptor 0 to 2 or one `keep` names is a socket this kernel's Landlock ABI does not let the ruleset govern, as `spawn`'s sandbox `whole` says, with no root of its own: a unix socket that is not a connected or listening stream below ABI 9 (default false)
 */

/*
 * --- Holds this process, and everything it starts, for good to what `restriction` names: its limits, then Landlock's ruleset, then the promises filter (core/promises.c), the last, so a later call narrows both and lowers no limit the filter refuses. Where no grant that gives `x` is this program's file or above it, or its file cannot be told, the process is made undumpable and hands its artifact descriptor to no child (`artifact_kept`). Called again it adds: Landlock stacks rulesets and the kernel takes the intersection of the filters. Refused while this process has another thread (a restriction holds the thread that makes it), a child not yet reaped, or a descriptor above 2 is open that neither `keep` names nor the runtime keeps itself (this program's artifact and the databases of its store), or where `keep` names one that is not open: those checks change nothing, and the kernel's own calls after them, which can fail, can leave the limits lowered or the ruleset made. The process's /proc is read through descriptors it opens at its first restriction and keeps (close-on-exec, and not counted as the program's), since Landlock then refuses the path: a process forked from a restricted one cannot be inspected, and refuses. The filter's kill and scheduling rules take this process's pid, so a process it starts afterwards, which has another, cannot signal itself, and its abort() ends by SIGSEGV, until Landlock's signal scope (ABI 6, which the ruleset sets where the kernel has it) holds signals instead. Linux on x86_64 and aarch64. On macOS it holds the process to `restriction`'s `seatbelt` profile instead (sandbox_init_with_parameters), after its limits: the profile holds every thread, so another thread does not refuse it, but a child not yet reaped or a descriptor not accounted for does, as on Linux, the descriptors found by asking each number. It is refused, EPERM, once a profile holds the process, since macOS applies no second one, and so is a `spawn` with `seatbelt` then; ENOSYS where the system has no `sandbox_init_with_parameters`
 * ---@param restriction Restriction what to hold this process to
 * ---@param keep? {integer} the descriptors above 2 this process keeps open, which no restriction closes
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, naming the descriptor, the path or the call, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(restrict_self, 2);

/*
 * --- Whether this process's user namespace maps `id` inside, as a user and as a group, as its /proc/self/uid_map and gid_map list them: false with EINVAL where either does not (setuid fails with EINVAL for an id it does not map), and ENOSYS off Linux.
 * ---@param id integer the id, from 0 below 2^32 - 1
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(maps_id, 1);

/*
 * --- Whether this process may run a child as another user than its own: its effective user is root, holding CAP_SETUID and CAP_SETGID in effect, and, where `namespace`, CAP_SETFCAP too, which mapping the user into a user namespace from outside takes, as `spawn`'s `user` does for a child that makes one. A child that makes none gives root up directly (`spawn`'s `credentials`), which asks only the first two. False with EPERM where it may not, and ENOSYS off Linux.
 * ---@param namespace boolean whether the child makes a user namespace its user is mapped into
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(may_map_ids, 1);

/*
 * --- Whether a sandbox gets a procfs of its own pid namespace here (`spawn`'s `unveil`), tested by starting a child that mounts one as a sandbox does, in user, mount and pid namespaces of its own: false with the errno that refused it where it would get the host's /proc instead -- EPERM where a user namespace may not mount a procfs, as where a container's runtime masks parts of /proc, or where no user namespace is to be had; EINVAL from a kernel before 5.8; ECHILD where that child was ended by a signal -- and ENOSYS off Linux.
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(own_proc, 0);

/*
 * --- Whether this platform can sandbox a child at all -- `spawn`'s `unveil`, `grants` and `promises`, `subreaper` -- whatever this host's kernel or its settings then refuse: true on Linux, false with ENOSYS elsewhere.
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(sandbox_platform, 0);

/*
 * --- Ignores SIGPIPE, so a write to a closed pipe fails with EPIPE instead of ending the process. A child started afterward gets the default back unless SIGPIPE was already ignored at this process's start.
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(ignore_sigpipe, 0);

/*
 * --- Creates a Unix stream socket, closed on exec, for a host capability probe. This says nothing about permission to bind a path or connect to a peer. The caller closes its descriptor.
 * ---@return integer|nil fd the socket descriptor, or nil on failure
 * ---@return string error what went wrong, when fd is nil
 * ---@return integer errno the error number, when fd is nil
 */
COSMIC_SYSCALL(unix_socket, 0);

/*
 * --- Opens a guard over SIGHUP, SIGINT and SIGTERM for bounded child supervision, the innermost of those open. The first open catches each signal this process does not ignore, and opens the wake pipe (`child_signal_fd`); an ignored signal stays ignored. Each caught signal moves the stamp, `SIGNAL_STAMP_UNIT` times the count of signals caught plus the last one's number, which is never reset. Every open must be closed by `unguard_child_signals`. With `passes`, a signal ends none of the core's waits while this guard is the innermost, and each SIGHUP counts, also a repeated one.
 * ---@param passes? boolean whether the holder only passes the signals on
 * ---@return integer|nil stamp the stamp as this guard opens, which it has read, or nil on failure
 * ---@return string error what went wrong, when stamp is nil
 * ---@return integer errno the error number, when stamp is nil
 */
COSMIC_SYSCALL(guard_child_signals, 1);

/*
 * --- Closes one open guard. The last close restores the dispositions the first open found and closes the wake pipe; any other hands the core's waits to the guard now innermost, which has read up to `read_to`. With no guard open it closes nothing.
 * ---@param read_to integer the stamp the guard innermost after this close last read; unread by the last close
 * ---@param passes? boolean what that guard was opened with
 * ---@return integer|nil stamp the stamp as the guard closed, or nil when the dispositions could not be restored
 * ---@return string error what went wrong, when stamp is nil
 * ---@return integer errno the error number, when stamp is nil
 */
COSMIC_SYSCALL(unguard_child_signals, 2);

/*
 * --- The stamp now. When `innermost`, the innermost guard has read it, and the core's waits are no longer ended by the signals it counts.
 * ---@param innermost boolean whether the innermost open guard reads it
 * ---@return integer stamp the stamp
 */
COSMIC_SYSCALL(child_signal_read, 1);

/*
 * --- How many times guards have caught `signal`, never reset.
 * ---@param signal integer SIGHUP, SIGINT or SIGTERM
 * ---@return integer count the count, or -1 where the signals are not counted apart (in a page), or for another signal
 */
COSMIC_SYSCALL(child_signal_count, 1);

/*
 * --- The read end of the wake pipe, which becomes readable when a guard catches a signal, or -1 while no guard is open. Non-blocking and close-on-exec. The pipe is shared by every guard, and its bytes say only that the stamp may have moved: a reader drains it after it wakes, then compares the stamp with its own.
 * ---@return integer fd the descriptor, or -1
 */
COSMIC_SYSCALL(child_signal_fd, 0);

/*
 * --- The numbers an epoll instance is on or a set holds ([`cosmic.sys`]'s `epoll_create`, `epoll_ctl` "add", until "del"; every number from 2^20) that were closed (`close`, a socket's close) or made another file's (`dup2`) since the last call, each once, in the order they were: the set keeps a closed descriptor's file while it is open elsewhere, and does not watch a file that took a number it watched, where its `poll` goes by the number. Past 4096 numbers it is false instead: the caller makes its set again, and gives up rather than closes an instance it cannot tell is its own. The read empties the list for the whole process, so one caller keeps it, cosmic/poll.tl's run, and none is public. A forked child starts with its parent's.
 * ---@param epfd integer the caller's own epoll instance, or -1 for none
 * ---@return {integer}|boolean closed the numbers, oldest first; true where there are none; false where `epfd` is one of them, or more were closed than are kept, so that the instance is not the caller's to close, and it makes another for all it watches
 */
COSMIC_SYSCALL(epoll_closed, 1);

/*
 * --- Closes the epoll instance `epfd` of the run that made it, a close `epoll_closed` does not tell of, unless its number was closed or made another file's since `epoll_closed` last read them, or more numbers were than are kept: then a program may own it. It takes no memory, so it is not refused any.
 * ---@param epfd integer the instance, from [`cosmic.sys`]'s `epoll_create`
 * ---@return boolean closed whether it was closed
 */
COSMIC_SYSCALL(epoll_end, 1);

/*
 * --- Whether the innermost open guard has yet to read a signal caught since it opened or last read (`child_signal_read`), as the core's own waits ask: false while no guard is open. It reads the signal without taking it.
 * ---@return boolean caught whether one is caught and unread
 */
COSMIC_SYSCALL(child_signal_caught, 0);

/*
 * --- Opens a watch of `signal`, one of SIGWINCH, SIGUSR1 and SIGUSR2: signals that end nothing, which a watch counts. The first watch of a signal catches it, whatever its disposition was (a handler not a watch's is EBUSY); the call a caught one lands in goes on. The first watch of any opens the wake pipe (`watch_signal_fd`). Another signal is EINVAL. Every open must be closed by `unwatch_signal`, and a fork is refused while one is open.
 * ---@param signal integer the signal
 * ---@return integer|nil count how many times the signal was caught while any watch of it was open, as this one opens; nil on failure
 * ---@return string error what went wrong, when count is nil
 * ---@return integer errno the error number, when count is nil
 */
COSMIC_SYSCALL(watch_signal, 1);

/*
 * --- Closes one open watch of `signal`. The last of the signal restores the disposition its first found, and the last of any closes the wake pipe. EINVAL where no watch of it is open.
 * ---@param signal integer the signal
 * ---@return integer|nil count the signal's count as the watch closed, or nil on failure
 * ---@return string error what went wrong, when count is nil
 * ---@return integer errno the error number, when count is nil
 */
COSMIC_SYSCALL(unwatch_signal, 1);

/*
 * --- How many times `signal` was caught while a watch of it was open; never reset. Raises for a signal no watch counts.
 * ---@param signal integer the signal
 * ---@return integer count the count
 */
COSMIC_SYSCALL(watched_signal_count, 1);

/*
 * --- The read end of the watches' wake pipe, which becomes readable when a watched signal is caught, or -1 while no watch is open. Non-blocking and close-on-exec, shared by every watch: its bytes say only that a count may have moved.
 * ---@return integer fd the descriptor, or -1
 */
COSMIC_SYSCALL(watch_signal_fd, 0);

/*
 * --- How `promise_filter` builds the program.
 * ---@class PromiseOptions
 * ---@field pid integer|nil the process id the program is for, which the calls that ask about a process, and the signal calls unless `scoped`, hold it to (default 1)
 * ---@field scoped boolean|nil whether the process is in a Landlock domain that scopes signals, so a signal call takes any pid and pidfd_send_signal is allowed (default false)
 * ---@field unix_held boolean|nil whether the process is in a root of its own, a network namespace of its own, and either a Landlock domain that handles unix sockets by path (ABI 9) or a root showing no directory or socket of the host's, so socket() may make a unix socket without `unix` (default false)
 * ---@field limits_held boolean|nil whether the process cannot raise a hard limit, so setrlimit and prlimit64 may set its own limits (default false)
 * ---@field pids_held boolean|nil whether the process is in a pid namespace of its own, so getpgid, getsid, setpgid and capget take any pid (default false)
 * ---@field network_held boolean|nil whether the process can change no network namespace but one it made, so with `inet` it may make a NETLINK_ROUTE socket, which lists the interfaces (default false)
 * ---@field truncate_held boolean|nil whether the process is in a Landlock domain that handles truncation (ABI 3), so truncate, and O_TRUNC beside O_RDONLY, are allowed (default false)
 * ---@field names_held boolean|nil whether the process is in a root of its own that shows only what it was granted, so inotify and reading extended attributes by path are allowed; without it they fail with ENOSYS and EOPNOTSUPP (default false)
 * ---@field no_x_only boolean|nil whether the program is the one `restrict_self` adds where no grant has `x`: it refuses execve and execveat, and allows every other call; it takes no promise, socket or hold (default false)
 * ---@field unix boolean|nil whether a unix socket may be made with socket(), and a unix socketpair of any type: a stream or seqpacket pair always may, a datagram one only with this (default false)
 * ---@field inet boolean|nil whether an AF_INET or AF_INET6 socket may be made with socket() (default false)
 */

/*
 * --- The seccomp program `spawn`'s `promises` hold a child to, as the instructions of classic BPF a kernel would be handed, eight bytes each, little-endian (`struct sock_filter`: a 16-bit code, two 8-bit jumps, a 32-bit operand), for either architecture whatever this host is. A test runs it against a call it makes up, as the kernel would (core/promises_test.tl).
 * ---@param promises {string} the promises, as `spawn`'s `promises` takes them
 * ---@param arch string "x86_64" or "aarch64"
 * ---@param options? PromiseOptions what the program is for
 * ---@return string program the instructions
 */
COSMIC_SYSCALL(promise_filter, 3);

/*
 * --- The numbers this table's calls take, from this build.
 * ---@class Constants
 * ---@field UNVEIL_MAX integer the most paths a sandbox binds in its root
 * ---@field SIGNAL_STAMP_UNIT integer what a stamp counts each caught signal as, above the last one's number
 * ---@field SPAWN_PLACED_ABOVE integer how many descriptors `spawn` places above the highest it hands a child, besides a copy of each it hands
 * ---@field SEATBELT_PARAMETER_MAX integer the most parameters a `seatbelt` profile takes
 * ---@field PROMISE_CALLS_REVIEWED integer one past the highest system call number the promises' tables have been reviewed to: a call above it fails with ENOSYS
 * ---@field PROMISE_CALLS_HEADERS integer one past the highest number the headers this core was built with name, or 0 where they name no count: past PROMISE_CALLS_REVIEWED, they name calls no one has judged
 */
COSMIC_CONSTANT(UNVEIL_MAX)
COSMIC_CONSTANT(SIGNAL_STAMP_UNIT)
COSMIC_CONSTANT(SPAWN_PLACED_ABOVE)
COSMIC_CONSTANT(SEATBELT_PARAMETER_MAX)
COSMIC_CONSTANT(PROMISE_CALLS_REVIEWED)
COSMIC_CONSTANT(PROMISE_CALLS_HEADERS)
