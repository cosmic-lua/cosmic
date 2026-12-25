--- The sandbox a test's processes run in: the stand-in for the process
--- table's `spawn` that says of each process a test starts what its
--- worker's sandbox lacked for it ([`confine.call`]); what of a sandbox
--- this host gives; and what a sandboxed worker of this very
--- program is given ([`worker_unveil`], `itself`; [`internal.build.test_hold`]
--- holds it), with the system's paths a sandbox gives
--- (`system_paths`) and where a path leads as one binds it
--- (`resolution`).

local Env = require("cosmic.env")
local Proc = require("cosmic.proc")
local Interpreter = require("internal.cosmic.interpreter")
local sys = require("cosmic.sys")

--- The raw process table, whose `spawn` [`cosmic.child`] starts every
--- child with: this module stands in for that call, to say why a child a
--- test starts is refused.
local type raw_process = require("internal.cosmic.process")

local process = require("internal.cosmic.process")
local socket = require("internal.cosmic.socket")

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

  --- What a sandboxed worker is given of the host's files: the paths it
  --- reads, and the ones it changes too.
  record Files
    reads: {string}
    writes: {string}
  end

  --- The most paths a sandbox unveils.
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
  realpath: function(path: string): (string) | (nil, string, integer)
  lstat: function(path: string): (sys.Stat) | (nil, string, integer)
  stat: function(path: string): (sys.Stat) | (nil, string, integer)
  getenv: function(name: string): string?
  open: function(path: string, flags: integer, mode?: integer): (integer) | (nil, string, integer)
  read: function(fd: integer, count: integer): (string) | (nil, string, integer)
  close: function(fd: integer): (true) | (false, string, integer)
end
--- The interpreter a program's start reads, as this module loads.
local interpreter_of <const> = Interpreter.of

