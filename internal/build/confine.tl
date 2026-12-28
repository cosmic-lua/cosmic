--- Sandboxing for a test's processes. This module provides:
---
--- - a stand-in for the process table's `spawn` ([`confine.call`]) that reports what a worker's sandbox lacked for
---   each process a test starts
--- - queries for what sandbox support this host provides
--- - the paths granted to a sandboxed worker of this program ([`worker_unveil`], `itself`;
---   [`internal.build.test_hold`] holds it), along with the system paths a sandbox grants (`system_paths`) and where
---   a path resolves when bound (`resolution`)

local Env = require("cosmic.env")
local Proc = require("cosmic.proc")
local Interpreter = require("internal.cosmic.interpreter")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

--- The raw process table whose `spawn` [`cosmic.child`] uses to start every child. This module stands in for that
--- call to report why a child started by a test is refused.
local type raw_process = require("internal.cosmic.process")

local process = require("internal.cosmic.process")
local socket = require("internal.cosmic.socket")

--- Host-query functions from the process table, captured when this module loads.
local sandbox_platform, may_map_ids, own_proc, landlock_abi = process.sandbox_platform,
  process.may_map_ids, process.own_proc, process.landlock_abi

--- The process table's original `spawn`, captured when this module loads, before `enter` installs any stand-in.
local own_spawn = process.spawn
--- A path used by probes that must attempt to start a process: no exec can run a path beneath a non-directory file.
local unrunnable_path <const> = "/dev/null/cosmic-probe"
local unix_socket, close_socket = process.unix_socket, sys.close
local listen, datagram = socket.listen, socket.datagram

local record confine
  --- The outcome of a function run by `call`: whether it returned, and either its first return value or the error it
  --- raised.
  record Ran
    ok: boolean
    produced: any
    --- One reason per start that failed because the sandbox lacked access ([`confine.unseen`]), deduplicated and in
    --- order. A failed test's report appends these if its own message does not already include them.
    unseen: {string}
  end

  --- The host file paths granted to a sandboxed worker: the paths it may read and the paths it may also modify.
  record Files
    reads: {string}
    writes: {string}
  end

  --- The maximum number of paths a sandbox unveils.
  mut unveil_max: integer

  --- See below.
  mut system_paths: {string}

  --- See below.
  mut held_variable: Env.Name
  --- See below.
  mut unseen: function(path: string, use: Use): string?

  --- What a process was doing with a path that it may find missing: reading it or starting it.
  enum Use
    "reads"
    "starts"
  end
end

--- Filesystem and environment functions captured when this module loads, before any test can replace them on
--- [`cosmic.sys`]'s shared table. Tests must not alter this module's own checks.
local record Calls
  realpath: function(path: string): (string) | (nil, string, integer)
  lstat: function(path: string): (sys.Stat) | (nil, string, integer)
  stat: function(path: string): (sys.Stat) | (nil, string, integer)
  getenv: function(name: string): string?
  open: function(path: string, flags: integer, mode?: integer): (integer) | (nil, string, integer)
  read: function(fd: integer, count: integer): (string) | (nil, string, integer)
  close: function(fd: integer): (true) | (false, string, integer)
end
--- Function that reads a program's interpreter, captured when this module loads.
local interpreter_of <const> = Interpreter.of

local asked: Calls = {
  realpath = sys.realpath, lstat = sys.lstat, stat = sys.stat, getenv = sys.getenv,
  open = sys.open, read = sys.read, close = sys.close,
}

--- State for one active stand-in (see `enter`): the directories owned by the running test (with its own directory
--- first), and whether this process runs in a sandbox inherited by every child it starts, as in `cosmic test`'s
--- sandboxed worker (internal/build/test_sandbox.tl).
local record Entry
  own: {string}
  sandboxed: boolean
  --- Messages from [`confine.unseen`] for each start that failed because the sandbox lacked access, once each.
  unseen: mut {string}
  --- The message from the core's spawn for the first start it refused because a Landlock ruleset holds this process
  --- ([`confine.held_variable`]). When set, it fails the call regardless of how the caller handled the start's
  --- result.
  mut refused?: string
  --- Whether the stand-in has exited, so any reference that outlives it can detect that.
  mut ended: boolean
