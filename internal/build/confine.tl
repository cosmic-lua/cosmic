--- The sandbox a test's processes run in: what a test declares the
--- processes it starts need (`confine`, [`must_confine`]); the stand-in
--- for the process table's `spawn` that holds each process it starts to
--- that (`enter`); and what a sandboxed worker of this very
--- program is given ([`worker_unveil`], `itself`; [`internal.build.test_hold`]
--- holds it), with the system's paths a sandbox gives
--- (`system_paths`) and where a path leads as one binds it
--- (`resolution`).

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Interpreter = require("cosmic.internal.interpreter")
local sys = require("cosmic.sys")

--- The raw process table, whose `spawn` [`cosmic.child`] starts every
--- child with: this module stands in for that call, to confine each child a
--- test starts.
local type raw_process = require("cosmic.internal.process")

local process = require("cosmic.internal.process")
local socket = require("cosmic.internal.socket")

--- The process table's questions of this host, as this module loads.
local sandbox_platform, may_map_ids, own_proc, landlock_abi = process.sandbox_platform,
  process.may_map_ids, process.own_proc, process.landlock_abi

--- The process table's own `spawn`, as this module loads -- before any
--- stand-in for it (see `enter`) is put in its place.
local own_spawn = process.spawn
--- What a probe that only a start can answer starts: no exec can run a
--- path beneath a file that is not a directory.
local unrunnable_path <const> = "/dev/null/cosmic-probe"
local unix_socket, close_socket = process.unix_socket, sys.close
local listen, datagram = socket.listen, socket.datagram

local record confine
  --- What a test declares the processes it starts need, beyond the
  --- system's own files (see `confine`) and its own directory:
  --- the paths they read, and the ones they change too.
  record Confinement
    reads?: {string}
    writes?: {string}
  end

  --- What a call `call` made came to: whether it returned, and its
  --- first result, or what it raised.
  record Ran
    ok: boolean
    produced: any
    --- Why each start that failed for what its sandbox lacked failed
    --- ([`confine.unseen`]), once each, in order: what a failed test's
    --- report adds where its own message does not say it.
    unseen: {string}
  end

  --- The most paths a sandbox unveils, its reads and writes together.
  mut unveil_max: integer

  --- See below.
  mut system_paths: {string}

  --- See below.
  mut held_variable: Env.Name
  --- See below.
  mut unseen: function(path: string, use: Use): string?

  --- What a test reads or starts that a process may meet missing.
  enum Use
    "reads"
    "starts"
  end
end

--- The calls each question this module asks of the filesystem and the
--- environment makes, taken as it loads, ahead of any test that could
--- replace them on [`cosmic.sys`]'s shared table: none of this module's
--- questions is its test's to bend.
local record Calls
  getcwd: function(): (string) | (nil, string, integer)
  realpath: function(path: string): (string) | (nil, string, integer)
  lstat: function(path: string): (sys.Stat) | (nil, string, integer)
  stat: function(path: string): (sys.Stat) | (nil, string, integer)
  readdir: function(path: string): ({string:sys.Kind}) | (nil, string, integer)
  getenv: function(name: string): string?
  environ: function(): {string:string}
  access: function(path: string, mode: integer): (true) | (false, string, integer)
  open: function(path: string, flags: integer, mode?: integer): (integer) | (nil, string, integer)
  read: function(fd: integer, count: integer): (string) | (nil, string, integer)
  close: function(fd: integer): (true) | (false, string, integer)
end
--- The interpreter a program's start reads, as this module loads.
local interpreter_of <const> = Interpreter.of

local asked: Calls = {
  getcwd = sys.getcwd, realpath = sys.realpath, lstat = sys.lstat, stat = sys.stat,
  readdir = sys.readdir, getenv = sys.getenv, environ = sys.environ, access = sys.access,
  open = sys.open, read = sys.read, close = sys.close,
}

--- One running stand-in (see `enter`): the directories the running
--- test owns, its own directory first, and whether this process runs
--- in a sandbox every process it starts inherits -- `cosmic test`'s
--- sandboxed worker (internal/build/test_sandbox.tl).
local record Entry
  own: {string}
  sandboxed: boolean
  --- What each start that failed for what the sandbox lacked said of
  --- it ([`confine.unseen`]), once each.
  unseen: mut {string}
  --- Whether the stand-in has been left, so a reference to it that
  --- outlives it is told.
  mut ended: boolean
end

--- Every running stand-in, innermost last: one wraps another when a
--- test runs one of its own ([`confine.call`]) inside the one running it.
local entered: mut {Entry} = {}

--- Whether this process runs in a sandbox, as a running stand-in says:
--- one a test runs of its own inside its sandboxed worker's knows no
--- sandbox, but the worker's does.
local function in_sandbox(): boolean
  for _, each in ipairs(entered) do
    if each.sandboxed then return true end
  end
  return false
end

--- The system's programs and libraries and its configuration: what a
--- host program, or the dynamic loader that starts one, reads.
local system_paths: {string} = { "/usr", "/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32",
  "/etc" }

confine.system_paths = system_paths