local asked: Calls = {
  realpath = sys.realpath, lstat = sys.lstat, stat = sys.stat, getenv = sys.getenv,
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
  --- What the core's spawn said of the first start it refused because a
  --- Landlock ruleset holds this process ([`confine.held_variable`]),
  --- which fails the call whatever it made of the start's result.
  mut refused?: string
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
local runtime_paths: {string} = { "/dev/null", "/dev/zero", "/dev/full", "/dev/urandom", "/proc" }

--- The variable a sandboxed worker held by a Landlock ruleset is
--- started with ([`internal.build.test_hold`]), naming its module: every process it
--- starts inherits the hold, and, through [`Test.environment`],
--- the variable, so the core's spawn (core/spawn.c) refuses a root of its
--- own, and a `cosmic test` one of them runs refuses to sandbox its
--- workers ([`internal.build.test`]), each naming the grant that lets
--- the module nest.
-- TODO: tell a held process whose environment dropped this variable --
-- a `cosmic test` a held worker's process starts with one, say -- from
-- a host that refuses a user namespace. Nothing tells them apart now: its probe of the sandbox fails EPERM, and
-- it runs its workers unsandboxed, saying only that the host may be
-- refusing a user namespace or holding it by a ruleset
-- ([`test_sandbox.refusal`]).
confine.held_variable = "COSMIC_TEST_HELD"

--- The module whose worker's Landlock ruleset holds this process
--- (`held_variable`), or nil where none does. Read as this module loaded
--- `getenv`, past what a test stands in for it: it decides whether a test
--- fails, never what it reads.
local function held_by(): string?
  local module = asked.getenv(confine.held_variable)
  if module == nil or module == "" then return nil end
  return module
end

--- The directories the running test owns, where nothing holds it: its
--- worker runs unsandboxed (COSMIC_TEST_SANDBOX=0, or a host that refuses
--- the sandbox), so a library whose work starts programs holds them itself
--- (internal/build/c/init.tl's compilers). Nil where a sandbox or a
--- ruleset holds this process, which holds what it starts with it, and
--- where no test runs.
function confine.unheld_test(): {string}?
  local entry = entered[#entered]
  if entry == nil or in_sandbox() or held_by() ~= nil then return nil end
  return entry.own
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

--- What a sandboxed process of this very program needs to start: the program, and the core its launcher runs it on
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
--- sandboxed process's start fails (stage "proc").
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

--- Whether a socket on 127.0.0.1 that failed with `errno` says that
--- loopback is refused. A refusal is EPERM or EACCES, or EAFNOSUPPORT,
--- EPROTONOSUPPORT or ENOSYS, as a filter of address families gives. A
--- network namespace with no loopback address up (EADDRNOTAVAIL) is one
--- too, but not under `own_namespace`. There, any failure but a refusal
--- says nothing of a child's namespace, so loopback is taken as permitted.
--- Elsewhere, such a failure cannot tell, so it raises. `kind` is the
--- socket's, "TCP" or "UDP". `own_namespace`: as
--- [`confine.loopback_available`]'s.
function confine.loopback_refused(kind: string, why: string, errno: integer, own_namespace: boolean): boolean
  if errno == sys.EPERM or errno == sys.EACCES or errno == sys.EAFNOSUPPORT or
      errno == sys.EPROTONOSUPPORT or errno == sys.ENOSYS then
    return true
  end
  if own_namespace then return false end
  if sys.errno_name(errno) == "EADDRNOTAVAIL" then return true end
  error("the loopback " .. kind .. " probe failed: " .. why, 0)
end

--- Whether this host permits loopback sockets: a TCP listener bound to
--- 127.0.0.1 at a port the kernel chooses, and a UDP socket bound the
--- same way. Both are tried, since a host may refuse one kind alone, and
--- the name [`internal.build.host_requires`] checks is the pair
--- ([`confine.loopback_refused`]). `own_namespace` is whether what would
--- use loopback is a child of this process in a network namespace of its
--- own, whose loopback is up: only what the child inherits (a seccomp
--- filter, a security module, a Landlock ruleset) may then refuse it.
function confine.loopback_available(own_namespace?: boolean): boolean, string
  local names, _ = sys.uname()
  -- A web page has a loopback for TCP, by no socket of the system's. What needs one is skipped as it asks for it.
  if names ~= nil and names.sysname == "wasi" then return true, "" end
  local own = own_namespace == true
  local listener, why, errno = listen({ kind = "tcp", host = "127.0.0.1", port = 0 }, 1)
  if listener ~= nil then
    local closed, close_trouble = listener:close()
    if not closed then error("closing the loopback TCP probe: " .. close_trouble, 0) end
  elseif confine.loopback_refused("TCP", why, errno, own) then
    return false, "TCP " .. why
  end
  local udp, udp_why, udp_errno = datagram({ kind = "udp", host = "127.0.0.1", port = 0 })
  if udp ~= nil then
    local udp_closed, udp_close_trouble = udp:close()
    if not udp_closed then error("closing the loopback UDP probe: " .. udp_close_trouble, 0) end
  elseif confine.loopback_refused("UDP", udp_why, udp_errno, own) then
    return false, "UDP " .. udp_why
  end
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
--- there as it is given. `cosmic test`'s sandbox
--- (internal/build/test_sandbox.tl) gives a worker these, and what its test's
--- module reads.
function confine.worker_unveil(cwd: string?, scratch: string,
                               with_system?: boolean, with_program?: boolean,
                               projection?: string, runs_core?: boolean): confine.Files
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
function confine.unsandboxed_reason(text: string): string
  local why = text:match("no worker can be sandboxed here[^\n(]*[^\n( ]") or
    text:match("[^\n]*unsandboxed[^\n]*") or text
  return "the run it started sandboxed no worker: " .. why
end

--- The most paths a sandbox unveils (core/process.h's UNVEIL_MAX).
local UNVEIL_MAX <const> = process.UNVEIL_MAX
confine.unveil_max = UNVEIL_MAX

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

--- What ends a stand-in (`enter`).
local type Leave = function(): string?

--- Puts a stand-in for the process table's `spawn` in its place, for the
--- work of one test: `own` are the directories the test owns, and
--- `sandboxed` whether this process runs in a sandboxed worker's sandbox,
--- which every process it starts inherits. It starts each process as it
--- was asked to, and adds to a failure what the worker's sandbox lacked
--- for it ([`confine.unseen`]). A start in a root or with a /proc of its
--- own, each of which mounts, is refused by the core where a Landlock
--- ruleset holds this process, and fails the test too, whatever it made
--- of the result, so a test of the sandbox cannot pass over a process it
--- never ran. Every running stand-in hears both, one inside
--- another included. Returns what ends it, with that refusal if any, and
--- the list of what it added.
local function enter(own?: {string}, sandboxed?: boolean): Leave, {string}
  -- The call the stand-in wraps: what `spawn` was as it began.
  local spawn = process.spawn
  local entry: Entry = { own = own or {}, sandboxed = sandboxed == true, unseen = {}, ended = false }
  process.spawn = function(options: raw_process.SpawnOptions): (integer) | (nil, string, integer, string?) -- checked: field_fixed
    -- A reference to a stand-in that no longer stands in.
    if entry.ended then return own_spawn(options) end
    -- Declared as the real spawn is. For a process that started it returns
    -- its pid alone: the reason and errno slots are filled only by a
    -- failure, and the real one leaves them out.
    local pid, trouble, errno, stage = spawn(options)
    if pid ~= nil then return pid end
    local sandbox = options.sandbox
    -- The core refuses it before any step of the sandbox is built, so it names no stage.
    if errno == sys.EPERM and stage == nil and held_by() ~= nil and sandbox ~= nil and
        (sandbox.unveil ~= nil or sandbox.proc == true) then
      for _, each in ipairs(entered) do
        each.refused = each.refused or trouble
      end
    end
    if errno == sys.ENOENT and options.sandbox == nil and in_sandbox() then
      local why = unseen(options.path, "starts")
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
    return entry.refused
  end, entry.unseen
end

--- Calls `fn` with `argument` under a stand-in of its own (`enter`,
--- given `own` and `sandboxed`), which it puts back whether `fn`
--- returned or raised: whether it returned, and its first result or
--- what it raised ([`Ran`]). A call one of whose starts the core refused
--- for the ruleset that holds this process is one that failed, with that
--- refusal as what it raised -- before what it raised itself, where it
--- raised too. What a test worker runs its module's load and its test
--- under (internal.build.test_worker).
function confine.call(fn: function(...: any): (any...), argument?: any, own?: {string},
                      sandboxed?: boolean): confine.Ran
  local leave, heard = enter(own, sandboxed)
  local ok, produced: boolean, any = pcall(fn, argument)
  local refused = leave()
  local function ran(returned: boolean, result: any): confine.Ran
    return { ok = returned, produced = result, unseen = heard }
  end
  if refused == nil then return ran(ok, produced) end
  return ran(false, if ok then refused else refused .. "; and then: " .. tostring(produced) end)
end

return confine