end

--- Stack of active stand-ins, innermost last. One wraps another when a test runs its own ([`confine.call`]) inside
--- the stand-in running the test.
local entered: mut {Entry} = {}

--- Returns true if any active stand-in marks this process as running in a sandbox. A stand-in started by a test
--- inside a sandboxed worker does not know about the sandbox, but the worker's outer stand-in does.
local function in_sandbox(): boolean
  for _, each in ipairs(entered) do
    if each.sandboxed then return true end
  end
  return false
end

--- System program, library, and configuration paths read by host programs or the dynamic loader.
local system_paths: {string} = { "/usr", "/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32",
  "/etc" }

confine.system_paths = system_paths

--- The devices a program takes for granted, plus /proc, where a program finds itself (`/proc/self/exe`) and its
--- descriptors (`/dev/fd`). This is all a process of this program needs from the host to start and run a test that
--- starts no host program.
---
--- When traced, a worker for such a test opens /dev/urandom (SQLite's unix VFS seeds its randomness there), /dev/null
--- (a child's "null" stream), /proc/self/exe, and /proc/thread-self/children, and nothing in /usr, /lib, or /etc. It
--- does not open /dev/zero, but programs expect /dev/zero as they do /dev/null. Writes to /dev/full fail with ENOSPC,
--- which tests how a program handles a failed write; macOS has no /dev/full.
---
--- /proc does not enter a key on its own: a sandboxed process has a procfs for its own pid namespace, holding only
--- its own processes and nothing from the host. The devices always behave the same or produce output no key could
--- hold (/dev/urandom), so the key represents them through the host's identity alone.
local runtime_paths: {string} = { "/dev/null", "/dev/zero", "/dev/full", "/dev/urandom", "/proc" }

--- The environment variable set when starting a sandboxed worker held by a Landlock ruleset
--- ([`internal.build.test_hold`]), holding the worker's module name. Every process the worker starts inherits both
--- the hold and, through [`Test.environment`], this variable. Because of it, the core's spawn (core/spawn.c) refuses
--- to create a new root, and a nested `cosmic test` refuses to sandbox its workers ([`internal.build.test`]), each
--- naming the grant that lets the module nest.
-- TODO: distinguish a held process whose environment dropped this variable (for example, a `cosmic test` started by a
-- held worker's process with its own environment) from a host that refuses a user namespace. Nothing tells them apart
-- now: the sandbox probe fails with EPERM, and it runs its workers unsandboxed, saying only that the host may be
-- refusing a user namespace or holding it by a ruleset ([`test_sandbox.refusal`]).
confine.held_variable = "COSMIC_TEST_HELD"

--- Returns the name of the module whose worker's Landlock ruleset holds this process (`held_variable`), or nil if
--- none does. Reads through the `getenv` captured when this module loaded, bypassing any test stand-in, because this
--- decides whether a test fails, never what it reads.
local function held_by(): string?
  local module = asked.getenv(confine.held_variable)
  if module == nil or module == "" then return nil end
  return module
end

--- Returns the directories owned by the running test when nothing holds this process. In that case the worker runs
--- unsandboxed (COSMIC_TEST_SANDBOX=0, or a host that refuses the sandbox), so a library that starts programs holds
--- them itself (internal/build/c/init.tl's compilers). Returns nil if no test is running, or if a sandbox or ruleset
--- already holds this process and everything it starts.
function confine.unheld_test(): {string}?
  local entry = entered[#entered]
  if entry == nil or in_sandbox() or held_by() ~= nil then return nil end
  return entry.own
end

--- Returns `path` in a form a grant can name: unchanged if it has no `.` or `..` segment, or its resolved path
--- otherwise, because a grant may not contain "..". A program started by a relative name from beside its tree
--- (`../build/bin/cosmic`, run in internal/ci/) has its launcher's `$PWD/$0` and its relaunch artifact path named
--- this way.
function confine.grantable(path: string): string
  if not (path:find("/%.%./", 1) or path:find("/%.%.$") or path:find("/%./", 1) or
      path:find("/%.$")) then
    return path
  end
  local real, _ = asked.realpath(path)
  -- If `path` does not resolve, the dotted name stays and is refused as before.
  return real or path
end

--- Returns this program's executable path in a form a sandbox can name ([`confine.grantable`]), or nil if
--- unavailable.
function confine.executable(): string?
  local executable, _ = Proc.executable()
  if executable == nil then return nil end
  return confine.grantable(executable)
end

--- Returns the paths a sandboxed process of this program needs to start: the executable itself, the core its launcher
--- runs it on if it is a portable artifact, and any verification stamp beside the core in the cache. Without the
--- stamp, the launcher and the core hash the whole core again on every start (core/startup.c's `stamp_path`).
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

--- Returns true if this platform has a sandbox at all (core/process.h's `sandbox_platform`). Linux has one regardless
--- of what this host refuses; other platforms have none to give or check. Only the host probe calls this
--- ([`internal.build.tree_checks.declares`]' `restricted`). A test declares `requires` or ends itself with
--- [`Test.skip`].
function confine.sandbox_platform(): boolean
  local ok, _, _ = sandbox_platform()
  return ok
end

--- Returns true if this process may map another user's ids into a sandbox's user namespace from outside, as `spawn`'s
--- `user` does (core/process.h's `may_map_ids`). This holds when the process is root with effective CAP_SETUID,
--- CAP_SETGID and CAP_SETFCAP.
function confine.may_map_ids(): boolean
  local ok, _, _ = may_map_ids(true)
  return ok
end

--- Returns true if this host gives a sandboxed process a procfs of its own pid namespace (core/process.h's `unveil`),
--- tested by starting a child to mount procfs (core/process.h's `own_proc`). A user namespace may mount procfs only
--- if an existing procfs is wholly visible, which a container's masked /proc paths prevent. When it is not, starting
--- a sandboxed process fails at stage "proc".
function confine.own_proc_given(): boolean
  local ok, _, _ = own_proc()
  return ok
end

--- Returns true if this host gives a child its own user namespace, as an `offline` start creates (with a network
--- namespace inside it). Only a start can tell what a seccomp filter or security module refuses beyond kernel
--- settings, so this starts a child with an unrunnable path beneath /dev/null. The child creates its namespaces and
--- then executes the path. ENOTDIR means the namespaces succeeded and only exec failed, so no program runs. (ENOENT
--- does not show this, because a start fails with ENOENT before forking if the working directory is gone.) Returns
--- false and the reason if the start is refused at stage "namespace". Any other failure cannot tell and raises.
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

--- Returns the Landlock ABI version this kernel provides (core/process.h's `landlock_abi`), 1 or higher. Returns nil
--- and the reason if Landlock is unavailable (not built in, turned off, or refused by a filter).
function confine.landlock_abi(): integer?, string
  local abi, why, _ = landlock_abi()
  if abi == nil then return nil, why end
  return abi, ""
end

--- Returns true if this host permits creating a Unix stream socket. Binding a path or connecting to a peer may still
--- be refused separately.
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

--- Returns true if this host can apply a seccomp filter to a child, as `spawn`'s `promises` requests
--- (core/promises.c), without the rest of the sandbox. Only a start can tell, so this starts a child with only the
--- basics and an unrunnable path beneath /dev/null. On Linux, the child applies the filter and then executes the
--- path. ENOTDIR means the filter was applied and only exec failed, so no program runs to hang or need a grant in a
--- sandboxed worker. (ENOENT does not show this, because a start can fail with ENOENT before forking.) Returns false
--- if the kernel refuses the filter, either because seccomp is not built in (EINVAL) or because an existing filter on
--- this process refuses seccomp (ENOSYS, EPERM, EACCES). Any other failure cannot tell and raises.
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

--- Returns true if a failed socket on 127.0.0.1 with `errno` means loopback is refused. A refusal is EPERM, EACCES,
--- EAFNOSUPPORT, EPROTONOSUPPORT or ENOSYS, as an address-family filter returns. EADDRNOTAVAIL (a network namespace
--- with no loopback address up) also counts as a refusal, except when `own_namespace` is true. Under `own_namespace`,
--- any failure other than a refusal says nothing about a child's namespace, so loopback is taken as permitted
--- (returns false). Otherwise, such a failure cannot tell and raises. `kind` is the socket type, "TCP" or "UDP".
--- `own_namespace` has the same meaning as in [`confine.loopback_available`].
function confine.loopback_refused(kind: string, why: string, errno: integer, own_namespace: boolean): boolean
  if errno == sys.EPERM or errno == sys.EACCES or errno == sys.EAFNOSUPPORT or
      errno == sys.EPROTONOSUPPORT or errno == sys.ENOSYS then
    return true
  end
  if own_namespace then return false end
  if sys.errno_name(errno) == "EADDRNOTAVAIL" then return true end
  error("the loopback " .. kind .. " probe failed: " .. why, 0)
end

--- Returns true if this host permits loopback sockets: a TCP listener and a UDP socket, each bound to 127.0.0.1 on a
--- kernel-chosen port. Both are tried because a host may refuse one kind alone, and [`internal.build.host_requires`]
--- checks them as a pair ([`confine.loopback_refused`]). `own_namespace` is true when loopback will be used by a
--- child of this process in its own network namespace with loopback up; only what the child inherits (a seccomp
--- filter, a security module or a Landlock ruleset) can then refuse it.
function confine.loopback_available(own_namespace?: boolean): boolean, string
  -- A web page provides TCP loopback without a system socket. Anything that needs a system socket is skipped when it
  -- asks for it.
  if Wasm.here then return true, "" end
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

--- Returns the paths a sandboxed `cosmic test` worker (started as [`Proc.relaunch`] describes, in `cwd`) needs to
--- start and run a tree test, besides what the test itself reads.
---
--- Read paths:
--- - `runtime_paths` (/proc and /dev/null among them), if present on this host.
--- - `system_paths`, if `with_system` is true (for a module that declares `system`) and present on this host.
--- - The core and the stamp that avoids re-hashing it (`itself`). A host program is its own core, so it is included
---   only if `runs_core` is true (for a worker that runs it again).
--- - The program itself, if `with_program` is true (for a module that declares `tool`). The program is the artifact
---   carrying every module of the tool, so a worker whose test does not declare `tool` has no path to read it by; its
---   relaunch passes the artifact as a descriptor, which the core refuses to Lua (core/check.h's `cosmic_checkfd`).
--- - The tree's store, `projection` (which a worker attaches), and `cwd`, each if given.
---
--- Writable path: `scratch`, the worker's temporary directory. Each path is included as given. `cosmic test`'s
--- sandbox (internal/build/test_sandbox.tl) gives a worker these paths and what its test module reads.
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
  -- The program is withheld except when it is also the core and the worker runs it again (`runs_core`). A host
  -- program (its core with the database appended, which the kernel runs directly) is its own core. A worker that does
  -- not run it again needs the program only to start. cosmic.child's start grants it for startup alone, and its boot
  -- layer drops it ([`Child.start`]). By then the core holds the database it carries by descriptor (core/main.c), so
  -- the worker reads the program neither by path nor through /proc/self/exe.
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

--- Returns what an absolute `path` resolves to, symlinks included, when read. If `path` exists, this is its
--- `realpath`. If `path` does not exist (a stat or open of a missing file is also a read), this is the `realpath` of
--- its nearest existing ancestor followed by the missing components as written, including "." and "..". Because the
--- first missing component does not exist, nothing after it is reached. Runs of slashes collapse to one, and if a
--- missing path ends with "/", its final name is looked up in its directory like a file. Returns "" for a relative
--- path or if not even "/" resolves. Nothing is cached between calls because a symlink can be retargeted between
--- reads. This is where the sandbox binds a path (internal/build/test_sandbox.tl).
function confine.resolution(path: string): string
  if path:sub(1, 1) ~= "/" then return "" end
  local realpath = asked.realpath
  -- Returns the length of the first `n` bytes of `path` with trailing slashes removed.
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
  -- The loop ends only after some prefix of `path` has resolved.
  local names: mut {string} = {}
  for name in path:sub(finish + 1):gmatch("[^/]+") do
    names[#names + 1] = name
  end
  if #names == 0 then return real end
  return (if real == "/" then "" else real end) .. "/" .. table.concat(names, "/")
end

--- Returns the line from `cosmic test` output `text` that says why no worker was sandboxed, formatted for
--- [`Test.skip`]. Use this when a test asserts sandbox behavior on workers of a nested `cosmic test` and the host
--- refuses the sandbox (the kernel lets root nest sandboxes only two deep: core/sandbox_root.c's `map_ids`). Such a
--- test skips only when the platform can provide a sandbox ([`sandbox_platform`]); the skip ends the test.
function confine.unsandboxed_reason(text: string): string
  local why = text:match("no worker can be sandboxed here[^\n(]*[^\n( ]") or
    text:match("[^\n]*unsandboxed[^\n]*") or text
  return "the run it started sandboxed no worker: " .. why
end

--- The maximum number of paths a sandbox unveils (core/process.h's UNVEIL_MAX).
local UNVEIL_MAX <const> = process.UNVEIL_MAX
confine.unveil_max = UNVEIL_MAX

--- Returns true if `top`, the first component of a path, is in `system_paths`.
local function system_path(top: string): boolean
  for _, given in ipairs(system_paths) do
    if given == top then return true end
  end
  return false
end

--- Returns what a test declares to gain access to `top`, the first component of a path that it reads or starts (`use`
--- says which), for messages from [`confine.unseen`].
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

--- Returns an explanation if a process in a sandboxed worker's sandbox (internal/build/test_sandbox.tl) found nothing
--- at the absolute `path` because of the sandbox. `use` says whether the process reads or starts `path`. The sandbox
--- root holds only what the worker was granted, so a missing first path component is caused by the sandbox. System
--- paths are granted with /usr, which every Linux host has, so if /usr is present the host itself lacks the path.
---
--- For a start, the same check applies to:
--- - A script's `#!` interpreter when the script is present.
--- - A program's ELF interpreter (PT_INTERP, /lib64/ld-linux-x86-64.so.2), without which a host program copied into
---   the sandbox or granted without system paths fails to start.
--- - A bare name (`Child.run({ "sh" })`) not found in any PATH directory in a sandbox without system programs,
---   because a shell outside the sandbox may find it.
---
--- Returns nil if `path` is relative (except a bare name) or its first component is present; the missing file is then
--- for the test to report. Call this only from inside such a sandbox, because elsewhere a missing first component is
--- the host's own.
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

--- Ends a stand-in (`enter`).
local type Leave = function(): string?

--- Replaces the process table's `spawn` with a stand-in for one test. `own` lists the directories the test owns.
--- `sandboxed` is true if this process runs in a sandboxed worker's sandbox, which every process it starts inherits.
---
--- The stand-in starts each process as requested and adds to a failure what the worker's sandbox lacked for it
--- ([`confine.unseen`]). If a Landlock ruleset holds this process, the core refuses a start in a root or with a /proc
--- of its own, each of which mounts. That refusal also fails the test, regardless of what the test made of the
--- result, so a sandbox test cannot pass over a process it never ran.
---
--- Every active stand-in records both, including nested stand-ins. Returns a function that ends the stand-in
--- (returning that refusal, if any) and the list of what it added.
local function enter(own?: {string}, sandboxed?: boolean): Leave, {string}
  -- The `spawn` function active when this stand-in began.
  local spawn = process.spawn
  local entry: Entry = { own = own or {}, sandboxed = sandboxed == true, unseen = {}, ended = false }
  process.spawn = function(options: raw_process.SpawnOptions): (integer) | (nil, string, integer, string?) -- checked: field_fixed
    -- Called through a stand-in that has already ended.
    if entry.ended then return own_spawn(options) end
    -- Matches the real spawn's return shape. When a process starts, it returns only the pid; the reason and errno
    -- slots are filled only on failure, and the real spawn omits them.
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

--- Calls `fn` with `argument` under a stand-in from `enter` (given `own` and `sandboxed`), and ends the stand-in
--- whether `fn` returns or raises. Returns a [`Ran`] record with whether `fn` returned and its first result or what
--- it raised.
---
--- If the core refused a start because of the ruleset holding this process, the call fails with that refusal as the
--- error. If `fn` also raised, the refusal appears before what `fn` raised.
---
--- The test worker (internal.build.test_worker) runs module loading and each test under this function.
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