--- The devices a program takes for granted, and /proc, where a program
--- finds itself (`/proc/self/exe`) and its descriptors (`/dev/fd`): all
--- a process of this program needs of the host's to start and run a
--- test that starts no host program. Traced, a worker of such a test
--- opens /dev/urandom (SQLite's unix VFS seeds its randomness there),
--- /dev/null (a child's "null" stream), /proc/self/exe and
--- /proc/thread-self/children, and nothing of /usr, /lib or /etc;
--- /dev/zero it does not open, but a program takes it for granted as it
--- does /dev/null; /dev/full is where a write fails with ENOSPC, for a
--- test of how a program meets a failed write, and macOS has none.
--- /proc alone does not enter a key: a sandboxed process's is a
--- procfs of its own pid namespace, holding its own processes and
--- nothing of the host's. The devices always give the same, or none
--- a key could hold (/dev/urandom's), so the key holds them through the
--- host's identity alone.
--- Where the kernel refuses a confined process a procfs of its own (a
--- container masking parts of /proc), the start fails, unless
--- COSMIC_SANDBOX_HOST_PROC=1 opts in to the host's /proc, read-only
--- (core/sandbox_root.c's `place_proc`), which a key then does not hold.
local runtime_paths: {string} = { "/dev/null", "/dev/zero", "/dev/full", "/dev/urandom", "/proc" }

--- What a confined process has without its test naming it, each where
--- this host has it (and, in a sandboxed worker, where the worker was
--- given it): the system's paths and the runtime's.
local system: mut {string} = {}
for _, path in ipairs(system_paths) do
  system[#system + 1] = path
end
for _, path in ipairs(runtime_paths) do
  system[#system + 1] = path
end

--- A [`confine.Confinement`] with each list given and each path
--- absolute, as `absolute` makes it.
local record Resolved
  reads: {string}
  writes: {string}
end

local record Declared
  --- What the running test declared its processes need, or nil: see
  --- [`confine.confine`].
  mut confinement?: Resolved
  --- How the declaration in `confinement` is held: nil where a process
  --- the kernel cannot confine starts unconfined, and otherwise what
  --- names the call that asked for no fallback, for the failure a spawn
  --- returns instead (see [`confine.must_confine`]).
  mut strict?: string
  --- What the library whose work is running declared its processes need,
  --- or nil: see [`confine.declaring`].
  mut library?: Resolved
end

local declared_by: Declared = {}

--- The variable that turns every `confine` into [`must_confine`].
local SANDBOX_MODE <const> = "COSMIC_SANDBOX"

--- The variable that lets a confined process see the host's /proc,
--- read-only, where the kernel refuses it a procfs of its own (a
--- container masking parts of /proc): "1". Unset, such a start fails.
local HOST_PROC <const> = "COSMIC_SANDBOX_HOST_PROC"

--- Whether this process runs with every `confine` a [`must_confine`]:
--- `SANDBOX_MODE` set to "must". Unset or empty, it does not; any other
--- value raises, so a misspelt mode never passes for the default. Read
--- as this module loaded `getenv`, past what a test stands in for it:
--- it decides whether a test fails, never what it reads.
local function must_everywhere(): boolean
  local mode = asked.getenv(SANDBOX_MODE)
  if mode == nil or mode == "" then return false end
  if mode == "must" then return true end
  error(string.format("%s is %q: set it to \"must\", or leave it unset", SANDBOX_MODE, mode), 3)
end

--- The variable a sandboxed worker held by a Landlock ruleset is
--- started with ([`internal.build.test_hold`]), naming its module: every process it
--- starts inherits the hold, and, through [`Test.environment`],
--- the variable, so a `cosmic test` one of them runs refuses to sandbox
--- its workers ([`internal.build.test`]) as a spawn here refuses a root of its own
--- (`enter`), naming `nests`, rather than falling back to confining
--- nothing.
-- The core's spawn (core/spawn.c) reads it too, and refuses a raw start
-- in a root of its own the same way, where no stand-in wraps the start.
-- TODO: tell a held process whose environment dropped this variable --
-- a `cosmic test` a held worker's process starts with one, say -- from
-- a host that refuses a user namespace. Nothing tells them apart now: its probe of the sandbox fails EPERM, and
-- it runs its workers unsandboxed, saying only that the host may be
-- refusing a user namespace or holding it by a ruleset
-- ([`test_sandbox.refusal`]).
confine.held_variable = "COSMIC_TEST_HELD"

--- The module whose worker's Landlock ruleset holds this process
--- (`held_variable`), or nil where none does. Read as
--- [`must_everywhere`] reads its variable: it decides whether a test
--- fails, never what it reads.
local function held_by(): string?
  local module = asked.getenv(confine.held_variable)
  if module == nil or module == "" then return nil end
  return module
end

--- Why a process cannot start in a root of its own where the worker of
--- `module` is held by a Landlock ruleset: what the start fails with,
--- naming the declaration that lets it.
local function nests_refusal(program: string, module: string): string
  return string.format("%s cannot start in a root of its own: %s's worker is held by a " ..
      "Landlock ruleset, under which the kernel refuses every mount; declare " ..
      "the grant { calls = \"nest\" } in its Test.policy", program, module)
end

--- `wanted`, each relative path taken from the directory this process
--- is in.
local function absolute(wanted: confine.Confinement): Resolved
  local here, _ = asked.getcwd()
  local function from_here(path: string): string
    if path:sub(1, 1) == "/" or here == nil then return path end
    return (if here == "/" then "" else here end) .. "/" .. path
  end
  local reads: mut {string} = {}
  local writes: mut {string} = {}
  for _, path in ipairs(wanted.reads or {}) do
    reads[#reads + 1] = from_here(path)
  end
  for _, path in ipairs(wanted.writes or {}) do
    writes[#writes + 1] = from_here(path)
  end
  return { reads = reads, writes = writes }
end

--- `confine`'s work, with `must` naming the call that asked for no
--- fallback, or nil.
local function declare(declared: confine.Confinement?, strict: string?)
  if declared == nil then
    declared_by.confinement, declared_by.strict = nil, nil
    return
  end
  declared_by.confinement, declared_by.strict = absolute(declared), strict
end

--- Declares what every process the calling test starts from here on
--- needs. Only a test of the sandbox itself, which nests one sandbox in
--- another, calls it: any other test declares what its processes read
--- in its module's [`Test.policy`], whose sandboxed worker holds them to it.
---
--- `declared.reads` is read-only and `declared.writes` may be changed,
--- beside `system` -- each of it the worker has: a sandboxed worker
--- whose module does not declare `system` has only the runtime's -- and
--- the test's own directories (`enter`'s `own`), which a process may
--- change too. The kernel holds each process to that: a root of its
--- own holding those paths and nothing else, and no network (the
--- process table's `Sandbox`, `unveil` and `offline`).
---
--- A process started with a sandbox of its own is not confined further.
--- Where the kernel cannot confine one, it starts as it would have. A
--- process given no directory to start in
--- starts in the test's own, since the one the test runs in, the tree's
--- root, is not its to read. A process has a /tmp of its own, and one
--- that inherits a TMPDIR it may not change has the test's own
--- directory for it.
---
--- Called at a test module's top level, it holds for each of its tests;
--- called in a test, for the rest of that test. A relative path is taken
--- from the directory this is called in. Nil ends the declaration: a
--- process started after it is not confined. With COSMIC_SANDBOX=must in
--- the environment, it is [`must_confine`].
function confine.confine(declared: confine.Confinement?)
  declare(declared, if must_everywhere() then "confine (" .. SANDBOX_MODE .. "=must)" else nil end)
end

--- `confine` with no fallback: every process the calling test starts
--- from here on runs with the whole of its sandbox -- the root of its
--- own holding only what was declared, and no network -- in force, or
--- does not start.
---
--- Where the kernel refuses a part (no user namespaces for this user, a
--- mount or pivot_root refused), or a process cannot be confined at all
--- (more paths than a sandbox unveils, a program beneath none of them),
--- the spawn fails: `nil`, a message naming the program, the part of the
--- sandbox that could not be applied and why, errno's name included, and
--- the errno. The failure fails the test too, whatever it made of the
--- spawn's result, so a test cannot pass by passing over a process it
--- never ran. So does every running stand-in's failure (see `enter`),
--- one inside another included.
---
--- A process started with a sandbox of its own that unveils and takes
--- the network is held to that; one whose own sandbox does not -- a
--- one with promises alone, or grants and promises -- does not start. Nor does one started,
--- while the declaration holds, through a spawn taken while an earlier
--- stand-in ran, which no confinement would hold.
---
--- It covers only a test that declares: a process started with no
--- declaration in force, after `confine(nil)` or in a test that never
--- confines, has the sandboxed worker's own sandbox, or, where the
--- worker runs unsandboxed, runs unconfined. Only the sandbox's own tests
--- confine: every other test's processes are the worker's to hold,
--- which its module's [`Test.policy`] declares for them.
function confine.must_confine(declared: confine.Confinement?)
  must_everywhere() -- a misspelt mode raises here too
  declare(declared, "must_confine")
end

--- Calls `fn`, the work of a library that starts processes whose every
--- input it can name -- internal/build/c/init.tl's compilers: their toolchain and
--- what they compile. Each process it starts with no sandbox of its own
--- is held to `declared`: `declared.reads`, read-only, and
--- `declared.writes`, which it may change, beside `system` and the
--- running test's own directories, as `confine` holds a test's.
---
--- Where this process runs in a sandbox -- a sandboxed worker's
--- (`enter`'s `sandboxed`), or one a Landlock ruleset holds -- the process
--- inherits that and is held by it alone, as one started undeclared is:
--- a root of its own would nest in the worker's, which a ruleset
--- refuses. A test's own `confine` holds the process rather than this.
---
--- Where no stand-in runs (see `enter`) -- no test, `cosmic fix` --
--- nothing holds it. Where the kernel cannot confine one, it starts
--- unconfined, and with COSMIC_SANDBOX=must it does not
--- start. An unsandboxed run, keyed by what its tests declare (as
--- macOS runs, where nothing confines), stands on that key all the same,
--- which holds none of what the process read: that gap is the run's
--- own, and a Linux leg's sandbox closes it for the same test.
---
--- Relative paths are taken from the directory this is called in.
function confine.declaring(declared: confine.Confinement, fn: function())
  local before = declared_by.library
  declared_by.library = absolute(declared)
  local ok, trouble: boolean, any = pcall(fn)
  declared_by.library = before
  if not ok then error(trouble, 0) end
end

--- `path` as a grant can name it: as given where it has no `.` or `..`
--- segment, else where it resolves, since a grant may not contain "..".
--- A program started by a relative name from beside its tree
--- (`../build/bin/cosmic`, run in ci/) has its launcher's `$PWD/$0` and the
--- artifact path of its relaunch named so.
function confine.grantable(path: string): string
  if not (path:find("/%.%./", 1) or path:find("/%.%.$") or path:find("/%./", 1) or
      path:find("/%.$")) then
    return path
  end
  local real, _ = asked.realpath(path)
  -- Where it does not resolve, the dotted name stays, and is refused as before.
  return real or path
end

--- Where this program is, as a sandbox can name it ([`confine.grantable`]).
function confine.executable(): string?
  local executable, _ = Proc.executable()
  if executable == nil then return nil end
  return confine.grantable(executable)
end

--- What a confined process of this very program needs to start, for a
--- test's `confine`: the program, and the core its launcher runs it on
--- where it is a portable artifact, with the stamp beside it in the
--- cache that says it was verified, where there is one: without it,
--- the launcher and the core hash the whole core again at every start
--- (core/startup.c's `stamp_path`).
function confine.itself(): mut {string}
  local program: mut {string} = {}
  local executable = confine.executable()
  if executable ~= nil then program[#program + 1] = executable end
  local launched, _ = Proc.relaunch()
  if launched ~= nil then
    local core = launched.argv[1]
    assert(core, "Proc.relaunch's argv leads with the program it starts")
    program[#program + 1] = core
    local directory, name = core:match("^(.*)/(core%-[^/]*)$")
    if directory ~= nil and name ~= nil then
      local stamp = directory .. "/.verified-" .. name
      local there, _ = asked.lstat(stamp)
      if there ~= nil and there.kind == "file" then program[#program + 1] = stamp end
    end
  end
  return program
end

--- Whether this platform has a sandbox at all (core/process.h's
--- `sandbox_platform`): Linux has, whatever this host then refuses of
--- it; another platform has none to give or to check. Only the probe of
--- the host asks ([`internal.build.tree_checks.declares`]' `restricted`): a test declares
--- `requires`, or ends itself with [`Test.skip`].
function confine.sandbox_platform(): boolean
  local ok, _, _ = sandbox_platform()
  return ok
end

--- Whether this process may map another user's ids into a sandbox's
--- user namespace from outside, as `spawn`'s `user` does: it is root,
--- holding CAP_SETUID, CAP_SETGID and CAP_SETFCAP in effect
--- (core/process.h's `may_map_ids`).
function confine.may_map_ids(): boolean
  local ok, _, _ = may_map_ids(true)
  return ok
end

--- Whether this host gives a sandboxed process a procfs of its own pid
--- namespace (core/process.h's `unveil`), as the kernel tells a
--- child started to mount one (core/process.h's `own_proc`). A user
--- namespace may mount a procfs only where one is wholly visible, which
--- a container's masked /proc paths are not; where one is not, a
--- sandboxed process's start fails (stage "proc"), unless it asks for the
--- host's /proc, read-only (unveil's `host_proc`, which
--- COSMIC_SANDBOX_HOST_PROC=1 sets for a confined test).
function confine.own_proc_given(): boolean
  local ok, _, _ = own_proc()
  return ok
end

--- Whether this host gives a child a user namespace of its own, as a
--- start that is `offline` makes one (with a network namespace inside
--- it). Only a start can tell what a seccomp filter or a security module
--- refuses beyond the kernel's settings, so it starts one, whose program is
--- a path no exec can run, beneath /dev/null: the child makes its
--- namespaces and then executes the path, so ENOTDIR says they were made
--- and the exec alone failed, and no program runs. (An ENOENT is no such
--- answer: a start fails so before its fork where the working directory is
--- gone.) A start refused at its namespaces (stage
--- "namespace") is absent, with why; any other failure cannot tell, and
--- raises.
function confine.userns_available(): boolean, string
  local null, null_why = asked.open("/dev/null", sys.O_RDWR)
  if null == nil then error("the user namespace probe: /dev/null: " .. null_why, 0) end
  local pid, why, errno, stage = own_spawn({ path = unrunnable_path, argv = { unrunnable_path }, environment = {},
    stdin = null, stdout = null, stderr = null, sandbox = { offline = true } })
  local _, _ = asked.close(null)
  if pid ~= nil then
    local _, _ = process.waitpid(pid, false)
    error("the user namespace probe ran " .. unrunnable_path .. ", which no exec can run", 0)
  end
  if stage == nil and errno == sys.ENOTDIR then return true, "" end
  if stage == "namespace" then return false, why end
  local at = if stage ~= nil then " at " .. stage else "" end
  error("the user namespace probe failed" .. at .. ": " .. why, 0)
end

--- The Landlock ABI version this kernel gives (core/process.h's
--- `landlock_abi`), 1 and up, or nil and why where there is no Landlock to
--- be had: not built in, turned off, or refused by a filter.
function confine.landlock_abi(): integer?, string
  local abi, why, _ = landlock_abi()
  if abi == nil then return nil, why end
  return abi, ""
end

--- Whether this host permits creation of a Unix stream socket. Binding a
--- path or connecting to a peer may still be refused separately.
function confine.unix_socket_available(): boolean, string
  local fd, why, errno = unix_socket()
  if fd ~= nil then
    local closed, close_trouble = close_socket(fd)
    if not closed then error("closing the Unix socket probe: " .. close_trouble, 0) end
    return true, ""
  end
  if errno ~= sys.EPERM and errno ~= sys.EACCES and errno ~= sys.EAFNOSUPPORT and
      errno ~= sys.EPROTONOSUPPORT and errno ~= sys.ENOSYS then
    error("the Unix socket creation probe failed: " .. why, 0)
  end
  return false, why
end

--- Whether this host holds a child to a seccomp filter, as `spawn`'s
--- `promises` asks (core/promises.c), with no more of the sandbox. Only a
--- start can tell, so it starts a child under the basics alone, whose
--- program is a path no exec can run, beneath /dev/null: on Linux the
--- child applies the filter and then executes the path, so ENOTDIR says
--- the filter was applied and the exec alone failed, and no program runs,
--- to hang or to need a grant in a sandboxed worker. (An ENOENT is no such
--- answer: a start can fail so before its fork.) A failure to apply it is the kernel's refusal of
--- a filter -- one built without it (EINVAL), or a filter already holding
--- this process that refuses seccomp (ENOSYS, EPERM, EACCES) -- and is
--- absent; any other failure cannot tell, and raises.
function confine.seccomp_available(): boolean, string
  local null, null_why = asked.open("/dev/null", sys.O_RDWR)
  if null == nil then error("the seccomp probe: /dev/null: " .. null_why, 0) end
  local pid, why, errno = own_spawn({ path = unrunnable_path, argv = { unrunnable_path }, environment = {},
    stdin = null, stdout = null, stderr = null, sandbox = { promises = {} } })
  local _, _ = asked.close(null)
  if pid ~= nil then
    local _, _ = process.waitpid(pid, false)
    error("the seccomp probe ran " .. unrunnable_path .. ", which no exec can run", 0)
  end
  if errno == sys.ENOTDIR then return true, "" end
  if errno == sys.EINVAL or errno == sys.ENOSYS or errno == sys.EPERM or errno == sys.EACCES then
    return false, why
  end
  error("the seccomp probe failed: " .. why, 0)
end

--- Whether this host permits loopback sockets: a TCP listener bound to
--- 127.0.0.1 at a port the kernel chooses, and a UDP socket bound the
--- same way. Both are tried, since a host may refuse one kind alone, and
--- the name [`internal.build.host_requires`] checks is the pair. A refusal
--- means absent (EPERM or EACCES, or EAFNOSUPPORT, EPROTONOSUPPORT or
--- ENOSYS, as a filter of address families gives), as does a network
--- namespace with no loopback address up (EADDRNOTAVAIL). Any other
--- failure cannot tell whether loopback is permitted, so it raises.
function confine.loopback_available(): boolean, string
  local function absent(errno: integer): boolean
    return errno == sys.EPERM or errno == sys.EACCES or errno == sys.EAFNOSUPPORT or
      errno == sys.EPROTONOSUPPORT or errno == sys.ENOSYS or sys.errno_name(errno) == "EADDRNOTAVAIL"
  end
  local listener, why, errno = listen({ kind = "tcp", host = "127.0.0.1", port = 0 }, 1)
  if listener == nil then
    if not absent(errno) then error("the loopback TCP probe failed: " .. why, 0) end
    return false, "TCP " .. why
  end
  local closed, close_trouble = listener:close()
  if not closed then error("closing the loopback TCP probe: " .. close_trouble, 0) end
  local udp, udp_why, udp_errno = datagram({ kind = "udp", host = "127.0.0.1", port = 0 })
  if udp == nil then
    if not absent(udp_errno) then error("the loopback UDP probe failed: " .. udp_why, 0) end
    return false, "UDP " .. udp_why
  end
  local udp_closed, udp_close_trouble = udp:close()
  if not udp_closed then error("closing the loopback UDP probe: " .. udp_close_trouble, 0) end
  return true, ""
end

--- What a sandboxed worker of this very program -- `cosmic test`'s,
--- started as [`Proc.relaunch`] says, in `cwd` -- has to be given to start
--- and run a test of a tree, beside what the test itself
--- reads: to read, `runtime_paths` (/proc and /dev/null among them),
--- and with `with_system`, for a module that declares `system`,
--- `system_paths` too, each where this host has it; the core and the
--- stamp that spares hashing it again (`itself`) -- a host program, its
--- own core, only with `runs_core`, for a worker that runs it again --
--- and with `with_program`, for a module that declares `tool`, the program
--- itself -- the artifact, which carries every module of the tool, so a
--- worker whose test does not declare `tool` has no name to read it by
--- (its relaunch hands it the artifact as a descriptor, which the core
--- refuses to its Lua: core/check.h's `cosmic_checkfd`); the
--- tree's store, `projection` (which a worker attaches), and `cwd`,
--- each where given; to change, `scratch`, its temporary directory. Each is
--- there as it is given, so each may be handed to [`process.spawn`]'s
--- `unveil` whole. The worker can confine what its test starts in
--- turn, having a /proc of its own -- but where the kernel refuses it
--- one and its /proc is the host's, read-only. `cosmic test`'s sandbox
--- (internal/build/test_sandbox.tl) gives a worker these, and what its test's
--- module reads.
function confine.worker_unveil(cwd: string?, scratch: string,
                               with_system?: boolean, with_program?: boolean,
                               projection?: string, runs_core?: boolean): raw_process.Unveil
  local reads: mut {string} = {}
  local seen: mut {string:boolean} = {}
  local stat = asked.stat
  local function add(path: string)
    if seen[path] == true then return end
    local there, _ = stat(path)
    if there == nil then return end
    seen[path] = true
    reads[#reads + 1] = path
  end
  if with_system == true then
    for _, path in ipairs(system_paths) do
      add(path)
    end
  end
  for _, path in ipairs(runtime_paths) do
    add(path)
  end
  -- The program is withheld but where it is also what runs and the
  -- worker runs it again (`runs_core`): a host program (its core with
  -- the database appended, which the kernel runs itself) is its own
  -- core. A worker that does not run it again needs it only to start,
  -- which cosmic.child's start grants it alone, and which its boot layer
  -- drops ([`Child.start`]): its core has taken the database it carries
  -- by descriptor by then (core/main.c), so after it the worker reads
  -- the program neither at its name nor through /proc/self/exe.
  local program = confine.executable()
  local withheld = ""
  if with_program ~= true and program ~= nil then
    local launched, _ = Proc.relaunch()
    local core = (if launched ~= nil then launched.argv[1] else nil end) or program
    local a, _ = asked.stat(program)
    local b, _ = asked.stat(core)
    if a == nil or b == nil or a.dev ~= b.dev or a.ino ~= b.ino or runs_core ~= true then
      withheld = program
    end
  end
  for _, path in ipairs(confine.itself()) do
    if path ~= withheld then add(path) end
  end
  if projection ~= nil then add(projection) end
  if cwd ~= nil then add(cwd) end
  return { reads = reads, writes = { scratch } }
end

--- What an absolute path resolves to, links and all, when it is read:
--- `realpath` of the path, or, when it is not there (a stat or an open
--- of a missing file is a read too), of its nearest existing ancestor
--- with the missing names after it as written, "." and ".." included:
--- the first of them is missing, so nothing after it is reached, and
--- the result is that ancestor's. Each run of slashes is one, and a
--- name the path ends in with "/" after it is sought in its directory
--- when the whole is not there, as a file is. "" for a relative path,
--- or one not even "/" of which resolves. Nothing is remembered between
--- calls, since a link can be retargeted between two reads. This is
--- where the sandbox binds a path (internal/build/test_sandbox.tl).
function confine.resolution(path: string): string
  if path:sub(1, 1) ~= "/" then return "" end
  local realpath = asked.realpath
  -- The length of `path`'s first `n` bytes with the slashes they end
  -- in taken off.
  local function unslashed(n: integer): integer
    while n > 0 and path:byte(n) == 47 do n = n - 1 end
    return n
  end
  local finish = #path
  local real: string? = nil
  while true do
    local found, _ = realpath(path:sub(1, finish))
    if found ~= nil then
      real = found
      break
    end
    local trimmed = unslashed(finish)
    if trimmed == 0 then return "" end
    local name = trimmed
    while name > 0 and path:byte(name) ~= 47 do name = name - 1 end
    finish = unslashed(name)
    if finish == 0 then finish = 1 end
  end
  -- The loop ends only on a path some prefix of which resolved.
  assert(real ~= nil) -- checked: compare_disjoint
  local names: mut {string} = {}
  for name in path:sub(finish + 1):gmatch("[^/]+") do
    names[#names + 1] = name
  end
  if #names == 0 then return real end
  return (if real == "/" then "" else real end) .. "/" .. table.concat(names, "/")
end

--- Why a run of `cosmic test` that `text` is the output of sandboxed no
--- worker: the line of `text` that says so, for [`Test.skip`] where a test
--- whose assertion is about a sandbox (the workers of a `cosmic test` it
--- starts, nested in its own sandbox, which the kernel lets root nest
--- only two deep -- core/sandbox_root.c's `map_ids`) finds the host refused
--- it. Such a test skips only where the platform could give the sandbox
--- ([`sandbox_platform`]); the skip ends the test.
--- @param text what the run printed
--- @return the reason, a single line
function confine.unsandboxed_reason(text: string): string
  local why = text:match("no worker can be sandboxed here[^\n(]*[^\n( ]") or
    text:match("[^\n]*unsandboxed[^\n]*") or text
  return "the run it started sandboxed no worker: " .. why
end

--- The errnos a confined spawn fails with where the kernel cannot
--- confine a process at all: no user namespaces, or none for this user,
--- or a /proc that is read-only whole (a container masking parts of its
--- /proc, where the uid_map write fails with EROFS).
local unconfinable: {integer:boolean} = {
  [sys.ENOSYS] = true, [sys.EPERM] = true, [sys.EACCES] = true, [sys.EINVAL] = true,
  [sys.ENOSPC] = true,
}

--- Whether a spawn that failed with `errno` at `stage` ([`process.spawn`]'s
--- fourth result) failed because the kernel cannot give the sandbox: in
--- making its namespaces (one of [`unconfinable`]'s errnos) or its root (EPERM, ENOSYS).
--- Under [`must_confine`] it is refused, not fallen back from. A failure of
--- anything else -- the exec of the program, which finds it not executable
--- or its interpreter missing, or a path declared that cannot be read or
--- bound, which the root's steps find with an errno other than EPERM or
--- ENOSYS -- is the start's own, and runs nothing unconfined in its place.
---
--- @param errno what the spawn failed with
--- @param stage the step of the sandbox's setup that failed, or nil
--- @return whether the kernel cannot give this sandbox
local function cannot_confine(errno: integer, stage: string?): boolean
  -- The root's steps also bind each declared path, which fails with
  -- EACCES, EINVAL or ENOSPC for that path's own sake: only a refused
  -- mount (EPERM) or a kernel without them (ENOSYS) is the kernel's.
  if stage == "root" then return errno == sys.EPERM or errno == sys.ENOSYS end
  -- A procfs of its own refused (a container masking /proc), where the
  -- start is not to show the host's instead (COSMIC_SANDBOX_HOST_PROC):
  -- the kernel's refusal, which [`must_confine`] fails on.
  if stage == "proc" then return errno == sys.EPERM or errno == sys.EINVAL end
  -- A platform with no sandbox of this kind (macOS) answers ENOSYS before
  -- any step is named: nothing was built to refuse.
  if stage == nil then return errno == sys.ENOSYS end
  if stage ~= "namespace" then return false end
  -- EROFS has no name in [`cosmic.sys`].
  return unconfinable[errno] == true or sys.errno_name(errno) == "EROFS"
end

--- What a spawn that failed at `stage` ([`process.spawn`]'s fourth
--- result) says of it for [`must_confine`]'s failure: the step that the
--- kernel refused, before the reason.
---
--- @param trouble the spawn's message
--- @param stage the step of the sandbox's setup that failed, or nil
--- @return the message, naming the step
local function setup_trouble(trouble: string, stage: string?): string
  if stage == "namespace" then
    return "the sandbox's user, mount, pid or network namespace was refused: " .. trouble
  elseif stage == "root" then
    return "the sandbox's root could not be built: " .. trouble
  elseif stage == "proc" then
    return "the sandbox's own /proc was refused: " .. trouble
  end
  return trouble
end

--- A list of strings as the core reads one, raw: its entries from 1 on,
--- by rawget, to the first nil; nil when it holds anything else, which
--- the core refuses.
local function raw_strings(list: any): {string}?
  local out: mut {string} = {}
  if list == nil then return out end
  if not list is {any:any} then return nil end -- declared: key_type
  local at = 1
  while true do
    local value = rawget(list, at)
    if value == nil then return out end
    if not value is string then return nil end
    out[#out + 1] = value
    at = at + 1
  end
end

--- The fields of a sandbox and of its `unveil` that [`plain_sandbox`]
--- carries: one with any other (a policy's: grants, promises, strict) is
--- the core's to read as it stands, and no copy of it is made.
local plain_fields <const>: {string:boolean} = {
  unveil = true, noexec_scratch = true, offline = true, user = true, group = true,
}
local plain_unveil_fields <const>: {string:boolean} = { reads = true, writes = true, at = true, host_proc = true }

--- What a policy's sandbox ([`plain_sandbox`] copies none) is, read raw as
--- the core reads it: "rooted" where it builds a root of its own, "isolating"
--- where it makes a procfs or a network namespace, "held" where it only holds
--- the child to grants, promises or limits, and "" for a sandbox that is not
--- a policy's.
local function policy_kind(sandbox: raw_process.Sandbox): string
  local raw = sandbox as {string:any} -- checked: cast_refused
  local policy = false
  for _, key in ipairs({ "grants", "promises", "rlimits", "sockets", "strict", "proc" }) do
    if rawget(raw, key) ~= nil then policy = true end
  end
  if not policy then return "" end
  -- A policy's start sets `strict`; a sandbox that does not is no policy's,
  -- whatever else it names, and the core judges what it is.
  if rawget(raw, "strict") ~= true then return "held" end
  if rawget(raw, "unveil") ~= nil then return "rooted" end
  if rawget(raw, "proc") == true or rawget(raw, "offline") == true then return "isolating" end
  return "held"
end

--- Whether `value` is a table every key of which, read raw, is a string
--- `known` lists.
local function only_fields(value: any, known: {string:boolean}): boolean
  if not value is {any:any} then return false end -- declared: key_type
  for key, _ in next, value do -- checked: overload_value
    if not key is string or known[key] ~= true then return false end
  end
  return true
end

--- `sandbox` as the core reads it -- raw, with no metamethod standing
--- in for a field -- in a plain table of its own; nil when a field holds
--- what the core would refuse, for the core to refuse, or one this does
--- not copy, which the core is given as it is.
local function plain_sandbox(sandbox: raw_process.Sandbox): raw_process.Sandbox?
  local raw = sandbox as {string:any} -- checked: cast_refused
  if not only_fields(raw, plain_fields) then return nil end
  local listed = rawget(raw, "unveil")
  if listed ~= nil and not only_fields(listed, plain_unveil_fields) then return nil end
  local plain: raw_process.Sandbox = {}
  local unveil = rawget(raw, "unveil")
  if unveil is {any:any} then -- declared: key_type
    local reads, writes = raw_strings(rawget(unveil, "reads")), raw_strings(rawget(unveil, "writes"))
    if reads == nil or writes == nil then return nil end
    local host_proc = rawget(unveil, "host_proc")
    if host_proc ~= nil and not host_proc is boolean then return nil end
    local plain_unveil: raw_process.Unveil = { reads = reads, writes = writes,
      host_proc = if host_proc is boolean then host_proc else nil end }
    plain.unveil = plain_unveil -- checked: field_fixed
    local at = rawget(unveil, "at")
    if at is {any:any} then -- declared: key_type
      local names: mut {string:string} = {}
      for given, name in next, at do -- checked: overload_value
        if not given is string or not name is string then return nil end
        names[given] = name
      end
      plain_unveil.at = names -- checked: field_fixed
    elseif at ~= nil then
      return nil
    end
  elseif unveil ~= nil then
    return nil
  end
  local noexec = rawget(raw, "noexec_scratch")
  if noexec is boolean then plain.noexec_scratch = noexec elseif noexec ~= nil then return nil end -- checked: field_fixed
  plain.offline = rawget(raw, "offline") == true -- checked: field_fixed
  local user, group = rawget(raw, "user"), rawget(raw, "group")
  if user is integer then plain.user = user elseif user ~= nil then return nil end -- checked: field_fixed
  if group is integer then plain.group = group elseif group ~= nil then return nil end -- checked: field_fixed
  return plain
end

--- The most paths a sandbox unveils (core/process.h's UNVEIL_MAX).
local UNVEIL_MAX <const> = process.UNVEIL_MAX
confine.unveil_max = UNVEIL_MAX

--- Where the absolute `path` leads, with no link or `..` left in it:
--- its longest leading part that is there, resolved, then the rest as
--- named, since a directory a process is to make need not be there yet.
--- Nil for a relative path, or one no part of which resolves.
local function led_to(path: string): string?
  if path:sub(1, 1) ~= "/" then return nil end
  local realpath = asked.realpath
  local head, rest = path:gsub("/+$", ""), ""
  while head ~= "" do
    local real, _ = realpath(head)
    if real ~= nil then
      if rest == "" then return real end
      return (if real == "/" then "" else real end) .. "/" .. rest
    end
    local parent, last = head:match("^(.*)/([^/]+)$")
    if parent == nil or last == nil or last == ".." then return nil end
    rest = if rest == "" then last else last .. "/" .. rest end
    head = parent
  end
  return nil
end

--- Why a process cannot be confined: the reason, and the errno that
--- stands for it.
local record Unfit
  why: string
  errno: integer
end

--- Why a process cannot run confined to `reads` and `writes`, or nil
--- when it can: too many of them, or its program beneath none of them
--- -- where the system's own shell lives elsewhere (/nix/store), it
--- starts unconfined, or under [`must_confine`] not at all.
local function unfit_for(program: string, reads: {string}, writes: {string}): Unfit?
  if #reads + #writes > UNVEIL_MAX then
    return { why = string.format("%d paths, more than the %d a sandbox unveils",
      #reads + #writes, UNVEIL_MAX), errno = sys.EINVAL }
  end
  local realpath = asked.realpath
  local real, _ = realpath(program)
  if real == nil then return nil end -- its own failure to report
  for _, list in ipairs({ reads, writes }) do
    for _, given in ipairs(list) do
      local where, _ = realpath(given)
      if where ~= nil and Fs.within(real, where) then return nil end
    end
  end
  return { why = "the program, at " .. real .. ", is beneath none of the paths given",
    errno = sys.ENOENT }
end

--- Whether exec could run `program`, as a spawn given a sandbox names
--- it -- a relative one from the directory the child starts in, `from`
--- (this process's working directory where none is given): a file this
--- process may execute (`access`, its X_OK). One that is not fails at
--- exec, sandbox or none.
local function runnable(program: string, from: string?): boolean
  local named = program
  if from ~= nil and program:sub(1, 1) ~= "/" then named = from .. "/" .. program end
  local st, _ = asked.stat(named)
  if st == nil or st.kind ~= "file" then return false end
  local may, _ = asked.access(named, sys.X_OK)
  return may
end

--- Whether `top`, a first part of a path, is one of the system's own
--- paths (`system_paths`).
local function system_path(top: string): boolean
  for _, given in ipairs(system_paths) do
    if given == top then return true end
  end
  return false
end

--- What a test declares to be given `top`, the first part of a path it
--- `use`s, for what [`confine.unseen`] says.
local function remedy(top: string, use: confine.Use): string
  if system_path(top) and use == "starts" then
    return "a test that starts a host program grants it by its absolute path, in Test.policy " ..
      "{ grants = { ... } }, which gives its loader and libraries with it, or declares " ..
      "{ profiles = { \"system\" } } for all the system's programs (see cosmic docs cosmic.test)"
  elseif system_path(top) then
    return "a test that reads the system's own files declares Test.policy " ..
      "{ profiles = { \"system\" } }, or grants the few it reads by their absolute paths " ..
      "(see cosmic docs cosmic.test)"
  end
  return "a test grants each host file it starts or reads, by its absolute path, in Test.policy " ..
    "{ grants = { ... } } (see cosmic docs cosmic.test)"
end

--- Why a process in a sandboxed worker's sandbox (internal/build/test_sandbox.tl)
--- found nothing at the absolute `path` it `use`s, where the sandbox is
--- why: the sandbox's root holds only what the worker was given, so the
--- path's first part missing there is the sandbox's doing. One of the
--- system's own paths is given with /usr, which every Linux host has, so
--- with /usr there it is the host that lacks it. A start meets the same
--- in the `#!` interpreter of a script that is there. Nil where the path
--- is relative (but a bare name, below) or its first part is there: what is missing is then the
--- test's own to report. Only a caller in such a sandbox asks: elsewhere
--- a first part missing is the host's own. A start meets the same in a
--- program's ELF interpreter (its PT_INTERP, /lib64/ld-linux-x86-64.so.2),
--- which a host program copied where the sandbox has it, or granted in a
--- sandbox without the system's paths, fails to start without. A bare
--- name (`Child.run({ "sh" })`) no PATH directory holds, in a sandbox with
--- none of the system's programs, is the sandbox's doing too: a shell
--- outside it may find the name.
local function unseen(path: string, use: confine.Use): string?
  if use == "starts" and path ~= "" and not path:find("/", 1, true) then
    local here, _ = asked.lstat(path)
    if here ~= nil then return nil end
    local found, _ = Proc.find(path)
    if found ~= nil then return nil end
    for _, top in ipairs({ "/usr", "/bin" }) do
      local there, _ = asked.lstat(top)
      if there ~= nil then return nil end
    end
    return string.format("%q", path) .. " is a bare name, and this test's sandbox has none " ..
      "of the system's programs a PATH search would find it among: " .. remedy("/usr", use)
  end
  local first = path:match("^/+([^/]+)")
  if first == nil then return nil end
  local top = "/" .. first
  local there, _ = asked.lstat(top)
  if there == nil then
    local usr, _ = asked.lstat("/usr")
    if system_path(top) and usr ~= nil then return nil end
    return path .. " is not in this test's sandbox, which has nothing of " .. top .. ": " ..
      remedy(top, use)
  end
  if use ~= "starts" then return nil end
  -- Only a regular file is read for its `#!` or ELF header: a FIFO there
  -- would block.
  local st, _ = asked.stat(path)
  if st == nil or st.kind ~= "file" then return nil end
  local fd, _ = asked.open(path, sys.O_RDONLY | sys.O_NONBLOCK)
  if fd == nil then return nil end
  local head, _ = asked.read(fd, 2)
  local _, _ = asked.close(fd)
  local found = interpreter_of(path)
  if found == nil then return nil end
  local interpreter = found.path
  if interpreter == path or interpreter:sub(1, 1) ~= "/" then return nil end
  local why = unseen(interpreter, "starts")
  if why == nil then return nil end
  if head == "#!" then return path .. " is a script " .. interpreter .. " runs, and " .. why end
  return path .. " is a program " .. interpreter .. " loads, and " .. why
end
confine.unseen = unseen

--- The first spawn [`must_confine`] refused while each running stand-in
--- ran, by its entry: which fails that stand-in's call, whatever the
--- test made of the spawn's result.
local refusals: mut {Entry:string} = {}

--- Refuses a spawn `holder_name` holds to its sandbox: `program` could not
--- start with `part` of it applied, for `why` (`errno`). Every running
--- stand-in hears it. Returns the message the spawn fails with.
local function refuse(holder_name: string, program: string, part: string, why: string,
                      errno: integer): string
  local name = sys.errno_name(errno) or ("errno " .. tostring(errno))
  local message = string.format(
    "%s: %s could not start confined: %s could not be applied: %s (%s)",
    holder_name, program, part, why, name)
  for _, each in ipairs(entered) do
    if refusals[each] == nil then refusals[each] = message end
  end
  return message
end

--- Refuses a start of `program` in a root of its own -- a sandbox that
--- unveils, its own or `confine`'s -- where the worker of `module` is
--- held by a Landlock ruleset ([`held_by`]), which would refuse its
--- mounts: not tried, so it never falls back to running unconfined.
--- Every running stand-in hears it, which fails its test whatever the
--- test made of the result. Returns the message the spawn fails with.
local function refuse_nesting(program: string, module: string): string
  local message = nests_refusal(program, module)
  for _, each in ipairs(entered) do
    if refusals[each] == nil then refusals[each] = message end
  end
  return message
end

--- What ends a stand-in (`enter`).
local type Leave = function(): string?

--- The fields of `spawn`'s options, as the core reads them.
local spawn_fields <const>: {string:boolean} = {
  path = true, argv = true, environment = true, cwd = true, stdin = true, stdout = true, stderr = true,
  process_group = true, fds = true, sandbox = true, credentials = true, terminal = true, ends_with_parent = true,
}

--- `options` with its environment, directory and sandbox replaced: what
--- a stand-in hands the real `spawn` in place of what it was given. The
--- options themselves where nothing is replaced; and where a field is
--- one the core does not take, or a metatable answers for fields, for
--- the core to refuse, since a copy would pass over it.
local function started_as(options: raw_process.SpawnOptions, environment: {string:string}?, cwd: string?,
                          sandbox: raw_process.Sandbox?): raw_process.SpawnOptions
  if environment == options.environment and cwd == options.cwd and sandbox == options.sandbox then
    return options
  end
  if getmetatable(options) ~= nil or not only_fields(options, spawn_fields) then return options end
  return { path = options.path, argv = options.argv, environment = environment, cwd = cwd,
    stdin = options.stdin, stdout = options.stdout, stderr = options.stderr,
    process_group = options.process_group, fds = options.fds, sandbox = sandbox,
    credentials = options.credentials, terminal = options.terminal,
    ends_with_parent = options.ends_with_parent }
end

local function enter(own?: {string}, sandboxed?: boolean): Leave, {string}
  -- The call the stand-in wraps: what `spawn` was as it began.
  local spawn = process.spawn
  local owned: mut {string} = {}
  for _, directory in ipairs(own or {}) do
    owned[#owned + 1] = directory
  end
  local entry: Entry = { own = owned, sandboxed = sandboxed == true, unseen = {}, ended = false }
  process.spawn = function(options: raw_process.SpawnOptions): (integer) | (nil, string, integer, string?) -- checked: field_fixed
    local path, environment, sandbox = options.path, options.environment, options.sandbox
    local cwd = options.cwd
    -- Declared as the real spawn is. For a process that started it returns
    -- its pid with nil in the reason and errno slots: they are filled only by
    -- a failure, and the real one leaves them out.
    if entry.ended then
      local strict = declared_by.strict
      -- A reference to a stand-in that no longer stands in starts a
      -- process no confinement holds: under [`must_confine`], none.
      if strict ~= nil and declared_by.confinement ~= nil then
        return nil, refuse(strict, path, "unveil and offline",
          "started through a spawn taken while an earlier stand-in ran", sys.EINVAL), sys.EINVAL, nil
      end
      return own_spawn(options)
    end
    -- A sandbox of its own that unveils and takes the network holds a
    -- process as a confinement does. It is read as the core reads it,
    -- raw, and a plain copy is what the core is given, so what is
    -- judged of it is what holds the process.
    local plain = if sandbox ~= nil then plain_sandbox(sandbox) else nil end
    -- A root of its own, which a worker held by a Landlock ruleset
    -- cannot make: refused outright, naming `nests`.
    local holder = held_by()
    -- A policy's sandbox that makes a root, a procfs or a network namespace
    -- is refused so as well: it is not copied ([`plain_sandbox`]).
    local kind = if sandbox ~= nil and plain == nil then policy_kind(sandbox) else "" end
    if holder ~= nil and ((plain ~= nil and plain.unveil ~= nil) or
        kind == "rooted" or kind == "isolating" or
        (sandbox == nil and declared_by.confinement ~= nil)) then
      return nil, refuse_nesting(path, holder), sys.EPERM, nil
    end
    local strict = if declared_by.confinement ~= nil then declared_by.strict else nil end
    if plain ~= nil and plain.unveil ~= nil and plain.offline == true then
      local pid, trouble, errno, stage = spawn(started_as(options, environment, cwd, plain))
      if pid == nil and cannot_confine(errno, stage) and strict ~= nil and runnable(path, cwd) then
        return nil, refuse(strict, path, "its own sandbox's unveil and offline",
          setup_trouble(trouble, stage), errno), errno, stage
      end
      if pid == nil then return nil, trouble, errno, stage end
      return pid
    end
    -- A sandbox of its own that does not both unveil and take the
    -- network -- one with promises alone, or grants and promises -- leaves the process
    -- reading what its test did not declare: under [`must_confine`] it
    -- does not start, rather than be held to a sandbox it was not given.
    -- One the core would refuse raises there.
    -- A policy's that builds no root of its own is no more the sandbox the
    -- test was given, so it does not start either; one that does is a
    -- confinement of its own, as an unveil and offline is.
    if (plain ~= nil or kind == "held" or kind == "isolating") and strict ~= nil then
      return nil, refuse(strict, path, "unveil and offline",
        "a sandbox of its own that does not unveil and take the network, which " ..
          "must_confine does not add to", sys.EINVAL), sys.EINVAL, nil
    end
    -- One a library's work starts (`declaring`), where no confinement
    -- of the test's holds it: where this process runs in a sandbox, by
    -- that alone, started as it is, with no sandbox nested in it -- and
    -- elsewhere by what the library declared, as a test's own
    -- confinement holds one, but where a ruleset holds this process:
    -- that one starts as one declared by nothing does.
    local declared = declared_by.confinement
    local declared_strict = declared_by.strict
    if sandbox == nil and declared == nil and declared_by.library ~= nil and not in_sandbox() and
        holder == nil then
      declared = declared_by.library
      declared_strict = if must_everywhere() then "confine (" .. SANDBOX_MODE .. "=must)" else nil end
    end
    if sandbox == nil and declared ~= nil then
      local reads: mut {string} = {}
      for _, given in ipairs(system) do
        local there, _ = asked.stat(given)
        if there ~= nil then reads[#reads + 1] = given end
      end
      for _, given in ipairs(declared.reads) do
        reads[#reads + 1] = given
      end
      local writes: mut {string} = {}
      for _, given in ipairs(owned) do
        local there, _ = asked.stat(given)
        if there ~= nil then writes[#writes + 1] = given end
      end
      for _, given in ipairs(declared.writes) do
        -- One the test owns is there already.
        local mine = false
        for _, directory in ipairs(owned) do
          if Fs.within(given, directory) then mine = true end
        end
        if not mine then writes[#writes + 1] = given end
      end
      -- The directory a test runs in is the tree's root, which a confined
      -- process does not have: one given no directory starts in the
      -- test's own, confined or not, so it runs the same either way.
      local start_in = cwd
      if start_in == nil then start_in = writes[1] or "/" end
      local unfit = unfit_for(path, reads, writes)
      if unfit ~= nil and declared_strict ~= nil then
        return nil, refuse(declared_strict, path, "unveil", unfit.why, unfit.errno), unfit.errno, nil
      end
      if unfit == nil then
        -- A program takes a directory it can make temporary files in for
        -- granted, as it does /dev/null. Without a TMPDIR it has a /tmp
        -- of its own; one that inherits a TMPDIR it may not change --
        -- the host's, rather than one its test chose -- is given the
        -- test's own directory for it.
        local given_environment = environment
        local inherited = asked.getenv("TMPDIR")
        local temporary = inherited
        if environment ~= nil then temporary = environment["TMPDIR"] end
        local replace = temporary ~= nil and temporary == inherited
        for _, given in ipairs(writes) do
          if replace and temporary ~= nil and Fs.within(temporary, given) then replace = false end
        end
        if replace and writes[1] ~= nil then
          given_environment = {}
          for name, value in pairs(environment or asked.environ()) do
            given_environment[name] = value -- checked: view_written
          end
          given_environment.TMPDIR = writes[1] -- checked: map_field
        end
        -- A portable program's launcher looks for its core in the cache
        -- COSMIC_PORTABLE_CACHE names, and makes the cache there when it
        -- is not. The root a confined process has holds each path it was
        -- given at the name that path resolves to, so a cache named
        -- through a link above it -- under a test's own directory, which
        -- is one -- is not there, and the launcher, which cannot make it
        -- on that read-only root, ends. So the cache is named by where it
        -- leads: the same directory, under which the core this program
        -- runs on (`itself`) is bound, or which the launcher makes.
        -- TODO: give a confined process each link on a path it was given
        -- as the host has it (core/spawn.c's unveil links a name only
        -- at its last part, where the launcher refuses a link for its
        -- cache), and declare in `itself` the cache a launcher finds by
        -- default, from XDG_CACHE_HOME or HOME: a default cache reached
        -- through a link is still not there.
        -- TODO: drop this renaming (and [`led_to`]) once core/spawn.c's
        -- unveil gives a confined process each link on a path as the
        -- host has it (the TODO above): only the sandbox's own tests
        -- confine now, but one of them run where COSMIC_PORTABLE_CACHE
        -- is named through a link still needs it.
        local cache = (given_environment or asked.environ()).COSMIC_PORTABLE_CACHE -- checked: map_field
        local leads = if cache ~= nil then led_to(cache) else nil end
        if leads ~= nil and leads ~= cache then
          local renamed: mut {string:string} = {}
          for name, value in pairs(given_environment or asked.environ()) do
            renamed[name] = value
          end
          renamed.COSMIC_PORTABLE_CACHE = leads -- checked: map_field
          given_environment = renamed
        end
        local pid, trouble, errno, stage = spawn(started_as(options, given_environment, start_in,
          { unveil = { reads = reads, writes = writes, host_proc = asked.getenv(HOST_PROC) == "1" },
            offline = true }))
        if pid ~= nil then return pid end
        if not cannot_confine(errno, stage) then return nil, trouble, errno, stage end
        if declared_strict ~= nil then
          -- Nothing ran, and nothing runs in its place. A program exec
          -- could not have run unconfined either failed there, not in
          -- the sandbox: its failure is its own to report.
          if not runnable(path, start_in) then return pid, trouble, errno, stage end
          return nil, refuse(declared_strict, path, "unveil and offline",
            setup_trouble(trouble, stage), errno), errno, stage
        end
      end
      cwd = start_in
    end
    -- Declared by nothing, or where the kernel cannot confine it: as the
    -- test asked, a sandboxed worker's process with this one's sandbox
    -- and no more.
    local pid, trouble, errno, stage = spawn(started_as(options, environment, cwd, sandbox))
    if pid ~= nil then return pid end
    if errno == sys.ENOENT and sandbox == nil and in_sandbox() then
      -- Found nothing for what the worker's sandbox left out: the start
      -- fails as it would have, saying so, and every running stand-in
      -- hears it for a report its test's own message leaves it out of.
      local why = unseen(path, "starts")
      if why ~= nil then
        trouble = trouble .. ": " .. why
        for _, each in ipairs(entered) do
          local heard = false
          for _, said in ipairs(each.unseen) do
            if said == why then heard = true end
          end
          if not heard then each.unseen[#each.unseen + 1] = why end
        end
      end
    end
    return nil, trouble, errno, stage
  end
  entered[#entered + 1] = entry
  return function(): string?
    entry.ended = true
    process.spawn = spawn -- checked: field_fixed
    for at = #entered, 1, -1 do
      if entered[at] == entry then
        table.remove(entered, at)
        break
      end
    end
    local refused = refusals[entry]
    refusals[entry] = nil
    return refused
  end, entry.unseen
end

--- Calls `fn` with `argument` under a stand-in of its own (`enter`,
--- given `own` and `sandboxed`), which it puts back whether `fn`
--- returned or raised: whether it returned, and its first result or
--- what it raised ([`Ran`]). A call that had a spawn [`must_confine`] refused is one
--- that failed, with that refusal as what it raised -- before what it
--- raised itself, where it raised too. What a test worker runs its
--- module's load and its test under (internal.build.test_worker), and a test of
--- the sandbox its own nested ones.
function confine.call(fn: function(...: any): (any...), argument?: any, own?: {string},
                      sandboxed?: boolean): confine.Ran
  local leave, heard = enter(own, sandboxed)
  local ok, produced: boolean, any = pcall(fn, argument)
  local refused = leave()
  if refused ~= nil then
    produced = ok and refused or refused .. "; and then: " .. tostring(produced) -- checked: and_ternary
    ok = false
  end
  return { ok = ok, produced = produced, unseen = heard }
end

return confine
