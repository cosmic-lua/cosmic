--- Runs other programs and waits for them. [`Child.run`] runs one to its
--- end and returns a [`Child.Result`]: its exit `code` (or the `signal`
--- that ended it), `ok`, and the output it captured. [`Child.start`]
--- starts one and returns a handle to wait on or close. Each returns nil
--- and a [`Failure`] when the program cannot start: where the system
--- refused the start, its kind is "system" and its errno the spawn's
--- (`why.errno == sys.ENOENT`), its words the step and why it may have
--- come. Each takes an argv and
--- runs the program with no shell, and options for the environment, the
--- directory, the descriptors and a timeout. A bare name in `argv[1]` is
--- not searched on PATH ([`Proc.find`] finds it), except under a
--- `policy`.
---
--- A child owns a new process group by default, and its Handle owns
--- that group: once a wait, a timeout, or a close returns, no
--- process of the group is left. Anything still running when the
--- child exits is sent SIGTERM, then SIGKILL, and on Linux this
--- process becomes a child subreaper the first time it starts a
--- group, so a descendant orphaned by the child's exit is reparented
--- here and reaped here too, even on a host whose PID 1 never reaps.
--- A descendant that leaves the group (`setsid`) leaves supervision
--- with it. Start a child with `process_group = false` for one meant
--- to outlive the call that started it. On Linux a child
--- held to a `policy` whose `isolate` has "file" or "proc" starts a
--- session, and so a group, of its own whatever `process_group` says, in
--- a pid namespace of its own that ends when it does: nothing it starts
--- outlives it there.
---
--- A child started with a [`cosmic.sandbox`] policy (`policy`) is held to
--- nothing but what the policy grants -- paths, system calls, environment,
--- resources -- or does not start.
---
--- Standard streams are inherited unless redirected: to a caller-owned
--- descriptor, to "null", or to "capture", which collects the stream in
--- memory -- the last `capture_limit` bytes of it -- into the Result.
--- `input` feeds bytes to stdin. Every captured stream and the input
--- are serviced by one `poll` loop while waiting, so neither side can
--- stall the other on a full pipe, and several handles can be waited on
--- together with [`Child.wait_any`]. Completion is the child's exit, never
--- end of file: a descendant that escaped the group and still holds a
--- captured pipe cannot hold up a wait.
---
--- A child started with [`Child.start`] keeps running if a signal ends this process, which then never closes
--- its handle -- unless it asks for `ends_with_parent`, or a `policy` gives it a pid
--- namespace of its own, which ends with this process. Only [`Child.run`] holds SIGHUP,
--- SIGINT and SIGTERM for you. A supervisor takes a [`Signal.guard`] and asks
--- `g:cancelled()` after each round of [`Child.wait_any`] or
--- `h:try_wait`, which do not read the guard. Once one is caught, it
--- closes its handles, ending their children, and calls `g:release()`
--- -- not `g:close()`, which delivers the signal again and so ends this
--- process -- before it prints its report and exits non-zero, as the
--- `supervisor` example in [`cosmic/child_example.tl`] does
--- (`cosmic docs Child.wait_any` shows it).
---
--- In a task of [`Poll.run`], every wait here -- a handle's, a stream's,
--- [`Child.run`]'s, [`Child.wait_any`]'s, [`Child.end_strays`]'s -- waits
--- through the run, and the other tasks run meanwhile; elsewhere it
--- holds the thread. A child's exit wakes a wait once the kernel says
--- it has exited, where the platform gives a descriptor for that (a
--- pidfd on Linux, a kqueue on Darwin) -- a moment after the child's
--- last act, which its teardown and a busy host's scheduling lengthen
--- -- and is looked for every 10 ms elsewhere. A wait whose task is cancelled
--- returns nil and a Failure of kind "cancelled" (from a
--- stream end, the words [`Poll.CANCELLED`]), and leaves the child running, for its handle to end. Ending a
--- child in a cancelled task -- [`Child.run`]'s, a close, a timeout --
--- waits through the run all the same ([`Poll.shielded`]) until it is
--- done: its grace ([`Options.grace_ns`], 250 ms by default) and a second or
--- so for each child that ignores SIGTERM, most of it waiting for its group
--- to empty, and up to 10 s more for one that a system call holds in the
--- kernel past its SIGKILL; a close in a finalizer holds the thread as long.
--- [`Child.end_strays`] does not fail in a cancelled task: it goes on, and
--- returns its count.
---
--- A stream redirected to "stream" is the caller's to read or write
--- while the child runs, through the handle's `stdout_stream`,
--- `stderr_stream` (each a [`cosmic.stream`] Reader) or `stdin_stream` (a
--- Writer). While one of them waits, it services the child's other
--- streams too, so reading stdout cannot stall on a child blocked
--- writing a full stderr, nor writing stdin on one blocked writing a
--- full stdout: what arrives on a streamed output meanwhile waits in
--- memory, up to `capture_limit` unread bytes of each, after which the
--- child is left to wait until the caller reads. Nothing streamed is
--- dropped, and nothing is kept for the Result.
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Mounts = require("internal.cosmic.mounts")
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

-- The sandbox and relay modules are required where a start holds a child to a policy or serves it a relay (or asks
-- for a terminal on macOS), not here, so a program that starts children with no policy loads none of them.
local Store = require("cosmic.store")
local sys = require("cosmic.sys")
local Stream = require("cosmic.stream")
local Clock = require("cosmic.clock")

local isatty = sys.isatty

-- The calls that start, feed and reap a child, and hold this process's
-- signals while it does, live in the raw process table, under the
-- reserved `internal.cosmic.` namespace -- see cosmic/store.tl for
-- why. It is off the public surface so that
-- nothing but a handle reaps a child a handle owns: in an adopting
-- process `collect` reaps every child with `waitpid(-1)`, and a
-- public one would take a status from under it.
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
  --- Whether the child ran past a timeout -- its own
  --- [`Options.timeout_ns`], or [`Handle.wait`]'s -- and was ended for it.
  timed_out: boolean
  --- Captured stdout, when stdout was "capture".
  stdout?: string
  --- Captured stderr, when stderr was "capture".
  stderr?: string
  --- Every captured stream by the child's descriptor number, stdout and
  --- stderr included.
  captured: mut {integer:string}
  --- Whether any captured stream lost its beginning to `capture_limit`, or a file of a [`cosmic.volume`] that an output
  --- goes to did not take all of it, as where the disk is full.
  truncated: boolean
  --- What settling the child could not clear, in words: members of its
  --- process group still alive after SIGKILL, or a policy's `tmp`
  --- directory that could not be removed. Nil when it cleared all.
  remains?: string
  --- True where the child's network relay ([`Options.policy`]'s `connect`
  --- grants) died while the child ran, and the child was ended with SIGKILL
  --- for it, since its connections had no way out left; nil otherwise.
  relay_died?: boolean
  --- Which of this process's standard output and standard error is a file
  --- that did not take all that the child wrote, and why, where
  --- [`cosmic.sandbox.held_run`] copied it (a full disk, the policy's
  --- `limits.file_bytes`); nil otherwise. The child may have exited 0 all the same,
  --- since its own writes went into a pipe.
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

--- What makes a connection a start's [`Options.routes`] routes: to
--- `host` (a name, or a numeric address without brackets) at `port`,
--- waiting at most `timeout_ns`. The connection, or nil and a
--- [`Failure`], of which the program is told only whether it timed out, was
--- refused or was unreachable: a dial that is to say more logs it.
local type Dial = RelayRouteServe.Dial

--- What a yes of a start's [`Options.ask_connect`] opens: "once" the one
--- connection asked about, "run" every connection to that host and port
--- while the program runs.
local type Approval = RelayRouteServe.Approval

