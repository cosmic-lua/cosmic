--- Runs other programs and waits for them. [`Child.run`] runs a program to completion and returns a [`Child.Result`]
--- with its exit `code` (or the `signal` that ended it), `ok`, and captured output. [`Child.start`] starts a program
--- and returns a handle to wait on or close. Both return nil and a [`Failure`] when the program cannot start. When
--- the system refuses the start, the failure has kind "system", the spawn's errno (`why.errno == sys.ENOENT`), and a
--- message naming the step and reason. Both take an argv (run without a shell) and options for the environment,
--- working directory, descriptors, and timeout. A bare name in `argv[1]` is not searched on PATH ([`Proc.find`] finds
--- it), except under a `policy`.
---
--- By default, a child runs in a new process group owned by its Handle: once a wait, timeout, or close returns, no
--- process remains in that group. Any process still running when the child exits receives SIGTERM, then SIGKILL. On
--- Linux, this process becomes a child subreaper the first time it starts a group, so orphaned descendants are
--- reparented and reaped here even if PID 1 does not reap. A descendant that leaves the group (`setsid`) leaves
--- supervision. Pass `process_group = false` for a child meant to outlive the call. On Linux, a child under a
--- `policy` whose `isolate` includes "file" or "proc" always starts its own session and process group regardless of
--- `process_group`, inside a new pid namespace that ends when the child exits, so nothing it starts outlives it.
---
--- A child started with a [`cosmic.sandbox`] policy (`policy`) gets only what the policy grants (paths, system calls,
--- environment, resources), or it does not start.
---
--- Standard streams are inherited unless redirected to a caller-owned descriptor, "null", or "capture". "capture"
--- collects the last `capture_limit` bytes of the stream in memory for the Result. `input` feeds bytes to stdin. One
--- `poll` loop services every captured stream and `input` while waiting, so neither side can stall the other on a
--- full pipe. You can wait on several handles together with [`Child.wait_any`]. A wait ends when the child exits,
--- never at end of file. A descendant that escaped the group and still holds a captured pipe cannot block a wait.
---
--- A child started with [`Child.start`] keeps running if a signal ends this process, because this process never
--- closes its handle. Two options change that: `ends_with_parent`, or a `policy` that gives the child its own pid
--- namespace, which ends with this process. Only [`Child.run`] holds SIGHUP, SIGINT and SIGTERM for you. A supervisor
--- takes a [`Signal.guard`] and checks `g:cancelled()` after each round of [`Child.wait_any`] or `h:try_wait`,
--- because neither reads the guard. When a signal arrives, the supervisor closes its handles to end their children,
--- then calls `g:release()` before printing its report and exiting non-zero. Do not call `g:close()`, which delivers
--- the signal again and ends this process. See the `supervisor` example in [`cosmic/child_example.tl`]
--- (`cosmic docs Child.wait_any` shows it).
---
--- In a [`Poll.run`] task, every wait here (on a handle or stream, or in [`Child.run`], [`Child.wait_any`] and
--- [`Child.end_strays`]) yields to the run so other tasks keep running. Outside [`Poll.run`], a wait blocks the
--- thread.
---
--- Where the platform gives an exit descriptor (a pidfd on Linux, a kqueue on Darwin), a child's exit wakes a wait
--- once the kernel reports it. That comes a moment after the child's last act, lengthened by teardown and scheduling
--- on a busy host. On other platforms, waits poll every 10 ms.
---
--- If a wait's task is cancelled, the wait returns nil and a Failure of kind "cancelled" (or the string
--- [`Poll.CANCELLED`] from a stream end). The child keeps running until its handle ends it. Ending a child in a
--- cancelled task (from [`Child.run`], a close or a timeout) still waits through the run under [`Poll.shielded`]
--- until the child is gone. That takes up to its grace period ([`Options.grace_ns`], 250 ms by default) plus about a
--- second for each child that ignores SIGTERM, mostly waiting for its group to empty. A child stuck in a kernel
--- system call past SIGKILL can add up to 10 s. A close in a finalizer blocks the thread for the same time.
--- [`Child.end_strays`] does not fail in a cancelled task; it finishes and returns its count.
---
--- A stream redirected to "stream" is yours to read or write while the child runs. Use the handle's `stdout_stream`
--- or `stderr_stream` (each a [`cosmic.stream`] Reader) or `stdin_stream` (a Writer). While one stream waits, it also
--- services the child's other streams. Reading stdout cannot stall when the child blocks on a full stderr, and
--- writing stdin cannot stall when the child blocks on a full stdout. Output that arrives meanwhile waits in memory,
--- up to `capture_limit` unread bytes per stream; beyond that, the child waits until you read. Nothing streamed is
--- dropped, and nothing is kept for the Result.
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Mounts = require("internal.cosmic.mounts")
local Sinks = require("cosmic.child.sink")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local type RelayConfig = require("internal.cosmic.relay_config")
local type RelayStart = require("internal.cosmic.relay_start")
local Innermost = require("internal.cosmic.innermost_guard")
local Waits = require("internal.cosmic.waits")
local Signal = require("cosmic.signal")
local type Cgroup = require("cosmic.child.cgroup")
local type Rules = require("cosmic.sandbox")
local type TsStatus = require("cosmic.tailscale.node")
local type RawSocket = require("internal.cosmic.socket")
local type RelayRouteServe = require("internal.cosmic.relay_route")

-- Sandbox and relay modules are required only when a start uses a policy, a relay, or a terminal on macOS. A program
-- that starts children without a policy loads none of them.
local Store = require("cosmic.store")
local sys = require("cosmic.sys")
local Stream = require("cosmic.stream")
local Clock = require("cosmic.clock")

local isatty = sys.isatty

