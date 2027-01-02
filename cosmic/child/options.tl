--- What [`cosmic.child`]'s starts take: the options, and the check of an argv with them. Use [`cosmic.child`]; this module
--- is separate only to keep it smaller.

local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local type Rules = require("cosmic.sandbox")
local type TsStatus = require("cosmic.tailscale.node")
local type RelayRouteServe = require("internal.cosmic.relay_route")
local type Dial = RelayRouteServe.Dial
local type Approval = RelayRouteServe.Approval

local INT_MAX <const> = 2147483647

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

--- Where the network relay's decision lines go ([`Child.Options.relay_log`]).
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
  --- app under a supervisor) and would otherwise be left running if the parent is killed. If the parent ends
  --- before the start completes, the start fails.
  ---
  --- On Linux, the start sets PR_SET_PDEATHSIG. A program that gains privilege at exec (set-user-ID, set-group-ID or
  --- file capabilities) clears PR_SET_PDEATHSIG unless `credentials` holds no_new_privs.
  --- Only the child ends: processes it starts do not end with it, unless it runs under `isolate` "file", where all
  --- processes end with it.
  ---
  --- macOS has no PR_SET_PDEATHSIG. Instead, the start leaves a watcher process outside the child's group and session
  --- that ends the child when this process ends. If the child leads a group of its own (`process_group`, or a
  --- policy) and still runs, the watcher ends that group too. What a child that ended earlier left in its group runs on.
  --- On macOS, the child still outlives this process if it gained privilege this process's user cannot signal, or if a
  --- Seatbelt profile holds this process. A macOS start with a relay always sets this.
  ends_with_parent?: boolean
  --- How long the child may run from its start before it is ended in the same way as an expired [`Child.Handle.wait`]:
  --- SIGTERM, a grace period, then SIGKILL, including its process group. Its Result is marked `timed_out`. Every
  --- start must set this, so that no child runs forever unseen. Use [`Child.FOREVER`] for a child meant to run until
  --- ended (a session, a server), and never 0, which ends the child on the first wait.
  ---
  --- [`Child.run`]'s wait ends the child at the deadline. For a started child, any operation that waits on it after
  --- the deadline ends it: its handle's `wait` (with or without its own timeout), `try_wait`, [`Child.wait_any`],
  --- or a read or write of its streams. A child that exited on its own before then is not `timed_out`.
  ---
  --- Nothing ends the child while nothing waits on it, because only the caller's thread runs: it runs past the
  --- deadline until something waits or its handle closes. [`Child.Handle.drain`] ends no process and does not enforce the
  --- deadline. Call `try_wait` in a drain loop to keep the deadline.
  timeout_ns: integer
  --- How long an ended child gets after SIGTERM before SIGKILL, in nanoseconds, when its timeout passes,
  --- [`Child.Handle.wait`] expires, or its handle closes. Defaults to 250 ms. Remaining members of its process group get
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

local record ChildOptions
  type Dial = Dial
  type Approval = Approval
  type Stdin = Stdin
  type Stdout = Stdout
  type Stderr = Stderr
  type RelayLog = RelayLog
  type Credentials = Credentials
  type Options = Options
  FOREVER: integer
  STDIN_WORDS: {string: boolean}
  STDOUT_WORDS: {string: boolean}
  STDERR_WORDS: {string: boolean}
end
--- What [`Child.FOREVER`] is.
local FOREVER <const> = -1
ChildOptions.FOREVER = FOREVER

--- Raises at level 4, the caller of [`Child.start`] or [`Child.run`]: it and
--- [`without_nul`] run under `validate`, which runs under either one.
function ChildOptions.descriptor(value: (integer | string)?, name: string, words: {string:boolean}):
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
ChildOptions.STDIN_WORDS = STDIN_WORDS
local STDOUT_WORDS <const> = { inherit = true, null = true, capture = true, stream = true }
ChildOptions.STDOUT_WORDS = STDOUT_WORDS
local STDERR_WORDS <const> = {
  inherit = true, null = true, capture = true, stdout = true, stream = true,
}
ChildOptions.STDERR_WORDS = STDERR_WORDS

local function without_nul(value: string, name: string)
  if value:find("\0", 1, true) then error("child: " .. name .. " contains a NUL byte", 4) end
end

--- Returns whether `value` is nil, for typed parameters that a Lua caller may omit.
local function unstated(value: any): boolean
  return value == nil
end

function ChildOptions.validate(argv: {string}, opts: Options)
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
  local stdin = ChildOptions.descriptor(opts.stdin, "stdin", STDIN_WORDS)
  ChildOptions.descriptor(opts.stdout, "stdout", STDOUT_WORDS)
  ChildOptions.descriptor(opts.stderr, "stderr", STDERR_WORDS)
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
      ChildOptions.descriptor(value, "fds[" .. tostring(number) .. "]", { capture = true })
    end
  end
  local capture_limit = opts.capture_limit
  if capture_limit ~= nil and (capture_limit < 1 or capture_limit > INT_MAX) then
    error("child: capture_limit is out of range", 3)
  end
  if unstated(opts.timeout_ns) then
    error("child: opts.timeout_ns is required: a limit in nanoseconds, or Child.FOREVER for none", 3)
  end
  if opts.timeout_ns ~= FOREVER then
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

return ChildOptions