local record Options
  --- The child's whole environment, by name: it replaces this process's
  --- rather than adding to it. Nil inherits this process's.
  env?: {string:string}
  --- The directory the child starts in; nil for this process's own
  --- directory. An empty one raises.
  cwd?: string
  --- A descriptor, or "inherit" (the default), "null" or "stream", whose
  --- Writer is the handle's `stdin_stream`. A pipe to stdin, this one
  --- or `input`'s, makes this process ignore SIGPIPE from then on, so a
  --- write to a child that has gone fails with EPIPE instead of ending
  --- it.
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
  --- More descriptors the child gets, by the number it sees them as
  --- (3 to 255): a descriptor of this process, or "capture". Every other
  --- descriptor above 2 is closed in the child.
  ---
  --- Under a policy, a file open for appending is refused, here and as 0 to
  --- 2: the program could empty it, or clear O_APPEND and overwrite it. Give
  --- the program a pipe and copy the log from that, as
  --- [`cosmic.sandbox.held_run`] does. On Linux a program that runs as the
  --- user who made a pipe can open the pipe's other end through
  --- /proc/self/fd/N: give it a pipe that no other process shares, or run it
  --- with [`cosmic.sandbox.held_run`], which relays a standard stream.
  fds?: {integer:integer | string}
  --- How many bytes of each captured stream are kept, the newest ones,
  --- and how many unread bytes of each streamed one are held before the
  --- child is left to wait for the caller to read; 16 MiB by default.
  capture_limit?: integer
  --- Whether the child leads a new process group that its handle owns
  --- and ends with it; true by default. False for a child meant to
  --- outlive the call that started it.
  process_group?: boolean
  --- Whether the child is ended (SIGKILL) when this process ends,
  --- even by a SIGKILL that no handler sees; false by default. For a child
  --- that serves this process alone (a worker, a session, an app under a
  --- supervisor), which a parent that is killed would leave running. The
  --- child alone: what it starts is not ended with it, unless it is under
  --- `isolate` "file", whose processes end with it. A parent gone before
  --- the start completes fails the start. Linux sets PR_SET_PDEATHSIG, which a
  --- program that gains privilege at exec clears -- set-user-ID,
  --- set-group-ID or file capabilities -- unless `credentials` holds
  --- no_new_privs. macOS has none: the start leaves a watcher process,
  --- outside the child's group and session, that ends the child once this
  --- process ends -- with its group, for a policy's child, which leads its
  --- own -- unless the child gained privilege this process's user may not
  --- signal, or a Seatbelt profile holds this process, whose child then
  --- outlives it. A macOS start with a relay always asks for it.
  ends_with_parent?: boolean
  --- How long the child may run, from its start, before it is ended as an
  --- expired [`Handle.wait`] ends it -- SIGTERM, a grace period, then
  --- SIGKILL, its group included -- its Result `timed_out`. Every start
  --- states it, so that no child waits for good unseen: [`Child.FOREVER`]
  --- for a child meant to run until it is ended (a session, a server),
  --- never 0, which ends it at the first wait on it. [`Child.run`]'s
  --- wait ends the child at it. A started child is ended for it by
  --- whatever waits on it once it has passed: its handle's `wait` (with a
  --- timeout of its own or not), [`try_wait`], [`Child.wait_any`], or a
  --- read or write of its streams. A child that exited by itself before
  --- that is not `timed_out`. Nothing ends it while nothing waits on it,
  --- as no thread runs here but the caller's: it runs past the deadline
  --- until something waits, or its handle closes. [`Handle.drain`], which
  --- ends no process, does not end it either: a loop over it asks
  --- [`try_wait`] to have the deadline kept.
  timeout_ns: integer
  --- How long a child that is ended -- its timeout passed, an expired
  --- [`Handle.wait`], a close -- is given after SIGTERM before SIGKILL, in
  --- nanoseconds: 250 ms by default. Its group's members left once it
  --- exits get as long again. A program that saves its state when it is
  --- asked to end (a server, a database) wants more; the wait ends as soon
  --- as the child exits, but a close in a finalizer holds the thread for it.
  grace_ns?: integer
  --- A [`cosmic.sandbox`] policy the child is held to, met or the start
  --- fails (nil, and a message naming what is missing and how to give it).
  --- The policy is merged ([`Sandbox.union`], which resolves its
  --- profile grants), and then:
  ---
  --- - `grants` are the only paths the child reaches, by Landlock (by the
  ---   root alone under the `nest` promise), a relative one from `cwd`; the child's program, found on this
  ---   process's PATH when its name has no slash, and the interpreter it
  ---   names (`#!`, or an ELF's), need `r` and `x` grants: the "system"
  ---   profile gives them for the host's own programs.
  --- - `isolate` "file" runs the child in a root of its own holding only
  ---   the granted paths, each bound at its name (anything else is
  ---   ENOENT, not EACCES), read-only unless granted `w` or `c`, and a
  ---   writable one noexec unless granted `x`; a grant's `from` is the
  ---   host's path, bound at the grant's `path`, which only this has (a
  ---   `from` without it fails). The program's own file, its loader and
  ---   its directory (`cwd`, or this process's) must be granted. A
  ---   program named through a link (a virtual environment's interpreter)
  ---   is run by that name where the root shows the same file there (the
  ---   link is in a granted directory, or is a grant's name), else by its
  ---   real path. Beside them the root has a /proc of its own
  ---   (see `proc`), the links /dev/fd and /dev/stdin, /dev/stdout and
  ---   /dev/stderr into it, and, with `tmp`, a /tmp that is a tmpfs of
  ---   `limits.tmp_bytes` (256 MiB with none given), noexec unless a
  ---   grant of "/tmp" with no `from` has the letters `rwxc`, `TMPDIR` naming it (or a `set_env` TMPDIR beneath /tmp,
  ---   which the program makes, or one in a directory granted `w` and
  ---   `c`), gone with the sandbox. Landlock
  ---   holds the same grants from inside, with the root's own /proc and
  ---   /tmp added to it; it cannot list the root's directories above a
  ---   grant. A `u` grant is held by Landlock ABI 9 where there is one;
  ---   below it, by the root alone, which can then hold no other socket:
  ---   the start fails beside a grant of a directory, or of a socket not
  ---   granted `u`. Under `file` /dev holds only what is granted (the
  ---   "system" profile grants /dev/null, zero, urandom and random), besides
  ---   the /dev/fd links. Only here may the child make an inotify watch, or
  ---   read a file's extended attributes by path: Landlock holds neither,
  ---   so elsewhere the filter refuses both (ENOSYS, EOPNOTSUPP), and a
  ---   program reads the attributes of a file it may open to read or write.
  --- - `isolate` "proc" (which "file" implies) is a pid namespace and a /proc
  ---   of the sandbox's own, read-only, showing its processes alone: the
  ---   child is pid 2 beneath an init, and with "proc" alone it has the
  ---   host's filesystem otherwise, held by its grants. Where the kernel
  ---   refuses a procfs of its own (a container that masks /proc, as
  ---   Docker's does without --security-opt systempaths=unconfined) the
  ---   start fails, naming that option: there is no fallback to the host's
  ---   /proc. Every isolation needs unprivileged user namespaces; where
  ---   refused, the failure names the sysctl or AppArmor setting.
  --- - `loopback` and `u` grants give the child a network namespace of its
  ---   own with its loopback up, so it reaches no host network, nor a
  ---   service on the host's 127.0.0.1. `loopback` declares the addresses
  ---   of 127/8 it uses there, all of which are its own: it may make AF_INET
  ---   and AF_INET6 sockets, and bind and connect on them; AF_UNIX
  ---   sockets only with a `u` grant. With neither, every inet socket is
  ---   refused.
  --- - `calls` grants are the system calls it may make beyond its basics
  ---   (a seccomp filter). `nest` lets the program build a sandbox of its
  ---   own: it needs `isolate` "file", and it gives up Landlock, which the
  ---   kernel's refusal of a mount to a process it holds would make
  ---   useless, so the program's files are held by the root alone:
  ---   - A grant is a bind, read-only unless granted `w` or `c`, and noexec
  ---     unless granted `x`, so a program that can mount can unshare and
  ---     remount nothing wider: the mounts it copies into a user namespace
  ---     of its own are locked (read-only, noexec, nosuid and nodev stay),
  ---     and in the sandbox's own user namespace it has no capability to
  ---     mount at all. It may not call umount2 or pivot_root, which
  ---     bubblewrap and a cosmic released before 2026-12-23 build a
  ---     root with: a sandbox of theirs fails to start there.
  ---   - What Landlock told apart and a bind cannot is refused at the
  ---     start, naming the letters to add: `w` without `c` on a directory
  ---     (a writable bind lets it make and remove files, too), `c` without
  ---     `w`, and `x` without `r` (a bind that can be run can be read). A
  ---     read-only grant without `x` is mounted noexec as well, so a file
  ---     of it is neither run nor mapped executable.
  ---   - A `u` grant is held by the root alone, as below Landlock ABI 9: no
  ---     grant may be a directory, nor a socket but one granted `u`; the
  ---     sandbox's own `tmp` is none.
  ---   - Without a `u` grant, the program may make a unix socket where the
  ---     root shows no directory of the host and no socket file (`tmp`'s
  ---     own is the program's to make sockets in), in a network
  ---     namespace of its own (`loopback`): from Landlock ABI 9 whatever
  ---     it shows, since Landlock refuses a socket file no `u` grant names.
  ---     Under `nest`, which gives Landlock up, only where the root shows no
  ---     directory and no socket file, at any ABI.
  ---   - Held as ever: the pid and IPC namespaces, the network namespace
  ---     (with `loopback` or `u`), which the program may make others of but
  ---     not leave (the filter refuses setns), the socket families, signals
  ---     (to any pid, which reaches only the sandbox's own, the pid
  ---     namespace holding them) and every other rule of the filter.
  ---   - A descriptor handed in (`fds`, and 0 to 2) is refused where it is
  ---     a directory, or a regular file not open for reading and writing:
  ---     /proc/self/fd/N would open what is beneath and above the one, or
  ---     reopen the other for what it was not opened for, which Landlock
  ---     stopped. So is a socket, but for a unix stream or seqpacket one
  ---     that is connected or listening: it stays in the network it was made
  ---     in, so the program could connect or send with it to the host's
  ---     services, an abstract unix name's among them. So is a device not
  ---     open for reading and writing (but /dev/null, zero, full, random
  ---     and urandom), and any descriptor opened with O_PATH, as a
  ---     terminal's may be. A pipe is handed, as to every held program
  ---     (`fds`).
  ---   - Not held: the size of a tmpfs the program mounts itself, which counts as its
  ---     memory does, not as `tmp`'s; and a procfs it mounts in a pid
  ---     namespace of its own, which shows what the host's /proc shows a
  ---     user (cpuinfo, meminfo, version, the sysctls it may read; writes
  ---     are refused), where the sandbox's own /proc shows its processes alone.
  --- - `env` names the variables passed through from this process's
  ---   environment and `set_env` the ones set: the child's whole
  ---   environment, so `env` beside `policy` raises. `tmp` makes a fresh
  ---   directory the child may write, `TMPDIR` naming it (over a
  ---   variable of the policy's, but a `set_env` TMPDIR in a directory
  ---   granted `w` and `c` stays), removed after the child is settled; under
  ---   `isolate` file, the sandbox's own /tmp instead.
  --- - `limits` are rlimits on every process of the child: 1024 open
  ---   files (this process's own hard limit where that is lower) unless
  ---   `open_files` says, and no core dump; `file_bytes` and
  ---   `cpu_seconds` as given. `processes` (RLIMIT_NPROC) holds the
  ---   whole sandbox: the kernel counts the processes and threads of the
  ---   user namespace the program runs in, so the program itself is
  ---   counted and, depending on whose user namespace each is in, so may
  ---   be the sandbox's init; one past it fails with EAGAIN. It needs
  ---   `isolate` "proc" or "file", whose user namespace is the sandbox's
  ---   own, and a kernel from Linux 5.17 (an older one counts every process
  ---   of the user the namespace was made by); a limit above this
  ---   process's own hard RLIMIT_NPROC fails too. Under `isolate`, with
  ---   none given, it is 4096, where the kernel counts so and this
  ---   process's hard limit allows.
  --- - `limits.memory_bytes` and `limits.cpu_percent` hold every process of the
  ---   child together, on Linux, by a cgroup of its own: the program is in it
  ---   before it runs, and held to the limits before the start returns. All of
  ---   it is ended by SIGKILL past the memory limit, with no swap to go to,
  ---   and the settle ends whatever is left in it, a process that left the
  ---   group too. The relay that serves `connect` is this process's own, and
  ---   outside both limits. The cgroup is made beside this process's own,
  ---   so this process must be in one beneath a cgroup it may write that no
  ---   other program manages, as systemd's `Delegate=yes` with
  ---   `DelegateSubgroup=` gives a service, and most containers do not. The
  ---   start fails where it cannot be made, and where a grant to write
  ---   reaches a mount of the cgroups, as /sys/fs/cgroup is.
  --- - On Linux the child's OOM score is raised above this process's where
  ---   its /proc lets it be, so where memory runs out the kernel prefers to end
  ---   a process of the sandbox, unless this one holds far more memory.
  --- - `fds` names the only descriptors above 2 the child gets, as it
  ---   always has.
  --- - `connect` may name nodes of the machine's tailnet: `tag:db:5432`
  ---   grants each address of every peer tagged `tag:db`, and
  ---   `user:will@example.com:*` of every untagged peer that user owns, as
  ---   the status of `tailscale`, the client the start is given, lists
  ---   them when the start runs. Only addresses of Tailscale's ranges are
  ---   granted. A peer that joins later is not granted; a start with no
  ---   `tailscale`, whose daemon cannot be asked, whose node is not
  ---   running, or one of whose targets names no peer fails, naming the
  ---   target.
  --- - `credential` ([`Sandbox.Credential`]) gives the child what
  ---   `connect` gives it, below, and a placeholder in the variable's
  ---   place: the relay, not the child, holds the value. The start fails
  ---   where the variable is not set, is shorter than 16 bytes or holds a
  ---   space, or where `env` or `set_env` names it too;
  --- - `connect` gives the child a network namespace of its own, with
  ---   its loopback up and inet sockets, whose only way out is the network
  ---   relay this start runs: a process of this
  ---   program's core on a database sealed for it, held by a pid namespace
  ---   and the files its resolver reads, in this process's own network,
  ---   where it connects and resolves itself: no kernel rule holds where
  ---   it connects, sends or listens, so its own checks below are the
  ---   only ones. The
  ---   program reaches it at 127.0.0.1 ports 3128
  ---   (HTTP CONNECT) and 1080 (SOCKS5), which the child's environment names:
  ---   `HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY` (in both cases),
  ---   `NODE_USE_ENV_PROXY=1` and a `NO_PROXY` of `localhost`, 127.0.0.1, ::1
  ---   and the policy's `loopback`, which a proxy-aware client dials in its
  ---   own network, never through the relay, but for the address a `connect`
  ---   target names (a service of the host's own loopback, granted
  ---   literally): that is left out, with `localhost` where it is 127.0.0.1,
  ---   so a client reaches it through the relay (a grant of `localhost:P`
  ---   does not do this: `localhost` stays direct unless 127.0.0.1 is
  ---   granted literally). A `loopback` address a `connect` target also
  ---   names is refused: with a grant to 127.0.0.1, a service of the
  ---   sandbox's own is on another 127.x address, declared under `loopback`.
  ---   A policy with `connect` that names
  ---   any of them in `env` or `set_env` is refused. The relay connects a
  ---   request only where a `connect` target names its host and port,
  ---   resolves a name itself only then, and refuses an address of the host
  ---   or a private, loopback or metadata one unless a target names that
  ---   address literally. It reaches the network through
  ---   this process's `https_proxy`, and its `no_proxy`, where they are set:
  ---   the proxy's host is resolved once, as the start runs, and a host that
  ---   does not resolve fails the start. It lives as long
  ---   as the child's handle does: it is ended with the child, and a relay
  ---   that dies first ends the child (SIGKILL, at its next wait). A relay that
  ---   will not start fails the start, naming why, and ends the child. The
  ---   relay's decision lines go where `relay_log` says. It needs this
  ---   program to carry the relay's modules
  ---   and to be a cosmic core, which
  ---   the start says where it is not. On macOS the relay runs as below.
  ---
  --- A program that is this program's own file ([`Proc.executable`]) runs
  --- as its core by a relaunch ([`Proc.relaunch`]), granted with it, as any
  --- program is given what it needs to start: its launcher
  --- would fork and unpack a core into a cache the policy does not give
  --- it. Where this process is root, the child's user runs a copy of the
  --- core that every user may run, made once in /run/cosmic-sandbox-cores,
  --- root's alone. The relaunch's descriptors are two more `fds` the child
  --- gets; one `fds` names is refused, as is the `nest` promise (a core on a
  --- `database` below has no descriptor, and takes it).
  --- The core's `rx` is the start's, not the child's: on Linux the core holds itself at boot, before any module
  --- loads, to the policy's grants without it (a second Landlock layer,
  --- and the exec filter where no grant is left with `x`), so a child
  --- whose policy has no `x` runs no program, its own core included, and
  --- one that starts this program again grants its file by name. Under
  --- `nest` the core does not.
  ---
  --- With a `database` (see [`Sandbox.Policy`]) the program is this
  --- program's core run on that file (`core --database <path>`) whatever
  --- the policy grants of this program: the command must be this program
  --- ([`Proc.executable`]) and this process a cosmic core, not a host
  --- program, or the start fails. The child is granted its core to read
  --- and run and the database to read, and no more of this program: a
  --- grant that reaches this program's own file fails the start,
  --- since that file holds the modules the database leaves out. The
  --- child's [`Proc.relaunch`] is that same core and database, and so are
  --- its own children's. With `nest` the core and the database are read-only
  --- binds of the child's root, which the kernel locks once the child makes
  --- a user namespace of its own, and it has no descriptor of either: it
  --- starts children of its own on that database and cannot write either
  --- file. A process started on a core with `--database` and no policy
  --- `database` takes `nest` the same way, its database bound from its own
  --- start.
  ---
  --- On macOS, where Seatbelt holds a child, no credentials change: the
  --- child runs as this process's user and group. A `user` or `group` other
  --- than those is refused, and so is a root caller (the start fails
  --- before anything runs), until the core carries credentials there.
  ---
  --- A child never runs as root. Where this process is not root, it runs
  --- as this process's user, mapped as itself in its user namespace.
  --- Where this process is root, it runs as a user and group of its own,
  --- one id from the top of what this process's user namespace maps
  --- ([`Sandbox.user_id`], 4294963198 to 4294967293 on a host), chosen by
  --- the pid and a count of the sandboxes this process has started, so
  --- concurrent sandboxes differ -- or the policy's `user` and `group`,
  --- the same every start, which may own the files it works on (a caller
  --- that is not root may name only itself) -- which needs CAP_SETUID, CAP_SETGID and
  --- CAP_SETFCAP (the start fails, saying so, where it lacks them). A
  --- policy that makes a namespace (`isolate`, `loopback`, a `u` grant)
  --- maps that user into a user namespace from outside; one that makes
  --- none gives root up for it directly, as `credentials` does, and so
  --- has the host's /proc and pid namespace, as an unprivileged caller's
  --- child with no `isolate` has, and starts where a container masks
  --- /proc. A pool's user is
  --- none of the owners of the host's files, and a named one is the owner
  --- of its own and in its group's (in no other group): a grant it cannot
  --- use by the file's mode -- one not open to it, as another user's
  --- directory made 0700 is not -- fails the start naming it; under `isolate`
  --- "file" the grant is mounted idmapped instead, where the kernel
  --- (Linux 5.12) and the file system (ext4, xfs, btrfs, tmpfs) allow and
  --- this process holds CAP_SYS_ADMIN, so that user is the file's owner
  --- there, with the owner's rights, and what it creates is the owner's
  --- on the host; only the files of the grant's own owner are its, so
  --- those of other users beneath stay out of its reach. Without
  --- `isolate` "file" every directory above a grant, and the one the child
  --- starts in (`cwd`, else this process's), and the TMPDIR a `tmp` makes
  --- its directory in, must also be searchable by everyone. The check reads the
  --- grant's own mode; an access control list or what is beneath a
  --- directory is not read. A policy whose `stdio` is a terminal is not
  --- refused.
  ---
  --- On macOS the child is held by Seatbelt instead,
  --- by a process of this program that applies the profile to itself and
  --- then executes the child's program, so a profile the system refuses
  --- fails the start, with its text, and nothing runs unconfined. A cosmic
  --- child (this program, or a program on a `database`) applies the
  --- profile itself instead, as its core boots and before any module
  --- loads, since macOS applies one profile to a process and the start's
  --- would grant the core `rx`: a refusal then ends the child, exit 125,
  --- with its text. It holds
  --- `grants` (a relative one from `cwd`, which must exist, and the child's
  --- program needs `rx` -- the "system" profile gives the host's own),
  --- the `calls` grants `fork`, `jit` and `fattr`, `env`, `set_env` and `limits`
  --- but `processes`. It fails, saying so, for what Seatbelt cannot hold --
  --- `isolate`, `loopback`, `nest`, a grant's `from`,
  --- `limits.processes`. A `connect` is served by the relay held by a profile
  --- of its own, this program's core on its sealed database with the
  --- "system" profile and the resolver's files, which may connect to any
  --- address and resolve names itself (Seatbelt names no remote host by
  --- number, so the relay's own checks of the grants are what hold it), and
  --- serves a port of the host's loopback the kernel chooses, one port for
  --- both protocols, on 127.0.0.1 and on ::1: the profile's `localhost` is
  --- both, so the start binds both and hands the listening sockets to the
  --- relay, and holds them itself until the program is settled: no other
  --- process can take the port while the program runs, even once its relay
  --- has died. The program gets no descriptor of
  --- them, since Seatbelt would not stop it accepting there. A host with no IPv6
  --- loopback has no ::1 any process could listen on, and is held at
  --- 127.0.0.1 alone; the start fails where no port is free on both. The program's profile lets it connect to that port
  --- and to nothing else of the network, and its proxy variables name it
  --- with a token drawn for the start as the password of the user "cosmic"
  --- (`http://cosmic:TOKEN@127.0.0.1:PORT`, `socks5h://` in `ALL_PROXY`).
  --- Every user of the host can connect to that port: the token is what
  --- keeps the relay theirs, and the relay refuses a connection without it.
  --- The token is in the program's environment, which its children inherit
  --- and which processes of the same user, and root, can read (`ps -E`);
  --- other users cannot. A program held by another policy may read it too,
  --- but reaches no port but its own relay's. The relay refuses this host's
  --- own addresses as on Linux: the start lists them once, as it runs
  --- ([`sys.getifaddrs`]), so an address the host gains later is not refused.
  --- This program, and any program on a `database`,
  --- runs as its core, as under Landlock: the core is granted `r`, as it
  --- runs already, and the database `r` (it is opened read-only and
  --- immutable). So a cosmic child runs neither its core again nor a start
  --- through this program's trampoline (a `limits` or pty start), unless a
  --- grant gives `x` on the core. Where a `w` or `c` grant reaches the
  --- core, or the child is given a DYLD_ variable, the start's process
  --- applies the profile, with `rx` on the core, as for any program: a
  --- core the child could replace, or a library loaded before the profile,
  --- would run unconfined. `tmp` is a
  --- directory made for the start and granted `rwc`. The child leads
  --- a session of its own, with no controlling terminal unless it is started
  --- by [`Child.start_on_pty`] with stdin on the pty, so `process_group`
  --- false is refused there. A start from a
  --- process Seatbelt already holds fails closed, as its profile is refused
  --- there, and nothing runs.
  ---
  --- In a web page the page's host holds the child to
  --- paths with letters of `rwxc`, caps, `connect`, `fork` and `fattr`, with no relay:
  --- the page resolves a name that `connect` grants, and holds no address it
  --- leads to. The start fails for a policy with anything else but `env`,
  --- `set_env` and `tmp`.
  ---
  --- Where the platform has none of these the start
  --- fails. Nothing is printed about grants.
  policy?: Rules.Policy
  --- More policies the child is held to, as layers stacked on `policy`:
  --- the start holds it to their intersection with `policy`
  --- ([`Sandbox.intersect`]), what every one of them grants, so its checks
  --- and errors see the policy the child really has. With no `policy`,
  --- the layers alone. Given layers, each grant of a path without `from`,
  --- of `policy` and of each layer, is first named by its real path, from
  --- `cwd` where it is relative, as the kernel meets it: a link in one
  --- meets the file it names in another, and a grant whose name does not
  --- resolve is refused ([`Sandbox.real`]). An empty list is refused, as
  --- it would hold the child to nothing; so is a list whose layers name
  --- different setup (`set_env`, `user`, `group`, `database`, `mark`).
  ---
  ---     local base: Sandbox.Policy = { grants = { { path = "/srv", letters = "rwc" }, { calls = "fork" } } }
  ---     local tool: Sandbox.Policy = { grants = { { path = "/srv/data", letters = "r" } } }
  ---     -- The child reads /srv/data and nothing else, and does not fork.
  ---     assert(Child.run({ "/bin/true" }, { timeout_ns = Child.FOREVER, policy = base, layers = { tool } }))
  layers?: {Rules.Policy}
  --- Whether the policy's `database` is a file made for this start alone,
  --- in a directory of its own that no other user may search. Where a root
  --- caller's program runs as a user of its own, the start gives both to
  --- that user's group, to search and to read alone, so the program reads
  --- the file, cannot change it, and the host's other users do neither. A
  --- directory or a file that is another user's, or a directory others may
  --- search, fails such a start. With a policy's `group`, its other members
  --- read the file too. A policy that grants the program to write a
  --- directory above, one its user reaches only as this process's user
  --- does, lets it move or open the file's directory, though never write
  --- the file: a caller that removes the directory after the run does so by
  --- a descriptor of it, as its path may name another by then. No effect where the program runs as this process's
  --- user.
  own_database?: boolean
  --- The IDs and privilege limits for this launch. Excludes `policy`. Child setup errors precede exec;
  --- a parent dumpability restoration error can follow exec and ends
  --- the owned child before reporting failure.
  credentials?: Credentials
  --- With a `policy` whose `connect` the relay serves, where the relay's
  --- decision lines go, one for each connection it refused or made: "null"
  --- (the default), which drops them, "inherit", this process's standard
  --- error, or a descriptor of this process (the write end of a pipe a
  --- caller reads, as the verb's terminal relay does), which the caller
  --- keeps open and closes. A terminal is refused as any child's standard
  --- error is, so "inherit" with a terminal on this process's standard
  --- error fails the start. A policy with no `connect` starts no relay, and
  --- this has no effect.
  relay_log?: RelayLog | integer
  --- The client a policy's tailnet `connect` targets (`tag:db:5432`,
  --- `user:will@example.com:*`) are resolved through, once, as the start
  --- runs: a [`cosmic.tailscale`] client,
  --- [`Tailscale.connect()`]. A policy with such a target and no client, a
  --- daemon that cannot be asked, or a node that is not running fails the
  --- start.
  tailscale?: TsStatus.Source
  --- A tailnet node of this process (a [`cosmic.tailnet`] node) a
  --- policy's tailnet `connect` targets go through, in place of
  --- `tailscale`: they are resolved by its map, and their connections
  --- are made by it, not by the host's network, so they need no
  --- tailscaled. The relay judges each connection against the grants as
  --- ever, then asks this process for it, which connects only to a
  --- target routed so (a tailnet
  --- address, or a name under the node's MagicDNS suffix). A target of
  --- the tailnet that is no peer of the node now -- the node's own, or a
  --- Tailscale Service's name -- fails the start, unless `routes` has it;
  --- so does a node that is not running. A `*` is the host's network
  --- alone: it never goes through the node. The node's keys stay in this process. A start that routes a target runs in a
  --- task of [`Poll.run`], whose task serves the relay until the relay
  --- ends. Why the node made no connection stays in this process, for
  --- `route_failed`: neither the program nor `relay_log` is told more than
  --- that it timed out, was refused or was unreachable. Giving both `tailscale` and
  --- `tailnet` fails the start.
  tailnet?: TsStatus.Dialer
  --- The MagicDNS suffix the node of `tailnet` must have, such as
  --- `tail1234.ts.net`. The node has its suffix from the control server,
  --- so one that lies could claim `github.com` as the tailnet's and have
  --- a granted `api.github.com` go to a node of its own. With a suffix
  --- here, a node with any other fails the start, and one that comes to
  --- have another while the program runs makes no more connections. The
  --- node is asked only for a policy with a `connect`. An empty suffix, one
  --- that begins with a dot, or one with no `tailnet` or no policy, raises.
  tailnet_suffix?: string
  --- Targets of the policy's `connect` whose connections this process
  --- makes, by the [`Dial`] each names, in place of the host's network:
  --- keyed by a target of `connect` with one host and one port (`db:5432`,
  --- `10.0.0.7:443`), compared as grants are (a name in any case, with a
  --- final dot or not; `b:*` is one target, which no `b:8080` key
  --- routes). Two keys for one target, a tailnet `tag:` or `user:`
  --- target, or a start whose policy grants no `connect` fail it. The relay judges each
  --- connection against the grants as ever, then asks this process for
  --- it; a name is never looked up. A [`cosmic.net.passage`] gate's
  --- `route` makes one child's target another child's listener: a network
  --- of sandboxes the host's never sees. A key that is no target of the
  --- policy fails the start, as does one naming no host or port. A
  --- target also routed through `tailnet` goes by its route here. A start
  --- that routes a target runs in a task of [`Poll.run`], whose task
  --- serves the relay until the relay ends.
  routes?: {string: Dial}
  --- Told why a connection this process was asked for, by `tailnet` or
  --- `routes`, was not made: the target's host and port and the dial's own
  --- failure, or what it raised. It runs in a task of the run once the
  --- program is answered, what it raises is dropped, and while 64 calls of
  --- it wait a further failure is not told, nor is one of a dial still
  --- under way when the program ends. The program chooses when to ask, so
  --- what is kept of these is for the caller to bound. One with neither
  --- `tailnet` nor `routes` raises.
  route_failed?: function(host: string, port: integer, failure: Failure)
  --- Asked whether the program may connect to `host` at `port`, a target no
  --- `connect` grant of the policy matches, which is refused without this:
  --- so that a person can be asked, shown the exact host and port. `host`
  --- is a name in lower case, or a numeric address with no brackets. The
  --- answer is "once" or "run" ([`Approval`]), or nil for no. It opens that
  --- host and port alone, and is no literal grant: a name the relay resolves
  --- to a loopback, private or metadata address is still refused, and such
  --- an address, or a name such as `localhost`, is refused with no question.
  --- Behind an `https_proxy` the proxy resolves the name, as it does a
  --- granted one, and the relay cannot check its address.
  ---
  --- It runs in a task of the run while the program waits, one for each
  --- connection, so several may be asked at once, of one target too: a "run"
  --- settles them all. A question is cancelled after five minutes, when the
  --- program closes or half-closes its connection, and when it ends; that,
  --- and what it raises, is a no. The relay keeps a "run" and no other answer: the next
  --- connection asks again. A start with it runs in a task of [`Poll.run`],
  --- whose task serves the relay until the relay ends, and needs a policy.
  --- One that grants no `connect` has a relay for the questions alone.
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
  --- The unread chunks of a streamed pipe, by place: those from `head` to `tail`. Each is taken out of the front, so
  --- the keys are no sequence.
  mut queue: mut {integer: string}
  mut size: integer
  mut truncated: boolean
  --- A stream the caller reads, not one kept for the Result: `queue`
  --- (and not `chunks`) is then read from `head` and written at `tail`, and
  --- `size` is how much of it is unread.
  streamed: boolean
  --- The first terminal read or raw poll failure, after any queued bytes.
  mut failure?: string
  mut head: integer
  mut tail: integer
  --- The Reader ended this pipe, explicitly or after an escaped writer.
  mut reader_closed: boolean
  mut consuming: boolean
  --- The file of a mounted volume that the output is for, which this process writes.
  sink?: integer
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

--- How often a wait looks for what no descriptor tells it of: the exit
--- of a child with no `_exit_fd` (a Linux before pidfd_open, a filter
--- refusing it), a group's last member gone.
local POLL_NS <const> = Clock.ms(10)
--- How often a wait of an adopting process wakes, at the least, to reap
--- the orphans it adopted, which no descriptor announces: often enough
--- that a long wait leaves none a zombie for long.
local REAP_NS <const> = Clock.seconds(1)
--- The default of [`Options.grace_ns`].
local TERM_GRACE_NS <const> = Clock.ms(250)
--- How long what is left of a child after SIGKILL, its group or the orphans
--- it left, is waited for.
local STRAYS_NS <const> = Clock.seconds(1)
--- How long a child sent SIGKILL is waited for. It ends as it leaves the
--- kernel, and a sync to a busy disk holds it there for seconds; the bound
--- is for a call that never returns, as one on a lost mount.
local KILLED_NS <const> = Clock.seconds(10)
--- How long a network relay is given to end once its standard input has
--- closed, before it is ended.
local RELAY_STOP_NS <const> = Clock.seconds(1)
local INT_MAX <const> = 2147483647
local CHUNK <const> = 65536
local DEFAULT_CAPTURE_LIMIT <const> = 16 * 1024 * 1024

local type Guard = Signal.Guard

--- What a function returns for a failure of this module's own, no system
--- call's: nil and a [`Failure`] of `why` under the module's name.
local refuse <const> = Failure.refuser("child")

--- The [`Failure`] of a sandbox plan's refusal in `why`, words a check of
--- the policy gave: `sandbox: why`.
local function unplanned(why: string): nil, Failure
  return nil, Failure.new("sandbox: " .. why)
end

--- The [`Failure`] of a policy that no host could start, `why` saying
--- which of its fields does not fit the others ([`Hold.unmet`]):
--- `sandbox: policy: why`, as a policy that does not resolve is refused,
--- so a caller tells the policy's own fault from the host's.
--- Why a start with routes and no relay fails: nothing would ask for them.
local UNRELAYED_ROUTES <const> = "routes are given, but the policy grants no connect, so no relay asks for them: " ..
  "grant each routed target"
--- The same of a start with [`ask_connect`].
local UNRELAYED_ASK <const> = "ask_connect is given, but the policy grants no connect, so no relay asks: grant a target"

local function unfit(why: string): nil, Failure
  return nil, Failure.new("sandbox: policy: " .. why)
end

--- The [`Failure`] a wait or a run cancelled by `signal` returns.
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

--- Whether a wait on `handles` is woken by each one's exit: every one
--- not yet reaped has an `_exit_fd`.
local function exits_seen(handles: {Handle}): boolean
  for _, h in ipairs(handles) do
    if h._status == nil and h._exit_fd < 0 then return false end
    -- A relay's exit ends its child's wait too.
    local relay = h._relay
    if relay ~= nil and relay._status == nil and relay._exit_fd < 0 then return false end
  end
  return true
end

--- How long the next [`pump`] of `handles` may wait, in nanoseconds, -1
--- for no limit: until `deadline` where each one's exit wakes the wait,
--- but no longer than REAP_NS in an adopting process, and POLL_NS where
--- an exit must be looked for; less as `deadline` nears, and nil once it
--- has passed. A signal needs no bound: a wait that it ends watches the
--- guards' wake pipe while a guard is open. One that began with none
--- open is not ended by a guard another task of the run opens after:
--- a wait reads the guards open as it waits, and a guard opened
--- meanwhile guards the waits that come after it.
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

--- The earlier of `deadline` (nil for none) and the child's own, which
--- counts only while it is unsettled.
local function sooner(deadline: integer?, self: Handle): integer?
  local own = self._deadline
  if own == nil or self._status ~= nil or (deadline ~= nil and deadline <= own) then
    return deadline
  end
  return own
end

--- Whether the child's own deadline has passed while it is unsettled:
--- a wait that finds it so ends the child.
local function overdue(self: Handle): boolean
  local deadline = self._deadline
  return deadline ~= nil and self._status == nil and now() >= deadline
end

--- In an adopting process, reaps every child that has exited: an owned
--- pid's status is filed for its handle, and an adopted orphan is simply
--- gone. A process that does not adopt reaps only by pid, handle by
--- handle, and never touches a child it does not own.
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

--- What starts and watches the relay of a child, whose functions [`exited`], written above them, calls.
local record Relays
end

--- [`sys.poll`] as this module loaded it: the look at an exit watch in
--- [`exited`] is no wait of a pump's, and a test that stands in for
--- [`sys.poll`] to fail a pump does not fail the reap that ends a child.
local look_now <const> = sys.poll

--- This handle's child's exit status, once it has one. With `block`,
--- waits for it. Nil and nil while it runs, nil and a [`Failure`] where
--- it cannot be asked about.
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
    -- A readable watch says the exit is underway. On Linux a pidfd is
    -- readable only once the child is a zombie, so the look above found
    -- it. XNU's source posts NOTE_EXIT in proc_exit before it marks the
    -- process a zombie, so on Darwin the watch can be readable a moment
    -- before waitpid can reap it. Waiting for it then blocks only for the
    -- rest of that exit, where looking again would spin through the
    -- wait, so a [`try_wait`] made after the watch fired reports the exit.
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
    -- Still running: only now does a relay that has died end it, so a
    -- program that ended by itself first is not said to have been ended
    -- for its relay.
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
    local put, _, _ = sys.write(sink, data)
    if put ~= #data then stream.truncated = true end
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
    if sink ~= nil then local _, _ = sys.close(sink) end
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

--- Whether a wait here goes through [`Poll.run`]: in one of its tasks,
--- where the task can yield and is not being killed -- not in a
--- finalizer, say, which a handle's [`__gc`] runs in, nor in a killed
--- task's `<close>` handler, where Poll.ready and Clock.sleep hold the
--- thread and a shield would raise.
local function through_run(): boolean
  local parks = Waits.parks
  return parks ~= nil and parks()
end

--- What the descriptor a [`pump`] waits on is for.
local enum Kind
  --- A captured or streamed output, to read.
  "output"
  --- The bytes of `input`, to write.
  "input"
  --- Room in the stdin stream, which its writer, waiting on it, uses.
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
  --- Whether the entry is still its own: in a run, another task may
  --- have ended what this waited on meanwhile ([`Poll.closing`]), and
  --- its number be another file's.
  live: function(Entry): boolean
  --- Services it, once its descriptor has an event.
  ready: function(Entry)
  --- Gives up on it, once the wait found a descriptor gone bad: it
  --- cannot be serviced, so it is ended rather than spun on.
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
        -- Every pump of a child watches each of its streams: another task's read of a streamed one, waiting on this
        -- descriptor for what this read took, is woken to find it queued, as the descriptor will not wake it again.
        if stream.streamed then Poll.answer(fd, sys.POLLIN) end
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

--- What a [`pump`] of `handles` waits on: each one's open outputs, not
--- a streamed one holding `_limit` unread bytes, its pending input, and
--- its exit while it is not reaped. With `feeding`, room in that
--- handle's stdin stream too.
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

--- Services `entries` once: waits up to `timeout_ns` (-1 for no limit)
--- for any of them to be ready, then reads what is there and writes what
--- fits. Returns whether anything moved, and the [`Failure`] that ended
--- the wait early where one did (a cancel). A "feed" is waited on only to
--- end the wait; its writer does the writing. With `signalled`, a
--- signal an open guard catches ends the wait too, the guards' wake
--- pipe drained for the caller to read the guard.
---
--- In a task of [`Poll.run`], the wait goes through the run, the other
--- tasks running meanwhile. Once the task is cancelled, a `cancellable`
--- pump returns false and a Failure of kind "cancelled" at once; any other waits
--- shielded from the cancel ([`Poll.shielded`]), as the cleanup it
--- serves -- ending a child, emptying its pipes -- must finish.
local function pump(entries: mut {Entry}, timeout_ns: integer,
                    cancellable?: boolean, signalled?: boolean): boolean, Failure?
  -- Clock.sleep and Poll.ready wait through the run in a task, and hold
  -- the thread anywhere else -- outside a run, or in the `<close>`
  -- handler of a task being killed -- so one call serves both; only a
  -- wait of the run's is shielded from a cancel.
  --
  -- A wait that yields never, as one with no time to wait does, is
  -- no wait of the run's: it looks and goes on.
  local in_run = timeout_ns ~= 0 and through_run()
  -- Drained only by a wait of the run's, or with no task about: a wait
  -- holding the thread in a task, draining it, would take the wake from
  -- a task waiting on it (`g:wait`) before the run could tell it.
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
      -- Where no task waits, the poll itself failed: every live stream
      -- is broken with its words, as before.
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

--- Waits for a group to have no members left, collecting whatever this
--- process adopted from it meanwhile. False when it did not empty.
local function group_gone(self: Handle, until_ns: integer): boolean
  while true do
    local alive, _, errno = sys.kill(-self.pid, 0)
    if not alive and errno == sys.ESRCH then return true end
    if now() >= until_ns then return false end
    collect()
    local _, _ = pump(watching({ self }), POLL_NS)
  end
end

--- Removes the temporary directory a policy's `tmp` made for the child.
--- [`Fs.remove_tree`] walks by descriptor and follows no link, which
--- matters here: a process of the child's that outlived it (one with the
--- `fork` promise that left its group) may swap a subdirectory for a link
--- to a host directory while the walk runs, and a walk by path would
--- delete through it.
-- A removal fails for a directory the child made unreadable (its `fattr`
-- promise lets it chmod), or one a surviving descendant keeps filling:
-- the settle says so on the Result's `remains`.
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

--- Ends the child with SIGKILL, and with it its group and its cgroup where
--- it has them.
local function kill_whole(self: Handle)
  local _, _ = sys.kill(target(self), sys.SIGKILL)
  local cgroup = self._cgroup
  if cgroup ~= nil then require("cosmic.child.cgroup").kill(cgroup) end
end

--- Ends every process left in the child's cgroup and removes it: "" for
--- none, and once it is gone, or why it is still there.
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

--- Ends the child of `self` where its relay has died, the child's one way
--- out: SIGKILL to it and its group, once. [`exited`], which every look at a child goes through, calls it.
function Relays.lost(self: Handle)
  local relay = self._relay
  if relay == nil or self._relay_gone then return end
  local status, _ = exited(relay)
  if status == nil then return end
  self._relay_gone = true
  -- A wait on the program watches the relay's exit too ([`watching`]), so
  -- the program ends the moment its relay dies while anyone waits on it;
  -- between waits it runs on with no way out but the relay's port, which
  -- this process holds until the program is settled ([`end_relay`] closes
  -- the handover), so no other process can listen there in the meantime.
  local _, _ = sys.kill(target(self), sys.SIGKILL)
end

--- Ends the relay of `self` once its program is gone: its standard input
--- closes, which it takes as the end, and it is ended in a second should it
--- outlive that.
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

--- Ends what is left of the child, settles it and returns its Result.
--- A child still running is sent SIGTERM -- its group's too -- and
--- SIGKILL once its grace ([`Options.grace_ns`]) has passed, and its
--- Result says `timed_out`; what its group has left after the leader is
--- gone is ended the same way. What its pipes still hold is then drained, and
--- every descriptor of its own is closed. Nil and why when the child
--- cannot be signalled or does not exit after SIGKILL. Group members
--- still alive after SIGKILL, or a policy `tmp` that could not be
--- removed, are not a failure: the Result says so in `remains`.
---
--- Its waits go through the run in a task, shielded, for a cleanup does
--- not end with its task's cancel. In a `<close>` handler of a task
--- being killed, or a finalizer, no wait can yield, and they hold the
--- thread in [`sys.poll`]: the cleanup there must finish too.
local function end_child(self: Handle): (Result) | (nil, Failure)
  local _result = self._result
  if _result ~= nil then return _result end
  local status, trouble = exited(self)
  if trouble ~= nil then return nil, trouble end
  local timed_out, killed = status == nil, false
  if timed_out then
    local sent, kill_why, errno = sys.kill(target(self), sys.SIGTERM)
    -- ESRCH for a child not yet reaped is one already exiting: Darwin
    -- returns it from the start of a process's exit until it is a zombie,
    -- which waitpid cannot reap before then, so the wait below reaps it.
    -- A child reaped past this module fails that wait instead (ECHILD).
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
  -- Clearing the group waits, through the run in a task, where another
  -- task may settle this handle meanwhile: its Result is the one.
  if self__result ~= nil then return self__result end
  local final = assert(self._status)
  end_input(self)
  close_fd(self._feed_fd)
  self._feed_fd = nil
  local captured: mut {integer:string} = {}
  local truncated = false
  local streams = self._streams
  if streams then
    -- Anything still buffered in a pipe is there for the taking now;
    -- a writer that escaped the group can keep it open, so stop at the
    -- first round that finds nothing rather than wait for end of file.
    -- A streamed output is left open, and no fuller than its limit: its
    -- reader reads on from the pipe, and ends it (see [`pipe_reader`]).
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

--- Why a stream's wait should stop now, beyond its own data: the open
--- guard caught a signal, or the child could not be asked about. Nil
--- for neither.
local function interrupted(self: Handle): Failure?
  local active = Innermost.active()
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

-- How an object of this module is made. A handle and the Reader and
-- Writer of a streamed pipe are each one table, whose methods live once
-- on a class's own table, with the state in fields: no closure each. A
-- Reader or a Writer is a class of its own ([`PipeReader`], [`FeedWriter`])
-- implementing its interface. The note on how an object is
-- made in cosmic/stream.tl says why Teal limits how that is written.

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
      -- The child is gone: what it wrote is in the pipe already, and
      -- a round that finds nothing ready means only an escaped
      -- descendant holds it open, which this read does not wait for.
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
  --- Why a wait the child could not go on with ended, nil until one has:
  --- every later read returns it.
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

--- The Reader of `self`'s streamed output at `index`.
local function pipe_reader(self: Handle, index: integer): Stream.Reader
  local pipe = assert(assert(self._streams)[index], "child: no stream at that index")
  local owner: Consumption = { pipes = { pipe }, discard = false, reason = nil }
  local r: PipeReader = { child = self, pipe = pipe, closed = false, failed = nil, owner = owner, skip = nil }
  return r
end

--- One write to a child's stdin at a time, kept by its Writer: a write
--- whose task is killed, or that raises, with a part of it written ends the
--- stream, as one that fails part way does.
local class FeedTurn
  into: Stream.FdWriter
  mut busy: boolean
  --- What `into` had written when the write in progress began, or once it
  --- was written whole.
  mut before: integer
  --- The failure of a write that went in part: no later write goes after a part of one.
  mut failed?: Failure

  function __close(self)
    self.busy = false
    if self.failed == nil and self.into:written() > self.before then
      self.failed = Failure.new("child: a write to stdin was ended part way")
    end
  end
end

--- The Writer of a child's stdin stream: [`Stream.to_fd`] over the pipe,
--- whose waits for room pump the child's outputs meanwhile, so a child
--- that waits for its output to be read does not stall the write.
local class FeedWriter is Stream.Writer
  child: Handle
  --- The pipe's descriptor as this Writer was made with, to tell it
  --- from the one the handle holds once it has been closed.
  fd: integer
  mut closed: boolean
  --- Made after the Writer, whose `closed` its wait for room reads.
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
  -- A closure, for [`Stream.FdOptions.wait`] is called with no Writer.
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
    -- Another task may have closed it meanwhile, by this writer's
    -- close or a settle, and its number be another file's by now.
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

--- [`end_child`], with a net under it: whatever raises in the ending (an
--- allocation refused, a wait that fails) must still leave no process
--- behind, so a raise is followed by SIGKILL to the child, its group
--- included, and a reap that holds the thread and cannot wait through
--- anything that raised. The Result is left for a later `close` or
--- collection to settle; the failure is returned as the reason.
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
  local guard = Innermost.active()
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
  --- Readers of stdout and stderr, when each was "stream". Each reads
  --- until the child's end of the pipe closes, or until the child has
  --- exited and nothing more is waiting: a descendant that escaped the
  --- group still holding it cannot hold a read up. A wait leaves them
  --- to read on; `close` ends them once what is queued is read. While
  --- the innermost open guard has caught a signal, a read or a write
  --- fails with "child: cancelled by signal N", as a wait does. A read
  --- or a write that waits past the child's own [`Options.timeout_ns`]
  --- ends the child as an expired `wait` would: a read then reads what
  --- it left, and a write fails. A read or raw poll failure follows the
  --- bytes already queued, then remains the reader's failure on later
  --- reads.
  mut stdout_stream: Stream.Reader?
  --- See `stdout_stream`.
  mut stderr_stream: Stream.Reader?
  --- A Writer to stdin, when it was "stream": [`Stream.to_fd`] over the
  --- pipe, so a write goes out whole, and none goes after one that failed
  --- with a part of it written; its `close`
  --- (or `abort`) closes the child's stdin, so the child reads end of
  --- file. A write fails once the child has closed its stdin, or has
  --- exited and nothing else holds it, and after a wait. A write the
  --- child does not read waits for it, however long: a child that stops
  --- reading until its streamed stdout is read, which sits unread at
  --- `capture_limit`, waits forever -- read the outputs as the input
  --- goes in, or bound the child with a timeout.
  mut stdin_stream: Stream.Writer?
  --- Under a policy held by Landlock, each grant whose name led elsewhere
  --- when the start opened it -- through a link, `..` or a doubled slash --
  --- by the name the start was given, to the path the grant's rule is on:
  --- the one resolution that made the rule. Empty where every grant is
  --- where it is named; nil for a start held by no grants (no policy,
  --- `nest`, or macOS).
  resolved: {string:string}?
  mut _feed_fd: integer?
  --- A descriptor readable once the child has exited (`exit_watch`),
  --- until its status is claimed; -1 where there is none, so that
  --- setting it makes no new field, which could fail to allocate with
  --- the descriptor in hand.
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
  --- The directory of the cgroup the child was started in, ended and removed
  --- once the child is; nil for none.
  mut _cgroup: string?
  --- The network relay that serves a policy's `connect`, a child of its
  --- own, which a settle ends (the relay's standard input closes, and it
  --- is ended should it outlive that); nil for none, and once it is ended.
  mut _relay?: Handle
  --- Whether the relay was found dead while the child ran, which ended
  --- the child for want of its way out.
  mut _relay_gone: boolean
  --- Of a relay's own handle, what its starter handed it, closed with it;
  --- nil for any other handle.
  mut _handover?: RelayConfig.Handover
  --- The Seatbelt profile and parameters the child was started under, on
  --- macOS; nil for a child no profile holds.
  mut _seatbelt?: raw_process.Seatbelt

  --- Waits for the child to exit and returns its Result. With
  --- `timeout_ns`, or once the child's own [`Options.timeout_ns`]
  --- passes, whichever is first, a child still running is ended --
  --- SIGTERM, a grace period, then SIGKILL, its group included -- and
  --- the Result says `timed_out`; [`Child.wait_any`]'s timeout instead
  --- leaves every child running. While a [`Signal.guard`] is open, a
  --- SIGHUP, SIGINT or SIGTERM it catches ends the wait, timed or not, the same
  --- way: a child that has not exited is ended and the wait returns nil
  --- and a [`Failure`] of kind "cancelled" ("child: cancelled by signal
  --- N"); the guard keeps the signal, and a later wait returns the ended
  --- child's Result. In a task of [`Poll.run`] that is cancelled, it
  --- returns nil and a Failure of kind "cancelled", and leaves the child
  --- running. A `timeout_ns`
  --- below 0 or past [`Poll.MOST_NS`] raises.
  function wait(self, timeout_ns?: integer): (Result) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "child", "timeout_ns", 2)
    local _result = self._result
    if _result then return _result end
    if timeout_ns == nil and self._deadline == nil and Innermost.active() == nil and not self._streams and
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
      local active = Innermost.active()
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
    local active = Innermost.active()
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

  --- Whether the child has exited, without waiting: `finished` is false
  --- while it runs, and true with its `result` once it has exited and its
  --- group is cleared, as `wait` would return it. It services the child's
  --- captured and streamed outputs and input meanwhile. Once the child's
  --- own [`Options.timeout_ns`] has passed, a child still running is
  --- ended as an expired `wait` ends it, which waits for it to go, and
  --- `finished` is true, its Result `timed_out`. Nil and a [`Failure`]
  --- when settling the child fails.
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

  --- Ends the child if it is still running, as an expired `wait` does,
  --- reaps it and closes its stdin stream, and ends its streamed outputs so
  --- their readers read what is queued and stop. Closing a settled
  --- handle only ends the streamed outputs. Nil and a [`Failure`] when
  --- the child cannot be ended; what its settle could not clear is on
  --- the Result's `remains`.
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
    _explicit_close = false, _drain_next = 1, _deadline = deadline, _grace = grace, _relay_gone = false,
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

--- What [`Child.start_on_pty`] is asked for.
local record PtyOptions
  --- Which of the child's standard streams (0 for stdin, 1, 2) are the
  --- pty's terminal, none twice, at least one. A stream named here takes
  --- no `opts` field of its own (`stdin`, `stdout` or `stderr`, and
  --- `input` beside stdin); any other stream is as `opts` says, and a
  --- terminal among those is refused under a `policy` as it is by
  --- [`Child.start`].
  streams: {integer}
  --- Whether the caller is given the slave too, open and close-on-exec, to
  --- close once it has read all the child wrote: macOS drops the output the
  --- master has not read when the last slave descriptor closes, so a child
  --- that writes and exits at once loses it unless the caller holds one.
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

--- The status a shell reports for a child that ended as `result` says:
--- its exit status, or 128 plus the number of the signal that ended it.
--- A result carrying neither, which [`Child.run`] and `h:wait` never
--- return, is 1. Use it to exit as the child did; a child ended for
--- running past its timeout gets 128 plus the signal that ended it, not
--- the 124 of `timeout(1)`.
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
local FD_WORDS <const> = { capture = true }

local function without_nul(value: string, name: string)
  if value:find("\0", 1, true) then error("child: " .. name .. " contains a NUL byte", 4) end
end

--- Whether `value` is nil: of what the types say is there, which a Lua
--- caller may leave out.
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
      descriptor(value, "fds[" .. tostring(number) .. "]", FD_WORDS)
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

--- A pipe whose read end is ours and whose write end the child gets
--- as `child_fd`; the stream records it, as the caller's to read when
--- `streamed`, or this process's to write to `sink`.
local function capture(wiring: Wiring, child_fd: integer, streamed?: boolean, sink?: integer): integer?, string
  local ends, trouble = sys.pipe()
  if ends == nil then return nil, trouble end
  wiring.child_ends[#wiring.child_ends + 1] = ends.writer
  wiring.ours[#wiring.ours + 1] = ends.reader
  local nonblocking, nonblocking_trouble = sys.set_nonblocking(ends.reader, true)
  if not nonblocking then return nil, nonblocking_trouble end
  wiring.streams[#wiring.streams + 1] = {
    fd = ends.reader, child_fd = child_fd, chunks = {}, queue = {}, size = 0, truncated = false,
    streamed = streamed == true, head = 1, tail = 0, reader_closed = false, consuming = false, sink = sink,
  }
  return ends.writer, ""
end

local function null(wiring: Wiring, flags: integer): integer?, string
  local fd, trouble = sys.open("/dev/null", flags)
  if fd == nil then return nil, trouble end
  wiring.child_ends[#wiring.child_ends + 1] = fd
  return fd, ""
end

--- The descriptor the child's output `child_fd` goes to, as `how` asks:
--- a pipe to capture or stream, /dev/null, or a descriptor given; nil
--- and "" to inherit this process's, and nil and why when it fails.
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

--- Whether `name` is a bare name -- no slash -- that is not there in
--- `cwd` (this process's own when nil), which does exist: most often a
--- program meant to be found on PATH. Not when the directory is what
--- is missing, nor when the file is there and its `#!` interpreter is
--- not: those fail with the same ENOENT.
local function unfound_name(name: string, cwd?: string): boolean
  if name == "" or name:find("/", 1, true) ~= nil then return false end
  local dir = cwd or "."
  local there, _ = sys.stat(dir)
  if there == nil then return false end
  local found, _ = sys.lstat(dir .. "/" .. name)
  return found == nil
end

--- Whether `opts.cwd` is given and missing as this process sees it --
--- not there, rather than closed to it -- so that a start that failed
--- ENOENT or ENOTDIR failed on it.
local function missing_cwd(opts: Options): boolean
  local cwd = opts.cwd
  if cwd == nil then return false end
  local there, _, errno = sys.stat(cwd)
  return there == nil and (errno == sys.ENOENT or errno == sys.ENOTDIR)
end

--- Why a start that failed with EINVAL or EMFILE may have failed: the
--- descriptors it places above the highest it hands the child are
--- refused past RLIMIT_NOFILE's soft limit, which a process raises at
--- its start but no further than the hard one. "" where the limit
--- leaves them room.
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

--- Whether the start may grant `file`, a file a host program needs to
--- start, `rx` when no grant gives it: only a regular file the policy
--- gives no way to change or replace. A file a grant giving `w` or `c`
--- covers could be rewritten after the start and then run, as a policy
--- with no `x` grant never lets, so it needs a grant of `x` of its own;
--- so does a file at a name a grant with `from` shows another file at.
--- A file beneath /tmp where `tmp` makes the sandbox's own /tmp needs no
--- rule of its own: it is bound in at its name over that tmpfs, and the
--- rule holds its inode alone, so a file made at the name gets no `x`.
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

--- Whether a root of `grants` has the directory `base`, which it does when
--- some grant is at it, beneath it (the directories above are made) or above it.
local function holds_place(grants: {Rules.Path}, base: string): boolean
  for _, grant in ipairs(grants) do
    local name = named(grant.path, base)
    -- Where a grant with no `from` is placed is where it resolves to.
    if grant.from == nil then
      local real, _ = sys.realpath(name)
      if real ~= nil then name = real end
    end
    if beneath(base, name) or beneath(name, base) then return true end
  end
  return false
end

--- What `p` sets up for its program: its `setup`, or none.
local function setup_of(p: Rules.Policy): Rules.Setup
  return p.setup or {}
end

--- A path a root places, and whether it shows the host's file there; nil
--- for its own empty /tmp, which holds what is placed beneath it and the
--- links the root makes.
local record Placed
  at: string
  host: boolean?
end

--- The most links a path is followed through, as the kernel's MAXSYMLINKS.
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

--- The links the root `root` describes makes, each place to where it
--- leads, as core/spawn.c's [`host_links`] makes them. `resolved` holds
--- each bind's real path by its name. Each link a bind's name passes
--- through is made at the place the host has it, to its resolution, so
--- the name resolves as on the host. A link the root does not mirror
--- (its own places, procfs, or a place a bind at a name of its own is at
--- or beneath), or a chain past 40 links, ends the walk: the name as far
--- as it was followed is linked to the bind's real path. Nil where a link
--- on the way does not resolve, which fails the start.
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

--- Whether the root `root` describes shows at `name` the file the host
--- has at `real`, so a program reached by a link (a virtual environment's
--- interpreter) is run by its name: each link on the way is the host's,
--- in a bind at its real path, or one the root makes (the Lua
--- [`host_links`] above). A
--- bind at another name, the sandbox's own /proc, or a path the root has
--- not, shows another file; of its own /tmp only what is bound or linked
--- beneath it is the host's.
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
  -- The place a path is in is the longest holding it; of two at one
  -- name, the later, which the root mounts over the other.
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
  -- Whether a placed path or a link is strictly beneath `at`, which the
  -- root then makes a directory.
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
        -- A name another placed path is beneath is a directory the root
        -- makes for it, where no link is made (core/sandbox_root.c's
        -- make_link).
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

--- The core a policy's program runs as, where it is this program or runs on
--- a `database`: [`relaunch_of`]'s start, and for a `database`, with this
--- program's own file out of the child's reach (it holds modules the
--- database leaves out). False for any other program, or nil and why.
--- `user` is [`relaunch_of`]'s, `base` the directory grants are relative
--- to, and `reach` the grants that must not reach this program's own file:
--- the host's own (Landlock's profiles are not Seatbelt's).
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
    -- The core a database program runs is the file it is started by only
    -- where this process is that core already, so there it is granted.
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

--- The real path of the core that a policy's start of this program runs ([`Proc.relaunch`]), or nil where this
--- program is a host program, which runs as its own file. A policy that grants it `x` lets the child run this
--- program again, as a grant of `x` on this program's file does, but leaves that file unrun: a policy may then
--- let the child write the file.
function Child.core(): string?
  local found, _ = relaunch_of(nil)
  if found == nil then return nil end
  local core = found.argv[1]
  if core == nil then return nil end
  local real, _ = sys.realpath(core)
  return real
end

--- `policy` with a grant of `rx` on `core`, a cosmic child's core, and that grant, of
--- its own table: the one its boot layer leaves out but where another
--- grant runs it again (`reruns` in [`held_to`]).
local function granting_core(policy: Rules.Policy, core: string): Rules.Policy, Rules.Path
  local own: Rules.Path = { path = core, letters = "rx" }
  return with_grants(policy, { own }), own
end

--- `policy` with what a relaunch of `core` needs to start: the core
--- `rx` ([`granting_core`]) and, for a core on a database, that database
--- `r`, which it reads on its own start and on every relaunch of its own.
--- The core's grant, told apart from the policy's by its own table.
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
  --- The status of `opts.tailnet`'s node they were resolved by; nil where
  --- the start has no node, or connects to nothing.
  status?: TsStatus.Status
end

--- The policy a start holds once the tailnet targets of `joined` (a
--- merged policy the checks of its host let start) are resolved, by one
--- reading of its node's status, which its route is planned by too; or
--- nil and why. A policy that names the relay's own port is refused
--- first, so that the node is asked only of a policy that may start.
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

--- The `rx` grants a host program's start adds: each of its start `files`
--- (the program and the interpreters its start reads) that no grant of
--- `giving` gives already and that `paths`, the policy's, let start
--- ([`startable`]). They are the starter's need, not a right of the
--- program's, so a policy at the most a start takes is not pushed past it.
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

--- The environment a policy gives its child: each variable its `env`
--- grants names that this process has, then `set_env`'s values.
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

--- The secrets of `merged`'s `credential` grants, each variable's
--- placeholder put in `env`, the program's; none where it has no such
--- grant. Nil and why where one cannot be had.
local function credentials_of(merged: Rules.Policy, env: mut {string:string}): {RelayConfig.Credential}?, string
  if #require("cosmic.sandbox").credentials(merged) == 0 then return {}, "" end
  local held, why = require("internal.cosmic.relay_start").credentials(merged)
  if held == nil then return nil, why end
  for _, one in ipairs(held) do
    env[one.name] = one.placeholder
  end
  return held, ""
end

--- The argv that runs `argv` as a relaunch of its core, which adds the
--- relaunch's environment to `env`. A file it runs is run as
--- `--standalone`, writing no build directory, which its user may have none
--- to write, unless the policy says otherwise.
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

--- `merged` without the grants of "/tmp" with no `from`, which under
--- `isolate` file are the sandbox's own /tmp that `tmp` makes. That /tmp is
--- no bind of the host's, so it is no grant of the root's, and a grant of it
--- may only give its letters: `rwc`, or `rwxc` for a /tmp that may run what
--- is made there. Whether it may, or nil and why for other letters.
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

--- Whether a policy that grants `core_grant`, a cosmic child's core, runs
--- this program again from the child: a grant of `x` other than the core's
--- that reaches this program's file, or reaches its core ([`Child.core`]),
--- which runs this program with no `x` on its file, one that may lie where
--- the child writes. The child starts this program as a relaunch of its own
--- core, so such a policy keeps the core's `rx` in the boot layer too.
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

--- Whether the TMPDIR `merged`'s `set_env` names under `tmp` stays: a
--- normalized absolute path, with no empty, `.` or `..` component, that
--- the grants let the program write and make files in, or, where `own` is
--- true (`isolate` file), one beneath the /tmp it has, which it makes
--- there. Any other value is the directory `tmp` makes.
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

--- What [`held_to`] starts a relaunch `given` from under `nest` (`nest`
--- true): `given` as it is elsewhere.
--- A core on a database is started with no descriptor, so `nest` may
--- run it: the root binds the core and the database read-only (no `w`,
--- no `c`), and once the child makes a user namespace of its own the
--- kernel locks those binds (MNT_LOCK_READONLY, MNT_LOCKED). The
--- database is bound from the descriptor the start would have handed
--- (this process's own, on a relaunch of a core on a database), or one
--- opened here ([`Hold.database_fd`]), never from the path again: what
--- the child opens there is the file this process holds, and hashed.
--- A portable artifact hands its artifact and core as descriptors, which
--- [`refused_descriptor`] must refuse: a file open for reading alone may be
--- opened again for writing through /proc/self/fd where its owner may.
--- Under `nest` it is handed none, and its startup opens the artifact by
--- its path and the core by itself (core/startup.c's [`by_path`]), in the
--- root, which binds both read-only and locks the binds as a database's.
--- `bound` is the database's descriptor, and `merged` is `policy` with the
--- grant of an artifact opened by its path. Nil and why where it cannot.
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
    -- It opens its artifact itself, which the root then must hold. This
    -- comes before the core's grant, which is told apart from the
    -- policy's by its own table.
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

--- Gives the file `path` of [`Options.own_database`], and the directory it
--- is in, to `user`'s group, which may search the one and read the other:
--- both stay this process's user's, so the program cannot write the file,
--- move it or change its mode (the option's doc has the one exception,
--- for the directory). "" or why not.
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
  -- The group first: the mode it is given next is that group's.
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

--- The program [`held_to`] runs for `argv`, or the relaunch's core where
--- `relaunch` is given. A bare name is found on this process's PATH and run by its real path,
--- so what is granted is what runs; a name with a slash is run as
--- written (a virtual environment's interpreter link keeps its
--- prefix), and its grants are the real path's, which is what the
--- kernel opens. Under `isolate` file it is run as written where the
--- root shows the same file there ([`root_shows`]), else by its real
--- path.
--- `link_name` and `link_real` are a name with a slash and the real path
--- it reaches, where they differ under `isolate` file. Nil and why where
--- it cannot be found.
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

--- Why a start under `nest` cannot map the libraries of a program it
--- starts, or "": `files` ([`Rules.loaders`]) hold a dynamic ELF, whose
--- loader maps the libraries beside it (libc.so.6 beside
--- ld-linux-x86-64.so.2) to run them, and the grant of `paths` nearest
--- above that directory (each named beneath `base` and by its real path)
--- gives no `x`. Under `nest` the root's binds hold what Landlock would,
--- and each bind without `x` is mounted noexec, which refuses that
--- mapping: the program would fail to load its first library. A musl
--- loader is its libc, which the start grants `rx`, so it is left be.
--- Best-effort: libraries elsewhere (RUNPATH, another multiarch
--- directory, a cap's bind beneath the grant) are not looked at.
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

--- The root [`held_to`] builds under `isolate` file, binding the database
--- from `database_bound` where it is given: false with no `isolate`
--- file, nil and why where the root cannot hold what `merged` grants.
--- `asked` holds the paths the policy itself grants: the others are the
--- start's own.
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

--- The grants spawn holds [`held_to`]'s child to, and the layer its core
--- holds itself to at boot, of `merged`, with whether any grants `u`.
--- A cosmic child's core holds itself at boot to the grants without its
--- own `rx`, so a policy with no `x` runs no program, the core included.
--- Under `isolate` file the layer names each grant where the root binds
--- it: a grant with `from` at its `path`, from the directory the program
--- starts in, and one without at the real path of that name, where the
--- root places it (a link at the name may be missing). It holds
--- what the root makes of its own beside them: its /proc to read and the
--- /tmp of `tmp`, as the first ruleset does (core/sandbox_root.c's
--- `own_rules`). Under `nest` no ruleset holds the child.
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
  -- A root caller's child runs a copy of the core ([`Hold.relaunch_of`]), and
  -- runs that copy again where it runs this program: a grant of `x` on
  -- this process's own core is a grant of the copy the child runs.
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

--- What spawn is handed, counted once every path the start adds is in:
--- its core's, a database's, the program's start files, the directory
--- `tmp` makes, and under `isolate` file the root's own /proc. A start
--- past the most is refused here, with the count, and not raised inside
--- spawn ("too many grants", "too many unveiled paths").
--- "" where [`held_to`]'s start is within it; `boots` says whether the
--- child's core is sent `layer`.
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
      "them), the start holds " .. tostring(most_held) .. ", past the most a start takes, " .. tostring(MAX_GRANTS) ..
      "; grant a directory above them instead"
  end
  return ""
end

--- The real path of the directory a start of `opts` runs in, its `cwd`
--- or this process's, or nil and why.
local function real_cwd(opts: Options): (string) | (nil, Failure)
  local cwd = opts.cwd or "."
  local here, why, errno = sys.realpath(cwd)
  if here == nil then
    return nil, Failure.within(Failure.of_errno(errno, why), "sandbox: cwd " .. cwd)
  end
  return here
end

--- Makes a policy's start: merges it, refuses what is not yet available
--- and a program its grants do not let start, then builds the
--- environment, the limits, what isolates it and, for `tmp`, the
--- directory. Nil and why when it cannot. It holds nothing open past its
--- return and makes no directory of the child's: `tmp`'s is [`make_tmp`]'s.
--- For a cosmic child of a root caller it copies this program's core into
--- the shared directory it is run from, where none is there yet
--- ([`Hold.relaunch_of`]).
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
  -- The directory the root of `isolate` file is built around, and the one
  -- the program starts in there: the caller's (or `cwd`'s) real path, which
  -- is what the grants' names are relative to.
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
  -- Where this process is root its program runs as a user of its own.
  -- A policy that makes no namespace -- no isolation, no network of its
  -- own -- gives root up for that user directly (spawn's `credentials`),
  -- as an unprivileged caller's child runs as it, so it needs no procfs
  -- of its own, which a container masking /proc refuses. One that makes a
  -- namespace maps the user into it from outside.
  local namespaced = file or proc or #require("cosmic.sandbox").loopback(merged) > 0 or relayed or isolated_unix(merged)
  local user, user_trouble = mapped_user(merged, namespaced)
  -- This program, granted, runs by a relaunch of its core, which is granted
  -- with it: what runs is the file the grant names, through its core. On a
  -- `database` it is the core and that file alone, so this program's own
  -- file, which holds every module of the tree, is none of the child's.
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
  -- What the program needs to start is the starter's need, not a right
  -- of the program's: the start grants a host program and each
  -- interpreter its start reads (a `#!` line's, the ELF loader, the
  -- program a `#!/usr/bin/env` line finds on its PATH) `rx`, as
  -- it grants a core above, so a policy names only what the program may
  -- do once it runs, and the "system" profile reads libraries without
  -- running them. A file the policy lets the program change is not
  -- granted ([`startable`]). Landlock checks execve, not mmap: the ELF
  -- loader this grants runs any program the policy lets be read
  -- (`ld.so /usr/bin/cat`), so no `x` stops a program started by its
  -- path, not code the program can read. A relaunched core is granted above, beside a database
  -- it runs on, whose read-only grant a merge would join with the policy's.
  -- A host program is its own core (core/main.c starts on the database
  -- its file carries), so it is granted as a relaunched core is: to start,
  -- whatever the policy says of its file, and kept out of the layer it
  -- boots under but where the policy runs it again (`reruns`). Its core
  -- has taken the database by descriptor by then, so a policy that grants
  -- its file nothing gives it none of the modules it carries. As for a
  -- relaunched core, `startable` is not asked: a policy that writes the
  -- program's directory may still start it, and the boot layer leaves it
  -- that write but not the run.
  local named_program: string? = argv[1]
  local own_program: string? = nil
  if relaunch == nil and named_program ~= nil then
    own_program = this_program(named_program, opts.cwd)
  end
  if own_program ~= nil and files[1] ~= own_program then own_program = nil end
  if own_program ~= nil then merged, core_grant = granting_core(merged, own_program) end
  if relaunch == nil then
    -- Only a file no grant gives already, so a policy at the most a start
    -- takes is not pushed past it by a grant of what it names.
    -- Under `isolate` file a grant with `from` shows another file at the
    -- name, so only one without gives the program.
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
      -- The namespace is mapped from outside with this process's own group
      -- beside the program's, which may not be one id twice.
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
  -- Under `isolate` file the program runs from where the host has it, so
  -- only a grant at its own name gives it: one with `from` shows another.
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
  -- A network namespace of its own with a loopback holds the network of a
  -- program that declares addresses of it, has a relay to reach, or has a
  -- unix socket to reach: the filter then lets it make inet sockets (the
  -- namespace is their hold) when it declared a loopback or `connect`, and
  -- unix ones when it was granted `u`.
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
  -- A network namespace of its own, which a loopback or a `u` grant gives, is told by the one it is not, this
  -- process's, and the addresses it gives: the child's own [`Sandbox.restrict`] compares them with its own before
  -- it leaves sockets to this hold.
  local looped = require("cosmic.sandbox").loopback(merged)
  if #looped > 0 or unix then
    local outside, _ = sys.readlink("/proc/self/ns/net")
    if outside ~= nil then
      env["COSMIC_SANDBOX_OUTSIDE_NET"] = outside .. " " .. table.concat(looped, " ")
    end
  end
  -- Under `nest` no ruleset holds the paths: the kernel refuses a mount to
  -- a process Landlock holds, so the root, which only the grants are bound
  -- into, does ([`nest_unheld`]).
  -- `resolved` is the table spawn fills with the grants' resolutions.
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
    -- A start that hands the database as a descriptor hashes that
    -- descriptor, which the core then reads; a `nest` start, which hands
    -- none, hashes the descriptor its root binds the database from.
    local holds, held_why = database_holds(assert(setup_of(merged).database), relaunch, database_bound)
    if not holds then return unplanned(held_why) end
  end
  -- The boot ruleset counts only where it is sent: a cosmic child (a relaunched core, or this
  -- program where it is a host program, its own core), not under `nest`.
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

--- A policy's start on macOS: the profile [`Seatbelt.compile`] makes of
--- it, with the paths it names resolved on this host, for spawn to apply
--- before it runs the program (or a cosmic child's core at boot), and the environment and limits the policy
--- gives. Nil and why for a policy Seatbelt cannot hold or not yet: its
--- own refusals, for `isolate`, `loopback`, `nest`, `from`,
--- `limits.processes` and a digest without its value. With `connect`
--- the profile is compiled again once the relay's port is known
--- ([`relay_held`]); `serves_relay`, the port the relay accepts at, makes it
--- the relay's own.
--- It acquires nothing.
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
  -- The child leads a session of its own, so that it has no controlling
  -- terminal (the caller's would let it push input into the caller's
  -- session): a session is a group of its own too, so a start that wants
  -- the caller's group is refused rather than given another.
  if opts.process_group == false then
    return unplanned("a policy's child on macOS leads a session, and so a process group, of " ..
        "its own, so process_group = false is refused")
  end
  -- The pty's slave, where stdin is on it, is the child's controlling
  -- terminal, which the profile grants and /dev/tty with it.
  local terminal = if pty ~= nil and pty.streams[0] == true then pty.name else nil end
  -- This program, granted, and a program on a `database` run as their
  -- core, as Linux's start has them ([`core_of`]): the launcher would fork
  -- and unpack a core into a cache the profile does not grant. The profile
  -- grants that core `rx` and, where it runs on a database, the database
  -- `r` alone: the core opens it read-only and immutable.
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
  -- An xcrun shim of /usr/bin (git, python3, make, ...) needs more than
  -- a start grants ([`Rules.loaders`]): the start runs the developer directory's
  -- tool the shim would run in its place, with the SDKROOT xcrun would set,
  -- argv as given; a script whose interpreter is a shim, the tool with the
  -- script ahead of its arguments.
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
  -- The program, and an interpreter its `#!` line names, are the first to
  -- fail a profile that does not grant them, as an EPERM of the exec,
  -- which this says in words.
  local found_files, loader_trouble = require("cosmic.sandbox").loaders(path, opts.cwd, given_env(merged))
  if found_files == nil and shim_of ~= nil then
    return nil, Failure.within(loader_trouble!, "sandbox: " .. shim_of .. " runs " .. tostring(path))
  end
  if found_files == nil then return nil, loader_trouble! end
  local files = found_files
  -- A script the tool runs is a start file as the kernel's would be.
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
  -- As under Landlock, the start grants a host program and the
  -- interpreters its start reads `rx`: the starter's need, not the
  -- program's right. A relaunched core is granted above.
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
  -- A cosmic child holds itself to the profile at boot, which grants its
  -- core and this program `r` alone: it runs neither again. The relay is
  -- held by the trampoline, as its profile is the start's.
  local booted = relaunch ~= nil and serves_relay == nil and core ~= nil and
    startable(core, require("cosmic.sandbox").paths(merged), opts.cwd)
  for name in pairs(setup_of(merged).set_env or {}) do
    if name:sub(1, 5) == "DYLD_" then booted = false end
  end
  for _, name in ipairs(require("cosmic.sandbox").env(merged)) do
    if name:sub(1, 5) == "DYLD_" and sys.getenv(name) ~= nil then booted = false end
  end
  options.booted = booted
  -- The relay's port is known once it serves, after this: a port of the
  -- right form lets this compile refuse what the profile cannot hold, with
  -- nothing started, and [`relay_held`] compiles it again with the real one.
  if relayed then options.relay_port = 65535 end
  local profile, compile_trouble = SeatbeltMod.compile(policy, options)
  if profile == nil then return nil, Failure.within(compile_trouble, "sandbox") end
  local missing = ungranted(files, require("cosmic.sandbox").paths(merged), opts.cwd)
  if missing ~= "" then return unplanned(missing) end
  local env = given_env(merged)
  local secrets, untold = credentials_of(merged, env)
  if secrets == nil then return unfit(untold) end
  if sdkroot ~= nil then env["SDKROOT"] = sdkroot end
  -- The profile lets a program stat its directory but not read it, which getcwd(3) needs where nothing grants it:
  -- a shell (bash as /bin/sh) started there prints "shell-init: error retrieving current directory". A shell takes
  -- PWD in its place once a stat shows it names that directory, so the start sets it where the policy names no PWD
  -- (by `env` or `set_env`): PWD alone, no grant to list the directory. getcwd(3) in another program still fails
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

--- A policy's start in a web page, whose host holds the child to it (core/wasm/host.mjs). Nil and why for
--- what that host cannot hold. The program needs `rx`, or the start gives it to a file that the policy lets the child neither
--- write nor replace; the child then reads that file and runs it no second time, as on Linux.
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

--- How long a relay has to say it serves, from its start.
local RELAY_READY_NS <const> = Clock.seconds(30)

--- What a start needs of the relay before it starts the program, so that
--- a start that cannot have one fails with nothing running.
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
  --- What the relay is told and handed, which the start closes where the
  --- relay never starts, and the relay's handle once it has.
  handover: RelayConfig.Handover
  --- Whether the relay is held by Seatbelt and listens on the host's
  --- loopback itself, as on macOS ([`internal.cosmic.relay_config`]'s `listeners`).
  seatbelt: boolean
  --- The token the program presents to a relay on the host's loopback; nil
  --- for Linux's, whose listeners are in the program's own network.
  token?: string
  --- The port of the host's loopback such a relay listens at; nil for Linux's.
  port?: integer
  --- The channel the relay asks this process for routed connections
  --- over, where the start routes a target ([`Options.routes`], or a
  --- tailnet node's) or is asked about others ([`Options.ask_connect`]).
  route?: RelayRoute
end

--- The descriptor the relay is handed its end of the route channel at:
--- past its listener channel (3) on Linux, and past its two listeners (3
--- and 4) on macOS.
local ROUTE_FD <const> = 5

--- The channel a relay asks this process for routed connections over
--- ([`internal.cosmic.relay_route`]), and what makes them.
local record RelayRoute
  --- This process's end, which [`serve_route`] serves.
  mine: RawSocket.Socket
  --- The relay's end, handed at [`ROUTE_FD`] and closed here once the
  --- relay holds it.
  theirs: RawSocket.Socket
  --- Told why a connection was not made ([`Options.route_failed`]).
  failed?: RelayRouteServe.Failed
  --- What makes each connection, refusing a target not routed.
  dial: RelayRouteServe.Dial
  --- What is asked about a target no grant matches ([`Options.ask_connect`]).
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

--- Seals `main` ([`RELAY_MAIN`], or [`RELAY_CREDENTIAL_MAIN`]) and what it requires into a directory of its own,
--- which the user a root caller's program runs as can search and read
--- (the 0700 one [`StartFiles.mkdtemp`] makes is shut to it). The start removes it once
--- the relay has opened the database, before the program exists. Nil and why where this
--- program does not carry the module or the database cannot be written.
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
  -- Without the CA roots, which its closure calls for: a relay passes bytes on and checks no peer, or is
  -- told whom to trust ([`RelayConfig.Config`]'s `trust`).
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

--- A token for a relay on the host's loopback, which every user of the host
--- can reach: 32 bytes from the system's secure source, in hex. Nil and why
--- where the source fails.
local function relay_token(): string?, string
  local bytes, why = sys.entropy(32)
  if bytes == nil then return nil, "the relay's token: " .. why end
  return (bytes:gsub(".", function(byte: string): string
    return ("%02x"):format(byte:byte()!)
  end)), ""
end

--- The route the merged policy's `connect` needs, as
--- [`internal.cosmic.route_plan`] plans it from the start's options and
--- `status`, its node's as the start read it, bound into `handover` (its
--- descriptor at [`ROUTE_FD`], its config's `routed`, `asks` and
--- `route_fd`, and its `close`, which closes both ends where the route is
--- not yet served): nil and "" where nothing is routed or asked, or nil and
--- why.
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
    local how = if plan.own == 0 then "goes through the tailnet node, which this process serves" else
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

--- What the relay of a policy with `connect` needs before a program is
--- started: the host's own addresses, the sealed database and the config;
--- under Seatbelt (`seatbelt`), the listeners on the host's loopback and a
--- token too. Nil and why, with nothing left running, where it
--- cannot have them.
local function prepare_relay(connect: {string}, opts: Options, held: Held, seatbelt: boolean): RelayPrep?, string
  local status, credentials = held.tailnet_status, held.credentials or {}
  local Relay = require("internal.cosmic.relay_config")
  local RelayStarter = require("internal.cosmic.relay_start")
  -- A descriptor given as the relay's log is the relay's standard error, on
  -- which a terminal is refused as for any sandboxed process; say so naming
  -- the option, not the relay's own start. The descriptors this program
  -- retains for itself raise when asked (every binding refuses them).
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

--- Starts serving `prep`'s route, where it has one, once its relay holds
--- the relay's end: this process's end is served in a task of the run
--- until the relay ends, which closes its end.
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

--- A relay process started, and the lines it says on its standard output,
--- which the start reads through two stages.
local record RelayLaunch
  handle: Handle
  lines: Stream.Lines
end

--- Ends `relay` at once, and what it was handed, for a start
--- that goes no further.
local function kill_relay(relay: Handle)
  local _, _ = sys.kill(target(relay), sys.SIGKILL)
  local _, _ = end_or_kill(relay)
  local _handover = relay._handover
  if _handover ~= nil then _handover.close() end
end

--- What a relay that ended without the line a start waits for tells, as
--- `how` ended it and `read_trouble` is why its output failed.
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

--- Reads the relay's next line, which must be `wanted`: true; or false and
--- why, the relay ended. A relay that said `error: why` fails with why.
local function relay_says(launch: RelayLaunch, wanted: string, log: RelayLog | integer): boolean, string
  local line, read_trouble = launch.lines:next()
  if line == wanted then return true, "" end
  if line is string then
    kill_relay(launch.handle)
    return false, (line:gsub("^error: ", ""))
  end
  return false, relay_ended(launch.handle, if read_trouble ~= nil then tostring(read_trouble) else "" end, log)
end

--- The failure of a start whose relay has `trouble`: of kind "cancelled"
--- where the task that started it was.
local function relay_refused(trouble: string): nil, Failure
  if trouble == Poll.CANCELLED then return nil, Failure.cancelled("child: start: " .. trouble) end
  return refuse("start: sandbox: relay: " .. trouble)
end

--- Waits for the relay to say it serves, which it does once the program's
--- listeners have reached it. Nil of the relay's deadline then: it lives as
--- long as the program does.
local function await_relay(launch: RelayLaunch, log: RelayLog | integer): boolean, string
  local said, why = relay_says(launch, "ready", log)
  if not said then return false, why end
  launch.handle._deadline = nil
  return true, ""
end

--- `layer` merged, each grant of a path without `from` named by its real
--- path ([`Sandbox.real`]), from `base` where it is relative: what the
--- kernel meets, which [`Sandbox.intersect`] meets as written. So a link
--- in one layer meets the file it names in another, never more than both
--- give, and a relative grant meets an absolute one.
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

--- The policy `opts` holds a child to: `policy` met with each of
--- `layers` ([`Sandbox.intersect`]), each first resolved ([`resolved`]);
--- false for none, or nil and why where a layer is refused or the
--- layers do not meet.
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

--- The policy [`Child.start`] of `opts` holds its child to: `policy`, or
--- with `layers` their intersection, each grant of a path named by its
--- real path ([`Options.layers`]). False for a start with neither, nil
--- and a [`Failure`] where the layers are refused or do not meet.
function Child.policy_of(opts: Options): (Rules.Policy | false) | (nil, Failure)
  return policy_of(opts)
end

--- What [`start`]'s held child is to reach the network through: the relay
--- `held` names, started before the program. Its preparation, the
--- program's end of the channel it waits on (Linux), and the relay's
--- launch, each nil where `held` names no relay; nil and why where the
--- relay cannot start, with everything it made ended.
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
    -- The relay starts first on the listening sockets the preparation
    -- bound, opens its database, which is then removed, and serves before
    -- the program exists, whose profile and environment name its port.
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
    -- The program gets no descriptor of the relay's listeners: Seatbelt
    -- does not refuse accept() on one inherited, and any user of the
    -- host can connect to the port, so the program would have a way in
    -- that passes neither the token nor the relay.
    -- This process keeps its own hold of the listeners (the handover's
    -- descriptors) until the program is settled, so the port its profile
    -- reaches stays bound after the relay dies ([`Relays.lost`]).
    -- The program, and its process group, end with this process
    -- (`ends_with_parent`): else it would outlive it, and once the relay
    -- ends too (its standard input closes) the port is free for another
    -- process to listen at, which its profile still reaches.
    -- TODO: a descendant that leaves the group, or outlives the program,
    -- still reaches it; core/sandbox_rules.c's `watch_parent` says what
    -- ending it needs.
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

--- Which limit of `held`'s policy is above this process's own hard one, which a child may not raise: "" for none.
--- [`Hold.process_limit`] has refused such a `processes` before the start. The rest are told by the start's own refusal,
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

--- What [`start`] adds to `trouble`, spawn's refusal with `errno`, to say
--- why it may have come: "" where it knows nothing to add. `path` is the
--- file the start ran.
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
      name .. ") answers where a shell would find it: " .. on_path
  elseif errno == sys.EINVAL or errno == sys.EMFILE then
    return descriptor_limit_hint(slots)
  elseif (errno == sys.EACCES or errno == sys.EPERM) and not string.find(tostring(trouble), ":", 1, true) and
      opts.credentials == nil then
    -- A bare refusal, with no step of the start named: the run of the
    -- program, or entering its directory. Name the file the start ran,
    -- which is not always argv[1]: a cosmic program runs by its core,
    -- and a root caller's child by a copy of it (cosmic/child/hold.tl's `shared_core`).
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

--- The descriptors past stdio that [`start`] hands the child, from
--- `slots` and `held`'s relaunch, once it has refused a terminal on any
--- the child would hold under a policy (which may inject input, TIOCSTI,
--- into the caller's session), a file open for appending, and a descriptor
--- `nest` may not take. Nil
--- and why where it refuses.
local function held_slots(held: Held?, slots: {integer:integer}, pty?: Pty): {integer:integer}?, string
  -- No call of a page puts input into a terminal.
  if held ~= nil and held.page == nil then
    -- A terminal on any descriptor the child holds, not only stdio, lets it
    -- inject input (TIOCSTI) into the caller's session. The descriptors the
    -- runtime retains of its own (its artifact and core) are files, and
    -- every binding refuses them by raising; any other raise is rethrown.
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
        return nil, "terminal fds[" .. tostring(number) .. "] is a terminal, which a held program may not hold: pass a pipe"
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
        return nil, "fds[" .. tostring(number) .. "] is a descriptor this program's " ..
          "relaunch hands it (its artifact, core or database) on: name another"
      end
      extra[number] = fd
    end
  end
  return if next(extra) ~= nil then extra else nil end, ""
end

--- Removes what a start that failed had made for its child: the directory
--- of `tmp`, and `cgroup`.
local function unmake(held: Held?, cgroup: Cgroup.Made?)
  if held ~= nil and held.tmp ~= "" then local _, _ = Hold.remove_tmp(held.tmp, held.tmp_above) end
  if cgroup ~= nil then
    local _, _ = sys.close(cgroup.procs)
    local _ = require("cosmic.child.cgroup").remove(cgroup.path)
  end
end

--- [`start`]'s, under `policy`, which grants the file of `secured` where the
--- policy has a `credential` grant.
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
  -- Nothing but the spawn lies between the directory's making and its
  -- owner, the handle: a spawn that raises (an argument it refuses) must
  -- not leave it, nor the descriptors wired, behind.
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
  -- Opened last, once the handle is whole, so nothing that allocates
  -- comes between it and the handle taking it; and before anything
  -- reaps the child, as nothing since the spawn has called `collect`. A child with none -- where the
  -- platform or a filter gives none -- has its exit looked for every
  -- POLL_NS instead.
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

--- [`Child.start`] on options already validated. With `pty`, one that
--- [`Child.start_on_pty`] has just made, the standard streams it names are
--- its slave, which is not refused as a terminal is; stream 0 among them
--- also makes it the child's controlling terminal.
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

--- Starts the relay's process of `prep` as a child of its own: this
--- program's core on the sealed database, whose descriptor 3 is `channel`,
--- the end of the program's relay channel that will carry the listeners,
--- or, on macOS, whose descriptors from 3 are its listeners on the host's
--- loopback; held in this process's own network, where it connects and
--- resolves itself; and whose standard input carries the config and, held
--- open, keeps it alive. The relay's handle owns what it was handed from
--- then on.
--- It returns once the relay says it has opened its database, which it
--- does before it waits for the listeners: the database is then no longer
--- needed. Nil and why where it cannot start or ends first.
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
    return nil, "the relay would not take its config: " .. tostring(write_trouble)
  end
  local launch: RelayLaunch = { handle = relay, lines = Stream.lines(reader) }
  local began, why = relay_says(launch, "opened", prep.log)
  if not began then return nil, why end
  return launch, ""
end

--- Starts one executable and returns an owning handle. argv[1] is an exact
--- path, without PATH lookup: [`Proc.find`] finds a program by
--- name. Dropping or closing a handle whose child is unfinished ends the
--- child and its group; `wait(timeout)` does the same on expiry, and so
--- does a wait once the child's `timeout_ns`, counted from here, has
--- passed. Nothing ends it for `timeout_ns` while nothing waits on it
--- ([`Options.timeout_ns`]). Nil and a [`Failure`] where the child
--- cannot be started.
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

--- How [`Child.layers`] names the directory `tmp` makes at the start, which
--- it has not made.
local TMP_MADE <const> = "(the directory tmp makes at the start, named by TMPDIR)"

--- Spawn's grants as a policy's paths.
local function paths_of(grants?: {raw_process.Grant}): mut {Rules.Path}
  local out: mut {Rules.Path} = {}
  for _, grant in ipairs(grants or {}) do
    out[#out + 1] = { path = grant.path, letters = grant.access }
  end
  return out
end

--- The kernel layers [`Child.start`] of `argv` under `opts.policy` and
--- `opts.layers` would
--- hold the child to, read from the very plan the start hands its spawn,
--- with nothing started ([`Sandbox.Layers`]): the Landlock ruleset with
--- the start's own `rx` grants, the second one a cosmic child's core
--- applies at boot, the seccomp groups, whether execve is refused, the
--- socket families, the namespaces and root of its own, the relay's hosts,
--- the declared loopback addresses and the rlimits. The directory `tmp`
--- makes is named by what it will be, since none is made here.
---
--- It checks what a start checks of the policy and the program, and does
--- what a start does to plan: it asks tailscaled for a tailnet target's
--- nodes, or `opts.tailnet` for its status, and for a cosmic child of a root caller it copies this program's
--- core into the shared directory a start runs it from, and gives an
--- `own_database` to its user's group, as a start would.
--- It does not check what a start checks at the spawn itself: the
--- descriptors handed over (`fds`, a terminal, `nest`'s rules for them),
--- the relay's own start, and whether the kernel has Landlock and
--- namespaces at all. So a start may still fail where this answers. Nil
--- and a [`Failure`] for a start refused by the plan, for no policy, and on macOS,
--- where a Seatbelt profile holds the child instead.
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

--- The two ends of a pty [`Child.start_on_pty`] has opened, closed when
--- it returns or raises: the child holds its own slave once it is
--- started, and ours would keep the master from ever reading the end of
--- the child's output.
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

--- Starts a program as [`Child.start`] does, with a pty of its own as the
--- standard streams `pty.streams` names, and returns the child with the
--- pty's master. This is the one start that gives a child under a
--- `policy` a terminal, and the only terminal it gives is the one it opens
--- here, whose master the caller holds: a descriptor the caller names
--- never becomes the child's terminal, since a program holding the
--- caller's own terminal could push input into its session and write
--- control sequences to it. A caller that owns the master reads what the
--- child writes and filters it (the `cosmic sandbox` relay does). When
--- stdin is among the streams the child also starts a session of its own
--- with the pty as its controlling terminal, made before the policy's
--- confinement, so `process_group` has no say; without stdin it has none.
--- Under a `policy` on macOS the profile grants the child that terminal
--- and `/dev/tty`, which it is not otherwise given.
--- Nil and a [`Failure`] where the pty cannot be opened, its size cannot
--- be set or the start fails. A `pty.rows` or `pty.columns` that is not given with
--- the other, or is not in 0..65535, raises before a pty opens. `argv` is the
--- program and its arguments, as [`Child.start`] takes them. `opts` is the start's
--- options, naming none of the pty's streams.
function Child.start_on_pty(argv: {string}, opts: Options, pty: PtyOptions): (PtyStart) | (nil, Failure)
  validate(argv, opts)
  local streams: mut {integer:boolean} = {}
  for _, number in ipairs(pty.streams) do
    if number < 0 or number > 2 or streams[number] == true then
      error("child: pty streams are each of 0, 1 and 2 once", 2)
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
    error("child: a pty's rows and columns are given together", 2)
  end
  if rows ~= nil and columns ~= nil and (rows < 0 or rows > 65535 or columns < 0 or columns > 65535) then
    error("child: a pty's rows and columns are each in 0..65535", 2)
  end
  local made, why = sys.openpty()
  if made == nil then return nil, Failure.new("child: pty: " .. why) end
  -- Closes both ends where the start raises, or fails; the slave on any
  -- return, the master unless the caller is to have it.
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

--- Waits for the first of several handles to finish, servicing every
--- one's streams meanwhile, and returns it finished: its [`wait()`] returns
--- the Result, at once when the settle worked; when the settle failed,
--- the wait tries again and says why. Nil and a
--- [`Failure`] of kind "timeout" when `timeout_ns` passes first -- no
--- handle finished, and nothing failed -- and the handles are left
--- running; a Failure of another kind is a failure of the wait itself. A handle whose
--- own [`Options.timeout_ns`] passes first is ended, as an expired
--- [`Handle.wait`] ends it -- which waits for it to go, so the call
--- can outlast its own `timeout_ns` by the grace period -- and is
--- returned settled, its Result `timed_out`. In a task of
--- [`Poll.run`] that is cancelled, it returns nil and a Failure of kind
--- "cancelled", the handles left running too. A `timeout_ns`
--- below 0 or past [`Poll.MOST_NS`] raises.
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

--- The children of this process that no handle owns, as the process
--- table lists this thread's (`children`), but for the sandboxes' inits
--- it started (`sandbox_inits`), each of which ends with the child it
--- was started for; nil where there is no such list.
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

--- Ends and reaps every child of this process that no handle owns:
--- what a supervised child left behind when it died without ending
--- its own descendants -- a process group it started, say, which its
--- own group's SIGKILL never reached -- and that this process adopted
--- as their subreaper. Each is sent SIGKILL, with its group when it
--- leads one, until none is left or a second has passed; a stray in
--- one of the process groups `spared` names is left running. Returns
--- how many were ended. Only a Linux process that adopts orphans can
--- find them; elsewhere this returns 0 and they are init's.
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
  -- Closed after the child is ended, as the run is left: the child is
  -- ended before the guard gives back the signals.
  local guard <close>: Guard = held
  local started, start_trouble = start(argv, opts)
  local r: Result?
  local waited: Failure?
  local cleanup_trouble: Failure?
  if started ~= nil then
    -- Ends the child where the run is left by a raise, or a task's kill.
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

--- Runs a program -- one executable path -- to completion and returns its
--- [`Result`]. A child that exits nonzero, or is ended by a signal or its
--- timeout, is still a [`Result`], with `ok` false. `argv[1]` is used exactly as given:
--- there is no PATH search, and [`Proc.find`] finds a program by name. A nil
--- environment inherits this process's environment; a table replaces it
--- exactly. Standard streams inherit by default, or accept caller-owned
--- descriptors (which remain open here), "null", or "capture"; "stream"
--- is refused, as nothing could read or write it before the run returns.
--- A captured stream is seen once the child has ended: to show a child's
--- output as it comes and keep it too, start it with [`Child.start`] and
--- `stdout = "stream"`, and read the handle's `stdout_stream` a line at a
--- time, as the tee example of [`cosmic/child_example.tl`] does.
--- The child owns a new process group by default, so timeout cleanup
--- includes descendants. What the cleanup could not clear -- group members
--- alive after SIGKILL, a policy `tmp` not removed -- is in the Result's
--- `remains`, and is not a failure of the run.
---
--- The child starts with SIGINT and SIGTERM at their default, though this
--- process ignores them (a shell's `cmd &` ignores SIGINT).
--- While the child runs, SIGHUP, SIGINT and SIGTERM are held in a
--- [`Signal.guard`]: any one ends the child and its group, then the caller's
--- dispositions are restored and the signal delivered again. The run
--- then returns nil and a [`Failure`] of kind "cancelled", with the message
--- "child: cancelled by signal N". A run made while the
--- caller holds a [`Signal.guard`] holds one inside it: a signal the
--- caller's guard caught before the run began does not end it, and one
--- that ends it is left to the caller's guard rather than delivered.
--- It also returns nil and a Failure when the child cannot be started,
--- and one whose message is "child: signal guard: ..." when its guard
--- cannot be opened. In a task of [`Poll.run`] that is cancelled, it ends
--- the child, as a timeout would, and returns nil and a Failure of kind
--- "cancelled" ([`Poll.CANCELLED`]).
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