-- The calls that start, feed and reap a child (and hold this process's signals meanwhile) live in the raw process
-- table under the reserved `internal.cosmic.` namespace. See cosmic/store.tl for why. Keeping it private ensures only
-- a handle reaps a child it owns. In an adopting process, `collect` reaps every child with `waitpid(-1)`, and a
-- public call could steal a status from it.
local type raw_process = require("internal.cosmic.process")

local raw = require("internal.cosmic.process")

local Hold = require("cosmic.child.hold")
local type Held = Hold.Held
local type MappedUser = Hold.MappedUser
local RELAY_MAIN = Hold.RELAY_MAIN
local RELAY_CREDENTIAL_MAIN = Hold.RELAY_CREDENTIAL_MAIN
--- The most grants spawn takes, as hold.tl counts them (`GRANT_MAX` in
--- core/sandbox.h, which is `UNVEIL_MAX`).
local MAX_GRANTS <const> = raw.UNVEIL_MAX
local beneath = Hold.beneath
local by_path = Hold.by_path
local without_database_fd = Hold.without_database_fd
local database_holds = Hold.database_holds
local effective_group = Hold.effective_group
local holds_by_seatbelt = Hold.holds_by_seatbelt
local copies_granted_core = Hold.copies_granted_core
local isolated_unix = Hold.isolated_unix
local isolates = Hold.isolates
local layer_text = Hold.layer_text
local lettered = Hold.lettered
local make_tmp = Hold.make_tmp
local mapped_user = Hold.mapped_user
local named = Hold.named
local refused_descriptor = Hold.refused_descriptor
local nest_unheld = Hold.nest_unheld
local process_limit = Hold.process_limit
local reached_by = Hold.reached_by
local reaching = Hold.reaching
local relaunch_of = Hold.relaunch_of
local relay_held = Hold.relay_held
local reserved_by_relay = Hold.reserved_by_relay
local root_of = Hold.root_of
local seatbelt_credentials = Hold.seatbelt_credentials
local this_program = Hold.this_program
local ungranted = Hold.ungranted
local unix_unheld = Hold.unix_unheld
local unmet = Hold.unmet
local held_caps = Hold.held_caps
local with_grants = Hold.with_grants

local record Result
  --- The child's exit status, or nil when a signal ended it.
  code?: integer
  --- The number of the signal that ended the child, or nil when it
  --- exited by itself.
  signal?: integer
  --- Whether the child exited with status 0 and was not ended for
  --- running past its timeout.
  ok: boolean
  --- Whether the child ran past its own [`Options.timeout_ns`] or [`Handle.wait`]'s timeout and was ended for it.
  timed_out: boolean
  --- Captured stdout, when stdout was "capture".
  stdout?: string
  --- Captured stderr, when stderr was "capture".
  stderr?: string
  --- Every captured stream by the child's descriptor number, stdout and
  --- stderr included.
  captured: mut {integer:string}
  --- Whether any captured stream lost its beginning to `capture_limit`, or a [`cosmic.volume`] file receiving output
  --- could not take all of it (for example, when the disk is full).
  truncated: boolean
  --- What settling the child could not clear, in words: members of its
  --- process group still alive after SIGKILL, or a policy's `tmp`
  --- directory that could not be removed. Nil when it cleared all.
  remains?: string
  --- True if the child's network relay (for [`Options.policy`]'s `connect` grants) died while the child ran. The
  --- child is ended with SIGKILL because its connections have no way out. Nil otherwise.
  relay_died?: boolean
  --- Which of this process's stdout or stderr files could not take all the child's output, and why (such as a full
  --- disk or the policy's `limits.file_bytes`), when [`cosmic.sandbox.held_run`] copied it. Nil otherwise. The child
  --- may still have exited 0, because its own writes went to a pipe.
  lost_output?: string
end

--- Where a child's stdin comes from, beside a descriptor number.
local enum Stdin
  --- This process's own.
  "inherit"
  --- /dev/null.
  "null"
  --- A pipe the caller writes through the handle's `stdin_stream`.
  "stream"
end

--- Where a child's stdout goes, beside a descriptor number.
local enum Stdout
  --- This process's own.
  "inherit"
  --- /dev/null.
  "null"
  --- Memory, the last `capture_limit` bytes of it, for the Result: seen
  --- once the child has ended. "stream" shows it as it comes.
  "capture"
  --- A pipe the caller reads through the handle's `stdout_stream`.
  "stream"
end

--- Where a child's stderr goes, beside a descriptor number.
local enum Stderr
  --- This process's own.
  "inherit"
  --- /dev/null.
  "null"
  --- Memory, for the Result, as stdout's.
  "capture"
  --- A pipe the caller reads through the handle's `stderr_stream`.
  "stream"
  --- Stdout's destination, capture or stream included.
  "stdout"
end

--- Where the network relay's decision lines go ([`Options.relay_log`]).
local enum RelayLog
  --- Nowhere.
  "null"
  --- This process's standard error.
  "inherit"
end

--- An ordinary-filesystem Linux launch under both nonzero IDs. All
--- real, effective and saved IDs are set, supplementary groups and
--- effective/permitted/inheritable/ambient capabilities are cleared,
--- and no_new_privs prevents privileged exec from restoring privilege.
--- The capability bounding set stays unchanged. Inherited cwd and
--- descriptors remain grants; an explicit cwd is checked after the
--- transition. Unsupported platforms fail before starting a child.
local record Credentials
  --- The user ID, from 1 through 4294967294.
  user?: integer
  --- The group ID, from 1 through 4294967294.
  group?: integer
end

--- Opens a connection routed by [`Options.routes`] to `host` (a name, or a numeric address without brackets) at
--- `port`, waiting at most `timeout_ns`. Returns the connection, or nil and a [`Failure`]. The program is told only
--- whether the connection timed out, was refused or was unreachable; a dial function that needs to report more logs
--- it.
local type Dial = RelayRouteServe.Dial

--- What an approval from [`Options.ask_connect`] allows: "once" allows only the requested connection, and "run"
--- allows every connection to that host and port while the program runs.
local type Approval = RelayRouteServe.Approval

local record Options
  --- The child's whole environment, by name: it replaces this process's
  --- rather than adding to it. Nil inherits this process's.
  env?: {string:string}
  --- The directory the child starts in; nil for this process's own
  --- directory. An empty one raises.
  cwd?: string
  --- A descriptor, or "inherit" (the default), "null" or "stream" (written through the handle's `stdin_stream`).
  --- Opening a pipe to stdin, either here or through `input`, makes this process ignore SIGPIPE from then on. A write
  --- to an exited child then fails with EPIPE instead of ending this process.
  stdin?: integer | Stdin
  --- Bytes fed to the child's stdin, which is then closed. Excludes a
  --- `stdin` of its own.
  input?: string
  --- A descriptor, or "inherit" (the default), "null", "capture" or
  --- "stream", which the handle's `stdout_stream` reads.
  stdout?: integer | Stdout
  --- A descriptor, or "inherit" (the default), "null", "capture",
  --- "stream" (read by the handle's `stderr_stream`) or "stdout", which
  --- shares stdout's destination, capture or stream included.
  stderr?: integer | Stderr
  --- More descriptors the child gets, by the number it sees them as (3 to 255): a descriptor of this process, or
  --- "capture". Every other descriptor above 2 is closed in the child.
  ---
  --- Under a policy, a file open for appending is refused here and on descriptors 0 to 2. The program could empty it,
  --- or clear O_APPEND and overwrite it. Give the program a pipe and copy the log from it, as
  --- [`cosmic.sandbox.held_run`] does. On Linux, a program running as the user who created a pipe can open the pipe's
  --- other end through /proc/self/fd/N. Give it a pipe that no other process shares, or run it with
  --- [`cosmic.sandbox.held_run`], which relays a standard stream.
  fds?: {integer:integer | string}
  --- The byte limit for each stream, 16 MiB by default. For a captured stream, only the newest bytes up to this limit
  --- are kept. For a streamed one, unread bytes are buffered up to this limit before the child waits for the caller
  --- to read.
  capture_limit?: integer
  --- Whether the child leads a new process group that its handle owns and ends with the child. Defaults to true. Set
  --- to false for a child meant to outlive the call that started it.
  process_group?: boolean
  --- Whether the child is ended with SIGKILL when this process ends, even if this process is ended by SIGKILL (which
  --- no handler sees). Defaults to false. Use this for a child that serves only this process (a worker, a session, an
  --- app under a supervisor) and would otherwise be left running if the parent is killed. Only the child ends:
  --- processes it starts do not end with it, unless it runs under `isolate` "file", where all processes end with it.
  --- If the parent ends before the start completes, the start fails.
  ---
  --- On Linux, the start sets PR_SET_PDEATHSIG. A program that gains privilege at exec (set-user-ID, set-group-ID or
  --- file capabilities) clears PR_SET_PDEATHSIG unless `credentials` holds no_new_privs.
  ---
  --- macOS has no PR_SET_PDEATHSIG. Instead, the start leaves a watcher process outside the child's group and session
  --- that ends the child when this process ends. For a policy's child, which leads its own group, the watcher ends
  --- the child's group too. On macOS, the child still outlives this process if it gained privilege this process's
  --- user cannot signal, or if a Seatbelt profile holds this process. A macOS start with a relay always sets this.
  ends_with_parent?: boolean
  --- Whether the handle's `wait`, [`Handle.drain`] and its streams go on when a [`Signal.guard`] catches a signal. Defaults to false:
  --- the signal ends the wait and the child. Use this in a part of a program that does not know what the guard of the
  --- program is for, such as a service within a shell, whose guard takes each Ctrl-C and goes on. The child then ends
  --- when its handle is closed.
  past_guard?: boolean
  --- How long the child may run from its start before it is ended in the same way as an expired [`Handle.wait`]:
  --- SIGTERM, a grace period, then SIGKILL, including its process group. Its Result is marked `timed_out`. Every
  --- start must set this, so that no child runs forever unseen. Use [`Child.FOREVER`] for a child meant to run until
  --- ended (a session, a server), and never 0, which ends the child on the first wait.
  ---
  --- [`Child.run`]'s wait ends the child at the deadline. For a started child, any operation that waits on it after
  --- the deadline ends it: its handle's `wait` (with or without its own timeout), [`try_wait`], [`Child.wait_any`],
  --- or a read or write of its streams. A child that exited on its own before then is not `timed_out`.
  ---
  --- Nothing ends the child while nothing waits on it, because only the caller's thread runs: it runs past the
  --- deadline until something waits or its handle closes. [`Handle.drain`] ends no process and does not enforce the
  --- deadline. Call [`try_wait`] in a drain loop to keep the deadline.
  timeout_ns: integer
  --- How long an ended child gets after SIGTERM before SIGKILL, in nanoseconds, when its timeout passes,
  --- [`Handle.wait`] expires, or its handle closes. Defaults to 250 ms. Remaining members of its process group get
  --- the same grace period again after the child exits. A program that saves state when asked to end (a server, a
  --- database) needs more time. The wait ends as soon as the child exits, but a close in a finalizer holds the thread
  --- for it.
  grace_ns?: integer
  --- A [`cosmic.sandbox`] policy that the child is held to. If the policy cannot be met, the start fails with nil and
  --- a message naming what is missing and how to provide it. The policy is merged with [`Sandbox.union`], which
  --- resolves its profile grants, and then:
  ---
  --- - `grants` are the only paths the child can reach, enforced by Landlock (or by the root alone under the `nest`
  ---   promise). Relative paths resolve from `cwd`. The child's program (found on this process's PATH when its name
  ---   has no slash) and any interpreter it names (`#!` or an ELF interpreter) need `r` and `x` grants. The "system"
  ---   profile provides these for the host's own programs.
  --- - `isolate` "file" runs the child in its own root holding only the granted paths, each bound at its path
  ---   (anything else returns ENOENT, not EACCES). Each bind is read-only unless granted `w` or `c`, and a writable
  ---   bind is noexec unless granted `x`. A grant's `from` is the host path bound at the grant's `path`; only
  ---   `isolate` "file" supports `from`, and a `from` without it fails. The program's file, its loader and its
  ---   directory (`cwd`, or this process's directory) must be granted. A program named through a link (such as a
  ---   virtual environment's interpreter) runs by that name when the root shows the same file there (the link is in a
  ---   granted directory or is a grant's path), and otherwise by its real path. Besides the grants, the root has its
  ---   own /proc (see `proc`) and the links /dev/fd, /dev/stdin, /dev/stdout and /dev/stderr into it. With `tmp`, it
  ---   also has a /tmp tmpfs of `limits.tmp_bytes` (256 MiB by default), removed with the sandbox. /tmp is noexec
  ---   unless a grant of "/tmp" with no `from` has the letters `rwxc`. `TMPDIR` names /tmp, or a `set_env` TMPDIR
  ---   beneath /tmp (which the program creates) or in a directory granted `w` and `c`. Landlock enforces the same
  ---   grants from inside, with the root's /proc and /tmp added; the child cannot list the root's directories above a
  ---   grant. A `u` grant is enforced by Landlock ABI 9 when available. Below ABI 9, it is enforced by the root
  ---   alone, which cannot hold any other socket: the start fails if any grant is a directory or a socket not granted
  ---   `u`. Under `file`, /dev holds only what is granted (the "system" profile grants /dev/null, zero, urandom and
  ---   random) besides the /dev/fd links. Only here may the child create an inotify watch or read a file's extended
  ---   attributes by path. Landlock enforces neither, so elsewhere the filter refuses both (ENOSYS, EOPNOTSUPP), and
  ---   a program reads attributes of a file it can open to read or write.
  --- - `isolate` "proc" (implied by "file") gives the sandbox its own pid namespace and read-only /proc showing only
  ---   its own processes. The child is pid 2 beneath an init. With "proc" alone, the child sees the host's filesystem
  ---   otherwise, restricted by its grants. If the kernel refuses a private procfs (such as a container that masks
  ---   /proc, like Docker without --security-opt systempaths=unconfined), the start fails and names that option; it
  ---   does not fall back to the host's /proc. Every isolation requires unprivileged user namespaces. If they are
  ---   refused, the failure names the sysctl or AppArmor setting.
  --- - `loopback` and `u` grants give the child its own network namespace with loopback up, so it cannot reach the
  ---   host network or any service on the host's 127.0.0.1. `loopback` declares the addresses in 127/8 the child uses
  ---   there, all private to it. With `loopback`, the child may create, bind and connect AF_INET and AF_INET6
  ---   sockets; it may create AF_UNIX sockets only with a `u` grant. With neither, every inet socket is refused.
  --- - `calls` grants are the system calls the child may make beyond the basics, enforced by a seccomp filter. `nest`
  ---   lets the program build its own sandbox. It requires `isolate` "file" and gives up Landlock (because the kernel
  ---   refuses mounts to a Landlocked process), so the root alone restricts the program's files:
  ---   - Each grant is a bind mount, read-only unless granted `w` or `c`, and noexec unless granted `x`. A program
  ---     that can mount cannot unshare and remount anything wider: mounts copied into a new user namespace are locked
  ---     (read-only, noexec, nosuid and nodev stay), and in the sandbox's own user namespace it has no capability to
  ---     mount at all. It cannot call umount2 or pivot_root, which bubblewrap and a cosmic released before 2026-12-23
  ---     use to build a root, so those sandboxes fail to start inside `nest`.
  ---   - Combinations that Landlock distinguishes but a bind mount cannot are refused at start, naming the letters to
  ---     add: `w` without `c` on a directory (a writable bind also allows creating and removing files), `c` without
  ---     `w`, and `x` without `r` (an executable bind is also readable). A read-only grant without `x` is mounted
  ---     noexec so its files cannot be run or mapped executable.
  ---   - A `u` grant is enforced by the root alone, as below Landlock ABI 9: no grant may be a directory or a socket
  ---     other than one granted `u`. The sandbox's own `tmp` is not a grant and does not trigger this.
  ---   - Without a `u` grant, the program may create a unix socket in its own network namespace (`loopback`) when the
  ---     root shows no host directory and no socket file (`tmp` is available for sockets). On Landlock ABI 9 and
  ---     later, this is allowed regardless of what the root shows because Landlock refuses any socket file not named
  ---     by a `u` grant. Under `nest`, which gives up Landlock, it is allowed only when the root shows no directory
  ---     and no socket file, at any ABI.
  ---   - Still enforced: the pid and IPC namespaces, the network namespace (with `loopback` or `u`), the socket
  ---     families, signals (only to processes in the sandbox's pid namespace) and every other filter rule. The
  ---     program may create new network namespaces, but cannot leave its own because the filter refuses setns.
  ---   - Inherited descriptors (`fds`, and 0 to 2) are refused if they are directories or regular files not open for
  ---     both reading and writing: /proc/self/fd/N could otherwise traverse above or below a directory, or reopen a
  ---     file with wider access, which Landlock prevented. Sockets are also refused, except connected or listening
  ---     unix stream or seqpacket sockets, because a socket stays in the network namespace it was created in and
  ---     could reach host services (including abstract unix names). Devices not open for reading and writing are
  ---     refused (except /dev/null, zero, full, random and urandom), as is any descriptor opened with O_PATH (as
  ---     one for a terminal may be). Pipes are allowed, as for every sandboxed program (`fds`).
  ---   - Not enforced: the size of a tmpfs the program mounts itself (which counts against memory, not `tmp`), and a
  ---     procfs it mounts in its own pid namespace, which exposes host user-readable entries (cpuinfo, meminfo,
  ---     version and readable sysctls; writes are refused) rather than only the sandbox's processes.
  --- - `env` lists the variables passed through from this process's environment and `set_env` sets explicit values.
  ---   Together they form the child's whole environment, so passing `env` beside `policy` raises. `tmp` creates a
  ---   fresh writable directory for the child, sets `TMPDIR` to it (overriding a policy `env` entry, though a
  ---   `set_env` TMPDIR in a directory granted `w` and `c` stays), and removes it after the child settles. Under
  ---   `isolate` "file", `tmp` uses the sandbox's own /tmp instead.
  --- - `limits` sets rlimits on every process of the child: 1024 open files (or this process's hard limit if lower)
  ---   unless `open_files` is set, no core dumps, and `file_bytes` and `cpu_seconds` as given. `processes`
  ---   (RLIMIT_NPROC) applies to the whole sandbox. The kernel counts processes and threads in the child's user
  ---   namespace, including the program itself and, depending on its user namespace, the sandbox's init; exceeding it
  ---   fails with EAGAIN. `processes` requires `isolate` "proc" or "file" (for a dedicated user namespace) and Linux
  ---   5.17 or newer (older kernels count all processes of the creating user). A limit above this process's hard
  ---   RLIMIT_NPROC also fails. Under `isolate`, `processes` defaults to 4096 when the kernel and this process's hard
  ---   limit allow it.
  --- - On Linux, `limits.memory_bytes` and `limits.cpu_percent` apply across all processes of the child via a
  ---   dedicated cgroup. The program enters the cgroup before it runs and is held to the limits before the start
  ---   returns. Exceeding the memory limit ends all processes in the cgroup with SIGKILL, with no swap. Settling the
  ---   child ends any remaining processes in the cgroup, even ones that left the process group. The relay serving
  ---   `connect` belongs to this process and is outside both limits. The cgroup is created beside this process's own,
  ---   so this process must live beneath a writable cgroup that no other program manages (as systemd's `Delegate=yes`
  ---   with `DelegateSubgroup=` provides, and most containers do not). The start fails if the cgroup cannot be
  ---   created or if a writable grant reaches a cgroup mount such as /sys/fs/cgroup.
  --- - On Linux, the child's OOM score is raised above this process's when /proc allows it, so when memory runs out
  ---   the kernel prefers to end a sandbox process unless this process holds far more memory.
  --- - `fds` lists the only descriptors above 2 that the child inherits.
  --- - `connect` may target nodes on the machine's tailnet. `tag:db:5432` grants every address of every peer tagged
  ---   `tag:db`, and `user:will@example.com:*` grants every address of every untagged peer owned by that user, as
  ---   listed by the `tailscale` client status when the start runs. Only addresses in Tailscale's ranges are granted,
  ---   and peers that join later are not granted. The start fails if no `tailscale` client is given, the daemon
  ---   cannot be reached, the node is not running, or a target matches no peer (naming the target).
  --- - `credential` ([`Sandbox.Credential`]) gives the child everything `connect` gives (below) plus a placeholder in
  ---   place of the variable's value; the relay holds the real value, not the child. The start fails if the variable
  ---   is unset, shorter than 16 bytes, contains a space, or is also listed in `env` or `set_env`.
  --- - `connect` gives the child its own network namespace with loopback up and inet sockets. Its only way out is the
  ---   network relay started for it: a process of this program's core on a sealed database, restricted by a pid
  ---   namespace and the files its resolver reads, running in this process's own network where it connects and
  ---   resolves itself. No kernel rule restricts where the relay connects, sends or listens, so its own checks below
  ---   are the only enforcement. The child reaches the relay at 127.0.0.1 ports 3128 (HTTP CONNECT) and 1080
  ---   (SOCKS5), set in the child's environment via `HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY` (in both cases),
  ---   `NODE_USE_ENV_PROXY=1` and `NO_PROXY` (`localhost`, 127.0.0.1, ::1 and the policy's `loopback`). Proxy-aware
  ---   clients dial `NO_PROXY` addresses directly in their own network, never through the relay. An address literally
  ---   named by a `connect` target (a service on the host's loopback) is omitted from `NO_PROXY` so clients reach it
  ---   through the relay; if 127.0.0.1 is granted literally, `localhost` is omitted too (a grant of `localhost:P`
  ---   leaves `localhost` direct). A `loopback` address also named by a `connect` target is refused: with a grant to
  ---   127.0.0.1, put a sandbox service on another 127.x address declared under `loopback`. A policy with `connect`
  ---   that lists any of these proxy variables in `env` or `set_env` is refused. The relay connects only when a
  ---   `connect` target matches the host and port, resolves hostnames itself only then, and refuses host, private,
  ---   loopback or metadata addresses unless a target names that address literally. It uses this process's
  ---   `https_proxy` and `no_proxy` when set; the proxy host is resolved once at start, and an unresolvable host
  ---   fails the start. The relay lives as long as the child's handle: it ends with the child, and if the relay dies
  ---   first, the child is ended with SIGKILL at its next wait. If the relay fails to start, the start fails with the
  ---   reason and ends the child. Relay decision lines go to `relay_log`. The relay requires this program to carry
  ---   the relay's modules and to be a cosmic core; otherwise the start fails and says so. On macOS the relay runs as
  ---   below.
  ---
  --- When the command is this program's own file ([`Proc.executable`]), it runs as its core via a relaunch
  --- ([`Proc.relaunch`]). The start grants the core so it can start; the launcher would otherwise fork and unpack a
  --- core into a cache the policy does not grant. If this process is root, the child runs a copy of the core that
  --- every user can run, created once in /run/cosmic-sandbox-cores, owned only by root. The relaunch adds two
  --- descriptors to the child's `fds`. Naming either descriptor in `fds` is refused, as is the `nest` promise (a core
  --- on a `database`, below, has no descriptor and accepts `nest`).
  ---
  --- The core's `rx` grant is only for startup, not for the child. On Linux, before any module loads, the core drops
  --- that grant by applying a second Landlock layer and, if no `x` grant remains, the exec filter. A child whose
  --- policy has no `x` runs no program, including its own core. A child that starts this program again must grant
  --- this program's file by name. Under `nest`, the core does not drop that grant.
  ---
  --- With a `database` (see [`Sandbox.Policy`]), the child runs this program's core on that file
  --- (`core --database <path>`), regardless of what the policy grants of this program. The command must be
  --- [`Proc.executable`] and this process must be a cosmic core, not a host program, or the start fails. The child is
  --- granted its core to read and run and the database to read, and nothing else of this program. Any grant that
  --- reaches this program's own file fails the start, because that file holds modules the database omits. The child's
  --- [`Proc.relaunch`] uses that same core and database, as do its own children. With `nest`, the core and database
  --- are read-only binds in the child's root. The kernel locks them once the child creates its own user namespace.
  --- The child has no descriptor for either file, so it starts children on that database and cannot write either
  --- file. A process started on a core with `--database` and no policy `database` accepts `nest` the same way,
  --- binding its database from its own start.
  ---
  --- On macOS, Seatbelt holds the child and credentials do not change. The child runs as this process's user and
  --- group. Any other `user` or `group` is refused, and a root caller is refused before anything runs, until the core
  --- carries credentials on macOS.
  ---
  --- A child never runs as root. When this process is not root, the child runs as this process's user, mapped as
  --- itself in its user namespace; a non-root caller can name only itself in `user` and `group`. When this process is
  --- root, the child runs as a user and group of its own. By default, the start picks a pool id from the top of this
  --- process's user namespace mapping ([`Sandbox.user_id`], 4294963198 to 4294967293 on a host), chosen from the pid
  --- and the count of sandboxes this process has started so concurrent sandboxes differ. A policy can instead name
  --- `user` and `group`, which stay the same across starts and can own the files the child works on. Dropping root
  --- requires CAP_SETUID, CAP_SETGID and CAP_SETFCAP; if this process lacks them, the start fails and says so.
  ---
  --- A policy that creates a namespace (`isolate`, `loopback`, or a `u` grant) maps that user into a user namespace
  --- from outside. A policy that creates no namespace drops root directly for that user, as `credentials` does. It
  --- keeps the host's /proc and pid namespace, like an unprivileged caller's child without `isolate`, and starts
  --- where a container masks /proc.
  ---
  --- A pool user owns no host files. A named user owns its own files and belongs only to its own group. If a grant's
  --- file mode denies that user (for example, another user's 0700 directory), the start fails and names the grant.
  --- Under `isolate` "file", the grant is mounted idmapped instead when the kernel (Linux 5.12) and file system
  --- (ext4, xfs, btrfs, tmpfs) support it and this process holds CAP_SYS_ADMIN. That user then acts as the file's
  --- owner with owner rights, and files it creates belong to that owner on the host. Only files owned by the grant's
  --- own owner map to that user; files of other users beneath the grant stay out of reach.
  ---
  --- Without `isolate` "file", every directory above a grant must be searchable by everyone. The same holds for the
  --- child's starting directory (`cwd`, or this process's directory) and the TMPDIR where `tmp` creates its
  --- directory. The check reads only the grant's own mode; it does not read access control lists or what lies beneath
  --- a directory. A policy whose `stdio` is a terminal is not refused.
  ---
  --- On macOS, Seatbelt holds the child. A process of this program applies the profile to itself and then executes
  --- the child's program. If the system refuses the profile, the start fails with its text and nothing runs
  --- unconfined. A cosmic child (this program, or a program on a `database`) applies the profile itself as its core
  --- boots, before any module loads, because macOS allows one profile per process and the start's profile would grant
  --- the core `rx`. A refusal then ends the child with exit 125 and its text.
  ---
  --- Seatbelt enforces `grants`, the `calls` grants `fork`, `jit` and `fattr`, `env`, `set_env`, and `limits` except
  --- `processes`. A relative grant resolves from `cwd`, which must exist, and the child's program needs `rx` (the
  --- "system" profile gives the host's own). The start fails and says so for what Seatbelt cannot hold: `isolate`,
  --- `loopback`, `nest`, a grant's `from`, and `limits.processes`.
  ---
  --- A `connect` grant is served by a relay held by its own profile: this program's core on its sealed database with
  --- the "system" profile and the resolver's files. The relay can connect to any address and resolve names itself.
  --- Seatbelt cannot name a remote host by address, so the relay's own checks of the grants enforce the policy. The
  --- relay serves one kernel-chosen loopback port for both protocols on 127.0.0.1 and ::1. Because the profile's
  --- `localhost` covers both, the start binds both, hands the listening sockets to the relay, and holds them itself
  --- until the program settles. No other process can take the port while the program runs, even after its relay dies.
  --- The program gets no descriptor for those sockets, because Seatbelt would not stop it from accepting on them. On
  --- a host with no IPv6 loopback, no process can listen on ::1, so the start binds 127.0.0.1 alone; otherwise the
  --- start fails if no port is free on both.
  ---
  --- The program's profile lets it connect only to that port and nowhere else on the network. Its proxy variables
  --- name that port with a per-start token as the password of user "cosmic" (`http://cosmic:TOKEN@127.0.0.1:PORT`,
  --- `socks5h://` in `ALL_PROXY`). Any user on the host can connect to that port; the token keeps the relay exclusive
  --- to the start, and the relay refuses connections without it. The token is in the program's environment, which its
  --- children inherit and which processes of the same user and root can read (`ps -E`); other users cannot. A program
  --- held by another policy can read it too, but reaches no port except its own relay's. The relay refuses this
  --- host's own addresses as on Linux. The start lists them once as it runs ([`sys.getifaddrs`]), so an address the
  --- host gains later is not refused.
  ---
  --- This program and any program on a `database` run as their core, as under Landlock. The core is granted `r` (it
  --- is already running) and the database `r` (opened read-only and immutable). A cosmic child therefore cannot run
  --- its core again or start through this program's trampoline (a `limits` or pty start), unless a grant gives `x` on
  --- the core. If a `w` or `c` grant reaches the core, or the child gets a DYLD_ variable, the start's process
  --- applies the profile with `rx` on the core, as for any program; a core the child could replace, or a library
  --- loaded before the profile, would otherwise run unconfined.
  ---
  --- `tmp` is a directory created for the start and granted `rwc`. The child leads its own session with no
  --- controlling terminal unless started by [`Child.start_on_pty`] with stdin on the pty, so `process_group` false is
  --- refused on macOS. A start from a process Seatbelt already holds fails closed: its profile is refused and nothing
  --- runs.
  ---
  --- In a web page, the page's host holds the child to paths with letters of `rwxc`, caps, `connect`, `fork` and
  --- `fattr`, with no relay. The page resolves a name that `connect` grants and does not restrict the address it
  --- leads to. The start fails for a policy with anything else except `env`, `set_env` and `tmp`.
  ---
  --- On a platform with none of these, the start fails. Nothing is printed about grants.
  policy?: Rules.Policy
  --- Additional policies stacked on `policy`. The start holds the child to the intersection of `policy` and all
  --- layers ([`Sandbox.intersect`]), which is what every one of them grants, so checks and errors see the policy the
  --- child actually has. Without `policy`, the layers alone apply.
  ---
  --- When `layers` is given, every path grant without `from` in `policy` and in each layer is first resolved to its
  --- real path, from `cwd` if relative, as the kernel sees it ([`Sandbox.real`]). A symlink in one matches the file
  --- it names in another, and a grant whose path does not resolve is refused. An empty list is refused because it
  --- would hold the child to nothing. A list whose layers disagree on setup (`set_env`, `user`, `group`, `database`,
  --- `mark`) is also refused.
  ---
  ---     local base: Sandbox.Policy = { grants = { { path = "/srv", letters = "rwc" }, { calls = "fork" } } }
  ---     local tool: Sandbox.Policy = { grants = { { path = "/srv/data", letters = "r" } } }
  ---     -- The child reads /srv/data and nothing else, and does not fork.
  ---     assert(Child.run({ "/bin/true" }, { timeout_ns = Child.FOREVER, policy = base, layers = { tool } }))
  layers?: {Rules.Policy}
  --- Whether the policy's `database` is a file created for this start alone, in its own directory that no other user
  --- can search. When a root caller runs the program as a different user, the start assigns both to that user's group
  --- with search and read-only access. The program can read the file but not change it, and other users on the host
  --- can do neither. The start fails if another user owns the directory or file, or if other users can search the
  --- directory. With a policy's `group`, other members of that group can read the file too. If the policy lets the
  --- program write a directory above (one its user reaches only as this process's user does), the program can move or
  --- open the file's directory, though never write the file. A caller that removes the directory after the run uses a
  --- descriptor for it, because its path may name another directory by then. Has no effect when the program runs as
  --- this process's user.
  own_database?: boolean
  --- The IDs and privilege limits for this launch. Excludes `policy`. Child setup errors precede exec;
  --- a parent dumpability restoration error can follow exec and ends
  --- the owned child before reporting failure.
  credentials?: Credentials
  --- Where the relay writes its decision lines when it serves a `policy`'s `connect`, one line per connection it
  --- refused or made. Accepts "null" (the default, which drops them), "inherit" (this process's standard error), or a
  --- descriptor of this process (the write end of a pipe a caller reads, as the verb's terminal relay does). The
  --- caller keeps a passed descriptor open and closes it. A terminal is refused as any child's standard error is, so
  --- "inherit" fails the start if this process's standard error is a terminal. A policy with no `connect` starts no
  --- relay, and this field has no effect.
  relay_log?: RelayLog | integer
  --- The [`cosmic.tailscale`] client ([`Tailscale.connect()`]) that resolves a policy's tailnet `connect` targets
  --- (`tag:db:5432`, `user:will@example.com:*`) once during start. The start fails if the policy has a tailnet target
  --- with no client, if the daemon cannot be reached, or if the node is not running.
  tailscale?: TsStatus.Source
  --- A [`cosmic.tailnet`] node of this process that serves a policy's tailnet `connect` targets in place of
  --- `tailscale`. The node resolves targets from its map and makes their connections instead of the host's network,
  --- so no tailscaled is needed. The relay checks each connection against the grants as usual, then asks this process
  --- to dial it. This process connects only to targets routed this way (a tailnet address, or a name under the node's
  --- MagicDNS suffix). A tailnet target that is not a current peer of the node (such as the node itself or a
  --- Tailscale Service name) fails the start unless `routes` has it. A node that is not running also fails the start.
  --- A `*` target uses only the host's network and never goes through the node. The node's keys stay in this process.
  --- A start that routes a target runs in a [`Poll.run`] task, which serves the relay until the relay ends. The
  --- reason a dial fails stays in this process for [`route_failed`]: the program and `relay_log` see only that it
  --- timed out, was refused, or was unreachable. Giving both `tailscale` and `tailnet` fails the start.
  tailnet?: TsStatus.Dialer
  --- The MagicDNS suffix the `tailnet` node must have, such as `tail1234.ts.net`. The node gets its suffix from the
  --- control server, so a lying server could claim `github.com` as the tailnet's and send a granted `api.github.com`
  --- to its own node. With a suffix set, a node with any other suffix fails the start, and a node whose suffix
  --- changes while the program runs makes no more connections. The node is queried only when the policy has a
  --- `connect`. Raises if the suffix is empty, begins with a dot, or is set without `tailnet` or a policy.
  tailnet_suffix?: string
  --- Policy `connect` targets whose connections this process makes via each target's [`Dial`] in place of the host's
  --- network. Keys are `connect` targets with one host and one port (`db:5432`, `10.0.0.7:443`), matched as grants
  --- are (names in any case, with or without a final dot; `b:*` is one target and is not routed by a `b:8080` key).
  --- The start fails if two keys match the same target, if a key is a tailnet `tag:` or `user:` target, if a key
  --- omits a host or port, if a key is not a policy target, or if the policy grants no `connect`. The relay checks
  --- each connection against the grants as usual, then asks this process to dial it without looking up the name. A
  --- [`cosmic.net.passage`] gate's `route` connects one child's target to another child's listener, forming a network
  --- of sandboxes the host network never sees. A target also routed through `tailnet` uses its route here. A start
  --- that routes a target runs in a [`Poll.run`] task, which serves the relay until the relay ends.
  routes?: {string: Dial}
  --- Called when a `tailnet` or `routes` connection fails, with the target's host, port, and the dial's failure (or
  --- what it raised). Runs in a task of the run after the program receives its reply, and anything it raises is
  --- dropped. Further failures are not reported while 64 calls are waiting, nor for dials still in progress when the
  --- program ends. Because the program controls when it connects, the caller must bound any data kept from these
  --- calls. Raises if neither `tailnet` nor `routes` is set.
  route_failed?: function(host: string, port: integer, failure: Failure)
  --- Called when the program connects to `host` at `port` and no `connect` grant matches (which is otherwise
  --- refused), so a person can approve the exact host and port. `host` is a lower-case name or a numeric address
  --- without brackets. Returns "once" or "run" ([`Approval`]), or nil to refuse. Approval opens only that host and
  --- port and is not a literal grant: a name the relay resolves to a loopback, private, or metadata address is still
  --- refused. Such an address, or a name such as `localhost`, is refused without asking. Behind an `https_proxy`, the
  --- proxy resolves the name as it does for granted targets, and the relay cannot check its address.
  ---
  --- Runs in a task of the run while the program waits, one per connection. Several calls can run at once, including
  --- for the same target; a "run" approval settles them all. A call is cancelled after five minutes, when the program
  --- closes or half-closes its connection, or when the program ends. Cancellation or a raised error counts as a
  --- refusal. The relay remembers only "run", so any other result asks again on the next connection. A start with
  --- this callback runs in a [`Poll.run`] task, which serves the relay until the relay ends, and requires a policy. A
  --- policy with no `connect` grants starts a relay for these questions alone.
  ask_connect?: function(host: string, port: integer): Approval?
end

--- What [`Handle.try_wait`] returns.
local record TryWait
  --- Whether the child has exited.
  finished: boolean
  --- Its outcome, once `finished`.
  result?: Result
end

-- A streamed output keeps its own queue rather than handing the caller
-- Stream.from_fd over the bare pipe: the queue lets a wait on one stream
-- service the rest, up to `capture_limit` unread bytes each, so reading
-- stdout does not stall on a full stderr, nor writing stdin on
-- a full stdout (child_lua_test's
-- test_reading_stdout_does_not_stall_on_a_full_stderr and
-- test_writing_stdin_does_not_stall_on_a_full_stdout).
--- One captured or streamed output of one child.
local record Pipe
  --- The read end, nil once the stream has ended and it is closed.
  mut fd?: integer
  child_fd: integer
  mut chunks: mut {string}
  --- The unread chunks of a streamed pipe, indexed from `head` to `tail`. Chunks are removed from the front, so the
  --- keys do not form a sequence.
  mut queue: mut {integer: string}
  mut size: integer
  mut truncated: boolean
  --- Whether the caller reads this stream instead of keeping it for the Result. When true, `queue` (not `chunks`) is
  --- read from `head` and written at `tail`, and `size` is how much of it is unread.
  streamed: boolean
  --- The first terminal read or raw poll failure, after any queued bytes.
  mut failure?: string
  mut head: integer
  mut tail: integer
  --- The Reader ended this pipe, explicitly or after an escaped writer.
  mut reader_closed: boolean
  mut consuming: boolean
  --- The mounted-volume file that this process writes the output to.
  sink?: Sinks.Sink
end

--- Bounds and borrowed destinations for [`Handle.drain`].
local record DrainOptions
  --- Required finite wait budget, in nanoseconds; 0 makes one nonblocking round.
  timeout_ns: integer
  --- Required positive total byte budget across both outputs.
  max_bytes: integer
  --- Required exactly when stdout was started as "stream"; never closed here.
  stdout?: Stream.Writer
  --- Required exactly when stderr was started as "stream"; never closed here.
  stderr?: Stream.Writer
end

--- Why a bounded output drain stopped.
local enum DrainKind
  "eof"
  "limit"
  "timeout"
  "interrupted"
  "failed"
end

--- The outcome of [`Handle.drain`], independent of the child's exit status.
local record DrainResult
  --- The stopping condition; an interrupted guard signal remains untaken.
  kind: DrainKind
  --- Source bytes offered to sinks, including a final failed write; never replayed.
  bytes: integer
  --- Empty except for interrupted or failed, which name the original cause.
  reason: string
end

--- How often a wait polls for events that no descriptor reports: the exit of a child without `_exit_fd` (Linux before
--- pidfd_open, or a filter refusing it), or the exit of a group's last member.
local POLL_NS <const> = Clock.ms(10)
--- How often, at minimum, an adopting process wakes during a wait to reap adopted orphans, which no descriptor
--- announces. Keeps a long wait from leaving zombies for long.
local REAP_NS <const> = Clock.seconds(1)
--- The default of [`Options.grace_ns`].
local TERM_GRACE_NS <const> = Clock.ms(250)
--- How long to wait after SIGKILL for the child's remaining group or orphans.
local STRAYS_NS <const> = Clock.seconds(1)
--- How long to wait for a child after SIGKILL. A child exits once it leaves the kernel, which a sync to a busy disk
--- can hold for seconds. The bound caps a call that never returns, such as one on a lost mount.
local KILLED_NS <const> = Clock.seconds(10)
--- How long to wait for a network relay to exit after its standard input closes before ending it.
local RELAY_STOP_NS <const> = Clock.seconds(1)
local INT_MAX <const> = 2147483647
local CHUNK <const> = 65536
local DEFAULT_CAPTURE_LIMIT <const> = 16 * 1024 * 1024

local type Guard = Signal.Guard

--- Returns nil and a [`Failure`] of `why` under this module's name, for module failures rather than system call
--- errors.
local refuse <const> = Failure.refuser("child")

--- Returns nil and a [`Failure`] for a refused sandbox plan (`sandbox: why`), where `why` comes from a policy check.
local function unplanned(why: string): nil, Failure
  return nil, Failure.new("sandbox: " .. why)
end

--- The [`Failure`] for a policy that no host can start (`sandbox: policy: why`), where `why` says which field
--- conflicts with the others ([`Hold.unmet`]). It matches the format of an unresolved policy so a caller can tell a
--- policy fault from a host fault. Why a start with routes and no relay fails: nothing asks for them.
local UNRELAYED_ROUTES <const> = "routes are given, but the policy grants no connect, so no relay asks for them: " ..
  "grant each routed target"
--- The same for a start with [`ask_connect`].
local UNRELAYED_ASK <const> = "ask_connect is given, but the policy grants no connect, so no relay asks: grant a target"

local function unfit(why: string): nil, Failure
  return nil, Failure.new("sandbox: policy: " .. why)
end

--- Returns the [`Failure`] for a wait or run cancelled by `signal`.
local function cancelled_by(signal: integer): Failure
  return Failure.cancelled("child: cancelled by signal " .. tostring(signal))
end

--- Every pid a handle owns until the handle has settled it. Pids, not
--- handles, so a dropped handle still reaches its finalizer.
local owned: mut {integer:boolean} = {}

--- Exit statuses an adopting process collected for an owned pid before
--- its handle asked; the handle takes its own out.
local reaped: mut {integer:raw_process.ChildStatus} = {}

local record Reaping
  --- Whether this process adopts orphaned descendants: nil until the
  --- first grouped start asks.
  mut adopting?: boolean
end

local reaping: Reaping = {}

local function now(): integer
  return Clock.monotonic_ns()
end

--- Returns whether each handle's exit wakes a wait on `handles`: every handle not yet reaped has an `_exit_fd`.
local function exits_seen(handles: {Handle}): boolean
  for _, h in ipairs(handles) do
    if h._status == nil and h._exit_fd < 0 then return false end
    -- A relay's exit ends its child's wait too.
    local relay = h._relay
    if relay ~= nil and relay._status == nil and relay._exit_fd < 0 then return false end
  end
  return true
end

--- Returns how long the next [`pump`] of `handles` may wait, in nanoseconds, -1 for no limit, or nil once `deadline`
--- has passed. When every exit wakes the wait, the limit is `deadline`, capped at REAP_NS in an adopting process.
--- When an exit must be polled, the limit is POLL_NS, or less as `deadline` nears.
---
--- A signal needs no bound: a wait that a signal can end watches the guards' wake pipe while a guard is open. A wait
--- that starts with no guard open is not ended by a guard another task opens later. Each wait checks the guards open
--- when it begins, and a guard opened meanwhile covers waits that come after it.
local function slice(deadline: integer?, handles: {Handle}): integer?
  local most = POLL_NS
  if exits_seen(handles) then most = if reaping.adopting == true then REAP_NS else -1 end end
  if deadline == nil then return most end
  local remaining = deadline - now()
  if remaining <= 0 then return nil end
  if most < 0 then return math.min(remaining, Poll.MOST_NS) end
  return math.min(most, remaining)
end

local function target(self: Handle): integer
  return if self.process_group then -self.pid else self.pid end
end

--- Returns the earlier of `deadline` (nil for none) and the child's own deadline, which applies only while the child
--- is unsettled.
local function sooner(deadline: integer?, self: Handle): integer?
  local own = self._deadline
  if own == nil or self._status ~= nil or (deadline ~= nil and deadline <= own) then
    return deadline
  end
  return own
end

--- Returns whether the child's own deadline has passed while it is unsettled. A wait that sees this ends the child.
local function overdue(self: Handle): boolean
  local deadline = self._deadline
  return deadline ~= nil and self._status == nil and now() >= deadline
end

--- In an adopting process, reaps every exited child. It stores an owned pid's status for its handle and discards
--- adopted orphans. A process that does not adopt reaps only by pid, handle by handle, and never touches a child it
--- does not own.
local function collect()
  if reaping.adopting ~= true then return end
  while true do
    local status, _ = raw.waitpid(-1, true)
    if status == nil or status.pid == 0 then return end
    if owned[status.pid] == true then reaped[status.pid] = status end
  end
end

--- Closes the handle's exit watch, once it has no more to say.
local function unwatch(self: Handle)
  local watch = self._exit_fd
  if watch >= 0 then
    self._exit_fd = -1
    -- Another task may be waiting on it, for this child among others.
    Poll.closing(watch)
    local _, _ = sys.close(watch)
  end
end

--- Files a status with its handle.
local function claim(self: Handle, status: raw_process.ChildStatus): raw_process.ChildStatus
  self._status = status
  reaped[self.pid] = nil
  owned[self.pid] = nil
  unwatch(self)
  return status
end

--- Forward declaration for starting and watching a child's relay, called by [`exited`] above.
local record Relays
end

--- [`sys.poll`] captured when this module loads. Checking an exit watch in [`exited`] is not a pump wait, so a test
--- that stubs [`sys.poll`] to fail a pump does not fail the reap that ends a child.
local look_now <const> = sys.poll

--- Returns the child's exit status once it has exited, waiting for it if `block` is true. Returns nil and nil while
--- the child runs, or nil and a [`Failure`] if its status cannot be queried.
local function exited(self: Handle, block?: boolean): raw_process.ChildStatus?, Failure?
  local _status = self._status
  if _status then return _status, nil end
  collect()
  local kept = reaped[self.pid]
  if kept ~= nil then return claim(self, kept), nil end
  local status, trouble = raw.waitpid(self.pid, block ~= true)
  if not status then
    -- A pid that cannot be waited for (ECHILD: reaped past this module)
    -- has a watch readable for good, which would end every wait at once.
    unwatch(self)
    return nil, Failure.of_words(trouble)
  end
  if status.pid == 0 and self._exit_fd >= 0 then
    -- A readable watch means the exit is underway. On Linux a pidfd becomes readable only once the child is a zombie,
    -- so the check above already found it. On Darwin, XNU posts NOTE_EXIT in proc_exit before marking the process a
    -- zombie, so the watch can become readable just before waitpid can reap it. Blocking here waits only for the rest
    -- of that exit instead of spinning, so a [`try_wait`] after the watch fires reports the exit.
    local polled, _ = look_now({ self._exit_fd }, { sys.POLLIN }, 0)
    if polled ~= nil and ((polled[1] or 0) & sys.POLLIN) ~= 0 then
      local waited, wait_trouble = raw.waitpid(self.pid, false)
      if waited == nil then
        unwatch(self)
        return nil, Failure.of_words(wait_trouble)
      end
      status = waited
    end
  end
  if status.pid == 0 then
    -- Still running: only now does a dead relay end the child, so a child that exited on its own is not reported as
    -- ended by its relay.
    if self._relay ~= nil then Relays.lost(self) end
    return nil, nil
  end
  return claim(self, status), nil
end

local function close_fd(fd: integer?)
  if fd ~= nil then
    Poll.closing(fd)
    local _, _ = sys.close(fd)
  end
end

--- Appends one chunk to a stream, dropping its oldest bytes past the
--- limit. Chunks are joined only when the kept size doubles, so a long
--- stream costs amortized linear time.
local function keep(self: Handle, stream: Pipe, data: string)
  local sink = stream.sink
  if sink ~= nil then
    if not sink:add(data) then stream.truncated = true end
    return
  end
  if stream.streamed then
    stream.tail = stream.tail + 1
    stream.queue[stream.tail] = data
    stream.size = stream.size + #data
    return
  end
  stream.chunks[#stream.chunks + 1] = data
  stream.size = stream.size + #data
  if stream.size > 2 * self._limit then
    local whole = table.concat(stream.chunks)
    stream.chunks = { whole:sub(-self._limit) }
    stream.size = self._limit
    stream.truncated = true
  end
end

local function text_of(self: Handle, stream: Pipe): string
  local whole = table.concat(stream.chunks)
  -- The Result holds the text now; the chunks would keep a second copy alive as long as the handle.
  stream.chunks = {}
  if #whole > self._limit then
    stream.truncated = true
    return whole:sub(-self._limit)
  end
  return whole
end

local function end_stream(stream: Pipe)
  local fd = stream.fd
  if fd ~= nil then
    close_fd(fd)
    stream.fd = nil
    local sink = stream.sink
    if sink ~= nil and not sink:close() then stream.truncated = true end
  end
end

--- Keep a source failure apart from a Reader's sticky cancellation:
--- another operation can discover it while that Reader stays cancelled.
local function fail_stream(stream: Pipe, trouble: string)
  if stream.streamed and stream.failure == nil then stream.failure = trouble end
  end_stream(stream)
end

local function end_input(self: Handle)
  close_fd(self._input_fd)
  self._input_fd = nil
end

--- Returns whether a wait here goes through [`Poll.run`]. That holds in a task that can yield and is not being
--- killed. It is false in a finalizer (such as a handle's [`__gc`]) and in a killed task's `<close>` handler, where
--- Poll.ready and Clock.sleep block the thread and a shield would raise.
local function through_run(): boolean
  local parks = Waits.parks
  return parks ~= nil and parks()
end

--- The role of a descriptor that [`pump`] waits on.
local enum Kind
  --- A captured or streamed output, to read.
  "output"
  --- The bytes of `input`, to write.
  "input"
  --- Room in the stdin stream for its waiting writer.
  "feed"
  --- The child's exit, which the caller reaps.
  "exit"
  --- A signal a guard caught, to drain.
  "wake"
end

--- One descriptor a [`pump`] waits on.
local record Entry
  fd: integer
  events: integer
  --- The child it belongs to; nil for a "wake".
  owner?: Handle
  kind: Kind
  --- The output an "output" reads.
  output?: Pipe
end

--- What a [`pump`] does about an [`Entry`] of one kind.
local record Service
  --- Returns whether the entry still refers to its original descriptor. In a run, another task may have closed it
  --- meanwhile ([`Poll.closing`]) and reused the descriptor number for another file.
  live: function(Entry): boolean
  --- Services it, once its descriptor has an event.
  ready: function(Entry)
  --- Gives up on an entry when the wait reports a bad descriptor. Ends it instead of spinning on it.
  broken: function(Entry, string)
end

local function nothing(_: Entry, _trouble?: string) end

local services: {Kind:Service} = {
  output = {
    live = function(e: Entry): boolean return assert(e.output).fd == e.fd end,
    ready = function(e: Entry)
      local stream, owner = assert(e.output), assert(e.owner)
      -- A streamed output takes no more than its limit leaves room for.
      local want = CHUNK
      if stream.streamed and owner._limit - stream.size < want then
        want = owner._limit - stream.size
      end
      -- Another task's pump filled it since this one began to wait; a read of no bytes would look like its end.
      if want <= 0 then return end
      -- `live` held the entry to an open descriptor.
      local fd = stream.fd
      if fd == nil then return end
      local data, trouble, errno = sys.read(fd, want)
      if data == nil then
        if errno ~= sys.EAGAIN and errno ~= sys.EINTR then fail_stream(stream, trouble) end
      elseif data == "" then
        end_stream(stream)
      else
        keep(owner, stream, data)
        -- Every pump of a child watches all its streams. Another task reading a streamed output may be waiting on
        -- this descriptor for the bytes this read took. Wake it to find them queued, because the descriptor will not
        -- wake it again.
        -- One that waits for the child learns so when what is held for a volume's file is due.
        if stream.streamed or stream.sink ~= nil then Poll.answer(fd, sys.POLLIN) end
      end
    end,
    broken = function(e: Entry, trouble: string) fail_stream(assert(e.output), trouble) end,
  },
  input = {
    live = function(e: Entry): boolean return assert(e.owner)._input_fd == e.fd end,
    ready = function(e: Entry)
      local h = assert(e.owner)
      local offset, input = assert(h._input_at), assert(h._input)
      local written, _, errno = sys.write(assert(h._input_fd), input, offset + 1, CHUNK)
      if written ~= nil then
        local at = offset + written
        h._input_at = at
        if at >= #input then end_input(h) end
      elseif errno ~= sys.EAGAIN and errno ~= sys.EINTR then
        -- EPIPE included: a child that stopped reading has said so.
        end_input(h)
      end
    end,
    broken = function(e: Entry, _trouble: string) end_input(assert(e.owner)) end,
  },
  feed = {
    live = function(e: Entry): boolean return assert(e.owner)._feed_fd == e.fd end,
    ready = nothing,
    broken = nothing,
  },
  exit = {
    live = function(e: Entry): boolean return assert(e.owner)._exit_fd == e.fd end,
    ready = nothing,
    broken = nothing,
  },
  wake = {
    live = function(e: Entry): boolean return raw.child_signal_fd() == e.fd end,
    ready = function(e: Entry) Innermost.drain_wake(e.fd) end,
    broken = nothing,
  },
}

--- Returns the entries that a [`pump`] of `handles` waits on: each handle's open outputs (skipping any streamed
--- output holding `_limit` unread bytes), its pending input, and its exit until the child is reaped. When `feeding`
--- is given, also watches for room in that handle's stdin stream.
local function watching(handles: {Handle}, feeding?: Handle): mut {Entry}
  local entries: mut {Entry} = {}
  local feed_fd = if feeding ~= nil then feeding._feed_fd else nil end
  if feed_fd ~= nil then
    entries[1] = { fd = feed_fd, events = sys.POLLOUT, owner = feeding, kind = "feed" }
  end
  for _, h in ipairs(handles) do
    for _, stream in ipairs(h._streams or {}) do
      local stream_fd = stream.fd
      if stream_fd ~= nil and (not stream.streamed or stream.size < h._limit) then
        entries[#entries + 1] = { fd = stream_fd, events = sys.POLLIN, owner = h,
          kind = "output", output = stream }
      end
    end
    local _input_fd = h._input_fd
    if _input_fd ~= nil then
      entries[#entries + 1] = { fd = _input_fd, events = sys.POLLOUT, owner = h, kind = "input" }
    end
    if h._status == nil and h._exit_fd >= 0 then
      entries[#entries + 1] = { fd = h._exit_fd, events = sys.POLLIN, owner = h, kind = "exit" }
    end
    local relay = h._relay
    if relay ~= nil and relay._status == nil and relay._exit_fd >= 0 then
      entries[#entries + 1] = { fd = relay._exit_fd, events = sys.POLLIN, owner = relay, kind = "exit" }
    end
  end
  return entries
end

--- What a shielded [`Clock.sleep`] returned, which a shield hands back to
--- [`pump`] in a table.
local record Delayed
  mut cancelled?: Failure
end

--- What a shielded [`Poll.ready`] returned, as [`Delayed`] does.
local record Readied
  mut answers?: {integer}
  mut why?: Failure
end

--- Services `entries` once: waits up to `timeout_ns` (-1 for no limit) for any entry to become ready, then reads
--- available data and writes what fits. Returns whether anything moved, and any [`Failure`] that ended the wait early
--- (such as a cancel). A "feed" entry only ends the wait; its writer does the writing. With `signalled`, a signal
--- caught by an open guard also ends the wait and drains the guards' wake pipe so the caller can read the guard.
--- Writes what is held for a file of a volume once that is due, and waits no longer than until then.
---
--- In a [`Poll.run`] task, the wait yields to the run so other tasks can execute. Once the task is cancelled, a
--- `cancellable` pump returns false and a Failure of kind "cancelled" at once. Any other pump waits shielded from
--- cancellation ([`Poll.shielded`]), because the cleanup it serves (ending a child or emptying its pipes) must
--- finish.
local function pump(entries: mut {Entry}, timeout_ns: integer,
                    cancellable?: boolean, signalled?: boolean): boolean, Failure?
  for _, e in ipairs(entries) do
    local stream = e.output
    local sink = if stream ~= nil then stream.sink else nil end
    local due = if sink ~= nil then sink.due else nil end
    if stream ~= nil and sink ~= nil and due ~= nil then
      local left = due - now()
      if left <= 0 then
        if not sink:flush() then stream.truncated = true end
      elseif timeout_ns < 0 or left < timeout_ns then
        timeout_ns = left
      end
    end
  end
  -- Clock.sleep and Poll.ready yield through the run inside a task, and block the thread everywhere else (outside a
  -- run, or in a killed task's `<close>` handler). One call serves both; only a wait through the run needs shielding
  -- from cancellation.
  --
  -- A wait that never yields, such as one with a zero timeout, does not go through the run: it checks and returns.
  local in_run = timeout_ns ~= 0 and through_run()
  -- Drain the wake pipe only in a run wait or outside any task. A thread-blocking wait inside a task would consume
  -- the wake before the run could deliver it to a task waiting on `g:wait`.
  if signalled == true and Innermost.active() ~= nil and (in_run or not Poll.in_task()) then
    table.insert(entries, { fd = raw.child_signal_fd(), events = sys.POLLIN, kind = "wake" })
  end
  local fds: mut {integer} = {}
  local events: mut {integer} = {}
  for _, e in ipairs(entries) do
    fds[#fds + 1], events[#events + 1] = e.fd, e.events
  end
  if #fds == 0 then
    -- Nothing here could end a wait with no limit: it waits a slice.
    if timeout_ns < 0 then timeout_ns = POLL_NS end
    if timeout_ns == 0 then return false, nil end
    local waited: Delayed = {}
    local function pause()
      local _, why = Clock.sleep(timeout_ns)
      if why ~= nil then waited.cancelled = why end
    end
    if in_run and cancellable ~= true then Poll.shielded(pause) else pause() end
    return false, waited.cancelled
  end
  local revents: {integer}? = nil
  local trouble = ""
  if timeout_ns == 0 then
    local polled, why = sys.poll(fds, events, 0)
    if polled == nil then trouble = why else revents = polled end
  else
    local looked: Readied = {}
    local function look()
      local answers, why = Poll.ready(fds, events, if timeout_ns >= 0 then timeout_ns else nil end)
      looked.answers = answers
      if why ~= nil then looked.why = why end
    end
    if in_run and cancellable ~= true then Poll.shielded(look) else look() end
    local answers = looked.answers
    if answers == nil then
      local why = looked.why
      -- A wait that ran out of time found nothing: no stream moved.
      if why == nil or why.kind == "timeout" then return false, nil end
      -- Outside a run wait, the poll itself failed: mark every live stream broken with its message.
      if not in_run and why.kind ~= "cancelled" then
        trouble = why.message
      else
        return false, why
      end
    else
      revents = answers
    end
  end
  if revents == nil then
    for _, e in ipairs(entries) do
      local service = services[e.kind]!
      if service.live(e) then service.broken(e, trouble) end
    end
    return true, nil
  end
  local moved = false
  for i, happened in ipairs(revents) do
    local e = entries[i]!
    local service = services[e.kind]!
    if happened ~= 0 and service.live(e) then
      moved = true
      service.ready(e)
    end
  end
  return moved, nil
end

--- Waits until the child's process group has no members left, collecting any orphans this process adopted from it
--- meanwhile. Returns false if the group did not empty before `until_ns`.
local function group_gone(self: Handle, until_ns: integer): boolean
  while true do
    local alive, _, errno = sys.kill(-self.pid, 0)
    if not alive and errno == sys.ESRCH then return true end
    if now() >= until_ns then return false end
    collect()
    local _, _ = pump(watching({ self }), POLL_NS)
  end
end

--- Removes the temporary directory that a policy's `tmp` created for the child. [`Fs.remove_tree`] walks by
--- descriptor and follows no links. That matters because a surviving descendant (one with the `fork` promise that
--- left its group) can swap a subdirectory for a link to a host directory during the walk; a walk by path would
--- delete through it.
-- Removal fails if the child made a directory unreadable (its `fattr` promise lets it chmod), or if a surviving
-- descendant keeps filling it. The Result reports this in `remains`.
local function remove_tmp(self: Handle): string
  local uncopy = self._uncopy
  self._uncopy = nil
  if uncopy ~= nil then
    local gone, trouble = uncopy()
    if not gone then return "child: the copy of the program was not removed: " .. trouble end
  end
  local dir = self._tmp
  if dir == nil then return "" end
  self._tmp = nil
  local above = self._tmp_above
  self._tmp_above = nil
  local removed, why = Hold.remove_tmp(dir, above)
  if not removed then
    return "child: the policy's tmp " .. dir .. " was not removed: " .. tostring(why)
  end
  return ""
end

--- Ends the child with SIGKILL, along with its group and cgroup if it has them.
local function kill_whole(self: Handle)
  local _, _ = sys.kill(target(self), sys.SIGKILL)
  local cgroup = self._cgroup
  if cgroup ~= nil then require("cosmic.child.cgroup").kill(cgroup) end
end

--- Ends every process left in the child's cgroup and removes the cgroup. Returns "" if there is no cgroup or once it
--- is removed, or the reason it remains.
local function end_cgroup(self: Handle): string
  local path = self._cgroup
  if path == nil then return "" end
  local Cgroups = require("cosmic.child.cgroup")
  Cgroups.kill(path)
  local until_ns = now() + KILLED_NS
  while true do
    local why = Cgroups.remove(path)
    if why == "" then
      -- Only now: this waits, and another task that settles the handle
      -- meanwhile must wait for the end as well.
      self._cgroup = nil
      return ""
    end
    if now() >= until_ns then return "child: the cgroup " .. path .. " was not removed: " .. why end
    collect()
    local _, _ = pump(watching({ self }), POLL_NS)
  end
end

--- Ends the child of `self` if its relay has died, sending SIGKILL once to the child and its group. The relay is the
--- child's only way out. [`exited`], which every check on a child goes through, calls this.
function Relays.lost(self: Handle)
  local relay = self._relay
  if relay == nil or self._relay_gone then return end
  local status, _ = exited(relay)
  if status == nil then return end
  self._relay_gone = true
  -- A wait on the program also watches the relay's exit ([`watching`]), so the program ends as soon as its relay dies
  -- while anything waits on it. Between waits, the program runs with no way out except the relay's port. This process
  -- holds that port until the program settles ([`end_relay`] closes the handover), so no other process can listen
  -- there in the meantime.
  local _, _ = sys.kill(target(self), sys.SIGKILL)
end

--- Ends the relay of `self` once its program is gone. Closing its standard input tells it to exit. If it still runs
--- after a second, it is ended.
local function end_relay(self: Handle)
  local relay = self._relay
  self._relay = nil
  if relay ~= nil then
    local feed = relay.stdin_stream
    if feed ~= nil then local _, _ = feed:close() end
    local _, _ = relay:wait(RELAY_STOP_NS)
    local _, _ = relay:close()
    local _handover = relay._handover
    if _handover ~= nil then _handover.close() end
  end
end

--- Ends what is left of the child, settles it and returns its Result. If the child is still running, this sends
--- SIGTERM to the child and its group, then SIGKILL after its grace period ([`Options.grace_ns`]), and marks the
--- Result `timed_out`. Any group members left after the leader exits are ended the same way. Remaining pipe data is
--- then drained, and all of its own descriptors are closed. Returns nil and a Failure if the child cannot be
--- signalled or does not exit after SIGKILL. Group members still alive after SIGKILL, or a policy `tmp` that could
--- not be removed, are not failures. The Result reports them in `remains`.
---
--- In a task, waits run shielded so cancelling the task does not stop cleanup. In a `<close>` handler of a task being
--- killed, or in a finalizer, waits cannot yield. They block the thread in [`sys.poll`] instead so cleanup still
--- finishes.
local function end_child(self: Handle): (Result) | (nil, Failure)
  local _result = self._result
  if _result ~= nil then return _result end
  local status, trouble = exited(self)
  if trouble ~= nil then return nil, trouble end
  local timed_out, killed = status == nil, false
  if timed_out then
    local sent, kill_why, errno = sys.kill(target(self), sys.SIGTERM)
    -- ESRCH on an unreaped child means it is already exiting. Darwin returns ESRCH from the start of exit until the
    -- process becomes a zombie, before waitpid can reap it, so the wait below reaps it. A child reaped outside this
    -- module fails that wait with ECHILD instead.
    if not sent and errno ~= sys.ESRCH then
      -- The child may have exited between the last look and this signal.
      local gone, _ = exited(self)
      if gone == nil then return nil, Failure.of_errno(errno, kill_why) end
    end
    local deadline = now() + self._grace
    while true do
      local gone, gone_trouble = exited(self)
      if gone ~= nil then break end
      if gone_trouble ~= nil then return nil, gone_trouble end
      local left = slice(deadline, { self })
      if left ~= nil then
        local _, _ = pump(watching({ self }), left)
      elseif killed then
        return refuse("the child was not reaped after SIGKILL")
      else
        -- Only a child that ignored TERM gets here; the group's
        -- stragglers, if the leader honored it, are ended below.
        kill_whole(self)
        killed, deadline = true, now() + KILLED_NS
      end
    end
  end
  local cleared = true
  if self.process_group then
    local alive, _, errno = sys.kill(-self.pid, 0)
    cleared = not alive and errno == sys.ESRCH
    if not cleared and not killed then
      local _, _ = sys.kill(-self.pid, sys.SIGTERM)
      cleared = group_gone(self, now() + self._grace)
    end
    if not cleared then
      kill_whole(self)
      cleared = group_gone(self, now() + STRAYS_NS)
    end
  end
  local cgroup_trouble = end_cgroup(self)
  -- The program's way out is of no use once its group is gone.
  end_relay(self)
  local self__result = self._result
  -- Clearing the group yields in a task, so another task may settle this handle meanwhile. If it did, return its
  -- Result.
  if self__result ~= nil then return self__result end
  local final = assert(self._status)
  end_input(self)
  close_fd(self._feed_fd)
  self._feed_fd = nil
  local captured: mut {integer:string} = {}
  local truncated = false
  local streams = self._streams
  if streams then
    -- Drain anything still buffered in the pipes now. A writer that escaped the group can keep a pipe open, so stop
    -- at the first round that finds nothing rather than waiting for end of file. A streamed output stays open, no
    -- fuller than its limit. Its reader keeps reading from the pipe and ends it (see [`pipe_reader`]).
    while true do
      local moved, _ = pump(watching({ self }), 0)
      if not moved then break end
    end
    for _, stream in ipairs(streams) do
      if not stream.streamed then
        end_stream(stream)
        if stream.sink == nil then captured[stream.child_fd] = text_of(self, stream) end
        if stream.truncated then truncated = true end
      end
    end
  end
  local remains: mut {string} = {}
  if not cleared then
    remains[#remains + 1] = "child: process group " .. tostring(self.pid) .. " still has members after SIGKILL"
  end
  if cgroup_trouble ~= "" then remains[#remains + 1] = cgroup_trouble end
  local tmp_trouble = remove_tmp(self)
  if tmp_trouble ~= "" then remains[#remains + 1] = tmp_trouble end
  local trust = self._trust
  if trust ~= nil then
    self._trust = nil
    local removed, why = Fs.remove_tree(trust)
    if not removed then
      remains[#remains + 1] = "child: the certificates in " .. trust .. " were not removed: " .. tostring(why)
    end
  end
  local r: Result = {
    code = if final.code >= 0 then final.code else nil end,
    signal = if final.signal >= 0 then final.signal else nil end,
    ok = final.code == 0 and not timed_out,
    timed_out = timed_out,
    stdout = if streams then captured[1] else nil end,
    stderr = if streams then captured[2] else nil end,
    captured = captured,
    truncated = truncated,
    remains = if #remains > 0 then table.concat(remains, "; ") else nil end,
    relay_died = if self._relay_gone then true else nil end,
  }
  self._result, self._closed = r, true
  return r
end

local closed_reader <const> = "the reader is closed"
local closed_writer <const> = "the writer is closed"
local EXITED <const> = "the child has exited"

--- Returns why a stream's wait must stop, beyond its own data: the open guard caught a signal, or checking the child
--- failed. Returns nil for neither.
local function interrupted(self: Handle): Failure?
  local active = Innermost.active(self._past_guard)
  if active ~= nil then
    local cancelled = active:cancelled()
    if cancelled ~= 0 then return cancelled_by(cancelled) end
  end
  local _, trouble = exited(self)
  return trouble
end

--- One read or drain owns its queues even while a sink or pipe wait yields.
local class Consumption
  pipes: {Pipe}
  mut discard: boolean
  mut reason?: string

  function __close(self)
    for _, pipe in ipairs(self.pipes) do
      if self.discard then
        if pipe.failure == nil then pipe.failure = self.reason end
        end_stream(pipe)
        pipe.chunks, pipe.queue, pipe.head, pipe.tail, pipe.size = {}, {}, 1, 0, 0
      end
      pipe.consuming = false
    end
  end
end

local function consume(pipes: {Pipe}): Consumption
  for _, pipe in ipairs(pipes) do
    if pipe.consuming then error("child: output is already being consumed", 3) end
  end
  local owner: Consumption = { pipes = pipes, discard = false, reason = "child: output sink did not complete" }
  for _, pipe in ipairs(pipes) do
    pipe.consuming = true
  end
  return owner
end

--- Takes only the queued prefix requested, shared by Reader and drain.
local function take_chunk(pipe: Pipe, want: integer): string
  local chunk = pipe.queue[pipe.head]!
  if #chunk <= want then
    pipe.queue[pipe.head] = nil
    pipe.head = pipe.head + 1
    pipe.size = pipe.size - #chunk
    return chunk
  end
  pipe.queue[pipe.head] = chunk:sub(want + 1)
  pipe.size = pipe.size - want
  return chunk:sub(1, want)
end

-- A handle, a streamed pipe's Reader, and its Writer are each a single table with state in fields and methods shared
-- on the class table, with no per-instance closures. Each Reader or Writer is its own class ([`PipeReader`],
-- [`FeedWriter`]) implementing its interface. See the note in cosmic/stream.tl for why Teal limits how this is
-- written.

local function waiting_read(self: PipeReader, max_bytes?: integer): (string | false) | (nil, Failure)
  local child, pipe = self.child, self.pipe
  local _ownership <close> = self.owner
  pipe.consuming = true
  while pipe.size == 0 do
    local failure = pipe.failure
    if failure ~= nil then
      local failed = Failure.of_words(failure)
      self.failed = failed
      return nil, failed
    end
    if pipe.fd == nil then return false end
    local why = interrupted(child)
    if why ~= nil then
      self.failed = why
      return nil, why
    end
    if child._status ~= nil then
      -- The child is gone, so everything it wrote is already in the pipe. If a round finds nothing ready, only an
      -- escaped descendant holds the pipe open, and this read does not wait for it.
      local _, _ = pump(watching({ child }), 0)
      if pipe.size == 0 and pipe.fd ~= nil then
        pipe.reader_closed = true
        end_stream(pipe)
      end
    elseif overdue(child) then
      -- Ended as a wait would end it; its pipe is read on from there.
      local ended, trouble = end_child(child)
      if ended == nil and child._status == nil then
        self.failed = trouble
        return nil, trouble
      end
    else
      local left = slice(sooner(nil, child), { child })
      if left ~= nil then
        local _, cancelled = pump(watching({ child }), left, true, true)
        -- Not kept as `failed`: the task's end, not the stream's.
        if cancelled ~= nil then return nil, cancelled end
      end
    end
  end
  return take_chunk(pipe, max_bytes or CHUNK)
end

--- The Reader of a child's streamed output: it takes what `pump` queued,
--- pumping every stream of the child while it waits.
local class PipeReader is Stream.Reader
  child: Handle
  pipe: Pipe
  mut closed: boolean
  --- The failure that ended a wait the child could not continue, or nil until one occurs. Every later read returns
  --- it.
  mut failed?: Failure
  --- Holds the pipe while a read waits; one per Reader, so a read costs no
  --- allocation.
  owner: Consumption

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes < 1 then
      error("child: read's max_bytes must be positive", 2)
    end
    local pipe = self.pipe
    if pipe.consuming then error("child: output is already being consumed", 2) end
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    if self.closed then return refuse(closed_reader) end
    if pipe.size ~= 0 then return take_chunk(pipe, max_bytes or CHUNK) end
    return waiting_read(self, max_bytes)
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    local pipe = self.pipe
    pipe.reader_closed = true
    -- The child's next write to it fails, as it would into `head`.
    end_stream(pipe)
    pipe.chunks, pipe.queue, pipe.head, pipe.tail, pipe.size = {}, {}, 1, 0, 0
    return true
  end
end

--- Returns the Reader for `self`'s streamed output at `index`.
local function pipe_reader(self: Handle, index: integer): Stream.Reader
  local pipe = assert(assert(self._streams)[index], "child: no stream at that index")
  local owner: Consumption = { pipes = { pipe }, discard = false, reason = nil }
  local r: PipeReader = { child = self, pipe = pipe, closed = false, failed = nil, owner = owner, skip = nil }
  return r
end

--- Tracks one write to a child's stdin at a time for its Writer. If a write raises or its task is killed after
--- writing part of the data, the stream ends, just as after a partial write failure.
local class FeedTurn
  into: Stream.FdWriter
  mut busy: boolean
  --- What `into` had written when the write in progress began, or once it
  --- was written whole.
  mut before: integer
  --- The failure from a partial write. No later write is allowed after a partial write.
  mut failed?: Failure

  function __close(self)
    self.busy = false
    if self.failed == nil and self.into:written() > self.before then
      self.failed = Failure.new("child: a write to stdin was ended part way")
    end
  end
end

--- The Writer for a child's stdin stream, built on [`Stream.to_fd`] over the pipe. While waiting for pipe space, it
--- pumps the child's outputs so a child blocked on output does not stall the write.
local class FeedWriter is Stream.Writer
  child: Handle
  --- The pipe's descriptor when this Writer was created, used to detect if the handle has closed it.
  fd: integer
  mut closed: boolean
  --- Created after the Writer, because its wait-for-room callback reads `closed`.
  mut turn?: FeedTurn

  function write(self, data: string): (true) | (nil, Failure)
    local turn = assert(self.turn)
    if turn.busy then error("child: stdin is already being written", 2) end
    if self.closed then return refuse(closed_writer) end
    -- Only a settled child's stdin is closed from under its writer.
    if self.child._feed_fd ~= self.fd then return refuse(EXITED) end
    local failed = turn.failed
    if failed ~= nil then return nil, failed end
    turn.busy, turn.before = true, turn.into:written()
    local _turn <close> = turn
    local ok, why = turn.into:write(data)
    if not ok then
      if turn.into:written() > turn.before then turn.failed = why end
      return nil, why
    end
    turn.before = turn.into:written()
    return true
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    local child, fd = self.child, self.fd
    if child._feed_fd == nil then return true end
    child._feed_fd = nil
    Poll.closing(fd)
    local ok, trouble, errno = sys.close(fd)
    if not ok then return nil, Failure.of_errno(errno, trouble) end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end
end

local function feed_writer(self: Handle, fd: integer): Stream.Writer
  local w: FeedWriter = { child = self, fd = fd, closed = false, turn = nil }
  -- A closure, because [`Stream.FdOptions.wait`] is called without a Writer.
  local function room(_fd: integer, _events: integer, _left: integer?): (true) | (nil, Failure)
    local why = interrupted(self)
    if why == nil and overdue(self) then
      local _, trouble = end_child(self)
      why = trouble
    end
    if why ~= nil then return nil, why end
    if self._status ~= nil then return refuse(EXITED) end
    local left = slice(sooner(nil, self), { self })
    if left ~= nil then
      local _, cancelled = pump(watching({ self }, self), left, true, true)
      if cancelled ~= nil then return nil, cancelled end
    end
    -- Another task may have closed the descriptor meanwhile, through this writer's close or a settle, and its number
    -- may now belong to another file.
    if self._feed_fd ~= fd then return refuse(if w.closed then closed_writer else EXITED end) end
    return true
  end
  local into = Stream.to_fd(fd, { nonblocking = true, wait = room })
  w.turn = { into = into, busy = false, before = 0, failed = nil }
  return w
end

--- Closes every streamed output a settle left open for its reader,
--- which then reads what is queued and ends.
local function end_streamed(self: Handle)
  local _streams = self._streams
  if not _streams then return end
  for _, stream in ipairs(_streams) do
    if stream.streamed then end_stream(stream) end
  end
end

--- Calls [`end_child`] safely so a raise during cleanup (such as a failed allocation or wait) leaves no process
--- behind. On a raise, this sends SIGKILL to the child and its group, then reaps the child while holding the thread
--- so it does not yield through what raised. A later `close` or collection settles the Result, and the failure is
--- returned as the reason.
local function end_or_kill(self: Handle): (Result) | (nil, Failure)
  local ok, r, why = pcall(function(): Result?, Failure?
    local ended, trouble = end_child(self)
    return ended, trouble
  end)
  if ok then
    if r ~= nil then return r end
    return nil, why or Failure.new("child: the child could not be ended")
  end
  kill_whole(self)
  for _ = 1, 100 do
    local status, _ = exited(self)
    if status ~= nil then break end
    local _, _ = sys.nanosleep(POLL_NS)
  end
  return nil, Failure.new(tostring(r))
end

local function drain(self: Handle, opts: DrainOptions): DrainResult
  if type(opts) ~= "table" or math.type(opts.timeout_ns) ~= "integer" or
      math.type(opts.max_bytes) ~= "integer" or opts.max_bytes < 1 then
    error("child: drain requires integer timeout_ns and positive max_bytes", 3)
  end
  Poll.checked_ns(opts.timeout_ns, "child", "timeout_ns", 3)
  local timeout_ns, max_bytes = opts.timeout_ns, opts.max_bytes
  local pipes: mut {Pipe} = {}
  local sinks: mut {Stream.Writer} = {}
  local stdout, stderr = false, false
  for _, pipe in ipairs(self._streams or {}) do
    if pipe.streamed then
      local sink = if pipe.child_fd == 1 then opts.stdout else opts.stderr end
      if sink == nil then error("child: drain requires a sink for each streamed output", 3) end
      if pipe.child_fd == 1 then stdout = true else stderr = true end
      pipes[#pipes + 1], sinks[#sinks + 1] = pipe, sink
    end
  end
  if #pipes == 0 or (opts.stdout ~= nil and not stdout) or (opts.stderr ~= nil and not stderr) then
    error("child: drain sinks must name streamed outputs", 3)
  end
  local owner <close> = consume(pipes)
  local bytes = 0
  local guard = Innermost.active(self._past_guard)
  local stamp: mut {integer} = {}
  local deadline = now() + timeout_ns
  local function result(kind: DrainKind, reason?: string): DrainResult
    return { kind = kind, bytes = bytes, reason = reason or "" }
  end
  local function control(): DrainResult?
    if self._explicit_close then return result("failed", "child: the handle is closed") end
    for _, pipe in ipairs(pipes) do
      if pipe.reader_closed then return result("failed", "child: " .. closed_reader) end
    end
    if guard ~= nil then
      if guard.state.closed then return result("failed", "child: the guard is closed") end
      local signal = guard:cancelled()
      if (stamp[1] == nil and guard.state.fresh ~= 0) or (stamp[1] ~= nil and guard.state.read ~= stamp[1]) then
        return result("interrupted", cancelled_by(signal).message)
      end
      if stamp[1] == nil then stamp[1] = guard.state.read end
    end
    return nil
  end
  local function complete(): DrainResult?
    local eof = true
    for _, pipe in ipairs(pipes) do
      local failure = pipe.failure
      if pipe.size == 0 and failure ~= nil then return result("failed", failure) end
      if pipe.fd ~= nil or pipe.size ~= 0 then eof = false end
    end
    if eof then return result("eof") end
    if bytes == max_bytes then return result("limit") end
    return nil
  end
  local stopped = control() or complete()
  if stopped ~= nil then return stopped end
  if timeout_ns == 0 then
    local _, _ = pump(watching({ self }), 0, true, guard ~= nil)
  end
  while true do
    stopped = control() or complete()
    if stopped ~= nil then return stopped end
    if timeout_ns ~= 0 and now() >= deadline then return result("timeout") end
    local moved = false
    local first = self._drain_next
    for offset = 0, #pipes - 1 do
      local index = (first + offset - 1) % #pipes + 1
      stopped = control() or complete()
      if stopped ~= nil then return stopped end
      if timeout_ns ~= 0 and now() >= deadline then return result("timeout") end
      local pipe = pipes[index]!
      if pipe.size ~= 0 then
        local chunk = take_chunk(pipe, math.min(CHUNK, max_bytes - bytes))
        bytes = bytes + #chunk
        self._drain_next = index % #pipes + 1
        owner.discard = true
        local ok, why = sinks[index]!:write(chunk)
        if not ok then
          local text = tostring(why)
          owner.reason = text
          return result("failed", text)
        end
        owner.discard = false
        moved = true
      end
    end
    stopped = control() or complete()
    if stopped ~= nil then return stopped end
    if timeout_ns == 0 then return result("timeout") end
    if not moved then
      local _, why = exited(self)
      if why ~= nil then return result("failed", why.message) end
      local left = slice(deadline, { self })
      if left == nil then return result("timeout") end
      local _, cancelled = pump(watching({ self }), left, true, guard ~= nil)
      stopped = control()
      if stopped ~= nil then return stopped end
      if cancelled ~= nil then return result("failed", cancelled.message) end
    end
  end
end

--- An explicit close ends a drain even while group cleanup is waiting.
local function closing_outputs(self: Handle)
  self._explicit_close = true
  for _, pipe in ipairs(self._streams or {}) do
    local fd = pipe.fd
    if pipe.streamed and fd ~= nil then Poll.closing(fd) end
  end
end

--- A child this module started and owns until it settles; see [`Child.start`]. A `<close>` variable holding it ends
--- the child, as `close` does, but reports no trouble. A handle dropped unclosed is ended when it is collected.
local class Handle
  --- The child's process id.
  pid: integer
  --- Whether the child leads a process group of its own that this
  --- handle owns ([`Options.process_group`]).
  process_group: boolean
  --- Readers of stdout and stderr, when configured as "stream". Each reads until the child's end of the pipe closes,
  --- or until the child has exited and nothing more is waiting. A descendant that escaped the group and still holds
  --- the pipe cannot block a read. A wait leaves them open to read on. Calling `close` ends them once what is queued
  --- is read. While the innermost open guard has caught a signal, a read or write fails with "child: cancelled by
  --- signal N", as a wait does, but not with [`Options.past_guard`]. A read or write that waits past the child's [`Options.timeout_ns`] ends the child as
  --- an expired `wait` does. A read then returns what is left, and a write fails. A read or raw poll failure is
  --- returned after any bytes already queued, and remains the reader's failure on later reads.
  mut stdout_stream: Stream.Reader?
  --- See `stdout_stream`.
  mut stderr_stream: Stream.Reader?
  --- A Writer to stdin when configured as "stream", using [`Stream.to_fd`] over the pipe. Each write goes out whole,
  --- and no write succeeds after a partial write fails. Calling `close` (or `abort`) closes the child's stdin so the
  --- child reads end of file. A write fails once the child closes its stdin, once it exits with nothing else holding
  --- stdin open, or after a wait. A write waits as long as needed for the child to read it. If the child stops
  --- reading until its streamed stdout is read, and stdout sits unread at `capture_limit`, the write waits forever.
  --- Read the outputs while writing input, or set a timeout on the child.
  mut stdin_stream: Stream.Writer?
  --- Under a Landlock policy, maps each grant name that resolved elsewhere when opened (through a link, `..`, or a
  --- doubled slash) to the path the grant's rule applies to. This records the exact resolution that made the rule.
  --- Empty if every grant resolved to its given name. Nil when no grants apply (no policy, `nest`, or macOS).
  resolved: {string:string}?
  mut _feed_fd: integer?
  --- A descriptor that becomes readable once the child exits (`exit_watch`), until its status is claimed. Uses -1
  --- when absent so assigning it does not add a new table field, which could fail to allocate while holding the
  --- descriptor.
  mut _exit_fd: integer
  mut _result?: Result
  mut _status?: raw_process.ChildStatus
  mut _closed: boolean
  mut _explicit_close: boolean
  mut _drain_next: integer
  mut _streams?: {Pipe}
  mut _input_fd: integer?
  mut _input?: string
  mut _input_at?: integer
  _limit: integer
  --- When the child's own `timeout_ns` passes, on the monotonic clock;
  --- nil for none ([`Options.timeout_ns`]).
  mut _deadline: integer?
  --- How long SIGTERM is given before SIGKILL ([`Options.grace_ns`]).
  _grace: integer
  --- The temporary directory a policy's `tmp` made for the child, removed
  --- once the child is settled; nil for none.
  mut _tmp: string?
  --- What removes the copy of the child's program, which lies in a volume; nil for none.
  mut _uncopy: (function(): (true) | (nil, string))?
  --- The descriptor [`Hold.remove_tmp`] takes with it, or nil.
  mut _tmp_above: integer?
  --- The directory of the certificates the program is to trust, removed once
  --- the child is settled ([`internal.cosmic.relay_start`]'s `secured`); nil
  --- for none.
  mut _trust: string?
  --- The directory of the cgroup the child was started in, ended and removed once the child settles; nil for none.
  mut _cgroup: string?
  --- The network relay child that serves a policy's `connect`, or nil if none or once ended. Settling closes the
  --- relay's standard input and ends it if it still runs.
  mut _relay?: Handle
  --- Whether the relay died while the child ran, ending the child because its relay was gone.
  mut _relay_gone: boolean
  --- The handover passed by the relay's starter on a relay's own handle, closed with the handle; nil for any other
  --- handle.
  mut _handover?: RelayConfig.Handover
  --- The Seatbelt profile and parameters the child started under on macOS, or nil if no profile applies.
  mut _seatbelt?: raw_process.Seatbelt

  --- Whether a signal that a guard caught ends no wait for it ([`Options.past_guard`]).
  mut _past_guard: boolean

  --- Waits for the child to exit and returns its Result. If `timeout_ns` or the child's [`Options.timeout_ns`]
  --- expires first, a running child and its group are ended with SIGTERM, a grace period, then SIGKILL, and the
  --- Result sets `timed_out`. By contrast, [`Child.wait_any`]'s timeout leaves every child running. While a
  --- [`Signal.guard`] is open, and without [`Options.past_guard`], a caught SIGHUP, SIGINT or SIGTERM ends the wait, timed or not. A running child is
  --- ended, and `wait` returns nil and a [`Failure`] of kind "cancelled" ("child: cancelled by signal N"). The guard
  --- keeps the signal, and a later wait returns the ended child's Result. In a cancelled [`Poll.run`] task, `wait`
  --- returns nil and a Failure of kind "cancelled", and leaves the child running. A `timeout_ns` below 0 or past
  --- [`Poll.MOST_NS`] raises.
  function wait(self, timeout_ns?: integer): (Result) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "child", "timeout_ns", 2)
    local _result = self._result
    if _result then return _result end
    if timeout_ns == nil and self._deadline == nil and Innermost.active(self._past_guard) == nil and not self._streams and
        not self._input_fd and self._relay == nil and not through_run() then
      local status, trouble = exited(self, true)
      if status == nil then
        return nil, trouble or Failure.new("child: the wait for the child's exit found none")
      end
      return end_child(self)
    end
    local deadline = sooner(Clock.deadline(timeout_ns), self)
    -- Services the child's pipes until it exits, `deadline` passes (nil)
    -- or the wait cannot go on: a signal the innermost open guard
    -- caught, a task cancelled, a child that cannot be asked about.
    local why: Failure? = nil
    while true do
      local status, trouble = exited(self)
      if status ~= nil then return end_child(self) end
      why = trouble
      if why ~= nil then break end
      local active = Innermost.active(self._past_guard)
      if active ~= nil and active:cancelled() ~= 0 then
        why = cancelled_by(active:cancelled())
        break
      end
      local left = slice(deadline, { self })
      if left == nil then break end
      local _, stopped = pump(watching({ self }), left, true, true)
      if stopped ~= nil then
        why = stopped
        break
      end
    end
    local active = Innermost.active(self._past_guard)
    local cancelled = if active ~= nil then active:cancelled() else 0 end
    if cancelled ~= 0 then
      -- A wait the guard's signal ended leaves no child running. The
      -- signal may have landed after the deadline, so say so here.
      local stopped = why or cancelled_by(cancelled)
      local ended, ended_trouble = end_child(self)
      if ended == nil then
        -- `stopped` names the module already.
        return nil, Failure.cancelled(stopped.message .. "; " .. (ended_trouble.message:gsub("^child: ", "")))
      end
      return nil, stopped
    end
    if why ~= nil then return nil, why end
    return end_child(self)
  end

  --- Fairly copies streamed outputs to borrowed Writers within both required
  --- bounds. EOF requires closed pipes, including escaped writers. A previous
  --- guard cancellation may be bypassed only after its signal was taken; a
  --- fresh signal interrupts without being consumed. Ordinary Reader failures
  --- remain sticky. No process is ended, reaped to completion, or timed out,
  --- past the child's own [`Options.timeout_ns`] or not.
  --- Concurrent reads/drains raise. Sink failure may have written a prefix;
  --- it ends the selected read ends, and the caller still owns child cleanup.
  --- The deadline bounds pipe waits, not arbitrary code in a Writer. A zero
  --- timeout pumps once without waiting and writes at most one chunk per pipe.
  function drain(self, opts: DrainOptions): DrainResult
    return drain(self, opts)
  end

  --- Checks whether the child has exited without waiting, servicing its captured and streamed outputs and input.
  --- `finished` is false while the child runs, and true with `result` once it exits and its group clears, as `wait`
  --- returns. If the child's [`Options.timeout_ns`] has passed, a running child is ended as in an expired `wait`,
  --- waiting for it to exit; `finished` is true and its Result has `timed_out`. Returns nil and a [`Failure`] if
  --- settling the child fails.
  function try_wait(self): (TryWait) | (nil, Failure)
    local _result = self._result
    if _result then return { finished = true, result = _result } end
    local _, _ = pump(watching({ self }), 0)
    local status, trouble = exited(self)
    if status == nil then
      if trouble ~= nil then return nil, trouble end
      if not overdue(self) then return { finished = false } end
    end
    local r, settle_trouble = end_child(self)
    if r == nil then return nil, settle_trouble end
    return { finished = true, result = r }
  end

  --- Sends `signal` (SIGTERM by default) to the child, or to its whole
  --- group when `process_group` is true. It does not wait. Nil and a
  --- [`Failure`] when the child has been reaped already or the signal
  --- cannot be sent.
  function stop(self, signal?: integer): (true) | (nil, Failure)
    if self._closed then return nil, Failure.new("child: process already reaped") end
    local ok, trouble, errno = sys.kill(target(self), signal or sys.SIGTERM)
    if not ok then return nil, Failure.of_errno(errno, trouble) end
    return true
  end

  --- Ends the child if it is still running, as an expired `wait` does, reaps it, and closes its stdin stream. Also
  --- ends its streamed outputs so their readers read what is queued and stop. Closing a settled handle only ends the
  --- streamed outputs. Returns nil and a [`Failure`] if the child cannot be ended. Anything settling could not clear
  --- is recorded on the Result's `remains`.
  function close(self): (true) | (nil, Failure)
    closing_outputs(self)
    if not self._closed then
      local r, trouble = end_child(self)
      if r == nil then return nil, trouble end
    end
    end_streamed(self)
    return true
  end

  function __close(self)
    closing_outputs(self)
    if not self._closed then local _, _ = end_or_kill(self) end
    end_streamed(self)
  end

  --- Ends a child whose handle was dropped unclosed, when the handle is collected.
  function __gc(self)
    closing_outputs(self)
    if not self._closed then local _, _ = end_or_kill(self) end
    end_streamed(self)
  end
end

--- A handle for `pid`, owning it until it settles.
local function make_handle(pid: integer, process_group: boolean, limit: integer,
                           deadline: integer?, grace: integer, resolved?: {string:string}): Handle
  local h: Handle = {
    pid = pid, process_group = process_group, _closed = false, _exit_fd = -1, _limit = limit,
    _explicit_close = false, _past_guard = false, _drain_next = 1, _deadline = deadline, _grace = grace, _relay_gone = false,
    stdout_stream = nil, stderr_stream = nil, stdin_stream = nil, _feed_fd = nil, _result = nil, _status = nil,
    _streams = nil, _input_fd = nil, _input = nil, _input_at = nil, _tmp = nil, _uncopy = nil, _tmp_above = nil, _trust = nil, _cgroup = nil, _relay = nil, _handover = nil,
    _seatbelt = nil, resolved = resolved,
  }
  -- Owned only once the handle is made, with its finalizer, so the finalizer covers the child from then.
  owned[pid] = true
  return h
end

--- What [`Child.start_on_pty`] returns.
local record PtyStart
  --- The child, as [`Child.start`] returns it.
  child: Handle
  --- The pty's master, close-on-exec and blocking: the caller's to
  --- read, write and close. Closing it hangs the child's terminal up.
  master: integer
  --- The pty's slave, the caller's to close, when [`PtyOptions.keep_slave`]
  --- asked for it; -1 otherwise.
  slave: integer
end

--- Options for [`Child.start_on_pty`].
local record PtyOptions
  --- The child's standard streams (0 for stdin, 1, 2) attached to the pty terminal. Give at least one, with no
  --- duplicates. A stream listed here takes no `opts` field of its own (`stdin`, `stdout`, `stderr`, or `input` for
  --- stdin). Any other stream follows `opts`, and a terminal among them is refused under a `policy` as in
  --- [`Child.start`].
  streams: {integer}
  --- Whether to also return the open, close-on-exec slave descriptor for the caller to close after reading all
  --- output. On macOS, closing the last slave descriptor drops unread output on the master. Holding the slave
  --- prevents output loss when a child writes and exits at once.
  keep_slave?: boolean
  --- The terminal's size in character cells, set before the child starts,
  --- or nil for the system's default. Given with `columns` or not at all,
  --- each in 0..65535: anything else raises before a pty opens.
  rows?: integer
  --- Its width, set with `rows`.
  columns?: integer
end

local record Child
  type Result = Result
  type Options = Options
  type Dial = Dial
  type Approval = Approval
  type Credentials = Credentials
  type RelayLog = RelayLog
  type TryWait = TryWait
  type DrainOptions = DrainOptions
  type DrainKind = DrainKind
  type DrainResult = DrainResult
  type Handle = Handle
  type PtyStart = PtyStart
  type PtyOptions = PtyOptions
  type Stdin = Stdin
  type Stdout = Stdout
  type Stderr = Stderr

  --- The [`Options.timeout_ns`] of a child that runs until it is ended:
  --- no limit.
  FOREVER: integer
end

Child.FOREVER = -1

--- Returns the shell exit status for `result`: its exit code, or 128 plus the terminating signal number. Returns 1 if
--- `result` has neither, which [`Child.run`] and `h:wait` never return. Use this to exit with the child's status. A
--- child ended by timeout gets 128 plus its terminating signal, not the 124 of `timeout(1)`.
function Child.shell_status(result: Result): integer
  local signal = result.signal
  if signal ~= nil then return 128 + signal end
  return result.code or 1
end

--- Raises at level 4, the caller of [`Child.start`] or [`Child.run`]: it and
--- [`without_nul`] run under `validate`, which runs under either one.
local function descriptor(value: (integer | string)?, name: string, words: {string:boolean}):
    integer | string
  if value == nil then return "inherit" end
  if value is string then return value end
  if value >= 0 and value <= INT_MAX then return value end
  local allowed: mut {string} = {}
  for word in pairs(words) do
    allowed[#allowed + 1] = "'" .. word .. "'"
  end
  table.sort(allowed)
  error("child: " .. name .. " must be a file descriptor or one of " .. table.concat(allowed, ", "), 4)
end

local STDIN_WORDS <const> = { inherit = true, null = true, stream = true }
local STDOUT_WORDS <const> = { inherit = true, null = true, capture = true, stream = true }
local STDERR_WORDS <const> = {
  inherit = true, null = true, capture = true, stdout = true, stream = true,
}

local function without_nul(value: string, name: string)
  if value:find("\0", 1, true) then error("child: " .. name .. " contains a NUL byte", 4) end
end

--- Returns whether `value` is nil, for typed parameters that a Lua caller may omit.
local function unstated(value: any): boolean
  return value == nil
end

local function validate(argv: {string}, opts: Options)
  if #argv == 0 then error("child: argv is empty", 3) end
  if unstated(opts) then
    error("child: opts is required, with timeout_ns: a limit, or Child.FOREVER for none", 3)
  end
  for i, value in ipairs(argv) do
    -- The name is spelled only for a word that holds a NUL: a runner starts thousands of children.
    if value:find("\0", 1, true) then without_nul(value, "argv[" .. tostring(i) .. "]") end
  end
  local routes = opts.routes
  if routes ~= nil then
    if next(routes) ~= nil and opts.policy == nil and opts.layers == nil then
      error("child: routes need a policy whose connect grants each routed target", 3)
    end
  end
  if opts.route_failed ~= nil and opts.tailnet == nil and routes == nil then
    error("child: route_failed is told of the connections of tailnet and routes: give one of them", 3)
  end
  if opts.ask_connect ~= nil and opts.policy == nil and opts.layers == nil then
    error("child: ask_connect needs a policy, whose connect it adds to", 3)
  end
  local suffix = opts.tailnet_suffix
  if suffix ~= nil then
    if suffix == "" or suffix:sub(1, 1) == "." then
      error("child: tailnet_suffix is empty or begins with a dot: give the tailnet's MagicDNS suffix, or leave it nil", 3)
    end
    if opts.tailnet == nil or (opts.policy == nil and opts.layers == nil) then
      error("child: tailnet_suffix pins the node a policy's connect goes through: give tailnet and a policy", 3)
    end
  end
  local cwd = opts.cwd
  if cwd == "" then
    error("child: cwd is empty; leave it nil to start in this process's directory", 3)
  end
  if cwd ~= nil then without_nul(cwd, "cwd") end
  local env = opts.env
  if env ~= nil then
    for name, value in pairs(env) do
      if name == "" or name:find("=", 1, true) ~= nil then
        error("child: environment name is empty or contains '='", 3)
      end
      without_nul(name, "environment name")
      without_nul(value, "environment value")
    end
  end
  local stdin = descriptor(opts.stdin, "stdin", STDIN_WORDS)
  descriptor(opts.stdout, "stdout", STDOUT_WORDS)
  descriptor(opts.stderr, "stderr", STDERR_WORDS)
  local input = opts.input
  if input ~= nil then
    if stdin ~= "inherit" then
      error("child: input and a stdin of its own exclude each other", 3)
    end
  end
  local fds = opts.fds
  if fds ~= nil then
    for number, value in pairs(fds) do
      if number < 3 or number > 255 then
        error("child: fds keys are child descriptors from 3 to 255", 3)
      end
      descriptor(value, "fds[" .. tostring(number) .. "]", { capture = true })
    end
  end
  local capture_limit = opts.capture_limit
  if capture_limit ~= nil and (capture_limit < 1 or capture_limit > INT_MAX) then
    error("child: capture_limit is out of range", 3)
  end
  if unstated(opts.timeout_ns) then
    error("child: opts.timeout_ns is required: a limit in nanoseconds, or Child.FOREVER for none", 3)
  end
  if opts.timeout_ns ~= Child.FOREVER then
    Poll.checked_ns(opts.timeout_ns, "child", "timeout_ns", 3)
  end
  Poll.checked_ns(opts.grace_ns, "child", "grace_ns", 3)
  local logged = opts.relay_log
  if logged is integer and (logged < 0 or logged > INT_MAX) then
    error("child: relay_log must be \"null\", \"inherit\" or a descriptor", 3)
  end
  local layers = opts.layers
  if layers ~= nil and #layers == 0 then
    error("child: layers is empty, which holds the child to nothing: give a layer, or leave layers out", 3)
  end
  if opts.policy ~= nil or layers ~= nil then
    if opts.env ~= nil then
      error("child: policy and env exclude each other: the policy's env and set_env are the " ..
          "child's whole environment", 3)
    end
    if opts.credentials ~= nil then
      error("child: policy and credentials exclude each other: a policy's program never runs " ..
          "as root, and where this process is root the policy chooses its user", 3)
    end
  end
  local credentials = opts.credentials
  if credentials ~= nil then
    local user, group = credentials.user, credentials.group
    if user == nil or group == nil or
        user < 1 or user > 4294967294 or group < 1 or group > 4294967294 then
      error("child: credentials need integer user and group from 1 to 4294967294", 3)
    end
  end
end

--- The pty [`Child.start_on_pty`] made for one start: its slave, and
--- which of the child's standard streams (0 to 2) are the slave.
local record Pty
  slave: integer
  --- The slave's path.
  name?: string
  streams: {integer:boolean}
end

--- Descriptors this process opened for one start, closed together
--- whatever happens: the child's ends always, ours only on failure.
local record Wiring
  child_ends: mut {integer}
  ours: mut {integer}
  streams: mut {Pipe}
  mut input_fd?: integer
  --- What `input_fd` is fed.
  mut input?: string
  mut feed_fd?: integer
end

local function unwire(wiring: Wiring, keep_ours: boolean)
  for _, fd in ipairs(wiring.child_ends) do
    local _, _ = sys.close(fd)
  end
  if not keep_ours then
    for _, fd in ipairs(wiring.ours) do
      local _, _ = sys.close(fd)
    end
  end
end

--- Creates a pipe with the read end in this process and the write end for the child's `child_fd`. Records the stream
--- for the caller to read when `streamed` is true, or for this process to copy to `sink`.
local function capture(wiring: Wiring, child_fd: integer, streamed?: boolean, sink?: integer): integer?, string
  local ends, trouble = sys.pipe()
  if ends == nil then return nil, trouble end
  wiring.child_ends[#wiring.child_ends + 1] = ends.writer
  wiring.ours[#wiring.ours + 1] = ends.reader
  local nonblocking, nonblocking_trouble = sys.set_nonblocking(ends.reader, true)
  if not nonblocking then return nil, nonblocking_trouble end
  local to_file = if sink ~= nil then Sinks.new(sink) else nil end
  wiring.streams[#wiring.streams + 1] = {
    fd = ends.reader, child_fd = child_fd, chunks = {}, queue = {}, size = 0, truncated = false,
    streamed = streamed == true, head = 1, tail = 0, reader_closed = false, consuming = false, sink = to_file,
  }
  return ends.writer, ""
end

local function null(wiring: Wiring, flags: integer): integer?, string
  local fd, trouble = sys.open(Mounts.first("/dev/null"), flags)
  if fd == nil then return nil, trouble end
  wiring.child_ends[#wiring.child_ends + 1] = fd
  return fd, ""
end

--- Returns the descriptor for the child's output `child_fd` according to `how`: a pipe to capture or stream,
--- /dev/null, or a given descriptor. Returns nil and "" to inherit this process's descriptor, or nil and a reason on
--- failure.
local function wire_output(wiring: Wiring, child_fd: integer,
                           how: integer | string): integer?, string
  if how == "capture" or how == "stream" then
    return capture(wiring, child_fd, how == "stream")
  elseif how == "null" then
    return null(wiring, sys.O_WRONLY)
  end
  local mounted = Mounts.now
  local fd = if how is integer then how else child_fd end
  if mounted ~= nil and mounted.holds(fd) then
    -- The child has no such descriptor: it writes a pipe, and a wait on it writes the file.
    local sink, trouble = sys.dup(fd)
    if sink == nil then return nil, trouble end
    wiring.ours[#wiring.ours + 1] = sink
    return capture(wiring, child_fd, false, sink)
  end
  if how is integer then return how, "" end
  return nil, ""
end

--- Resolves the options into the descriptor each child slot copies:
--- nil to inherit, or a descriptor number.
local function wire(opts: Options, wiring: Wiring, pty?: Pty): {integer:integer}?, string
  local slots: mut {integer:integer} = {}
  local stdin = descriptor(opts.stdin, "stdin", STDIN_WORDS)
  local input = opts.input
  if input == nil and (pty == nil or pty.streams[0] ~= true) and (stdin == "inherit" or stdin is integer) then
    local mounted = Mounts.now
    local from = if stdin is integer then stdin else 0 end
    if mounted ~= nil and mounted.holds(from) then
      local rest, trouble = mounted.rest(from)
      if rest == nil then return nil, trouble end
      input = rest
    end
  end
  if pty ~= nil and pty.streams[0] == true then
    slots[0] = pty.slave
  elseif input ~= nil or stdin == "stream" then
    local ends, trouble = sys.pipe()
    if ends == nil then return nil, trouble end
    wiring.child_ends[#wiring.child_ends + 1] = ends.reader
    wiring.ours[#wiring.ours + 1] = ends.writer
    slots[0] = ends.reader
    -- A write to a child that has gone fails with EPIPE rather than
    -- ending this process, whoever writes it: this module feeding
    -- `input`, or the caller writing to `h.stdin_stream`.
    local ignored, ignore_trouble = raw.ignore_sigpipe()
    if not ignored then return nil, ignore_trouble end
    local nonblocking, nonblocking_trouble = sys.set_nonblocking(ends.writer, true)
    if not nonblocking then return nil, nonblocking_trouble end
    if input ~= nil then
      wiring.input_fd, wiring.input = ends.writer, input
    else
      wiring.feed_fd = ends.writer
    end
  elseif stdin == "null" then
    local fd, trouble = null(wiring, sys.O_RDONLY)
    if fd == nil then return nil, trouble end
    slots[0] = fd
  elseif stdin is integer then
    slots[0] = stdin
  end
  if pty ~= nil and pty.streams[1] == true then
    slots[1] = pty.slave
  else
    local out, out_trouble = wire_output(wiring, 1, descriptor(opts.stdout, "stdout", STDOUT_WORDS))
    if out_trouble ~= "" then return nil, out_trouble end
    if out ~= nil then slots[1] = out end
  end
  if pty ~= nil and pty.streams[2] == true then
    slots[2] = pty.slave
  else
    local stderr = descriptor(opts.stderr, "stderr", STDERR_WORDS)
    local mounted = Mounts.now
    local to_out = if opts.stdout is integer then opts.stdout else 1 end
    local to_err = if stderr is integer then stderr else 2 end
    local shared = mounted ~= nil and (stderr is integer or stderr == "inherit") and slots[1] ~= nil and mounted.same(to_out, to_err)
    if stderr == "stdout" or shared then
      slots[2] = slots[1] or 1
    else
      local err, err_trouble = wire_output(wiring, 2, stderr)
      if err_trouble ~= "" then return nil, err_trouble end
      if err ~= nil then slots[2] = err end
    end
  end
  local fds = opts.fds
  if fds ~= nil then
    local numbers: mut {integer} = {}
    for number in pairs(fds) do
      numbers[#numbers + 1] = number
    end
    table.sort(numbers)
    for _, number in ipairs(numbers) do
      local value = fds[number]
      local mounted = Mounts.now
      if value is integer and mounted ~= nil and mounted.holds(value) then
        return nil, "fds[" .. tostring(number) .. "] is a file of a mounted volume, which only this process has open"
      elseif value is integer then
        slots[number] = value
      else
        local fd, trouble = capture(wiring, number)
        if fd == nil then return nil, trouble end
        slots[number] = fd
      end
    end
  end
  return slots, ""
end

--- Returns whether `name` has no slash and does not exist in `cwd` (or the current directory when nil), while that
--- directory exists. This usually means a program meant to be found on PATH. Returns false when the directory is
--- missing, or when the file exists and its `#!` interpreter is missing, since those fail with the same ENOENT.
local function unfound_name(name: string, cwd?: string): boolean
  if name == "" or name:find("/", 1, true) ~= nil then return false end
  local dir = cwd or "."
  local there, _ = sys.stat(dir)
  if there == nil then return false end
  local found, _ = sys.lstat(dir .. "/" .. name)
  return found == nil
end

--- Returns whether `opts.cwd` is set and missing (ENOENT or ENOTDIR, not inaccessible), indicating that a start
--- failing with ENOENT or ENOTDIR failed on `cwd`.
local function missing_cwd(opts: Options): boolean
  local cwd = opts.cwd
  if cwd == nil then return false end
  local there, _, errno = sys.stat(cwd)
  return there == nil and (errno == sys.ENOENT or errno == sys.ENOTDIR)
end

--- Returns a hint when a start failing with EINVAL or EMFILE may have hit RLIMIT_NOFILE. Spawn places extra
--- descriptors above the highest descriptor handed to the child, which fails past the soft limit (a process can raise
--- it up to the hard limit). Returns "" if the limit leaves enough room.
local function descriptor_limit_hint(slots: {integer:integer}): string
  local top, count = 2, 0
  for number in pairs(slots) do
    count = count + 1
    if number > top then top = number end
  end
  local limits, _ = sys.getrlimit(sys.RLIMIT_NOFILE)
  -- The child's status end takes top + 1; above it, a copy of each
  -- descriptor handed and what spawn places besides.
  if limits == nil or limits.soft > top + 1 + count + raw.SPAWN_PLACED_ABOVE then return "" end
  local remedy = if limits.soft < limits.hard then "sys.setrlimit raises it as far as the hard one" else
    "only a higher hard limit makes room" end
  return ": the child is handed descriptor " .. tostring(top) .. ", and the start " ..
    "places descriptors above it, past RLIMIT_NOFILE's soft limit of " ..
    tostring(limits.soft) .. " (hard " .. tostring(limits.hard) .. "): " .. remedy
end

--- Returns whether a start may grant `rx` to `file` (a file a host program needs to start) when no grant covers it.
--- Only a regular file that the policy cannot change or replace qualifies. A file covered by a `w` or `c` grant could
--- be rewritten after start and then executed, so it needs its own `x` grant. The same applies to a file at a path
--- remapped by a `from` grant. A file under /tmp where `tmp` creates the sandbox's own /tmp needs no special rule: it
--- is bound over that tmpfs and the rule applies only to its inode, so a new file at that name gets no `x`.
local function startable(file: string, grants: {Rules.Path}, cwd?: string): boolean
  local st, _ = sys.stat(file)
  if st == nil or st.kind ~= "file" then return false end
  for _, grant in ipairs(grants) do
    local at = grant.path
    if cwd ~= nil and at:sub(1, 1) ~= "/" then at = cwd .. "/" .. at end
    if grant.from ~= nil then
      if beneath(file, at) then return false end
    elseif lettered(grant.letters, "w") or lettered(grant.letters, "c") then
      local real, _ = sys.realpath(at)
      if beneath(file, real or at) then return false end
    end
  end
  return true
end

--- Returns whether a root of `grants` includes the directory `base`. It does when a grant is at `base`, beneath it
--- (which makes its parent directories), or above it.
local function holds_place(grants: {Rules.Path}, base: string): boolean
  for _, grant in ipairs(grants) do
    local name = named(grant.path, base)
    -- A grant without `from` is placed at its resolved path.
    if grant.from == nil then
      local real, _ = sys.realpath(name)
      if real ~= nil then name = real end
    end
    if beneath(base, name) or beneath(name, base) then return true end
  end
  return false
end

--- Returns what `p` sets up for its program: its `setup`, or none.
local function setup_of(p: Rules.Policy): Rules.Setup
  return p.setup or {}
end

--- A path placed in a root, and whether it shows the host's file. Nil for the root's own empty /tmp, which holds only
--- what is placed or linked beneath it.
local record Placed
  at: string
  host: boolean?
end

--- The maximum number of links followed in a path, matching the kernel's MAXSYMLINKS.
local MAX_LINKS <const> = 40

--- The places a root makes no link at: its own /tmp, /proc and
--- /dev links into /proc (core/spawn.c's `unmirrored`, which also skips
--- every place beneath /proc).
local OWN_PLACES <const>: {string:boolean} = { ["/tmp"] = true, ["/dev/fd"] = true,
  ["/dev/stdin"] = true, ["/dev/stdout"] = true, ["/dev/stderr"] = true, ["/proc"] = true }

--- Whether `bind` is the root's own /proc, a procfs made there and not
--- the host's (core/sandbox_root.c's `place_proc`).
local function own_proc(bind: raw_process.Bind): boolean
  return bind.path == "/proc" and bind.at == nil
end

--- Returns the links that `root` makes, mapping each link path to its target, matching core/spawn.c's [`host_links`].
--- `resolved` maps each bind's path to its real path. Each link along a bind's path is made at its host path,
--- pointing to its resolved target, so the path resolves as on the host. The walk stops at a link the root does not
--- mirror (one of the root's own places, one in procfs, or one that a bind's `at` is at or beneath) or after 40
--- links. When it stops, the path followed so far is linked to the bind's real path. Returns nil if a link along the
--- way does not resolve, which fails the start.
local function host_links(root: raw_process.Unveil, resolved: {string:string}): {string:string}?
  local function holds_an_at(place: string): boolean
    for _, bind in ipairs(root.binds) do
      if bind.at ~= nil and beneath(bind.at, place) then return true end
    end
    return false
  end
  local links: mut {string:string} = {}
  for _, bind in ipairs(root.binds) do
    local real = resolved[bind.path]
    if bind.at == nil and real ~= nil then
      local current = bind.path
      local whole = true
      for _ = 1, MAX_LINKS do
        local place: string? = nil
        local prefix = ""
        for part in current:gmatch("[^/]+") do
          prefix = prefix .. "/" .. part
          local st, _ = sys.lstat(prefix)
          if st ~= nil and st.kind == "link" then
            place = prefix
            break
          end
        end
        if place == nil then
          whole = current ~= real
          break
        end
        if OWN_PLACES[place] == true or place:sub(1, 6) == "/proc/" or holds_an_at(place) then
          break
        end
        local led, _ = sys.realpath(place)
        if led == nil then return nil end
        if links[place] == nil then links[place] = led end
        local rest = current:sub(#place + 1)
        current = (if led == "/" and rest ~= "" then "" else led end) .. rest
      end
      if whole and links[current] == nil then links[current] = real end
    end
  end
  return links
end

--- Returns whether `root` shows the host file `real` at `name`, so a program reached through a link (such as a
--- virtual environment's interpreter) can run by its link name. Every link along the way must be either the host's
--- (in a bind at its real path) or one the root makes ([`host_links`]). A bind at another path, the sandbox's own
--- /proc, or a path missing from the root does not show the host file. Under the root's own /tmp, only paths bound or
--- linked beneath it show the host's files.
local function root_shows(root: raw_process.Unveil, name: string, real: string): boolean
  local placed: mut {Placed} = { { at = "/proc", host = false } }
  if root.tmp ~= nil then placed[#placed + 1] = { at = "/tmp", host = nil } end
  local resolved: mut {string:string} = {}
  for _, bind in ipairs(root.binds) do
    if bind.at ~= nil then
      placed[#placed + 1] = { at = bind.at, host = false }
    elseif not own_proc(bind) then
      local bound, _ = sys.realpath(bind.path)
      if bound == nil then return false end
      placed[#placed + 1] = { at = bound, host = true }
      resolved[bind.path] = bound
    end
  end
  local links = host_links(root, resolved)
  if links == nil then return false end
  -- Returns the `host` status of the longest placed path containing `at`. When two entries have the same path, the
  -- later one wins because the root mounts it over the earlier one.
  local function shown(at: string): boolean?
    local longest = -1
    local host: boolean?
    for _, place in ipairs(placed) do
      if beneath(at, place.at) and #place.at >= longest then
        longest, host = #place.at, place.host
      end
    end
    return host
  end
  -- Returns whether any placed path or link is strictly beneath `at`, meaning the root creates `at` as a directory.
  local function above(at: string): boolean
    for _, place in ipairs(placed) do
      if place.at ~= at and beneath(place.at, at) then return true end
    end
    for link, _ in pairs(links) do
      if link ~= at and beneath(link, at) then return true end
    end
    return false
  end
  local rest: mut {string} = {}
  for part in name:gmatch("[^/]+") do
    rest[#rest + 1] = part
  end
  local at = ""
  local followed = 0
  while #rest > 0 do
    local part = assert(table.remove(rest, 1), "a part is left")
    if part == ".." then
      at = at:match("^(.*)/[^/]*$") or ""
    elseif part ~= "." then
      local here = at .. "/" .. part
      local host = shown(here)
      if host == false then return false end
      local points: string?
      if host == true then
        local st, _ = sys.lstat(here)
        if st == nil then return false end
        if st.kind == "link" then
          local read, _ = sys.readlink(here)
          if read == nil then return false end
          points = read
        end
      elseif links[here] ~= nil and not above(here) then
        -- A path with a placed path beneath it becomes a directory in the root, so no link is made there
        -- (core/sandbox_root.c's make_link).
        points = links[here]
      elseif not above(here) then
        return false
      end
      if points ~= nil then
        followed = followed + 1
        if followed > MAX_LINKS then return false end
        local spliced: mut {string} = {}
        for piece in points:gmatch("[^/]+") do
          spliced[#spliced + 1] = piece
        end
        for _, left in ipairs(rest) do
          spliced[#spliced + 1] = left
        end
        rest = spliced
        if points:sub(1, 1) == "/" then at = "" end
      else
        at = here
      end
    end
  end
  return (if at == "" then "/" else at end) == real
end

--- Returns the core relaunch from [`relaunch_of`] when the policy's program is this program or runs on a `database`,
--- false for any other program, or nil and a Failure. For a `database`, this program's own file must be outside the
--- child's reach because it holds modules the database leaves out. `user` is passed to [`relaunch_of`], `base` is the
--- directory grants are relative to, and `reach` lists the host's grants that must not reach this program's own file
--- (Landlock's profiles differ from Seatbelt's).
local function core_of(argv: {string}, opts: Options, merged: Rules.Policy, user: MappedUser?,
                       base: string?, reach: {Rules.Path}): (Proc.Relaunch | false) | (nil, Failure)
  local setup = merged.setup or {}
  local named_database = setup.database
  local database = if named_database ~= nil then named_database.path else nil end
  local program: string?
  if database ~= nil then
    program = this_program(argv[1]!, opts.cwd)
    if program == nil then
      return unplanned("database " .. database .. ": a program runs on a database only " ..
          "where it is this program's core, and " .. argv[1]! .. " is not this program")
    end
  elseif this_program(argv[1]!, opts.cwd) == nil then
    return false
  end
  local found, relaunch_trouble = relaunch_of(user, database, named_database ~= nil and named_database.sha256 ~= nil)
  if found == nil and relaunch_trouble ~= "" then return unplanned(relaunch_trouble) end
  if found == nil and database ~= nil then
    return unplanned("database " .. database .. ": this program is a host program, " ..
        "which has no core to start on a database")
  end
  if found ~= nil and database ~= nil and program ~= nil then
    -- A database program's core is its own file only when this process is already that core, so granting that file is
    -- allowed there.
    local started, _ = Proc.relaunch()
    local started_real: string?
    if started ~= nil then
      local real, _ = sys.realpath(started.argv[1]!)
      started_real = real
    end
    local own_core = started_real == program
    local reached = if own_core then "" else reaching(program, reach, base) end
    if reached ~= "" then
      return unplanned("grant \"" .. reached .. "\" reaches this program's own file, " ..
          program .. ", which holds modules the database " .. database .. " leaves out: " ..
          "a program on a database is given the core and the database alone (a profile's " ..
          "grant of a directory above it, as \"system\"'s /usr is for a program installed " ..
          "there, is such a grant: leave the profile out)")
    end
  end
  if found == nil then return false end
  return found
end

--- Returns the real path of the core that runs when a policy starts this program ([`Proc.relaunch`]), or nil if this
--- is a host program running as its own file. Granting `x` on the core lets the child run this program again without
--- granting `x` on this program's file, so a policy can allow writing that file.
function Child.core(): string?
  local found, _ = relaunch_of(nil)
  if found == nil then return nil end
  local core = found.argv[1]
  if core == nil then return nil end
  local real, _ = sys.realpath(core)
  return real
end

--- Returns `policy` with an `rx` grant on `core` (a cosmic child's core), and returns that grant as its own table.
--- Its distinct table lets the boot layer exclude it unless another grant reruns the core (`reruns` in [`held_to`]).
local function granting_core(policy: Rules.Policy, core: string): Rules.Policy, Rules.Path
  local own: Rules.Path = { path = core, letters = "rx" }
  return with_grants(policy, { own }), own
end

--- Returns `policy` with the grants a relaunch of `core` needs: `rx` on `core` ([`granting_core`]) and, for a core on
--- a database, `r` on the database (read on start and on each relaunch). Also returns the core's grant as its own
--- table so callers can tell it apart from the policy's grants.
local function granting_relaunch(policy: Rules.Policy, core: string, relaunch: Proc.Relaunch): Rules.Policy, Rules.Path
  local granted, core_grant = granting_core(policy, core)
  local sealed = if relaunch.argv[2] == "--database" then relaunch.argv[3] else nil end
  if sealed ~= nil then granted = with_grants(granted, { { path = sealed, letters = "r" } }) end
  return granted, core_grant
end

--- What [`tailnet_merged`] makes.
local record Resolved
  --- The policy, its tailnet targets resolved.
  merged: Rules.Policy
  --- The status of `opts.tailnet`'s node used to resolve the targets. Nil when the start has no node or makes no
  --- connections.
  status?: TsStatus.Status
end

--- Resolves the tailnet targets of `joined` (a merged policy already checked for its host) using a single read of its
--- node's status, which also plans its route. Returns the resolved policy and status, or nil and a Failure. A policy
--- that names the relay's own port fails first, so the node is queried only for a policy that can start.
local function tailnet_merged(joined: Rules.Policy, opts: Options): (Resolved) | (nil, Failure)
  local reserved = reserved_by_relay(joined)
  if reserved ~= "" then return nil, Failure.new(reserved) end
  local Tailnet = require("cosmic.sandbox.tailnet")
  local source: TsStatus.Source? = opts.tailscale
  local node, suffix = opts.tailnet, opts.tailnet_suffix
  local read: TsStatus.Status? = nil
  if node ~= nil then
    if source ~= nil then
      return nil, Failure.new("sandbox: tailscale and tailnet both name where the tailnet's nodes are found: give one")
    end
    if #require("cosmic.sandbox").connects(joined) > 0 then
      local status, trouble = node:status()
      if status == nil then
        return nil, Failure.within(trouble, "sandbox: the tailnet node's status")
      end
      local RoutePlan = require("internal.cosmic.route_plan")
      local strange = RoutePlan.unready(status)
      if strange == "" then strange = RoutePlan.unpinned(status, suffix) end
      if strange ~= "" then return nil, Failure.new("sandbox: " .. strange) end
      read, source = status, RoutePlan.read(status)
    end
  end
  local merged, unresolved = Tailnet.policy(joined, source)
  if merged == nil then return nil, unresolved end
  return { merged = merged, status = read }
end

--- Returns the `rx` grants added to start a host program: each file in `files` (the program and the interpreters its
--- start reads) that `giving` does not already grant and that the policy's `paths` allow starting ([`startable`]).
--- These grants are only what starting requires, not rights of the program, so a policy at the maximum allowed for a
--- start is not pushed past its limit.
local function start_grants_of(files: {string}, giving: {Rules.Path}, paths: {Rules.Path},
                               base?: string): {Rules.Path}
  local added: mut {Rules.Path} = {}
  for _, start_file in ipairs(files) do
    if ungranted({ start_file }, giving, base) ~= "" and startable(start_file, paths, base) then
      added[#added + 1] = { path = start_file, letters = "rx" }
    end
  end
  return added
end

--- Returns the environment for the child: each variable named by `merged`'s `env` grants that this process has,
--- followed by the values in `set_env`.
local function given_env(merged: Rules.Policy): mut {string:string}
  local env: mut {string:string} = {}
  for _, name in ipairs(require("cosmic.sandbox").env(merged)) do
    local value = sys.getenv(name)
    if value ~= nil then env[name] = value end
  end
  for name, value in pairs(setup_of(merged).set_env or {}) do
    env[name] = value
  end
  return env
end

--- Returns the secrets for `merged`'s `credential` grants and writes each variable's placeholder into `env`. Returns
--- an empty list if there are no credential grants, or nil and an error message if a secret cannot be obtained.
local function credentials_of(merged: Rules.Policy, env: mut {string:string}): {RelayConfig.Credential}?, string
  if #require("cosmic.sandbox").credentials(merged) == 0 then return {}, "" end
  local held, why = require("internal.cosmic.relay_start").credentials(merged)
  if held == nil then return nil, why end
  for _, one in ipairs(held) do
    env[one.name] = one.placeholder
  end
  return held, ""
end

--- Returns the argv to run `argv` as a relaunch of its core, and adds the relaunch's environment to `env`. Unless the
--- policy says otherwise, a file runs as `--standalone` and writes no build directory, because the child's user may
--- have nowhere to write one.
local function relaunched_argv(relaunch: Proc.Relaunch, argv: {string}, env: mut {string:string}): {string}
  for name, value in pairs(relaunch.env) do
    env[name] = value
  end
  if env["COSMIC_STANDALONE"] == nil then env["COSMIC_STANDALONE"] = "1" end
  local run_argv: mut {string} = {}
  for _, word in ipairs(relaunch.argv) do
    run_argv[#run_argv + 1] = word
  end
  for i = 2, #argv do
    run_argv[#run_argv + 1] = argv[i]
  end
  return run_argv
end

--- Returns `merged` with grants on "/tmp" that have no `from` removed, and whether that /tmp allows execution
--- (`rwxc`). Under `isolate` file, those grants refer to the sandbox's own /tmp made by `tmp`, not a bind of the
--- host's /tmp, so they are omitted from the root's grants. Only `rwc` and `rwxc` are valid letters; any other
--- letters fail with nil and a Failure.
local function own_tmp(merged: Rules.Policy): (Rules.Policy, boolean) | (nil, Failure)
  local tmp_exec = false
  local others: mut {Rules.Grant} = {}
  for _, grant in ipairs(merged.grants or {}) do
    if grant is Rules.Path and grant.from == nil and named(grant.path, "/") == "/tmp" then
      if grant.letters ~= "rwc" and grant.letters ~= "rwxc" then
        return unplanned("grant \"" .. grant.path .. "\" (" .. grant.letters .. ") is the " ..
            "sandbox's own /tmp, which tmp makes: it is `rwc`, and `rwxc` where the program is to " ..
            "run what it makes there")
      end
      tmp_exec = lettered(grant.letters, "x")
    else
      others[#others + 1] = grant
    end
  end
  return { ...merged, grants = others }, tmp_exec
end

--- Returns whether a policy granting `core_grant` (a cosmic child's core) allows the child to run this program again.
--- That holds when another grant gives `x` on this program's file or on its core ([`Child.core`]), which lets the
--- child run this program without `x` on a file the child may write. Because the child starts this program as a
--- relaunch of its own core, such a policy keeps the core's `rx` in the boot layer.
local function reruns_core(merged: Rules.Policy, core_grant: Rules.Path, base?: string): boolean
  local executable, _ = Proc.executable()
  local own: string? = nil
  if executable ~= nil then
    local real, _ = sys.realpath(executable)
    own = real
  end
  local runs_in: mut {Rules.Path} = {}
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    if grant ~= core_grant and lettered(grant.letters, "x") then runs_in[#runs_in + 1] = grant end
  end
  if own ~= nil and reaching(own, runs_in, base) ~= "" then return true end
  local core = Child.core()
  return core ~= nil and reaching(core, runs_in, base) ~= ""
end

--- Returns whether `merged`'s `set_env` TMPDIR is kept under `tmp`. It stays if it is a normalized absolute path with
--- no empty, `.`, or `..` components, and either the grants allow writing and creating files there or `own` is true
--- (`isolate` file) and it is beneath the sandbox's own /tmp (where it is created). Any other value is replaced by
--- the directory `tmp` makes.
local function tmpdir_kept(merged: Rules.Policy, own: boolean): boolean
  local chosen = (setup_of(merged).set_env or {})["TMPDIR"]
  if chosen == nil or chosen:find("^/[^/]") == nil then return false end
  for part in chosen:gmatch("[^/]*") do
    if part == "." or part == ".." then return false end
  end
  if chosen:find("//", 1, true) ~= nil or chosen:sub(-1) == "/" then return false end
  if own and chosen:find("^/tmp/") ~= nil then return true end
  return require("cosmic.sandbox").allows(merged, chosen, "wc").ok
end

--- Prepares the relaunch `given` for [`held_to`] under `nest`, or returns `given` unchanged when `nest` is false. A
--- core on a database starts without descriptors so `nest` can run it. The root binds the core and database read-only
--- (no `w` or `c`), and when the child creates its own user namespace the kernel locks those binds
--- (MNT_LOCK_READONLY, MNT_LOCKED). The database is bound from the descriptor the start would have passed (this
--- process's own on a relaunch) or from one opened here ([`Hold.database_fd`]), never by reopening the path, so the
--- child gets the exact file this process holds and hashed. A portable artifact normally passes its artifact and core
--- as descriptors, which [`refused_descriptor`] must refuse because a read-only descriptor can be reopened for
--- writing through /proc/self/fd by its owner. Under `nest`, no descriptors are passed; startup opens the artifact by
--- path and the core by itself (core/startup.c's [`by_path`]) inside the root, which binds both read-only and locks
--- them like a database. `bound` is the database's descriptor, and `merged` is `policy` with the grant for an
--- artifact opened by path. Returns nil and a Failure if the relaunch cannot be prepared.
local record NestRelaunch
  found: Proc.Relaunch?
  bound: integer?
  merged: Rules.Policy
end

local function nest_relaunch(given?: Proc.Relaunch, nest: boolean, policy: Rules.Policy): (NestRelaunch) | (nil, Failure)
  local database_bound: integer? = nil
  local found, merged = given, policy
  if found ~= nil and nest and found.argv[2] == "--database" then
    local stripped, handed = without_database_fd(found)
    found = stripped
    local bound_at = assert(found.argv[3], "a database start names its database")
    if handed == nil then
      local opened, open_trouble = Hold.database_fd(bound_at)
      if opened == nil then return unplanned("database " .. bound_at .. ": " .. open_trouble) end
      handed = opened
    end
    database_bound = handed
  elseif found ~= nil and nest and next(found.fds) ~= nil then
    found = by_path(found)
    -- The child opens its artifact by path, so the root must include it. Add this grant before the core's grant,
    -- which is identified by its own table.
    local named_artifact = found.argv[3]
    if found.argv[2] ~= "--artifact" or named_artifact == nil then
      return unplanned("this program's relaunch names no artifact to open by its path")
    end
    -- The launcher names it as it was run (`$PWD/$0`, which may hold `..`
    -- or a link); the root binds the real path, which is what it opens.
    local artifact, artifact_trouble, errno = sys.realpath(named_artifact)
    if artifact == nil then
      return nil, Failure.within(Failure.of_errno(errno, artifact_trouble), "sandbox: " .. named_artifact)
    end
    local words: mut {string} = {}
    for i, word in ipairs(found.argv) do
      words[#words + 1] = if i == 3 then artifact else word end
    end
    found = { argv = words, env = found.env, fds = found.fds, cwd = found.cwd }
    local widened, widen_trouble = require("cosmic.sandbox").union(merged, { grants = { { path = artifact, letters = "r" } } })
    if widened == nil then return nil, Failure.within(widen_trouble, "sandbox") end
    merged = widened
  end
  return { found = found, bound = database_bound, merged = merged }
end

--- Changes the group of `path` (from [`Options.own_database`]) and its parent directory to `user`'s group, allowing
--- that group to search the directory and read the file. Both stay owned by this process's user, so the program
--- cannot write the file, move it, or change its mode (the option's doc notes the one exception for the directory).
--- Returns "" on success, or an error message.
local function share_database(path: string, user: MappedUser): string
  local file, real_trouble = sys.realpath(path)
  if file == nil then return real_trouble end
  local dir = Fs.dirname(file)
  local own = sys.geteuid()
  local st, dir_trouble = sys.lstat(dir)
  if st == nil then return dir_trouble end
  if st.kind ~= "dir" or st.uid ~= own or (st.mode & 7) ~= 0 then
    return "own_database needs a directory of this process's user that no other may search, which " .. dir .. " is not"
  end
  local at, file_trouble = sys.lstat(file)
  if at == nil then return file_trouble end
  if at.kind ~= "file" or at.uid ~= own then
    return "own_database needs a file of this process's user"
  end
  -- Change the group before the mode so the group permissions apply to that group.
  for _, given in ipairs({ { path = file, mode = 6 * 64 + 4 * 8 }, { path = dir, mode = 7 * 64 + 8 } }) do
    local handed, own_trouble = sys.chown(given.path, own, user.gid)
    if not handed then
      return "cannot give it to the program's group, which needs CAP_CHOWN here: " .. own_trouble
    end
    local shared, mode_trouble = sys.chmod(given.path, given.mode)
    if not shared then return mode_trouble end
  end
  return ""
end

--- Resolves the program that [`held_to`] runs for `argv`, or the relaunch's core when `relaunch` is given. A bare
--- name is looked up on this process's PATH and runs by its real path, so the granted path matches what runs. A name
--- with a slash runs as written (keeping a virtual environment's interpreter link prefix), while grants apply to the
--- real path that the kernel opens. Under `isolate` file, a name with a slash runs as written when the root shows the
--- same file there ([`root_shows`]), and otherwise runs by its real path. `link_name` and `link_real` hold the slash
--- name and its real path when they differ under `isolate` file. Returns nil and a Failure if the program cannot be
--- found.
local record Program
  path: string
  link_name: string?
  link_real: string
end

local function program_of(argv: {string}, relaunch: Proc.Relaunch?, file: boolean, base?: string): (Program) | (nil, Failure)
  local path = assert(argv[1], "a start names a program")
  local link_name, link_real: string?, string = nil, ""
  if relaunch ~= nil then
    path = assert(relaunch.argv[1], "a relaunch leads with its core")
  elseif not path:find("/", 1, true) then
    local real, find_trouble = Hold.found_program(path)
    if real == nil then return nil, find_trouble end
    path = real
  elseif file then
    local written = named(path, (assert(base, "isolate file starts in a directory")))
    local real, real_trouble, errno = sys.realpath(written)
    if real == nil then return nil, Failure.within(Failure.of_errno(errno, real_trouble), path) end
    if real ~= written then link_name, link_real = written, real end
    path = real
  end
  return { path = path, link_name = link_name, link_real = link_real }
end

--- Returns why a start under `nest` cannot map a program's libraries, or "". A dynamic ELF in `files`
--- ([`Rules.loaders`]) uses a loader that maps libraries beside it (libc.so.6 beside ld-linux-x86-64.so.2) to run the
--- program. Under `nest`, the root's binds replace Landlock, and each bind without `x` is mounted noexec. If the
--- grant in `paths` nearest above that directory (beneath `base` and by its real path) has no `x`, the bind refuses
--- the mapping and the program fails to load its first library. A musl loader is its own libc, which the start grants
--- `rx`, so it is skipped. Best-effort: libraries elsewhere (RUNPATH, another multiarch directory, a cap's bind
--- beneath the grant) are not checked.
local function nest_unmapped(files: {string}, paths: {Rules.Path}, base: string): string
  for _, file in ipairs(files) do
    local head = ""
    local fd, _ = sys.open(file, sys.O_RDONLY | sys.O_NONBLOCK)
    if fd ~= nil then
      local read, _ = sys.read(fd, 4)
      head = read or ""
      local _, _ = sys.close(fd)
    end
    local found = if head == "\x7fELF" then require("cosmic.sandbox").interpreter(file) else nil end
    local loader: string? = nil
    if found ~= nil then
      local real, _ = sys.realpath(found.path)
      loader = real
    end
    if loader ~= nil and not Fs.basename(loader):find("^ld%-musl") then
      local libraries = Fs.dirname(loader)
      local nearest, run = "", false
      for _, grant in ipairs(paths) do
        local real, _ = sys.realpath(named(grant.path, base))
        if grant.from == nil and real ~= nil and beneath(libraries, real) and #real >= #nearest then
          nearest, run = real, lettered(grant.letters, "x") or (#real == #nearest and run)
        end
      end
      if not run then
        return file .. " is a dynamic program, whose loader " .. loader .. " maps the libraries in " ..
          libraries .. " to run them, which a root cannot hold once \"nest\" gives up Landlock: a grant " ..
          "without x is mounted noexec; add the \"programs\" profile, or grant " .. libraries ..
          " rx, or start a static program"
      end
    end
  end
  return ""
end

--- Builds the root for [`held_to`] under `isolate` file, binding the database from `database_bound` when given.
--- Returns false without `isolate` file, or nil and a failure when the root cannot hold what `merged` grants. `asked`
--- holds the paths the policy itself grants. The others are the start's own.
local function held_root(merged: Rules.Policy, base?: string, idmap: {integer: boolean}, nest: boolean,
                         tmp_exec: boolean, file: boolean, database_bound: integer?,
                         relaunch: Proc.Relaunch?, asked: {string:boolean}): (raw_process.Unveil | false) | (nil, Failure)
  if not file then
    -- [`unmet`] refuses `nest` without `isolate` file, which alone holds a nested child.
    assert(not nest, "nest needs isolate file")
    return false
  end
  local here = assert(base, "isolate file starts in a directory")
  if isolated_unix(merged) then
    local unheld = unix_unheld(merged, here, nest)
    if unheld ~= "" then return unplanned(unheld) end
  end
  if nest then
    local unheld = nest_unheld(merged, here)
    if unheld ~= "" then return unplanned(unheld) end
  end
  local held: {string:integer}? = nil
  if database_bound ~= nil and relaunch ~= nil then
    held = { [assert(relaunch.argv[3])] = database_bound }
  end
  local own: mut {string:boolean} = {}
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    if asked[grant.path] == nil then own[grant.path] = true end
  end
  local made, root_trouble = root_of(merged, here, idmap, nest, tmp_exec, held, own)
  if made == nil then return unplanned(root_trouble) end
  -- The hash below is of that descriptor, so the root must bind from it.
  if database_bound ~= nil then
    local from_it = false
    for _, bind in ipairs(made.binds) do
      if bind.fd == database_bound then from_it = true end
    end
    if not from_it then
      local named_db = if relaunch ~= nil then relaunch.argv[3] else nil end
      return unplanned("the database " .. tostring(named_db) .. " is not bound " ..
          "from the descriptor it was checked through: grant it at its own real path, with no " ..
          "`from`, and not idmapped")
    end
  end
  return made
end

--- Returns the grants spawn applies to [`held_to`]'s child, the layer its core applies to itself at boot from
--- `merged`, and whether any grant includes `u`. A cosmic child's core applies the grants without its own `rx` at
--- boot, so a policy with no `x` runs no program, including the core. Under `isolate` file, the layer names each
--- grant where the root binds it. A grant with `from` uses its `path` relative to the starting directory, and one
--- without uses its real path where the root places it (a link at the name may be missing). The layer also includes
--- what the root creates itself: its /proc to read and the /tmp of `tmp`, matching the first ruleset
--- (core/sandbox_root.c's `own_rules`). Under `nest`, no ruleset holds the child.
local function grants_of(merged: Rules.Policy, base?: string, file: boolean, core_grant: Rules.Path?,
                         reruns: boolean, relaunch: Proc.Relaunch?,
                         root: raw_process.Unveil?): mut {raw_process.Grant}, mut {raw_process.Grant}, boolean
  local SandboxRules = require("cosmic.sandbox")
  local grants: mut {raw_process.Grant} = {}
  local layer: mut {raw_process.Grant} = {}
  local unix = false
  local within = if file then assert(base, "isolate file starts in a directory") else "" end
  for _, grant in ipairs(SandboxRules.paths(merged)) do
    local at = grant.from or grant.path
    if base ~= nil and at:sub(1, 1) ~= "/" then at = base .. "/" .. at end
    grants[#grants + 1] = { path = at, access = grant.letters }
    if grant ~= core_grant or reruns then
      if file then
        local name = named(grant.path, within)
        local placed: string = name
        if grant.from == nil then
          local real, _ = sys.realpath(name)
          placed = real or name
        end
        layer[#layer + 1] = { path = placed, access = grant.letters }
      else
        -- The child reads each path from where it starts, so it is handed
        -- the real one, not one relative to this process's directory.
        local real, _ = sys.realpath(at)
        layer[#layer + 1] = { path = real or at, access = grant.letters }
      end
    end
    if lettered(grant.letters, "u") then unix = true end
  end
  -- A root caller's child runs a copy of the core ([`Hold.relaunch_of`]) and runs that copy again when it runs this
  -- program. A grant of `x` on this process's own core grants `x` on the copy the child runs.
  if relaunch ~= nil then
    local copy = assert(relaunch.argv[1], "a relaunch leads with its core")
    local copies, _ = copies_granted_core(copy, SandboxRules.paths(merged), core_grant, base)
    if copies then
      layer[#layer + 1] = { path = copy, access = "rx" }
    end
  end
  if root ~= nil then
    for _, bind in ipairs(root.binds) do
      if own_proc(bind) then layer[#layer + 1] = { path = "/proc", access = "r" } end
    end
    if root.tmp ~= nil then
      layer[#layer + 1] = { path = "/tmp", access = if root.tmp_exec == true then "rwxc" else "rwc" end }
    end
  end
  return grants, layer, unix
end

--- Checks whether [`held_to`]'s start exceeds the grant limit once all added paths are included: the core, a
--- database, the program's start files, the `tmp` directory, and under `isolate` file the root's /proc. Returns an
--- error message with the count when over the limit, or "" when within it. This refuses the start here instead of
--- raising inside spawn ("too many grants", "too many unveiled paths"). `boots` says whether the child's core
--- receives `layer`.
local function count_refused(merged: Rules.Policy, nest: boolean, file: boolean, boots: boolean,
                             grants: {raw_process.Grant}, layer: {raw_process.Grant},
                             root: raw_process.Unveil?): string
  local made_tmp = if setup_of(merged).tmp == true and not file then 1 else 0 end
  local handed = (if nest then 0 else #grants end) + made_tmp
  local laid = if boots then #layer + made_tmp else 0 end
  local unveiled = if root ~= nil then #root.binds else 0 end
  local most_held = math.max(handed, laid, unveiled)
  if most_held > MAX_GRANTS then
    return "sandbox: grants: with the paths the start adds (the program's start files, its core, a " ..
      "database and " .. (if file then "the sandbox's /proc" else "tmp's directory" end) .. ", where it has " ..
      "them), the start holds " .. tostring(most_held) .. ", past the limit of " .. tostring(MAX_GRANTS) ..
      "; grant a directory above them instead"
  end
  return ""
end

--- Returns the real path of the directory `opts` starts in (its `cwd` or this process's working directory), or nil
--- and a failure.
local function real_cwd(opts: Options): (string) | (nil, Failure)
  local cwd = opts.cwd or "."
  local here, why, errno = sys.realpath(cwd)
  if here == nil then
    return nil, Failure.within(Failure.of_errno(errno, why), "sandbox: cwd " .. cwd)
  end
  return here
end

--- Builds a policy's start. Merges the policy, refuses what is not yet available and programs its grants do not allow
--- to start, then builds the environment, limits, isolation, and `tmp` configuration. Returns nil and a failure when
--- it cannot. It holds nothing open past its return and creates no child directory (`tmp`'s directory is made by
--- [`make_tmp`]). For a cosmic child of a root caller, it copies this program's core into the shared directory it
--- runs from if none is there yet ([`Hold.relaunch_of`]).
local function held_to(argv: {string}, opts: Options, policy: Rules.Policy, online: boolean): (Held) | (nil, Failure)
  local joined, why = require("cosmic.sandbox").union(policy)
  if joined == nil then return nil, why end
  local trouble = unmet(joined)
  if trouble ~= "" then return unfit(trouble) end
  local resolved, unresolved = tailnet_merged(joined, opts)
  if resolved == nil then return nil, unresolved end
  local merged = resolved.merged
  local relayed = require("cosmic.sandbox").relayed(merged) or opts.ask_connect ~= nil
  if not relayed and opts.routes ~= nil and next(opts.routes) ~= nil then
    return unfit(UNRELAYED_ROUTES)
  end
  if not relayed and opts.ask_connect ~= nil then return unfit(UNRELAYED_ASK) end
  local file = isolates(merged, "file")
  local proc = isolates(merged, "proc")
  local nest = require("cosmic.sandbox").nests(merged)
  local tmp_exec = false
  if file and setup_of(merged).tmp == true then
    local without, exec = own_tmp(merged)
    if without == nil then return nil, exec end
    merged, tmp_exec = without, exec
  end
  -- The directory the `isolate` file root is built around and where the program starts. Uses the real path of `cwd`
  -- (or the caller's working directory), which grant names are relative to.
  local base = opts.cwd
  if file then
    local here, here_why = real_cwd(opts)
    if here == nil then return nil, here_why end
    base = here
  end
  if #require("cosmic.sandbox").caps(merged) > 0 then
    local capped, cap_trouble = held_caps(merged, opts.cwd, file)
    if capped == nil then return unplanned(cap_trouble) end
    merged = capped
  end
  -- When this process is root, the child runs as its own user. A policy that makes no namespace (no isolation and no
  -- network of its own) drops root to that user directly through spawn's `credentials`, just as an unprivileged
  -- caller's child runs as that caller. It then needs no procfs of its own, which a container masking /proc refuses.
  -- A policy that makes a namespace maps the user into it from outside.
  local namespaced = file or proc or #require("cosmic.sandbox").loopback(merged) > 0 or relayed or isolated_unix(merged)
  local user, user_trouble = mapped_user(merged, namespaced)
  -- When this program is granted, it runs by relaunching its core, which is granted with it: the core runs the file
  -- the grant names. With a `database`, only the core and that file are granted, so this program's own file (which
  -- holds every module of the tree) is not exposed to the child.
  local relaunch: Proc.Relaunch?
  local named_database = setup_of(merged).database
  local database = if named_database ~= nil then named_database.path else nil end
  local asked: mut {string:boolean} = {}
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    asked[grant.path] = true
  end
  for _, cap in ipairs(require("cosmic.sandbox").caps(merged)) do
    asked[cap.at_most] = true
  end
  local core, relaunch_trouble = core_of(argv, opts, merged, user, base, require("cosmic.sandbox").paths(merged))
  if core == nil then return nil, relaunch_trouble end
  local found: Proc.Relaunch? = if core ~= false then core else nil end
  local nested, nest_trouble = nest_relaunch(found, nest, merged)
  if nested == nil then return nil, nest_trouble end
  found, merged = nested.found, nested.merged
  local database_bound = nested.bound
  local core_grant: Rules.Path?
  if found ~= nil then
    relaunch = found
    merged, core_grant = granting_relaunch(merged, assert(found.argv[1], "a relaunch leads with its core"), found)
  end
  local program, program_trouble = program_of(argv, relaunch, file, base)
  if program == nil then return nil, program_trouble end
  local path, link_name, link_real = program.path, program.link_name, program.link_real
  local files, loader_trouble = require("cosmic.sandbox").loaders(path, base, given_env(merged))
  if files == nil then return nil, loader_trouble end
  if nest then
    local unmapped = nest_unmapped(files, require("cosmic.sandbox").paths(merged), (assert(base, "nest starts in a directory")))
    if unmapped ~= "" then return unplanned(unmapped) end
  end
  -- What the program needs to start is the starter's need, not a right of the program. The start grants `rx` to a
  -- host program and each interpreter it reads (a `#!` interpreter, the ELF loader, and the program a
  -- `#!/usr/bin/env` line finds on its PATH), as it grants a core above. A policy then names only what the program
  -- may do once it runs, and the "system" profile reads libraries without running them. A file the policy lets the
  -- program modify is not granted ([`startable`]).
  --
  -- Landlock checks execve, not mmap. The granted ELF loader can run any program the policy lets the child read
  -- (`ld.so /usr/bin/cat`), so omitting `x` stops starting a program by its path, not running code the child can
  -- read.
  --
  -- A relaunched core is granted above beside its database, whose read-only grant a merge would join with the
  -- policy's. A host program is its own core (core/main.c starts on the database its file carries), so it is granted
  -- the same way: it can start regardless of what the policy says about its file, and it is left out of the boot
  -- layer unless the policy runs it again (`reruns`). By then its core has opened the database by descriptor, so a
  -- policy granting its file nothing exposes none of the modules it carries. As with a relaunched core, `startable`
  -- is not checked: a policy that writes the program's directory can still start it, and the boot layer keeps that
  -- write without granting execute.
  local named_program: string? = argv[1]
  local own_program: string? = nil
  if relaunch == nil and named_program ~= nil then
    own_program = this_program(named_program, opts.cwd)
  end
  if own_program ~= nil and files[1] ~= own_program then own_program = nil end
  if own_program ~= nil then merged, core_grant = granting_core(merged, own_program) end
  if relaunch == nil then
    -- Add only files not already covered by a grant, so a policy at the grant limit is not pushed past it by
    -- duplicate start grants. Under `isolate` file, a grant with `from` shows another file at that name, so only a
    -- grant without `from` covers the program.
    local giving: mut {Rules.Path} = {}
    for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
      if not file or grant.from == nil then giving[#giving + 1] = grant end
    end
    local start_grants = start_grants_of(files, giving, require("cosmic.sandbox").paths(merged), base)
    if #start_grants > 0 then
      local widened, widen_trouble = require("cosmic.sandbox").union(merged, { grants = start_grants })
      if widened == nil then return nil, widen_trouble end
      merged = widened
      local over = unmet(merged)
      if over ~= "" then return unfit(over) end
    end
  end
  local idmap: {integer: boolean} = {}
  local drop: MappedUser?
  if user ~= nil then
    local here, here_why = real_cwd(opts)
    if here == nil then return nil, here_why end
    if opts.own_database == true and named_database ~= nil then
      local share_trouble = share_database(named_database.path, user)
      if share_trouble ~= "" then
        return unplanned("database " .. named_database.path .. ": " .. share_trouble)
      end
    end
    local reached, reach_trouble = reached_by(merged, here, file, user)
    if reached == nil then return unplanned(reach_trouble) end
    idmap = reached
    if namespaced then
      proc = true
      -- The namespace maps this process's own group beside the program's from outside, and the same group id cannot
      -- appear twice.
      if user.gid == effective_group() then
        return unplanned("group " .. tostring(user.gid) .. " is this process's own, which its " ..
            "program's user namespace maps beside the program's: name another group, or a " ..
            "policy that makes no namespace")
      end
    else
      drop = user
    end
  end
  local made_root, root_trouble = held_root(merged, base, idmap, nest, tmp_exec, file, database_bound, relaunch, asked)
  if made_root == nil then return nil, root_trouble end
  local root: raw_process.Unveil? = if made_root ~= false then made_root else nil end
  -- Under `isolate` file, the program runs from its host path. Only a grant without `from` covers it, because a grant
  -- with `from` shows a different file.
  local checked: mut {Rules.Path} = {}
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    if not file or grant.from == nil then checked[#checked + 1] = grant end
  end
  local missing = ungranted(files, checked, base)
  if missing ~= "" then return unplanned(missing) end
  if root ~= nil and link_name ~= nil and root_shows(root, link_name, link_real) then
    path = link_name
  end
  if file and not holds_place(require("cosmic.sandbox").paths(merged), (assert(base, "isolate file starts in a directory"))) then
    return unplanned("under isolate file the root holds only what is granted, so the " ..
        "directory the program starts in, " .. string.format("%q", base) .. ", must be at, " ..
        "beneath or above a grant: grant it, or start in a directory that is")
  end

  local reruns = core_grant ~= nil and reruns_core(merged, core_grant, base)
  local grants, layer, unix = grants_of(merged, base, file, core_grant, reruns, relaunch, root)
  local env = given_env(merged)
  local credentials, untold = credentials_of(merged, env)
  if credentials == nil then return unfit(untold) end
  if relayed then
    for name, value in pairs(require("internal.cosmic.relay_config").proxy_env(require("cosmic.sandbox").loopback(merged), nil, nil, require("cosmic.sandbox").connects(merged))) do
      env[name] = value
    end
  end
  local run_argv = if relaunch ~= nil then relaunched_argv(relaunch, argv, env) else nil end
  local rlimits: mut {string:integer} = require("cosmic.sandbox").rlimits(merged.limits)
  local counted, count_trouble = process_limit(merged, file or isolates(merged, "proc"))
  if counted == nil and count_trouble ~= "" then return unplanned(count_trouble) end
  -- A malformed policy is refused for its own rule even where this root
  -- cannot map a child: the static checks above need no mapped user.
  if user == nil and user_trouble ~= "" then return unplanned(user_trouble) end
  if counted ~= nil then rlimits["nproc"] = counted else rlimits["nproc"] = nil end
  local cgrouped = false
  if merged.limits ~= nil and (merged.limits.memory_bytes ~= nil or merged.limits.cpu_percent ~= nil) then
    cgrouped = true
    local mountinfo, mounts_why = Fs.read("/proc/self/mountinfo")
    if mountinfo == nil then
      return unplanned("where the cgroups are mounted: " .. tostring(mounts_why))
    end
    local points = require("cosmic.child.cgroup").mounts(mountinfo)
    for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
      if grant.letters:find("[wc]") ~= nil then
        local reached = require("cosmic.child.cgroup").reached(named(grant.from or grant.path, base or "."), points)
        if reached ~= "" then return unplanned(reached) end
      end
    end
  end
  local promises: mut {string} = {}
  for _, promise in ipairs(require("cosmic.sandbox").calls(merged)) do
    promises[#promises + 1] = promise
  end
  -- A program that declares loopback addresses, uses a relay, or reaches a unix socket gets its own network namespace
  -- with a loopback. The filter then allows inet sockets (confined to that namespace) when the policy declares a
  -- loopback or `connect`, and unix sockets when granted `u`.
  local inet = #require("cosmic.sandbox").loopback(merged) > 0 or relayed
  -- The relay's own start (`online`) makes inet sockets in this process's
  -- network instead: it connects and resolves itself, and holds no
  -- loopback, `connect` or `u` grant of its own.
  if online and (inet or unix) then
    return unplanned("the relay's policy holds no network of its own")
  end
  local sockets: mut {string} = {}
  if unix then sockets[#sockets + 1] = "unix" end
  if inet or online then sockets[#sockets + 1] = "inet" end
  -- A network namespace from a loopback or `u` grant is identified by this process's namespace (which it must differ
  -- from) and its loopback addresses. The child's [`Sandbox.restrict`] compares these with its own before relying on
  -- the namespace to confine sockets.
  local looped = require("cosmic.sandbox").loopback(merged)
  if #looped > 0 or unix then
    local outside, _ = sys.readlink("/proc/self/ns/net")
    if outside ~= nil then
      env["COSMIC_SANDBOX_OUTSIDE_NET"] = outside .. " " .. table.concat(looped, " ")
    end
  end
  -- Under `nest`, no Landlock ruleset holds the paths because the kernel refuses mounts to a Landlock-restricted
  -- process. The root, which binds only the grants, holds them instead ([`nest_unheld`]). `resolved` is the table
  -- spawn fills with the grants' resolutions.
  local sandbox: raw_process.Sandbox = { unveil = root, grants = if not nest then grants else nil end,
    resolved = if not nest then {} else nil end, promises = promises,
    rlimits = rlimits,
    sockets = sockets, offline = inet or unix, online = online,
    whole = if setup_of(merged).whole == true then true else nil end,
    proc = proc and not file, user = if user ~= nil and drop == nil then user.uid else nil end,
    group = if user ~= nil and drop == nil then user.gid else nil end }
  if root ~= nil and setup_of(merged).tmp == true and not tmpdir_kept(merged, true) then
    env["TMPDIR"] = "/tmp"
  end
  if relaunch ~= nil and database ~= nil then
    -- A start that passes the database as a descriptor hashes that descriptor, which the core then reads. A `nest`
    -- start passes no descriptor, so it hashes the descriptor its root binds the database from.
    local holds, held_why = database_holds(assert(setup_of(merged).database), relaunch, database_bound)
    if not holds then return unplanned(held_why) end
  end
  -- The boot ruleset counts only when it is sent: for a cosmic child (a relaunched core, or this program acting as
  -- its own core), and not under `nest`.
  local boots = (relaunch ~= nil or own_program ~= nil) and not nest
  local over_count = count_refused(merged, nest, file, boots, grants, layer, root)
  if over_count ~= "" then return nil, Failure.new(over_count) end
  return { path = path, env = env, tmp = "", wants_tmp = setup_of(merged).tmp == true and not file,
    keeps_tmpdir = tmpdir_kept(merged, false),
    layer = if boots then layer else nil end,
    sandbox = sandbox, cwd = if file then base else nil end, user = user, drop = drop, nests = nest,
    cgroup_limits = if cgrouped then merged.limits else nil end,
    argv = run_argv, fds = if relaunch ~= nil then relaunch.fds else nil end,
    relay = if relayed then require("cosmic.sandbox").connects(merged) else nil end, credentials = credentials, tailnet_status = resolved.status }
end

--- Builds a policy's start on macOS. Compiles the profile with [`Seatbelt.compile`] (resolving its paths on this
--- host) for spawn to apply before running the program or a cosmic child's core at boot, along with the policy's
--- environment and limits. Returns nil and a failure for policies Seatbelt cannot enforce or does not yet support:
--- its own refusals, `isolate`, `loopback`, `nest`, `from`, `limits.processes`, and a digest without its value. With
--- `connect`, the profile is compiled again once the relay's port is known ([`relay_held`]). Passing `serves_relay`
--- (the port the relay listens on) builds the relay's own start. Acquires no resources.
local function held_by_seatbelt(argv: {string}, opts: Options, policy: Rules.Policy, pty?: Pty,
                                serves_relay?: integer): (Held) | (nil, Failure)
  local SeatbeltMod = require("cosmic.sandbox.seatbelt")
  local joined, why = require("cosmic.sandbox").union(policy)
  if joined == nil then return nil, why end
  local credentials = seatbelt_credentials(joined)
  if credentials ~= "" then return unplanned(credentials) end
  local resolved, unresolved = tailnet_merged(joined, opts)
  if resolved == nil then return nil, unresolved end
  local merged = resolved.merged
  -- The profile holds the addresses the tailnet targets resolved to.
  policy = require("cosmic.sandbox.tailnet").applied(policy, merged)
  local relayed = require("cosmic.sandbox").relayed(merged) or opts.ask_connect ~= nil
  if not relayed and opts.routes ~= nil and next(opts.routes) ~= nil then
    return unfit(UNRELAYED_ROUTES)
  end
  if not relayed and opts.ask_connect ~= nil then return unfit(UNRELAYED_ASK) end
  -- The child leads its own session so it has no controlling terminal (the caller's terminal would let it push input
  -- into the caller's session). Because a session is also its own process group, a start that asks for the caller's
  -- group is refused rather than given another.
  if opts.process_group == false then
    return unplanned("a policy's child on macOS leads a session, and so a process group, of " ..
        "its own, so process_group = false is refused")
  end
  -- When stdin is on the pty's slave, that slave is the child's controlling terminal. The profile grants both it and
  -- /dev/tty.
  local terminal = if pty ~= nil and pty.streams[0] == true then pty.name else nil end
  -- This program (when granted) and any program on a `database` run as their core, as on Linux ([`core_of`]).
  -- Otherwise the launcher would fork and unpack a core into a cache the profile does not grant. The profile grants
  -- the core `rx`. When it runs on a database, the profile grants the database `r` only, because the core opens it
  -- read-only and immutable.
  local core_found, core_trouble = core_of(argv, opts, merged, nil, opts.cwd, SeatbeltMod.grants(policy))
  if core_found == nil then return nil, core_trouble end
  local relaunch: Proc.Relaunch? = if core_found ~= false then core_found else nil end
  local core: string?
  local sealed: string?
  if relaunch ~= nil then
    local core_file = assert(relaunch.argv[1], "a relaunch leads with its core")
    local real, real_trouble, errno = sys.realpath(core_file)
    if real == nil then
      return nil, Failure.within(Failure.of_errno(errno, real_trouble), "sandbox: " .. core_file)
    end
    core = real
    merged = granting_relaunch(merged, real, relaunch)
    if relaunch.argv[2] == "--database" then sealed = relaunch.argv[3] end
  end
  local path = core or argv[1]!
  if core == nil and not path:find("/", 1, true) then
    local real, trouble = Hold.found_program(path)
    if real == nil then return nil, trouble! end
    path = real
  end
  -- An xcrun shim in /usr/bin (git, python3, make, ...) needs more than a start grants ([`Rules.loaders`]). Instead,
  -- the start runs the developer directory's tool that the shim would run, with the SDKROOT xcrun would set and the
  -- given argv. For a script whose interpreter is a shim, it runs the tool with the script ahead of its arguments.
  local sdkroot: string? = nil
  local shim_of: string? = nil
  local shim_argv: {string}? = nil
  if core == nil then
    local shim = require("cosmic.sandbox").xcrun_start(path!, opts.cwd, given_env(merged))
    if shim ~= nil then path, sdkroot, shim_of = shim.tool, shim.sdkroot, path end
    local head = shim and shim.argv
    if head ~= nil then
      local words: mut {string} = {}
      for _, word in ipairs(head) do
        words[#words + 1] = word
      end
      for i = 2, #argv do
        words[#words + 1] = argv[i]
      end
      shim_argv = words
    end
  end
  -- If the profile does not grant the program or its `#!` interpreter, exec fails with EPERM. Checking them here
  -- reports that failure in words.
  local found_files, loader_trouble = require("cosmic.sandbox").loaders(path, opts.cwd, given_env(merged))
  if found_files == nil and shim_of ~= nil then
    return nil, Failure.within(loader_trouble!, "sandbox: " .. shim_of .. " runs " .. tostring(path))
  end
  if found_files == nil then return nil, loader_trouble! end
  local files = found_files
  -- A script that the tool runs is a start file, like one the kernel runs.
  if shim_argv ~= nil then
    local given = assert(shim_of)
    if given:sub(1, 1) ~= "/" and opts.cwd ~= nil then given = opts.cwd .. "/" .. given end
    local script, script_trouble, errno = sys.realpath(given)
    if script == nil then
      return nil, Failure.within(Failure.of_errno(errno, script_trouble), "sandbox: " .. given)
    end
    local with_script: mut {string} = { script }
    for _, file in ipairs(found_files) do
      with_script[#with_script + 1] = file
    end
    files = with_script
  end
  -- As under Landlock, the start grants `rx` to a host program and the interpreters its start reads. This is the
  -- starter's need, not the program's right. A relaunched core is granted above.
  if relaunch == nil then
    local start_grants = start_grants_of(files, require("cosmic.sandbox").paths(merged), require("cosmic.sandbox").paths(merged), opts.cwd)
    policy = with_grants(policy, start_grants)
    local widened, widen_trouble = require("cosmic.sandbox").union(merged, { grants = start_grants })
    if widened == nil then return nil, widen_trouble end
    merged = widened
  end
  local options, resolve_trouble = SeatbeltMod.resolve(policy, opts.cwd, core, sealed, terminal)
  if options == nil then return nil, Failure.within(resolve_trouble!, "sandbox") end
  options.serves_relay = serves_relay
  -- A cosmic child holds itself to the profile at boot. The profile grants only `r` on its core and on this program,
  -- so the child runs neither again. The trampoline holds the relay, because its profile is the start's.
  local booted = relaunch ~= nil and serves_relay == nil and core ~= nil and
    startable(core, require("cosmic.sandbox").paths(merged), opts.cwd)
  for name in pairs(setup_of(merged).set_env or {}) do
    if name:sub(1, 5) == "DYLD_" then booted = false end
  end
  for _, name in ipairs(require("cosmic.sandbox").env(merged)) do
    if name:sub(1, 5) == "DYLD_" and sys.getenv(name) ~= nil then booted = false end
  end
  options.booted = booted
  -- The relay's port is known only after it starts serving. A placeholder port lets this compile refuse what the
  -- profile cannot hold before anything starts. [`relay_held`] compiles it again with the real port.
  if relayed then options.relay_port = 65535 end
  local profile, compile_trouble = SeatbeltMod.compile(policy, options)
  if profile == nil then return nil, Failure.within(compile_trouble, "sandbox") end
  local missing = ungranted(files, require("cosmic.sandbox").paths(merged), opts.cwd)
  if missing ~= "" then return unplanned(missing) end
  local env = given_env(merged)
  local secrets, untold = credentials_of(merged, env)
  if secrets == nil then return unfit(untold) end
  if sdkroot ~= nil then env["SDKROOT"] = sdkroot end
  -- The profile lets a program stat its directory but not read it. Without read access, getcwd(3) fails, and a shell
  -- (bash as /bin/sh) started there prints "shell-init: error retrieving current directory". A shell accepts PWD
  -- instead once stat confirms it names that directory. If the policy does not name PWD (by `env` or `set_env`), the
  -- start sets PWD alone without granting permission to list the directory. getcwd(3) in another program still fails
  -- there. The program learns its directory's real path, which it could stat its way to anyway.
  local names_pwd = (setup_of(merged).set_env or {})["PWD"] ~= nil
  for _, name in ipairs(require("cosmic.sandbox").env(merged)) do
    if name == "PWD" then names_pwd = true end
  end
  if not names_pwd then
    local here, _ = sys.realpath(opts.cwd or ".")
    if here ~= nil then env["PWD"] = here end
  end
  local run_argv = if relaunch ~= nil then relaunched_argv(relaunch, argv, env) else shim_argv end
  local database = setup_of(merged).database
  if relaunch ~= nil and database ~= nil then
    local holds, held_why = database_holds(database, relaunch)
    if not holds then return unplanned(held_why) end
  end
  local sandbox: raw_process.Sandbox = {
    seatbelt = { profile = profile.text, parameters = profile.parameters, boot = booted },
    rlimits = profile.rlimits,
  }
  return { path = path, env = env, tmp = "", wants_tmp = setup_of(merged).tmp == true, tmp_parameter = profile.tmp,
    keeps_tmpdir = tmpdir_kept(merged, false),
    sandbox = sandbox, nests = false, seatbelt = true, argv = run_argv,
    fds = if relaunch ~= nil then relaunch.fds else nil end, relay = if relayed then require("cosmic.sandbox").connects(merged) else nil end, credentials = secrets, tailnet_status = resolved.status,
    seatbelt_policy = policy, seatbelt_options = options }
end

--- Prepares a policy for starting a child in a web page, where the host (core/wasm/host.mjs) holds the child to it.
--- Fails if the host cannot hold the policy. The program needs `rx`, or the start grants `rx` to a file that the
--- policy lets the child neither write nor replace. As on Linux, the child reads that file once and does not run it
--- again.
local function held_by_page(argv: {string}, opts: Options, policy: Rules.Policy): (Held) | (nil, Failure)
  local Page = require("cosmic.sandbox.page")
  local merged, why = require("cosmic.sandbox").union(policy)
  if merged == nil then return nil, why end
  local lacks = Page.unsupported(merged)
  if lacks ~= "" then return unplanned(lacks) end
  if opts.routes ~= nil or opts.ask_connect ~= nil or opts.tailnet ~= nil or opts.tailscale ~= nil then
    return unplanned("routes, ask_connect, tailnet and tailscale need the network relay, which cannot run in a web page")
  end
  local program = argv[1]!
  if not program:find("/", 1, true) then
    local found, absent = Hold.found_program(program)
    if found == nil then return nil, absent end
    program = found
  end
  local real, trouble, errno = sys.realpath(if opts.cwd ~= nil then named(program, opts.cwd) else program end)
  if real == nil then
    return nil, Failure.within(Failure.of_errno(errno, trouble), "sandbox: " .. program)
  end
  local paths = require("cosmic.sandbox").paths(merged)
  local missing = ungranted({ real }, paths, opts.cwd)
  if missing ~= "" and not startable(real, paths, opts.cwd) then return unplanned(missing) end
  local plan, unread = Page.plan(merged, opts.cwd)
  if plan == nil then return nil, unread end
  for _, cap in ipairs(plan.caps) do
    if beneath(real, cap.path) and not lettered(cap.letters, "x") then
      return unplanned("the cap of " .. cap.path .. " leaves no x on the program " .. real)
    end
  end
  return { path = real, env = given_env(merged), tmp = "", wants_tmp = setup_of(merged).tmp == true,
    keeps_tmpdir = tmpdir_kept(merged, false), sandbox = {}, page = plan, nests = false }
end

--- How long a relay has to report that it is serving after it starts.
local RELAY_READY_NS <const> = Clock.seconds(30)

--- What a start needs from the relay before starting the program, so that a start that cannot prepare one fails with
--- nothing running.
local record RelayPrep
  --- The directory holding the database the relay runs on, which the start
  --- removes once the relay has opened it.
  dir: string
  --- The policy the relay's process is started under.
  policy: Rules.Policy
  --- The relay's config, one line of query text ([`RelayConfig.encode`]).
  config: string
  --- Where its decision lines go.
  log: RelayLog | integer
  --- What the relay is told and handed. The start closes it if the relay never starts; the relay's handle closes it
  --- once the relay has started.
  handover: RelayConfig.Handover
  --- Whether the relay is held by Seatbelt and listens on the host's
  --- loopback itself, as on macOS ([`internal.cosmic.relay_config`]'s `listeners`).
  seatbelt: boolean
  --- The token the program presents to a relay on the host's loopback. Nil on Linux, where listeners are in the
  --- program's own network.
  token?: string
  --- The host loopback port that a Seatbelt relay listens on. Nil on Linux.
  port?: integer
  --- The channel over which the relay asks this process for routed connections. Set when the start routes a target
  --- ([`Options.routes`] or a tailnet node) or is asked about other targets ([`Options.ask_connect`]).
  route?: RelayRoute
end

--- The descriptor for the relay's end of the route channel: past its listener channel (3) on Linux, and past its two
--- listeners (3 and 4) on macOS.
local ROUTE_FD <const> = 5

--- The channel over which a relay asks this process for routed connections ([`internal.cosmic.relay_route`]), and
--- what makes them.
local record RelayRoute
  --- This process's end, which [`serve_route`] serves.
  mine: RawSocket.Socket
  --- The relay's end, handed at [`ROUTE_FD`] and closed here once the
  --- relay holds it.
  theirs: RawSocket.Socket
  --- Called with the reason when a connection fails ([`Options.route_failed`]).
  failed?: RelayRouteServe.Failed
  --- Makes each connection and refuses targets that are not routed.
  dial: RelayRouteServe.Dial
  --- Callback asked about a target that no grant matches ([`Options.ask_connect`]).
  decide?: RelayRouteServe.Decide
  --- Whether `mine` is served, and so closed by the task serving it.
  mut serving: boolean
end

--- The database a relay runs on, in a directory of its own.
local record RelayProgram
  dir: string
  path: string
  --- The SHA-256 of the file, in hex, which the start holds it to.
  digest: string
end

--- Seals `main` ([`RELAY_MAIN`] or [`RELAY_CREDENTIAL_MAIN`]) and its dependencies into a dedicated directory. The
--- directory is readable and searchable by the user that a root caller's program runs as (unlike the 0700 directory
--- [`StartFiles.mkdtemp`] creates). The start removes the directory once the relay opens the database, before the
--- program exists. Returns nil and a reason if this program does not carry the module or cannot write the database.
local function seal_relay(main: string): RelayProgram?, string
  local found, names = pcall(Store.closure, { main })
  if not found then
    return nil, "this program does not carry " .. main .. ", the relay's program (" ..
      (tostring(names):gsub("^.-:%d+: ", "")) .. "): a policy with connect needs a program that has it"
  end
  local made, dir_trouble = require("internal.cosmic.start_files").mkdtemp("cosmic-relay-")
  if made == nil then return nil, tostring(dir_trouble) end
  local dir: string = made
  local function fail(why: string): nil, string
    local _, _ = Fs.remove_tree(dir)
    return nil, why
  end
  local searchable, search_trouble = sys.chmod(dir, 0x1ed)
  if not searchable then return fail(dir .. ": " .. search_trouble) end
  local path = dir .. "/relay.db"
  -- Omit the CA roots that the closure pulls in: a relay either forwards bytes without checking peers or is told whom
  -- to trust ([`RelayConfig.Config`]'s `trust`).
  local sealed, digest, seal_trouble = pcall(function(): string?, string
    local sealed_digest, why = Store.seal(names, path, { main = main, data = false })
    if sealed_digest == nil then return nil, tostring(why) end
    return sealed_digest, ""
  end)
  if not sealed then return fail(main .. ": " .. (tostring(digest):gsub("^.-:%d+: ", ""))) end
  if not digest is string then return fail(path .. ": " .. tostring(seal_trouble)) end
  local shared, share_trouble = sys.chmod(path, 0x1a4)
  if not shared then return fail(path .. ": " .. share_trouble) end
  return { dir = dir, path = path, digest = digest }, ""
end

--- Returns a hex token of 32 random bytes from the system's secure source for a relay on the host's loopback, which
--- every user on the host can reach. Returns nil and a reason if the source fails.
local function relay_token(): string?, string
  local bytes, why = sys.entropy(32)
  if bytes == nil then return nil, "the relay's token: " .. why end
  return (bytes:gsub(".", function(byte: string): string
    return ("%02x"):format(byte:byte()!)
  end)), ""
end

--- Plans the route needed by the merged policy's `connect` using [`internal.cosmic.route_plan`], from `opts` and the
--- node's `status` as read by the start. Binds the route into `handover`: its descriptor at [`ROUTE_FD`], its
--- config's `routed`, `asks` and `route_fd`, and its `close` (which closes both ends if the route is not yet served).
--- Returns nil and "" if nothing is routed or asked, or nil and a reason on failure.
local function relay_route(connect: {string}, opts: Options, status: TsStatus.Status?,
                           handover: RelayConfig.Handover): RelayRoute?, string
  local plan, plan_trouble = require("internal.cosmic.route_plan").of(connect, { routes = opts.routes, node = opts.tailnet,
    status = status, suffix = opts.tailnet_suffix })
  if plan == nil then return nil, plan_trouble end
  local routed = plan.routed
  local decide = opts.ask_connect
  if #routed == 0 and decide == nil then return nil, "" end
  if not Poll.in_task() then
    if decide ~= nil then
      return nil, "ask_connect is answered by this process, which serves the relay in a task of Poll.run: start the child in one"
    end
    local how = if plan.own == 0 then "goes through this process's tailnet node, which serves" else
      "is routed by this process, which serves" end
    return nil, "connect \"" .. routed[1]! .. "\" " .. how .. " the relay in a task of Poll.run: start the child in one"
  end
  local pair, pair_trouble = require("internal.cosmic.socket").pair()
  if pair == nil then return nil, "the relay's route: " .. pair_trouble end
  local mine, theirs = assert(pair[1]), assert(pair[2])
  local route: RelayRoute = { mine = mine, theirs = theirs, serving = false, dial = plan.dial, failed = opts.route_failed,
    decide = decide }
  handover.fds[ROUTE_FD] = theirs:fd()
  handover.config.route_fd = ROUTE_FD
  if #routed > 0 then handover.config.routed = routed end
  if decide ~= nil then handover.config.asks = true end
  local closing = handover.close
  handover.close = function()
    closing()
    local _, _ = theirs:close()
    if not route.serving then local _, _ = mine:close() end
  end
  return route, ""
end

--- Prepares what a relay needs before starting a program for a policy with `connect`: the host's own addresses, the
--- sealed database, and the config. Under Seatbelt (`seatbelt`), this also includes listeners on the host's loopback
--- and a token. Returns nil and a reason on failure, with nothing left running.
local function prepare_relay(connect: {string}, opts: Options, held: Held, seatbelt: boolean): RelayPrep?, string
  local status, credentials = held.tailnet_status, held.credentials or {}
  local Relay = require("internal.cosmic.relay_config")
  local RelayStarter = require("internal.cosmic.relay_start")
  -- A descriptor given as the relay's log becomes the relay's standard error. Like any sandboxed process, the relay
  -- refuses a terminal there, so report that naming the option rather than the relay's start. Descriptors this
  -- program keeps for itself raise when checked because every binding refuses them.
  local logged = opts.relay_log
  if logged is integer then
    local looked, terminal = pcall(isatty, logged)
    if not looked then
      return nil, "relay_log " .. tostring(logged) .. " is a descriptor this program keeps for itself"
    elseif terminal then
      return nil, "relay_log " .. tostring(logged) .. " is a terminal, which a sandboxed relay may not hold as its " ..
        "standard error: give a pipe, or \"inherit\" where this process's standard error is not one"
    end
  end
  -- The host's own addresses are read once, here: an address the host gains
  -- while the program runs is not refused by this relay.
  local trust: string? = nil
  if #credentials > 0 then
    local pem, trust_trouble = RelayStarter.trust()
    if pem == nil then return nil, trust_trouble end
    trust = pem
  end
  local addresses, address_trouble = Relay.host_addresses()
  if addresses == nil then return nil, address_trouble end
  local token: string?
  if seatbelt then
    local drawn, token_trouble = relay_token()
    if drawn == nil then return nil, token_trouble end
    token = drawn
  end
  local program, seal_trouble = seal_relay(if #credentials > 0 then RELAY_CREDENTIAL_MAIN else RELAY_MAIN end)
  if program == nil then return nil, seal_trouble end
  local handover, handover_trouble = RelayStarter.handover(connect, addresses)
  if handover == nil then
    local _, _ = Fs.remove_tree(program.dir)
    return nil, handover_trouble
  end
  local port: integer?
  if seatbelt then
    local held_port, loopback_trouble = RelayStarter.hold_loopback(handover)
    if held_port == nil then
      local _, _ = Fs.remove_tree(program.dir)
      return nil, loopback_trouble
    end
    port = held_port
  end
  local asked_log = opts.relay_log
  local log: RelayLog | integer = if asked_log ~= nil then asked_log else "null" end
  local config = handover.config
  config.log = if log == "null" then "null" else "stderr" end
  config.token = token
  if trust ~= nil then
    local pair = assert(held.pair, "a start with credentials has their hosts' certificate")
    config.credentials, config.trust, config.cert, config.cert_key = credentials, trust, pair.cert, pair.key
  end
  -- `program.digest` is the hex SHA-256 [`Store.seal`] hashed the file to,
  -- which is what `$.database.sha256` holds; [`Rules.union`] checks it anyway.
  local policy = RelayStarter.policy(program.path, program.digest, seatbelt)
  local route, route_trouble = relay_route(connect, opts, status, handover)
  if route_trouble ~= "" then
    local _, _ = Fs.remove_tree(program.dir)
    handover.close()
    return nil, route_trouble
  end
  return { dir = program.dir, policy = policy, config = Relay.encode(config), log = log,
    handover = handover, seatbelt = seatbelt, token = token, port = port, route = route }, ""
end

--- Starts serving `prep`'s route, if it has one, once the relay holds its end. Serves this process's end in a task
--- until the relay exits and closes its end.
local function serve_route(prep: RelayPrep)
  local route = prep.route
  if route == nil then return end
  route.serving = true
  local _, _ = route.theirs:close()
  local mine, dial, failed, decide = route.mine, route.dial, route.failed, route.decide
  Poll.spawn(function()
    require("internal.cosmic.relay_route").serve(mine:fd(), dial, nil, failed, decide)
    local _, _ = mine:close()
  end)
end

--- Removes the database `prep` sealed, which the relay has opened or never
--- will.
local function abandon_relay(prep: RelayPrep?)
  if prep ~= nil then
    local _, _ = Fs.remove_tree(prep.dir)
  end
end

--- A started relay process and its standard output line reader, which the start reads through two stages.
local record RelayLaunch
  handle: Handle
  lines: Stream.Lines
end

--- Kills `relay` at once and closes its handover when a start does not proceed.
local function kill_relay(relay: Handle)
  local _, _ = sys.kill(target(relay), sys.SIGKILL)
  local _, _ = end_or_kill(relay)
  local _handover = relay._handover
  if _handover ~= nil then _handover.close() end
end

--- Returns the error message when a relay ends without the line a start waits for. The message reports `how` the
--- relay ended and `read_trouble` for why its output failed.
local function relay_ended(relay: Handle, read_trouble: string, log: RelayLog | integer): string
  local ended, _ = end_or_kill(relay)
  -- This process's task was cancelled as it waited; the relay did nothing.
  if read_trouble == Poll.CANCELLED then return Poll.CANCELLED end
  local signal = if ended ~= nil then ended.signal else nil end
  local how = if signal ~= nil then "signal " .. tostring(signal) else
    "status " .. (if ended ~= nil and ended.code ~= nil then tostring(ended.code) else "unknown" end) end
  return "the relay ended (" .. how .. ") before it served" ..
    (if read_trouble ~= "" then ": " .. read_trouble else "" end) ..
    (if log ~= "null" then "" else "; start with relay_log = \"inherit\" to see why" end)
end

--- Reads the relay's next line and expects `wanted`. Returns true on a match, or false and a reason after ending the
--- relay. If the relay wrote `error: why`, returns why.
local function relay_says(launch: RelayLaunch, wanted: string, log: RelayLog | integer): boolean, string
  local line, read_trouble = launch.lines:next()
  if line == wanted then return true, "" end
  if line is string then
    kill_relay(launch.handle)
    return false, (line:gsub("^error: ", ""))
  end
  return false, relay_ended(launch.handle, if read_trouble ~= nil then tostring(read_trouble) else "" end, log)
end

--- Returns nil and a failure for a relay `trouble`, with kind "cancelled" if the starting task was cancelled.
local function relay_refused(trouble: string): nil, Failure
  if trouble == Poll.CANCELLED then return nil, Failure.cancelled("child: start: " .. trouble) end
  return refuse("start: sandbox: relay: " .. trouble)
end

--- Waits for the relay to report that it is serving, which it does once the program's listeners have reached it.
--- Clears the relay's deadline afterward so it lives as long as the program does.
local function await_relay(launch: RelayLaunch, log: RelayLog | integer): boolean, string
  local said, why = relay_says(launch, "ready", log)
  if not said then return false, why end
  launch.handle._deadline = nil
  return true, ""
end

--- Merges `layer` and resolves each path grant without `from` to its real path ([`Sandbox.real`]), relative to `base`
--- when needed. The kernel matches real paths, whereas [`Sandbox.intersect`] matches paths as written. Resolving
--- first ensures a symlink in one layer matches its target in another (never granting more than both allow) and a
--- relative grant matches an absolute one.
local function resolved(layer: Rules.Policy, base: string): (Rules.Policy) | (nil, Failure)
  local SandboxRules = require("cosmic.sandbox")
  local merged, why = SandboxRules.union(layer)
  if merged == nil then return nil, why end
  local grants: mut {Rules.Grant} = {}
  for _, grant in ipairs(merged.grants or {}) do
    if grant is Rules.Path and grant.from == nil then
      local real, real_why = SandboxRules.real(named(grant.path, base))
      if real == nil then return nil, real_why end
      grants[#grants + 1] = { path = real, letters = grant.letters }
    else
      grants[#grants + 1] = grant
    end
  end
  return { ...merged, grants = grants }
end

--- Returns the policy that `opts` holds a child to: `policy` intersected with each of `layers`
--- ([`Sandbox.intersect`]), each first resolved ([`resolved`]). Returns false if neither is set, or fails if a layer
--- is refused or the layers do not intersect.
local function policy_of(opts: Options): (Rules.Policy | false) | (nil, Failure)
  local layers = opts.layers
  if layers == nil then
    local given = opts.policy
    if given == nil then return false end
    return given
  end
  local base, base_why = real_cwd(opts)
  if base == nil then return nil, base_why end
  local all: mut {Rules.Policy} = {}
  local given = opts.policy
  if given ~= nil then
    local held, why = resolved(given, base)
    if held == nil then return nil, Failure.within(why, "sandbox: policy") end
    all[1] = held
  end
  for i, layer in ipairs(layers) do
    local held, why = resolved(layer, base)
    if held == nil then
      return nil, Failure.within(why, "sandbox: layers[" .. tostring(i) .. "]")
    end
    all[#all + 1] = held
  end
  local met, why = require("cosmic.sandbox").intersect(table.unpack(all))
  if met == nil then return nil, Failure.within(why, "sandbox: layers") end
  return met
end

--- Returns the policy that [`Child.start`] holds its child to for `opts`: `policy`, or with `layers`, their
--- intersection with each path grant resolved to its real path ([`Options.layers`]). Returns false if neither is set,
--- or nil and a [`Failure`] if the layers are refused or do not intersect.
function Child.policy_of(opts: Options): (Rules.Policy | false) | (nil, Failure)
  return policy_of(opts)
end

--- The relay that [`start`]'s held child uses to reach the network, started before the program. Holds its
--- preparation, the program's end of the channel it waits on (Linux), and the relay's launch, each nil if `held`
--- names no relay. Returns nil and a reason if the relay cannot start, ending everything it created.
local record StartedRelay
  prep: RelayPrep?
  channel: {integer}?
  early: RelayLaunch?
end

local function start_relay(held: Held, opts: Options): StartedRelay?, string
  local held_relay = held.relay
  local prep: RelayPrep?
  local channel: {integer}?
  local early: RelayLaunch?
  if held_relay ~= nil and held.seatbelt == true then
    -- The relay starts first on the listening sockets bound during preparation. It opens its database, which is then
    -- removed, and serves before the program exists. The program's profile and environment name its port.
    local made, relay_trouble = prepare_relay(held_relay, opts, held, true)
    if made == nil then
      return nil, relay_trouble
    end
    prep = made
    local began_ok, began, began_trouble = pcall(Relays.begin, made, nil)
    local launched: RelayLaunch? = if began_ok then began else nil end
    local launch_trouble = if began_ok then began_trouble else tostring(began) end
    abandon_relay(made)
    local started = launched
    if started ~= nil then
      local awaited, served, await_trouble = pcall(await_relay, started, made.log)
      if not awaited then
        kill_relay(started.handle)
        launched, launch_trouble = nil, tostring(served)
      else
        launch_trouble = await_trouble
        if not served then launched = nil end
      end
    end
    local served_relay = launched
    if served_relay ~= nil then
      launch_trouble = relay_held(held, assert(made.port), assert(made.token))
      if launch_trouble ~= "" then
        kill_relay(served_relay.handle)
        launched = nil
      end
    end
    if launched == nil then
      made.handover.close()
      return nil, launch_trouble
    end
    -- The program gets no descriptor of the relay's listeners. Seatbelt does not refuse accept() on an inherited
    -- listener, and any host user can connect to the port. Inheriting it would give the program a path that bypasses
    -- both the token and the relay. This process keeps the handover's listener descriptors until the program settles,
    -- so the port its profile reaches stays bound after the relay dies ([`Relays.lost`]). The program and its process
    -- group end with this process (`ends_with_parent`). Otherwise the program would outlive this process, and once
    -- the relay ends (when its standard input closes), another process could bind the port that the program's profile
    -- still reaches. TODO: a descendant that leaves the group or outlives the program still reaches the port;
    -- core/sandbox_rules.c's `watch_parent` says what ending it needs.
    early = launched
  elseif held_relay ~= nil then
    -- The relay starts first and opens its database before the program
    -- exists: the database is then removed, so no program can swap it
    -- while the relay opens it. The relay waits for the program's
    -- listeners on its end of this channel.
    local made, relay_trouble = prepare_relay(held_relay, opts, held, false)
    if made == nil then
      return nil, relay_trouble
    end
    prep = made
    local pair, pair_trouble = raw.stream_pair()
    if pair == nil then
      abandon_relay(made)
      made.handover.close()
      return nil, pair_trouble
    end
    channel = pair
    local began_ok, began, began_trouble = pcall(Relays.begin, made, pair[2])
    local launched: RelayLaunch? = if began_ok then began else nil end
    local launch_trouble = if began_ok then began_trouble else tostring(began) end
    local _, _ = sys.close(pair[2]!)
    abandon_relay(made)
    if launched == nil then
      local _, _ = sys.close(pair[1]!)
      made.handover.close()
      return nil, launch_trouble
    end
    early = launched
  end
  if prep ~= nil then serve_route(prep) end
  return { prep = prep, channel = channel, early = early }, ""
end

--- Returns which limit in `held`'s policy exceeds this process's hard limit, which a child cannot raise, or "" for
--- none. [`Hold.process_limit`] refuses `processes` before the start. The rest are reported by the start's refusal,
--- since a process with CAP_SYS_RESOURCE may raise them.
local function over_hard_limit(held: Held): string
  local rlimits = held.sandbox.rlimits or {}
  for _, limit in ipairs({
      { field = "open_files", name = "nofile", resource = sys.RLIMIT_NOFILE },
      { field = "file_bytes", name = "fsize", resource = sys.RLIMIT_FSIZE },
      { field = "cpu_seconds", name = "cpu", resource = sys.RLIMIT_CPU },
  }) do
    local wanted = rlimits[limit.name]
    local own, _ = sys.getrlimit(limit.resource)
    if wanted ~= nil and own ~= nil and own.hard < wanted then
      return ": limits." .. limit.field .. " " .. tostring(wanted) .. " is above this process's own hard limit, " ..
        tostring(own.hard) .. ", which a child cannot raise"
    end
  end
  return ""
end

--- Returns what [`start`] appends to `trouble` (spawn's refusal with `errno`) to explain why it may have failed, or
--- "" if it has nothing to add. `path` is the file the start ran.
local function spawn_hint(trouble: string, errno: integer, held: Held?, argv: {string}, opts: Options,
                          path: string?, slots: {integer:integer}): string
  if held ~= nil and errno == sys.EPERM and trouble:find(":", 1, true) == nil then
    local over = over_hard_limit(held)
    if over ~= "" then return over end
  end
  if held ~= nil and held.seatbelt == true and errno == sys.ENOSYS then
    return ": this system has no sandbox_init_with_parameters, which holds a " ..
      "policy's child by Seatbelt"
  elseif held ~= nil and held.seatbelt == true and errno == sys.EPERM and
      trouble:find("execve", 1, true) ~= nil then
    -- The profile held the start itself: what it runs is the one thing it
    -- must grant.
    return ": a child held by Seatbelt needs an `rx` grant for its program, " ..
      "and the \"system\" profile for the host's own files it loads; a start with `limits` " ..
      "or a pty runs this program first, which a cosmic child under a policy is granted " ..
      "`r` and not `rx`"
  elseif held ~= nil and errno == sys.ENOSYS then
    return ": a policy is held by Landlock and seccomp, which only Linux gives"
  elseif held ~= nil and errno == sys.ELOOP then
    return ": a link loop, or a grant reached through a link that leads out of another grant it is beneath " ..
      "and is not the system's (root's, in a directory only root writes), or out of a grant that gives w or c, " ..
      "which a program a sandbox held may have put there (core/sandbox_rules.c's cosmic_grant_open); grant the " ..
      "real path"
  elseif (errno == sys.ENOENT or errno == sys.ENOTDIR) and missing_cwd(opts) then
    return ": cwd " .. string.format("%q", opts.cwd) .. " does not exist"
  elseif errno == sys.ENOENT and unfound_name(argv[1]!, opts.cwd) then
    -- Proc.find is offered only where it finds the name: a sandbox holding
    -- this process may have none of the system's programs, and says so
    -- itself before this.
    local bare = argv[1]!
    local name = string.format("%q", bare)
    local on_path, _ = Proc.find(bare)
    if on_path == nil then
      return ": " .. name .. " is run as a path, with no PATH search, and no directory of " ..
        "this process's PATH holds a program it may run there either"
    end
    return ": " .. name .. " is run as a path, with no PATH search; Proc.find(" ..
      name .. ") returns where a shell would find it: " .. on_path
  elseif errno == sys.EINVAL or errno == sys.EMFILE then
    return descriptor_limit_hint(slots)
  elseif (errno == sys.EACCES or errno == sys.EPERM) and not string.find(tostring(trouble), ":", 1, true) and
      opts.credentials == nil then
    -- A bare refusal with no step named means running the program or entering its directory failed. Name the file the
    -- start ran, which is not always argv[1]: a cosmic program runs by its core, and a root caller's child runs by a
    -- copy of it (cosmic/child/hold.tl's `shared_core`).
    return ": running " .. string.format("%q", tostring(path)) ..
      " (the program, or the interpreter it starts through)" ..
      (if held ~= nil then
        ": a program to run needs an `rx` grant on it in this start's policy, and in any sandbox holding this process"
        else
        ": a sandbox holding this process gives no `rx` there, or the file's mode refuses it"
        end) ..
      (if opts.cwd ~= nil then "; or its directory, " .. string.format("%q", opts.cwd) .. ", cannot be entered" else "" end)
  end
  return ""
end

--- Returns the descriptors past stdio that [`start`] hands the child, from `slots` and `held`'s relaunch. Refuses a
--- terminal on any descriptor the child would hold under a policy (which can inject input via TIOCSTI into the
--- caller's session), a file open for appending, and any descriptor `nest` cannot take. Returns nil and a reason when
--- it refuses.
local function held_slots(held: Held?, slots: {integer:integer}, pty?: Pty): {integer:integer}?, string
  -- No call of a page puts input into a terminal.
  if held ~= nil and held.page == nil then
    -- A terminal on any descriptor the child holds, not only stdio, lets it inject input (TIOCSTI) into the caller's
    -- session. The descriptors the runtime retains of its own (its artifact and core) are files, and every binding
    -- refuses them by raising; any other error is raised again.
    for number = 0, 2 do
      local fd = slots[number] or number
      if not (pty ~= nil and pty.streams[number] == true) and isatty(fd) then
        return nil, "terminal stdio[" .. tostring(number) .. "] needs a pty relay: run it with HeldRun.run (cosmic.sandbox.held_run)"
      end
    end
    for number, fd in pairs(slots) do
      if number <= 2 then continue end
      local looked, terminal = pcall(isatty, fd)
      if not looked then
        if not tostring(terminal):find("retained", 1, true) then error(terminal, 0) end
      elseif terminal then
        return nil, "terminal fds[" .. tostring(number) .. "] is a terminal, which a held program cannot use: pass a pipe"
      end
    end
  end
  if held ~= nil then
    local why = refused_descriptor(slots, held.nests)
    if why ~= "" then
      return nil, why
    end
  end
  local extra: mut {integer:integer} = {}
  for number, fd in pairs(slots) do
    if number > 2 then
      extra[number] = fd
    end
  end
  if held ~= nil and held.fds ~= nil then
    for number, fd in pairs(held.fds) do
      if slots[number] ~= nil then
        return nil, "fds[" .. tostring(number) .. "] is reserved for this program's " ..
          "relaunch (its artifact, core or database): choose another"
      end
      extra[number] = fd
    end
  end
  return if next(extra) ~= nil then extra else nil end, ""
end

--- Removes what a failed start made for its child: the `tmp` directory and `cgroup`.
local function unmake(held: Held?, cgroup: Cgroup.Made?)
  if held ~= nil and held.tmp ~= "" then local _, _ = Hold.remove_tmp(held.tmp, held.tmp_above) end
  if cgroup ~= nil then
    local _, _ = sys.close(cgroup.procs)
    local _ = require("cosmic.child.cgroup").remove(cgroup.path)
  end
end

--- Runs [`start`] under `policy`, which grants `secured`'s file when the policy has a `credential` grant.
local function start_under(argv: {string}, opts: Options, policy: Rules.Policy?, secured: RelayStart.Secured?, pty?: Pty,
                           serves_relay?: integer, relays?: boolean): (Handle) | (nil, Failure)
  -- Refuse an explicit terminal before inspecting any platform policy:
  -- it needs a relay even on a host that cannot apply that policy.
  if policy ~= nil and not Hold.holds_by_page() then
    local stdin, stdout, stderr = opts.stdin, opts.stdout, opts.stderr
    local streams = { if stdin is integer then stdin else -1 end, if stdout is integer then stdout else -1 end,
      if stderr is integer then stderr else -1 end }
    for i, stream in ipairs(streams) do
      if stream >= 0 and isatty(stream) then
        return refuse("start: sandbox: terminal stdio[" .. tostring(i - 1) .. "] needs a pty relay: run it with HeldRun.run (cosmic.sandbox.held_run)")
      end
    end
  end
  local mounted = Mounts.now
  if policy ~= nil and mounted ~= nil and mounted.within(opts.cwd) then
    return refuse("start: " .. (if opts.cwd ~= nil then "cwd" else "the current directory" end) ..
        " is in a mounted volume, which a program under a policy does not have: name another in cwd")
  end
  -- It finds the directories of the system by the system's names.
  if policy ~= nil and mounted ~= nil and opts.cwd ~= nil then
    opts = { ...opts, cwd = mounted.first_name(opts.cwd!) }
  end
  local held: Held?
  if policy ~= nil then
    local made: Held?
    local why: Failure?
    if Hold.holds_by_page() then
      made, why = held_by_page(argv, opts, policy)
    elseif holds_by_seatbelt() then
      made, why = held_by_seatbelt(argv, opts, policy, pty, serves_relay)
    else
      made, why = held_to(argv, opts, policy, relays == true)
    end
    if made == nil then return nil, Failure.within(why!, "child: start") end
    if secured ~= nil then
      made.pair = secured.pair
      for _, name in ipairs(require("internal.cosmic.relay_certificate").VARIABLES) do
        -- A value of the policy's own stays. One passed on from this process does not: the file holds the
        -- certificates it names.
        if (setup_of(policy).set_env or {})[name] == nil then made.env[name] = secured.file end
      end
    end
    held = made
  end
  local grouped = opts.process_group ~= false
  if grouped and reaping.adopting == nil then
    local subreaper, _ = raw.subreaper()
    reaping.adopting = subreaper
  end
  local wiring: Wiring = { child_ends = {}, ours = {}, streams = {} }
  local slots, wire_trouble = wire(opts, wiring, pty)
  if slots == nil then
    unwire(wiring, false)
    return refuse("start: " .. wire_trouble)
  end
  local extra, slots_trouble = held_slots(held, slots, pty)
  if slots_trouble ~= "" then
    unwire(wiring, false)
    return refuse("start: sandbox: " .. slots_trouble)
  end
  local sandbox: raw_process.Sandbox? = nil
  local credentials: raw_process.Credentials?
  local opts_credentials = opts.credentials
  if opts_credentials ~= nil then
    credentials = { user = opts_credentials.user!, group = opts_credentials.group! }
  end
  local path, env, cwd = argv[1], opts.env, opts.cwd
  local prep: RelayPrep?
  local channel: {integer}?
  local early: RelayLaunch?
  local cgroup: Cgroup.Made?
  local cgroup_limits = if held ~= nil then held.cgroup_limits else nil end
  if held ~= nil then
    path, env = held.path, held.env
    local drop = held.drop
    if drop ~= nil then credentials = { user = drop.uid, group = drop.gid } end
    local held_cwd = held.cwd
    if held_cwd ~= nil then cwd = held_cwd end
    local relay, relay_trouble = start_relay(held, opts)
    if relay == nil then
      unwire(wiring, false)
      return relay_refused(relay_trouble)
    end
    prep, channel, early = relay.prep, relay.channel, relay.early
    -- Both put what they make in `held.sandbox`.
    local why = if held.wants_tmp then make_tmp(held) else "" end
    sandbox = held.sandbox
    if channel ~= nil then
      local RelayPorts = require("internal.cosmic.relay_config")
      sandbox = { ...sandbox, relay = { fd = channel[1]!, ports = { RelayPorts.http_port, RelayPorts.socks_port } } }
    end
    local unveil = sandbox.unveil
    if unveil ~= nil then
      sandbox = { ...sandbox, unveil = { ...unveil, above = require("internal.cosmic.start_files").directory() } }
    end
    local plan = held.page
    if plan ~= nil and why == "" then
      local text, unsaid = require("cosmic.sandbox.page").text(plan)
      if text == nil then why = unsaid.message else sandbox = { page = text } end
    end
    local layer = held.layer
    if why == "" and layer ~= nil then held.env["COSMIC_SANDBOX_LAYER"] = layer_text(layer) end
    if why == "" and cgroup_limits ~= nil then
      cgroup, why = require("cosmic.child.cgroup").make(cgroup_limits)
      if cgroup ~= nil then sandbox = { ...sandbox, cgroup = cgroup.procs } end
    end
    if why ~= "" then
      unwire(wiring, false)
      if channel ~= nil then local _, _ = sys.close(channel[1]!) end
      if early ~= nil then kill_relay(early.handle) end
      unmake(held, nil)
      return refuse("start: sandbox: " .. why)
    end
  end
  local copy: Mounts.Copied? = nil
  local run_argv = if held ~= nil and held.argv ~= nil then held.argv else argv end
  if mounted ~= nil and held == nil then
    local handed = mounted.handed(cwd)
    if handed.refused ~= nil then
      unwire(wiring, false)
      return refuse("start: cwd: " .. handed.refused)
    end
    local keys = handed.keys
    local told = ""
    if keys ~= nil then
      local reader, trouble = Mounts.pipe_of(keys)
      if reader == nil then
        unwire(wiring, false)
        return refuse("start: the keys of the mounted volumes: " .. trouble)
      end
      wiring.child_ends[#wiring.child_ends + 1] = reader
      local number = 3
      while (extra or {})[number] ~= nil do number = number + 1 end
      told = Mounts.told(reader, number) or ""
      local more: mut {integer:integer} = { [number] = reader }
      for given_number, fd in pairs(extra or {}) do
        more[given_number] = fd
      end
      extra = more
    end
    local made, why, code = mounted.program(path!, cwd)
    if made ~= nil then
      copy, path = made, made.path
      if made.lock ~= nil then
        -- Past those a script names, which have one digit.
        local number = 10
        while (extra or {})[number] ~= nil do number = number + 1 end
        local more: mut {integer:integer} = { [number] = made.lock }
        for given_number, fd in pairs(extra or {}) do
          more[given_number] = fd
        end
        extra = more
      end
    elseif why ~= "" then
      unwire(wiring, false)
      return nil, Failure.system(code, nil, "child: start: " .. path! .. ": " .. why)
    end
    local given: mut {string:string} = {}
    for name, value in pairs(env or sys.environ()) do
      given[name] = value
    end
    given[Mounts.VARIABLE] = told .. ";" .. handed.text
    local reach = handed.reach
    if reach ~= nil and Hold.holds_by_page() then
      local programs: mut {string} = { path! }
      if copy ~= nil and copy.core ~= nil then programs[#programs + 1] = copy.core!.path end
      local text, unsaid = require("internal.cosmic.reach").text(reach(programs))
      if text == nil then
        unwire(wiring, false)
        if copy ~= nil and copy.remove ~= nil then local _, _ = copy.remove() end
        return refuse("start: the mounts: " .. unsaid)
      end
      sandbox = { page = text }
    end
    local core = if copy ~= nil then copy.core else nil end
    -- Another user may not reach this one's core. On a pty there is no second try: the first took the terminal.
    if core ~= nil and credentials == nil and pty == nil then
      path = core.path
      local words: mut {string} = { core.path, table.unpack(core.words) }
      table.move(argv, 2, #argv, #words + 1, words)
      run_argv = words
      for name, value in pairs(core.env) do
        given[name] = value
      end
      -- As the launcher does with a start that the caller's environment describes.
      given["COSMIC_PORTABLE_ARTIFACT_FD"] = nil
      given["COSMIC_PORTABLE_CORE_FD"] = nil
      given["COSMIC_PORTABLE_CORE_HASHED"] = nil
    end
    env = given
    cwd = handed.cwd or cwd
  end
  -- Nothing but the spawn lies between making the directory and handing ownership to the handle. A spawn that raises
  -- (on a refused argument) must not leave the directory or the wired descriptors behind.
  --
  -- The pty's path is the terminal where stdin is on it.
  local terminal: boolean | string = false
  if pty ~= nil and pty.streams[0] == true then
    terminal = if pty.name ~= nil then pty.name else true end
  end
  local start: raw_process.SpawnOptions = { path = path!, argv = run_argv, environment = env, cwd = cwd,
    stdin = slots[0], stdout = slots[1], stderr = slots[2], process_group = grouped, fds = extra, sandbox = sandbox, credentials = credentials, terminal = terminal, ends_with_parent = opts.ends_with_parent == true or (early ~= nil and held ~= nil and held.seatbelt == true) }
  local called, pid, trouble, errno = pcall(raw.spawn, start)
  if called and pid == nil and copy ~= nil and run_argv ~= argv then
    -- The core was removed since, or a policy keeps this process from it and lets it run another file.
    path = copy.path
    called, pid, trouble, errno = pcall(raw.spawn, { ...start, path = copy.path, argv = argv })
  end
  if (not called or pid == nil) and copy ~= nil and copy.remove ~= nil then
    local _, _ = copy.remove()
  end
  if not called then
    unwire(wiring, false)
    if channel ~= nil then local _, _ = sys.close(channel[1]!) end
    if early ~= nil then kill_relay(early.handle) end
    unmake(held, cgroup)
    error(pid, 0)
  end
  unwire(wiring, pid ~= nil)
  if channel ~= nil then
    -- The program's end of the channel is its own now.
    local _, _ = sys.close(channel[1]!)
  end
  if not pid then
    if early ~= nil then kill_relay(early.handle) end
    unmake(held, cgroup)
    -- The errno stays the cause a caller tests; the words say the step
    -- and why it may have come.
    local reason, code = trouble, errno
    local said = "child: start: " .. reason .. spawn_hint(reason, code, held, argv, opts, path, slots)
    if code == 0 then return nil, Failure.new(said) end
    return nil, Failure.system(code, nil, said)
  end
  local timeout = opts.timeout_ns
  local deadline = Clock.deadline(if timeout ~= Child.FOREVER then timeout else nil end)
  local h = make_handle(pid, grouped, opts.capture_limit or DEFAULT_CAPTURE_LIMIT, deadline,
    opts.grace_ns or TERM_GRACE_NS, if sandbox ~= nil then sandbox.resolved else nil end)
  if held ~= nil and held.tmp ~= "" then h._tmp, h._tmp_above = held.tmp, held.tmp_above end
  if copy ~= nil then h._uncopy = copy.remove end
  if cgroup ~= nil then
    h._cgroup = cgroup.path
    local _, _ = sys.close(cgroup.procs)
  end
  if held ~= nil and held.seatbelt == true then h._seatbelt = held.sandbox.seatbelt end
  if #wiring.streams > 0 then h._streams = wiring.streams end
  h._past_guard = opts.past_guard == true
  local input_fd = wiring.input_fd
  if input_fd ~= nil then
    local input = assert(wiring.input)
    h._input_fd, h._input, h._input_at = input_fd, input, 0
    if #input == 0 then end_input(h) end
  end
  local feed_fd = wiring.feed_fd
  if feed_fd ~= nil then
    h._feed_fd = feed_fd
    h.stdin_stream = feed_writer(h, feed_fd)
  end
  for index, stream in ipairs(wiring.streams) do
    if stream.streamed then
      local reader = pipe_reader(h, index)
      if stream.child_fd == 1 then h.stdout_stream = reader else h.stderr_stream = reader end
    end
  end
  -- Opened last, once the handle is whole, so no allocation comes between opening the watch and storing it in the
  -- handle. It is also opened before anything reaps the child, since nothing after spawn has called `collect`.
  -- Without a watch (when the platform or a filter provides none), the handle polls for exit every POLL_NS instead.
  local watch, _ = raw.exit_watch(pid)
  if watch ~= nil then h._exit_fd = watch end
  if early ~= nil then h._relay = early.handle end
  if cgroup ~= nil and cgroup_limits ~= nil then
    local why = require("cosmic.child.cgroup").hold(cgroup.path, cgroup_limits)
    if why ~= "" then
      if early ~= nil then kill_relay(early.handle) end
      kill_whole(h)
      local _, _ = end_or_kill(h)
      return refuse("start: sandbox: " .. why)
    end
  end
  if channel ~= nil then
    -- A channel is made with the relay it serves and the preparation it
    -- was started from.
    local relay, prepared = assert(early), assert(prep)
    local awaited, served, serve_trouble = pcall(await_relay, relay, prepared.log)
    local lost = if not awaited then tostring(served) elseif not served then serve_trouble else nil end
    if lost ~= nil then
      -- A program with no way out is no program the policy described.
      kill_relay(relay.handle)
      local _, _ = sys.kill(target(h), sys.SIGKILL)
      local _, _ = end_or_kill(h)
      return relay_refused(lost)
    end
  end
  return h
end

--- Runs [`Child.start`] on validated options. When `pty` is given (created by [`Child.start_on_pty`]), the standard
--- streams `pty` lists use its slave and are not refused as a terminal. If stream 0 is among them, the slave also
--- becomes the child's controlling terminal.
local function start(argv: {string}, opts: Options, pty?: Pty, serves_relay?: integer, relays?: boolean): (Handle) | (nil, Failure)
  local layered, layered_why = policy_of(opts)
  if layered == nil then return nil, Failure.within(layered_why, "child: start") end
  if layered == false or #require("cosmic.sandbox").credentials(layered) == 0 then
    return start_under(argv, opts, if layered ~= false then layered else nil end, nil, pty, serves_relay, relays)
  end
  local secured, unsecured = require("internal.cosmic.relay_start").secured(layered)
  if secured == nil then return refuse("start: sandbox: " .. unsecured) end
  local own <close> = secured
  local policy = with_grants(layered, { { path = own.file, letters = "r" } })
  local handle, why = start_under(argv, opts, policy, own, pty, serves_relay, relays)
  if handle == nil then return nil, why end
  handle._trust, own.kept = own.dir, true
  return handle
end

--- Starts the relay process for `prep` as a child running this program's core on the sealed database. Descriptor 3 is
--- `channel` (the end of the program's relay channel that carries the listeners); on macOS, descriptors from 3 onward
--- are the listeners on the host's loopback. The relay runs in this process's network, where it connects and resolves
--- itself. Its standard input carries the config and, while held open, keeps the relay alive. From then on, the
--- relay's handle owns what it was handed.
---
--- Returns once the relay reports that it has opened its database, which happens before it waits for the listeners;
--- the database is not needed after that. Returns nil and a reason if it cannot start or exits first.
function Relays.begin(prep: RelayPrep, channel: integer?): RelayLaunch?, string
  local program, program_trouble = Proc.executable()
  if program == nil then
    return nil, "this program's own file is unknown: " .. tostring(program_trouble)
  end
  local logged = prep.log
  local log: integer | Stderr
  if logged is integer then
    log = logged
  else
    log = if logged == "inherit" then "inherit" else "null" end
  end
  local fds: mut {integer: integer} = {}
  if channel ~= nil then fds[3] = channel end
  for number, fd in pairs(prep.handover.fds) do
    fds[number] = fd
  end
  local started, trouble = start({ program }, { policy = prep.policy, cwd = "/", stdin = "stream",
    stdout = "stream", stderr = log, fds = fds, capture_limit = 4096, timeout_ns = RELAY_READY_NS },
    nil, prep.port, true)
  if started == nil then return nil, (tostring(trouble):gsub("^child: start: ", "")) end
  local relay: Handle = started
  relay._handover = prep.handover
  local feed, reader = relay.stdin_stream, relay.stdout_stream
  if feed == nil or reader == nil then
    kill_relay(relay)
    return nil, "the relay has no standard streams"
  end
  local written, write_trouble = feed:write(prep.config .. "\n")
  if not written then
    kill_relay(relay)
    return nil, "cannot write the relay's config: " .. tostring(write_trouble)
  end
  local launch: RelayLaunch = { handle = relay, lines = Stream.lines(reader) }
  local began, why = relay_says(launch, "opened", prep.log)
  if not began then return nil, why end
  return launch, ""
end

--- Starts one executable and returns an owning handle. argv[1] is an exact path, without PATH lookup: [`Proc.find`]
--- finds a program by name. Dropping or closing a handle whose child is unfinished ends the child and its group.
--- `wait(timeout)` does the same on expiry, as does any wait once the child's `timeout_ns` (counted from here) has
--- passed. Nothing ends the child for `timeout_ns` while nothing waits on it ([`Options.timeout_ns`]). Returns nil
--- and a [`Failure`] if the child cannot be started.
function Child.start(argv: {string}, opts: Options): (Handle) | (nil, Failure)
  validate(argv, opts)
  local started, why = start(argv, opts)
  if started == nil then return nil, why end
  return started
end

--- Each promise and socket family by its name, as spawn takes them.
local PROMISE_OF <const>: {string:Rules.Promise} = { fork = "fork", jit = "jit", fattr = "fattr", nest = "nest",
  setid = "setid" }
local SOCKET_OF <const>: {string:Rules.Socket} = { unix = "unix", inet = "inet" }

--- How [`Child.layers`] names the directory `tmp` makes at the start, since [`Child.layers`] does not create it.
local TMP_MADE <const> = "(the directory tmp makes at the start, named by TMPDIR)"

--- Spawn's grants as a policy's paths.
local function paths_of(grants?: {raw_process.Grant}): mut {Rules.Path}
  local out: mut {Rules.Path} = {}
  for _, grant in ipairs(grants or {}) do
    out[#out + 1] = { path = grant.path, letters = grant.access }
  end
  return out
end

--- Returns the kernel layers that [`Child.start`] of `argv` under `opts.policy` and `opts.layers` would apply, read
--- from the spawn plan without starting a child ([`Sandbox.Layers`]). The layers include the Landlock ruleset with
--- the start's `rx` grants, the second ruleset a cosmic child's core applies at boot, the seccomp groups, whether
--- execve is refused, the socket families, the namespaces and root, the relay's hosts, the declared loopback
--- addresses, and the rlimits. Because no `tmp` directory is created here, it is named by what it will be.
---
--- This runs the same policy and program checks and planning steps as a start. It queries tailscaled for a tailnet
--- target's nodes (or `opts.tailnet` for its status). For a cosmic child of a root caller, it copies this program's
--- core into the shared directory a start runs it from, and gives an `own_database` to its user's group.
---
--- It does not check what a start checks at spawn time: handed-over descriptors (`fds`, a terminal, and `nest`'s
--- rules for them), the relay's start, and whether the kernel supports Landlock and namespaces. A start may still
--- fail where this succeeds. Returns nil and a [`Failure`] if the plan refuses the start, if there is no policy, or
--- on macOS (where a Seatbelt profile holds the child instead).
function Child.layers(argv: {string}, opts: Options): (Rules.Layers) | (nil, Failure)
  local SandboxRules = require("cosmic.sandbox")
  validate(argv, opts)
  local policy, layered_why = policy_of(opts)
  if policy == nil then return nil, Failure.within(layered_why, "child: layers") end
  if policy == false then return refuse("layers: a start with no policy is held by no layer") end
  if Hold.holds_by_page() then
    return refuse("layers: in a web page the page's host holds the child, not Landlock and seccomp")
  end
  if holds_by_seatbelt() then
    return refuse("layers: on macOS a Seatbelt profile holds the child, not Landlock and seccomp")
  end
  local held, why = held_to(argv, opts, policy, false)
  if held == nil then return nil, Failure.within(why, "child: layers") end
  local merged, merge_why = SandboxRules.union(policy)
  if merged == nil then return nil, Failure.within(merge_why, "child: layers") end
  local sandbox = held.sandbox
  local landlock = paths_of(sandbox.grants)
  local boot = paths_of(held.layer)
  -- The directory `tmp` makes outside `isolate` file, granted to both
  -- rulesets at the start ([`make_tmp`]).
  if held.wants_tmp then
    local made: Rules.Path = { path = TMP_MADE, letters = "rwc" }
    landlock[#landlock + 1] = made
    if held.layer ~= nil then boot[#boot + 1] = made end
  end
  local unveiled = sandbox.unveil ~= nil or sandbox.proc == true
  -- What an unveiled child's ruleset is given of its own in the child
  -- (core/sandbox_root.c's `own_rules`): its procfs to read, and the
  -- tmpfs `tmp` mounts at /tmp.
  local unveil = sandbox.unveil
  local shows_proc = sandbox.proc == true
  if unveil ~= nil then
    for _, bind in ipairs(unveil.binds) do
      if own_proc(bind) then shows_proc = true end
    end
  end
  if shows_proc then landlock[#landlock + 1] = { path = "/proc", letters = "r" } end
  if unveil ~= nil and unveil.tmp ~= nil then
    landlock[#landlock + 1] = { path = "/tmp", letters = if unveil.tmp_exec == true then "rwxc" else "rwc" end }
  end
  local last = if held.layer ~= nil then boot else landlock end
  local runs = held.layer == nil
  if not runs then
    for _, grant in ipairs(last) do
      if grant.letters:find("x", 1, true) ~= nil then runs = true end
    end
  end
  local calls: mut {Rules.Promise} = {}
  for _, name in ipairs(sandbox.promises or {}) do
    local promise = PROMISE_OF[name]
    if promise ~= nil then calls[#calls + 1] = promise end
  end
  local sockets: mut {Rules.Socket} = {}
  for _, name in ipairs(sandbox.sockets or {}) do
    local family = SOCKET_OF[name]
    if family ~= nil then sockets[#sockets + 1] = family end
  end
  local namespaces: mut {Rules.Namespace} = {}
  if unveiled then namespaces = { "user", "pid", "mount", "ipc" } end
  if sandbox.offline == true then
    if not unveiled then namespaces[#namespaces + 1] = "user" end
    namespaces[#namespaces + 1] = "net"
  end
  local credentials: mut {string} = {}
  for _, one in ipairs(held.credentials or {}) do
    credentials[#credentials + 1] = one.name .. "@" .. one.host
  end
  local rlimits: mut {string:integer} = {}
  for name, value in pairs(sandbox.rlimits or {}) do
    rlimits[name] = value
  end
  return {
    landlock = landlock, boot = boot, calls = calls, exec_refused = not runs,
    sockets = sockets, namespaces = namespaces, root = sandbox.unveil ~= nil, relay = held.relay or {}, credentials = credentials,
    loopback = SandboxRules.loopback(merged), rlimits = rlimits,
    memory_bytes = (held.cgroup_limits or {}).memory_bytes, cpu_percent = (held.cgroup_limits or {}).cpu_percent,
  }
end

--- The two ends of a pty opened by [`Child.start_on_pty`], closed when it returns or raises. Once the child starts,
--- it holds its own slave; keeping the parent's slave open would stop the master from ever reading the end of the
--- child's output.
local class PtyHolder
  master: integer
  slave: integer
  --- Whether the master is the caller's.
  mut keep: boolean
  --- Whether the slave is the caller's too.
  mut keep_slave: boolean

  function __close(self)
    if not self.keep_slave then
      local _, _ = sys.close(self.slave)
    end
    if not self.keep then
      local _, _ = sys.close(self.master)
    end
  end
end

--- Starts a program as [`Child.start`] does, using a new pty for the standard streams `pty.streams` lists, and
--- returns the child with the pty's master. This is the only start that gives a child under a `policy` a terminal,
--- and that terminal is always the one opened here with the caller holding the master. A descriptor the caller passes
--- never becomes the child's terminal, because a program holding the caller's own terminal could inject input into
--- its session and write control sequences to it. A caller that owns the master reads what the child writes and
--- filters it (as the `cosmic sandbox` relay does).
---
--- When stdin is among the streams, the child starts its own session with the pty as its controlling terminal before
--- policy confinement, so `process_group` has no effect. Without stdin, it has no controlling terminal. Under a
--- `policy` on macOS, the profile grants the child that terminal and `/dev/tty`, which it does not otherwise get.
---
--- Returns nil and a [`Failure`] if the pty cannot be opened, its size cannot be set, or the start fails. Giving
--- `pty.rows` or `pty.columns` without the other, or outside 0..65535, raises before a pty opens. `argv` is the
--- program and its arguments, as [`Child.start`] takes them. `opts` is the start's options and must not name any of
--- the pty's streams.
function Child.start_on_pty(argv: {string}, opts: Options, pty: PtyOptions): (PtyStart) | (nil, Failure)
  validate(argv, opts)
  local streams: mut {integer:boolean} = {}
  for _, number in ipairs(pty.streams) do
    if number < 0 or number > 2 or streams[number] == true then
      error("child: each pty stream must be 0, 1 or 2, without duplicates", 2)
    end
    streams[number] = true
  end
  if next(streams) == nil then error("child: a pty needs at least one stream", 2) end
  if (streams[0] == true and (opts.stdin ~= nil or opts.input ~= nil)) or
      (streams[1] == true and opts.stdout ~= nil) or (streams[2] == true and opts.stderr ~= nil) then
    error("child: a stream on the pty takes no stdin, input, stdout or stderr of its own", 2)
  end
  local rows = pty.rows
  local columns = pty.columns
  if (rows == nil) ~= (columns == nil) then
    error("child: a pty's rows and columns must be given together", 2)
  end
  if rows ~= nil and columns ~= nil and (rows < 0 or rows > 65535 or columns < 0 or columns > 65535) then
    error("child: a pty's rows and columns must each be in 0..65535", 2)
  end
  local made, why = sys.openpty()
  if made == nil then return nil, Failure.new("child: pty: " .. why) end
  -- Closes both ends if start raises or fails; closes the slave on any return, and the master unless the caller keeps
  -- it.
  local holding <close>: PtyHolder = { master = made.master, slave = made.slave, keep = false, keep_slave = false }
  if rows ~= nil and columns ~= nil then
    local sized, size_why = sys.setwinsize(made.master, rows, columns)
    if not sized then return nil, Failure.new("child: pty size: " .. size_why) end
  end
  -- Darwin's start opens the slave by name to make it the controlling
  -- terminal, and its profile grants that path; Linux has no use for it.
  local slave_path: string?
  if streams[0] == true and holds_by_seatbelt() then
    local found, name_why = sys.ttyname(made.slave)
    if found == nil then return nil, Failure.new("child: pty: " .. name_why) end
    slave_path = found
  end
  local started, trouble = start(argv, opts, { slave = made.slave, streams = streams, name = slave_path })
  if started == nil then return nil, trouble end
  holding.keep = true
  holding.keep_slave = pty.keep_slave == true
  return { child = started, master = made.master, slave = if holding.keep_slave then made.slave else -1 end }
end

--- Waits for the first handle in `handles` to finish while servicing all of their streams, and returns that handle.
--- Its [`wait()`] returns the Result at once if settling succeeded; if settling failed, [`wait()`] tries again and
--- returns why.
---
--- Returns nil and a [`Failure`] of kind "timeout" if `timeout_ns` passes first. In that case no handle finished,
--- nothing failed, and the handles stay running. A Failure of any other kind is a failure of the wait itself.
---
--- If a handle's own [`Options.timeout_ns`] passes first, it is ended as an expired [`Handle.wait`] ends it and
--- returned settled with its Result `timed_out`. Waiting for it to exit can make this call outlast `timeout_ns` by
--- the grace period.
---
--- In a cancelled [`Poll.run`] task, returns nil and a Failure of kind "cancelled" and leaves the handles running.
--- Raises if `timeout_ns` is below 0 or past [`Poll.MOST_NS`].
function Child.wait_any(handles: {Handle}, timeout_ns?: integer): (Handle) | (nil, Failure)
  if #handles == 0 then error("child: no handles to wait for", 2) end
  Poll.checked_ns(timeout_ns, "child", "timeout_ns", 2)
  local deadline = Clock.deadline(timeout_ns)
  while true do
    for _, h in ipairs(handles) do
      if h._result then return h end
      local status, trouble = exited(h)
      -- A settle that fails leaves the handle unsettled: its `wait` says why.
      if status ~= nil then
        local _, _ = end_child(h)
        return h
      end
      if trouble ~= nil then return nil, trouble end
      if overdue(h) then
        local _, _ = end_child(h)
        return h
      end
    end
    local soonest = deadline
    for _, h in ipairs(handles) do
      soonest = sooner(soonest, h)
    end
    local left = slice(soonest, handles)
    if left ~= nil then
      local _, cancelled = pump(watching(handles), left, true)
      if cancelled ~= nil then return nil, cancelled end
    elseif deadline ~= nil and now() >= deadline then
      return nil, Failure.timeout(Poll.TIMEOUT)
    end
  end
end

--- Returns this thread's children from `children` that no handle owns, excluding the sandbox inits from
--- `sandbox_inits` (each ends with the child it was started for). Returns nil if no child list is available.
local function strays(): {integer}?
  local children, _ = raw.children()
  if children == nil then return nil end
  local inits: mut {integer:boolean} = {}
  for _, pid in ipairs(raw.sandbox_inits()) do
    inits[pid] = true
  end
  local found: mut {integer} = {}
  for _, pid in ipairs(children) do
    if owned[pid] ~= true and inits[pid] ~= true then found[#found + 1] = pid end
  end
  return found
end

--- Ends and reaps every child of this process that no handle owns. These are descendants a supervised child left
--- behind when it died without ending them (for example, in a separate process group that its group's SIGKILL did not
--- reach) and that this process adopted as subreaper.
---
--- Sends SIGKILL to each stray, and to its process group if it leads one, until none remain or one second passes.
--- Leaves running any stray in a process group listed in `spared`. Returns the number of strays ended. Only a Linux
--- process that adopts orphans can find strays; on other systems this returns 0 and init adopts them.
function Child.end_strays(spared?: {integer}): integer
  if reaping.adopting ~= true then return 0 end
  local groups: mut {integer:boolean} = {}
  for _, group in ipairs(spared or {}) do
    groups[group] = true
  end
  local ended = 0
  local seen: mut {integer:boolean} = {}
  local deadline = now() + STRAYS_NS
  while true do
    collect()
    local found = strays()
    if found ~= nil and next(groups) ~= nil then
      local ending: mut {integer} = {}
      for _, pid in ipairs(found) do
        -- No group found: ended as before.
        local group, _ = sys.getpgid(pid)
        if group == nil or groups[group] ~= true then ending[#ending + 1] = pid end
      end
      found = ending
    end
    if found == nil or #found == 0 or now() >= deadline then return ended end
    for _, pid in ipairs(found) do
      local _, _ = sys.kill(-pid, sys.SIGKILL)
      local _, _ = sys.kill(pid, sys.SIGKILL)
      if seen[pid] ~= true then
        seen[pid] = true
        ended = ended + 1
      end
    end
    -- Shielded in a run: ending the strays is a cleanup, which a cancel
    -- does not cut short. Anywhere else Clock.sleep holds the thread.
    local function settle() local _, _ = Clock.sleep(POLL_NS // 10) end
    if through_run() then Poll.shielded(settle) else settle() end
  end
end

--- The body of [`Child.run`], once its arguments are checked.
local function run_checked(argv: {string}, opts: Options): (Result) | (nil, Failure)
  local held, guard_trouble = Signal.guard()
  if held == nil then
    return nil, Failure.new("child: signal guard: " .. tostring(guard_trouble))
  end
  -- Closed on exit after the child ends, so the child is ended before the guard restores signals.
  local guard <close>: Guard = held
  local started, start_trouble = start(argv, opts)
  local r: Result?
  local waited: Failure?
  local cleanup_trouble: Failure?
  if started ~= nil then
    -- Ends the child if the run exits by a raise or a killed task.
    local _ending <close> = started
    -- Bounded by the deadline `start` gave it from `opts.timeout_ns`.
    local got, why = started:wait()
    r, waited = got, why
    if not started._closed and (guard:cancelled() ~= 0 or r == nil) then
      local ended, failure = end_or_kill(started)
      if ended == nil then cleanup_trouble = failure end
    end
  end
  -- Closing re-delivers a caught signal, after the cleanup above.
  local restored, restore_trouble = guard:close()
  if not restored then
    return nil, Failure.new("child: signal restore: " .. tostring(restore_trouble))
  end
  local cancellation = guard:cancelled()
  if cancellation ~= 0 then
    if cleanup_trouble ~= nil then return nil, Failure.cancelled(cleanup_trouble.message) end
    if waited ~= nil then return nil, Failure.cancelled(waited.message) end
    if start_trouble ~= nil then return nil, Failure.cancelled(start_trouble.message) end
    return nil, cancelled_by(cancellation)
  end
  if cleanup_trouble ~= nil then
    -- A cancelled task's run stays "cancelled" though its cleanup failed.
    if waited ~= nil and waited.kind == "cancelled" then
      return nil, Failure.cancelled(cleanup_trouble.message)
    end
    return nil, cleanup_trouble
  end
  if r then return r end
  if waited ~= nil then return nil, waited end
  return nil, (assert(start_trouble, "a run with no result did not start"))
end

--- Runs a program (one executable path) to completion and returns its [`Result`]. A child that exits nonzero, or is
--- ended by a signal or timeout, still returns a [`Result`] with `ok` false. `argv[1]` is used as given without a PATH
--- search; use [`Proc.find`] to find a program by name. A nil environment inherits this process's environment, and a
--- table replaces it.
---
--- Standard streams inherit by default, or accept caller-owned descriptors (which remain open), "null", or "capture".
--- "stream" is refused because nothing can read or write it before the run returns. A captured stream is available
--- only after the child ends. To show output as it arrives and keep it, start the child with [`Child.start`] and
--- `stdout = "stream"`, and read the handle's `stdout_stream` line by line (see the tee example in
--- [`cosmic/child_example.tl`]).
---
--- The child owns a new process group by default, so timeout cleanup includes descendants. Anything cleanup could not
--- clear (such as group members still alive after SIGKILL or an unremoved policy `tmp`) is listed in the Result's
--- `remains` and is not a run failure.
---
--- The child starts with default SIGINT and SIGTERM dispositions even if this process ignores them (as a shell's
--- `cmd &` ignores SIGINT). While the child runs, SIGHUP, SIGINT and SIGTERM are held in a
--- [`Signal.guard`]: any one ends the child and its group, then the caller's
--- dispositions are restored and the signal is delivered again. The run then returns nil and a [`Failure`] of kind
--- "cancelled" with the message "child: cancelled by signal N".
---
--- If the caller already holds a [`Signal.guard`], the run holds a nested guard. A signal the caller's guard caught
--- before the run began does not end the run, and a signal that ends the run is left to the caller's guard instead of
--- being delivered.
---
--- Returns nil and a Failure if the child cannot be started, or if its guard cannot be opened (with message "child:
--- signal guard: ..."). In a cancelled [`Poll.run`] task, ends the child as a timeout would and returns nil and a
--- Failure of kind "cancelled" ([`Poll.CANCELLED`]).
function Child.run(argv: {string}, opts: Options): (Result) | (nil, Failure)
  validate(argv, opts)
  if opts.stdin == "stream" or opts.stdout == "stream" or opts.stderr == "stream" then
    error("child: a \"stream\" is read or written while the child runs: use Child.start", 2)
  end
  local Measured = require("internal.cosmic.measured")
  local began = if Measured.tell ~= nil then Clock.monotonic_ns() else 0 end
  local result, why = run_checked(argv, opts)
  local tell = Measured.tell
  if tell ~= nil then
    tell("child", Fs.basename(argv[1] or ""), began, result == nil or result.code ~= 0)
  end
  if result == nil then return nil, why end
  return result
end

return Child
