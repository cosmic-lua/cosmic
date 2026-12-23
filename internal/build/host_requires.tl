--- What a test may require of the host it runs on, as a closed table of
--- names, each with a probe, a class and the text a verdict key holds
--- while the requirement is met: the table [`Test.policy`]'s `requires`
--- names, which the build checks a declaration against (`check`) and the
--- runner asks of the host once a run, before any worker starts.
---
--- The names, how they are read and refused, and the rules a declaration
--- breaks are [`internal.build.host_names`]'s, which reads nothing of the host; this
--- module probes each name:
---
--- - `sandbox`: this host can run a worker under a policy (the runner's
---   probe, [`internal.build.test_sandbox_probe`]'s `available`, handed in as
---   [`host_requires.Context`]'s `sandbox`);
--- - `landlock` or `landlock:N`: Landlock, of ABI version N or later
---   ([`confine.landlock_abi`]);
--- - `seccomp`: a child started under `spawn`'s `promises` gets its filter
---   ([`confine.seccomp_available`], which starts one);
--- - `userns`: the kernel's settings allow a user namespace (a sysctl a
---   container or a distribution turns off), and a start that makes one is
---   not refused, as a seccomp filter or a security module may refuse it
---   beyond them ([`confine.userns_available`]);
--- - `nest`: a sandboxed process may build a sandbox of its own: `userns`,
---   and, for a root, CAP_SETUID, CAP_SETGID and CAP_SETFCAP to map the
---   user its child runs as ([`confine.may_map_ids`]). It needs no Landlock:
---   the `nest` promise is for a program no ruleset holds, and a ruleset
---   would refuse the mounts a root of its own is made of;
--- - `own_proc`: a sandbox gets a procfs of its own ([`confine.own_proc_given`]);
--- - `proc`: /proc is mounted;
--- - `portable`: this run is a portable artifact (`runtime_context`
---   "portable-v1", which the runner hands in as `portable`), not a native
---   start or a core with a database;
--- - `relaunch`: this program can start itself again ([`Proc.relaunch`]):
---   a portable artifact, a core run on a database or a host program. A
---   native start, a core run with no artifact, has none to start again
---   ([`Proc.NO_ARTIFACT`]), and the outcome there is `na`; a program that
---   has one and cannot reopen it is a defect, which raises;
--- - `checked`: this core is the checked build (`checked`, which the runner
---   reads from [`internal.cosmic.testing`]'s `configuration`): another
---   core has none of the instruments such a test uses, so it is n/a there;
--- - `all_cores`: the tool carries a core for every release target, which
---   `bin/zig build boot -Dboot-cores=all` gives it and a bare boot does not
---   (a placeholder stands where each other core goes: [`host_only`], which the
---   runner reads from the tool's prefix): only such a tool makes a
---   portable program. What tests one is skipped where it is not, saying
---   so, and a leg that promises `all_cores` fails the run that skips;
--- - `pinned_zig`: a test's worker can start the zig a check of the core's
---   C starts (the runner's probe, handed in as [`Context`]'s
---   [`pinned_zig`], which reads the zig pin and cache this module cannot):
---   where it is not installed a check falls back to bin/zig, which a
---   sandboxed worker cannot start or let fetch;
--- - `root`: a test's worker is root: the run's user is, and its workers run
---   unsandboxed, since a root run that sandboxes them starts each as a user of
---   its own;
--- - `processors`: the run has more than one processor ([`Proc.cpu_count`]),
---   so a copy of the process may be forked ([`internal.build.compile_fanout`]); a test
---   of the copies skips naming it ([`Test.skip`]'s `need`), and a leg that
---   promises it fails such a skip;
--- - `cpu:<feature>[+<feature>...]`: the processor has each feature
---   ([`cosmic.sys`]'s `cpu_features`);
--- - `unix_socket`: this host permits creation of a Unix stream socket,
---   without asserting permission to bind a path or connect to a peer;
--- - `loopback`: this host permits loopback sockets, a TCP listener and
---   a UDP socket bound to 127.0.0.1 ([`confine.loopback_available`]).
---   Only a refusal of permission means absent; any other failure of
---   the probe raises, since it cannot tell. A module declares it by
---   declaring loopback addresses, not by writing the name: the runner
---   derives it ([`internal.build.test_key`]'s `ask_host`). Where this run's
---   workers run sandboxed, each gets a loopback of its own in its own
---   network namespace ([`internal.build.test_sandbox`]), so the requirement is
---   present by that (`worker`) and the runner process's own namespace,
---   which may have no loopback up, is never probed;
--- - `path:<absolute path>`: a file or directory of the host;
--- - `program:<name>`: a program the PATH finds ([`Proc.find`]);
--- - `env:<NAME>`: a worker's environment would hold NAME
---   ([`Context`]'s `getenv`), which `check` holds the module to pass.
---   Without it the outcome is `na`.
---
--- Every probe runs in the process that asks (the runner's), not in a
--- worker: `path:` and `program:` use its filesystem, which a
--- sandboxed worker may not see the same, and `program:` the PATH a
--- worker has ([`Context`]'s `path`), and `nest` and `userns` say what
--- that process may do, where a worker held by a Landlock ruleset and no
--- `nest` promise is refused the mounts a root of its own is made of.

--- A name's class ([`internal.build.host_names`]) says what an absence means: where
--- a `platform` requirement is one the platform never has, the outcome is
--- `na`; otherwise `skipped`. Whether a platform has a requirement at all
--- is the platform's own to say ([`confine.sandbox_platform`], which is
--- Linux's), never a probe's; whether a run has an `env:` variable is
--- what its workers' environment holds.
---
--- A CI leg's run (`COSMIC_TEST_LEG`), and a held one (`COSMIC_TEST_SANDBOX=1`,
--- `COSMIC_CI_REQUIRE_SANDBOX=1`), fails a module for an absence only of a
--- requirement its leg promises (COSMIC_TEST_PROMISES, which ci/capabilities.tl
--- lists per leg and [`internal.build.host_names`]'s `promised` reads): a test that
--- finds `jq` missing returned without a skip before, so failing each
--- `program:` or `path:` absence would fail hosts that never promised the
--- tool. What a held run holds beyond the promises is the sandbox, as it
--- always did.
--- Each probe runs once per [`host_requires.Host`], in the process that
--- asks (the runner's, never a test's), and a probe that cannot tell raises
--- rather than say present or absent, since a wrong "present" would run
--- a test that fails for the host and a wrong "absent" would pass one that
--- checked nothing.
---
--- It is a harness module (internal/build/harness_epoch.tl): the runner reads it
--- before any worker starts and its results are part of a verdict's key, so
--- it reaches the host through the raw bindings and the libraries `library`
--- names, and takes what it calls of them as locals when it loads.

local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local confine = require("internal.build.confine")
local digest = require("internal.build.digest")
local host_names = require("internal.build.host_names")

local find_program, status = Proc.find, Fs.status
local relaunch, getuid, realpath, getenv = Proc.relaunch, sys.getuid, Fs.absolute, sys.getenv
local NO_ARTIFACT <const> = Proc.NO_ARTIFACT
local sandbox_platform, may_map_ids = confine.sandbox_platform, confine.may_map_ids
local own_proc_given, landlock_abi = confine.own_proc_given, confine.landlock_abi
local unix_socket_available, seccomp_available = confine.unix_socket_available, confine.seccomp_available
local userns_available = confine.userns_available
local cpu_features = sys.cpu_features
local cpu_count = Proc.cpu_count
local loopback_available = confine.loopback_available
local hex_sha256 = digest.hex_sha256
local system_paths = confine.system_paths

local record host_requires
  --- What a probe found of one requirement.
  enum Kind
    "present"
    "na"
    "skipped"
    "refused"
  end

  --- The outcome a probe returns: whether present, and what a key holds or
  --- why not.
  record Found
    present: boolean
    text: string
  end

  --- A requirement's table entry.
  record Entry
    --- Of a `platform` entry, whether this platform ever has it, where the
    --- result is no probe's but the platform's own; the outcome is `na`
    --- where it does not.
    --- It is handed the host and the argument ("" for none).
    platform_has?: function(host: host_requires.Host, argument: string): boolean
    --- The probe, handed its argument ("" for none) and the host.
    probe: function(argument: string, host: host_requires.Host): Found
  end

  --- One requirement's outcome.
  record Answer
    --- The requirement as written.
    name: string
    --- Its class; "host" for a refused name, which no platform decides.
    class: host_names.Class
    kind: Kind
    --- Where `present`, what a verdict key holds of it (the Landlock ABI
    --- the kernel gives, a program's digest, ...); "" otherwise.
    key: string
    --- Where not `present`, why: what the probe found, or the rule a
    --- refused name breaks; "" where `present`.
    why: string
  end

  --- What reading a file came to.
  record Read
    --- Its bytes, where `why` is "".
    data: string
    --- Why it could not be read, "" where it was.
    why: string
    --- Whether it failed for there being no such file, which is the
    --- setting's absence, not a defect.
    missing: boolean
  end

  --- What the runner's probe of the sandbox found, in the shape of
  --- [`internal.build.test_sandbox_probe`]'s [`Answer`], which this module cannot name
  --- (the analyzer reads this module, and that one reads the analyzer).
  record Sandbox
    ok: boolean
    --- Why not, "" where it can.
    why: string
    --- Whether the failure is a defect, no limit of the host.
    broken: boolean
  end

  --- What the caller hands in that the table cannot probe itself.
  record Context
    --- A stand-in for the Unix stream socket creation probe; nil asks the host.
    unix_socket?: function(): boolean, string
    --- A stand-in for the loopback probe; nil asks the host.
    loopback?: function(): boolean, string
    --- A stand-in for the seccomp probe ([`confine.seccomp_available`]);
    --- nil asks the host.
    seccomp?: function(): boolean, string
    --- A stand-in for the processor's features ([`cosmic.sys`]'s
    --- `cpu_features`), which `cpu:` reads; nil asks the processor.
    cpu_features?: function(): {string}
    --- How many processors the run has, which `processors` reads; nil asks
    --- [`Proc.cpu_count`].
    cpu_count?: function(): integer
    --- Whether this run's workers run sandboxed, each with a loopback of
    --- its own in its own network namespace: then `loopback` is present
    --- (`worker`) without probing this process's namespace, which a
    --- sandboxed runner itself may sit in without loopback up. Nil or
    --- false keeps the direct probe of this process. Such a worker is never
    --- root, so `root` is absent.
    sandboxed_workers?: boolean
    --- Whether a worker can run sandboxed here: the runner's own
    --- [`internal.build.test_sandbox_probe`]'s `available` result. Without it `sandbox` is
    --- refused, since no cheaper probe tells the same.
    sandbox?: function(): host_requires.Sandbox
    --- Whether this run is a portable artifact, which the runner reads from
    --- the program's `runtime_context` ("portable-v1", as its launcher key
    --- does): this module cannot read the store, which the harness would
    --- carry with it. Nil is a native start.
    portable?: boolean
    --- How this program would start itself again, which `relaunch` asks;
    --- [`Proc.relaunch`] by default. A test stands in for it.
    relaunch?: function(): (Proc.Relaunch) | (nil, Failure)
    --- Whether this core is the checked build, which the runner reads from
    --- `configuration` ("sanitized"); nil is no.
    checked?: boolean
    --- Whether the tool carries no core for some target, as a boot without
    --- `-Dboot-cores=all` leaves it, or no portable prefix at all: asked only
    --- of a module that requires `all_cores`, since finding out reads the
    --- whole prefix, which this module cannot reach. Nil is a tool of every
    --- core.
    host_only?: function(): boolean
    --- What a check of the core's C would start for zig, where a worker can
    --- start it: the text a key holds of it, or nil and why not
    --- ([`pinned_zig`]). Without it [`pinned_zig`] raises, since a wrong
    --- "present" fails every check it runs.
    pinned_zig?: function(): string?, string
    --- Whether the platform is Linux, which is the platform's own to say
    --- ([`confine.sandbox_platform`]) where nil. A test of the runner
    --- sets it false to make every Linux requirement not applicable on a
    --- host that has them; `os:` then reads the host as none of
    --- [`host_names`]'s systems, so every `os:` is not applicable too.
    linux?: boolean
    --- The paths a worker with the profile "system" is given, which a
    --- `program:` must be under; [`confine.system_paths`] by default.
    system?: {string}
    --- The search list `program:` looks in; PATH by default
    --- ([`Proc.find`]). A run whose workers are sandboxed gives theirs
    --- ([`internal.build.test_sandbox`]'s `path`), which is not the runner's.
    path?: string
    --- Reads a variable of a worker's environment for `env:`: the
    --- runner's view of it ([`internal.build.test_key`]'s `worker_view`), which
    --- leaves out what no worker is given; [`cosmic.sys`]'s `getenv` by
    --- default.
    getenv?: function(name: string): string?
    --- Reads a file for the settings `userns` and `nest` read, which a
    --- test stands in for.
    read?: function(path: string): host_requires.Read
    --- A stand-in for the start `userns` makes where the settings allow
    --- one ([`confine.userns_available`]); nil starts one, unless `read`
    --- stands in for the settings, whose host is no real one to start in.
    userns_start?: function(): boolean, string
  end

  --- The probes of one run: each requirement is asked of the host once.
  record Host
    context: Context
    found: mut {string:host_requires.Answer}
  end

end

--- Whether this platform is Linux, which has every platform requirement
--- but a portable artifact.
local function linux(host: host_requires.Host): boolean
  local stood_in = host.context.linux
  if stood_in ~= nil then return stood_in end
  return sandbox_platform()
end

--- The name `os:` gives this host's operating system ([`host_names`]'s `systems`), "" for one it names none of.
--- Under the context's `linux` stand-in, "linux" where it is true and "" where false.
local function system(host: host_requires.Host): string
  local stood_in = host.context.linux
  if stood_in ~= nil then return if stood_in then "linux" else "" end end
  local names, trouble = sys.uname()
  if names == nil then error("host_requires: " .. tostring(trouble), 0) end
  for name, sysname in pairs(host_names.systems) do
    if names.sysname == sysname then return name end
  end
  return ""
end

local type Found = host_requires.Found
local type Entry = host_requires.Entry

--- Whether `path` is there; raises where the host cannot say, as for a
--- directory it may not search.
local function there(path: string): boolean
  local found, trouble = status(path)
  if found == nil then
    error("host_requires: " .. path .. " cannot be inspected: " .. tostring(trouble), 0)
  end
  return found.exists
end

--- Whether `path` is a directory, which it must be there to be.
local function directory(path: string): boolean
  local found, trouble = status(path)
  if found == nil then
    error("host_requires: " .. path .. " cannot be inspected: " .. tostring(trouble), 0)
  end
  return found.is_dir
end

local function present(text: string): Found
  return { present = true, text = text }
end

local function absent(why: string): Found
  return { present = false, text = why }
end

--- The most bytes of a file a probe reads, which a key's digest or a
--- setting never needs more than.
local MOST_BYTES <const> = 64 << 20

--- What opening a path once found.
local record Opened
  --- What it is, as fstat of the open descriptor says ("file", "dir",
  --- "fifo", ...); "" where it could not be opened.
  mut kind: string
  --- Its bytes where it is a regular file within `MOST_BYTES`.
  mut data: string
  --- Why there is none, "" where there is; and the errno of a failed open.
  mut why: string
  mut errno: integer
end

--- Opens `path` once, without waiting (a FIFO with no writer would
--- block an open without O_NONBLOCK), asks the descriptor what it is, and,
--- for a regular file, reads it from that descriptor: a path swapped
--- for a FIFO between a check and a read cannot hang it. A file larger
--- than `MOST_BYTES` is no regular file a key can hold.
local function slurp(path: string): Opened
  local fd, trouble, errno = sys.open(path, sys.O_RDONLY | sys.O_NONBLOCK)
  if fd == nil then
    return { kind = "", data = "", why = path .. ": " .. trouble, errno = errno }
  end
  local st, why, st_errno = sys.fstat(fd)
  if st == nil then
    local _, _ = sys.close(fd)
    return { kind = "", data = "", why = path .. ": " .. why, errno = st_errno }
  end
  local opened: Opened = { kind = st.kind, data = "", why = "", errno = 0 }
  if st.kind == "file" then
    local parts: mut {string} = {}
    local total = 0
    while true do
      local chunk, failure, read_errno = sys.read(fd, 1 << 20)
      if chunk == nil then
        opened.kind, opened.why, opened.errno = "", path .. ": " .. failure, read_errno
        break
      end
      if #chunk == 0 then
        opened.data = table.concat(parts)
        break
      end
      total = total + #chunk
      if total > MOST_BYTES then
        opened.why = string.format("%s is larger than %d MiB, which no key holds", path, MOST_BYTES >> 20)
        break
      end
      parts[#parts + 1] = chunk
    end
  else
    opened.why = string.format("%s is a %s, which no key can hold: name a regular file or a directory",
      path, st.kind)
  end
  local _, _ = sys.close(fd)
  return opened
end

--- `path`'s bytes, or nil and the rule a file that is no regular one or too
--- large breaks; raises where it cannot be opened or read, since a key that
--- could not hold the file would stand on whatever it held.
local function bytes_of(path: string): string?, string
  local opened = slurp(path)
  if opened.kind == "" then error("host_requires: " .. opened.why, 0) end
  if opened.why ~= "" then return nil, opened.why end
  return opened.data, ""
end

--- The reading a probe of a setting does: the context's, else a regular
--- file's.
local function reader(host: host_requires.Host): function(string): host_requires.Read
  return host.context.read or function(path: string): host_requires.Read
    local opened = slurp(path)
    return { data = opened.data, why = opened.why,
      missing = opened.errno == sys.ENOENT or opened.errno == sys.ENOTDIR }
  end
end

--- The sysctl at `path` as a number, or nil where the host has none: the read
--- says that there is no such file. Any other failure, or text that is
--- no number, raises: neither is the setting's absence.
local function sysctl(host: host_requires.Host, path: string): integer?
  local read = reader(host)(path)
  if read.why ~= "" then
    if read.missing then return nil end
    error("host_requires: " .. path .. " cannot be read: " .. read.why, 0)
  end
  local number = math.tointeger(tonumber((read.data:gsub("%s+$", ""))))
  if number == nil then error("host_requires: " .. path .. " holds no number: " .. read.data, 0) end
  return number
end

--- CAP_SYS_ADMIN, the capability bit a user namespace needs of no
--- security module's restriction (`CapEff` in /proc/self/status).
local CAP_SYS_ADMIN <const> = 21

--- Whether this process holds CAP_SYS_ADMIN in effect; raises where
--- /proc/self/status says no `CapEff`, since nothing else tells.
local function admin(host: host_requires.Host): boolean
  local read = reader(host)("/proc/self/status")
  if read.why ~= "" then
    error("host_requires: /proc/self/status cannot be read: " .. read.why, 0)
  end
  local effective = read.data:match("\nCapEff:%s*(%x+)")
  if effective == nil then error("host_requires: /proc/self/status has no CapEff", 0) end
  local bits = math.tointeger(tonumber(effective:sub(-8), 16)) or 0 -- the low 32 bits hold bit 21
  return bits & (1 << CAP_SYS_ADMIN) ~= 0
end

--- Whether this process gets a user namespace: the kernel's settings allow
--- one -- a limit above 0 and, unless it holds CAP_SYS_ADMIN, neither of
--- the switches a distribution or a container adds turned against it --
--- and a start that makes one is not refused ([`confine.userns_available`]).
--- Which switches bind is the capability's, not the user's: a root that has
--- given the capability up (a container's) is bound by them as any user is.
--- The settings say what the kernel is told, not what a seccomp filter or a
--- security module then refuses, and CapEff is the process's capabilities
--- in its own user namespace, which the initial namespace's checks may
--- still refuse: the start tells, once for each name that asks (`userns`,
--- `nest`), and only where the settings allow one, whose refusals are
--- reported first, since they name the setting to change.
--- What a key holds is "allowed", not the limit, which differs by host
--- and would split a verdict across hosts that all allow one.
local function userns_allowed(host: host_requires.Host): Found
  local limit = sysctl(host, "/proc/sys/user/max_user_namespaces")
  if limit == nil then
    -- A kernel with no such file has none built in, or a /proc that hides it.
    if not there("/proc/self") then
      return absent("/proc is not mounted, so no setting can be read")
    end
    return absent("the kernel has no user.max_user_namespaces: user namespaces are not built in")
  end
  if limit <= 0 then return absent("user.max_user_namespaces is " .. tostring(limit)) end
  if not admin(host) then
    if sysctl(host, "/proc/sys/kernel/unprivileged_userns_clone") == 0 then
      return absent("kernel.unprivileged_userns_clone is 0")
    end
    if sysctl(host, "/proc/sys/kernel/apparmor_restrict_unprivileged_userns") == 1 then
      return absent("kernel.apparmor_restrict_unprivileged_userns is 1")
    end
  end
  local start = host.context.userns_start
  if start == nil and host.context.read == nil then start = userns_available end
  if start ~= nil then
    local made, why = start()
    if not made then return absent("a start that makes a user namespace is refused: " .. why) end
  end
  return present("allowed")
end

--- What a program keys by: the digest of its own bytes, read once, and
--- for a script that of its interpreter beside it (the first word of its
--- `#!` line) and, where that is `env`, of the program `env` runs (its
--- options and NAME=value words skipped). The shared libraries and data files a
--- binary loads are not keyed, so a library changed under an unchanged
--- program moves no key. Nil and the rule where the file is no regular
--- one or too large.
local function program_key(path: string, search: string?): string?, string
  local data, why = bytes_of(path)
  if data == nil then return nil, why end
  local key = "sha256:" .. hex_sha256(data)
  local line = data:match("^#![ \t]*([^\n]*)")
  if line == nil then return key, "" end
  local words: mut {string} = {}
  for word in line:gmatch("%S+") do
    words[#words + 1] = word
  end
  --- The digest of the file at `named`, as an interpreter's, or a marker where it cannot be keyed.
  local function interpreter_digest(named: string?): string
    if named == nil then return "absent" end
    local opened = slurp(named)
    if opened.kind == "" or opened.why ~= "" then return "unkeyed" end
    return "sha256:" .. hex_sha256(opened.data)
  end
  key = key .. ";interpreter=" .. interpreter_digest(words[1])
  if words[1] ~= nil and words[1]:match("/env$") ~= nil then
    local index = 2
    while words[index] ~= nil do
      local word = words[index]
      if word == "-u" or word == "-C" or word == "--unset" or word == "--chdir" then
        index = index + 2
      elseif word:sub(1, 1) == "-" or word:match("^[%w_]+=") ~= nil then
        index = index + 1
      else
        break
      end
    end
    if words[index] ~= nil then
      local found, _ = find_program(words[index], search)
      key = key .. ";runs=" .. interpreter_digest(found)
    end
  end
  return key, ""
end

--- What `path` is keyed by, following links: a regular file by its digest, a
--- directory as "dir", /proc and /sys (by the path with its links
--- resolved) as "present", whose files change as they are read. Nil and the
--- rule where it is a device, a FIFO, a socket or a file too large. The
--- prefix classifies only those two: a procfs or other virtual filesystem
--- mounted elsewhere is caught by the regular-file check and the size cap,
--- which a file that never ends or changes as it is read breaks, not by
--- where it is.
local function file_key(path: string): string?, string
  local real, trouble = realpath(path)
  if real == nil then error("host_requires: " .. tostring(trouble), 0) end
  for _, virtual in ipairs({ "/proc", "/sys" }) do
    if real == virtual or real:sub(1, #virtual + 1) == virtual .. "/" then return "present", "" end
  end
  local opened = slurp(real)
  if opened.kind == "" then error("host_requires: " .. opened.why, 0) end
  if opened.kind == "dir" then return "dir", "" end
  if opened.why ~= "" then return nil, opened.why end
  return "sha256:" .. hex_sha256(opened.data), ""
end

--- Whether `path` is under a path of the "system" profile a worker is given.
local function given(path: string, host: host_requires.Host): boolean
  for _, root in ipairs(host.context.system or system_paths) do
    if path == root or path:sub(1, #root + 1) == root .. "/" then return true end
  end
  return false
end

local table_of: {string:Entry} = {
  unix_socket = { platform_has = function(_: host_requires.Host): boolean return true end,
    probe = function(_: string, host: host_requires.Host): Found
      local ok, why = (host.context.unix_socket or unix_socket_available)()
      if ok then return present("stream") end
      return absent("Unix stream socket creation is refused: " .. why)
    end },
  loopback = { platform_has = function(_: host_requires.Host): boolean return true end,
    probe = function(_: string, host: host_requires.Host): Found
      -- TODO: take the result from a loopback bind in the sandbox probe's
      -- child (internal/build/test_sandbox_probe.tl): a filter of the host (seccomp,
      -- an LSM) follows a worker into its own namespace, so `worker` can
      -- be present where its tests are refused.
      if host.context.sandboxed_workers == true then return present("worker") end
      local ok, why = (host.context.loopback or loopback_available)()
      if ok then return present("tcp+udp") end
      return absent("loopback is refused: " .. why)
    end },
  sandbox = { platform_has = linux,
    probe = function(_: string, host: host_requires.Host): Found
      local ask = host.context.sandbox
      if ask == nil then
        error("host_requires: `sandbox` needs the runner's sandbox probe in the context", 0)
      end
      local answer = ask()
      if answer.broken then
        -- A defect, no limit of the host: the run fails, as the runner's own probe's does.
        error("host_requires: the sandbox probe failed: " .. answer.why, 0)
      end
      if answer.ok then return present("worker") end
      return absent(answer.why)
    end },
  landlock = { platform_has = linux,
    probe = function(argument: string, _: host_requires.Host): Found
      local wanted = if argument == "" then 1 else assert(math.tointeger(tonumber(argument))) end
      local abi, why = landlock_abi()
      if abi == nil then return absent("no Landlock: " .. why) end
      if abi < wanted then
        return absent("Landlock ABI " .. tostring(abi) .. " is below " .. tostring(wanted))
      end
      return present("abi=" .. tostring(abi))
    end },
  seccomp = { platform_has = linux,
    probe = function(_: string, host: host_requires.Host): Found
      local ok, why = (host.context.seccomp or seccomp_available)()
      if not ok then return absent("no seccomp filter: " .. why) end
      return present("filter")
    end },
  userns = { platform_has = linux,
    probe = function(_: string, host: host_requires.Host): Found return userns_allowed(host) end },
  nest = { platform_has = linux,
    probe = function(_: string, host: host_requires.Host): Found
      local userns = userns_allowed(host)
      if not userns.present then return userns end
      if getuid() == 0 and not may_map_ids() then
        return absent("root without CAP_SETUID, CAP_SETGID and CAP_SETFCAP cannot map the user a sandbox runs as")
      end
      return present(if getuid() == 0 then "root" else "user" end)
    end },
  own_proc = { platform_has = linux,
    probe = function(_: string, _: host_requires.Host): Found
      if own_proc_given() then return present("own") end
      return absent("the kernel refuses a sandbox a procfs of its own (a container masking /proc, or no user namespace)")
    end },
  proc = { platform_has = linux,
    probe = function(_: string, _: host_requires.Host): Found
      if there("/proc/self") and directory("/proc/self") then return present("mounted") end
      return absent("/proc/self is not there")
    end },
  os = { platform_has = function(host: host_requires.Host, argument: string): boolean
    return system(host) == argument
  end,
    probe = function(argument: string, _: host_requires.Host): Found
      -- Only the system it names gets here ([`platform_has`]).
      return present(argument)
    end },
  portable = { platform_has = function(host: host_requires.Host): boolean
    return host.context.portable == true
  end,
    probe = function(_: string, _: host_requires.Host): Found
      -- Only a portable artifact gets here ([`platform_has`]), so what it cannot
      -- reopen to start again is a defect, never an absence.
      local found, trouble = relaunch()
      if found == nil then
        error("host_requires: a portable artifact cannot start again: " .. tostring(trouble), 0)
      end
      return present("artifact")
    end },
  relaunch = { platform_has = function(host: host_requires.Host): boolean
    -- A native start never has a program to start again; what has one and
    -- fails to reopen it gets to the probe, which raises.
    local found, trouble = (host.context.relaunch or relaunch)()
    return found ~= nil or trouble.message ~= NO_ARTIFACT
  end,
    probe = function(_: string, host: host_requires.Host): Found
      local found, trouble = (host.context.relaunch or relaunch)()
      if found == nil then
        error("host_requires: this program cannot start again: " .. tostring(trouble), 0)
      end
      return present("relaunch")
    end },
  checked = { platform_has = function(host: host_requires.Host): boolean
    return host.context.checked == true
  end,
    probe = function(_: string, _: host_requires.Host): Found
      return present("checked")
    end },
  all_cores = { platform_has = function(_: host_requires.Host): boolean return true end,
    probe = function(_: string, host: host_requires.Host): Found
      local only = host.context.host_only
      if only ~= nil and only() then
        return absent("this tool carries the host's core alone; boot it with bin/zig build boot -Dboot-cores=all")
      end
      return present("all")
    end },
  pinned_zig = {
    probe = function(_: string, host: host_requires.Host): Found
      local ask = host.context.pinned_zig
      if ask == nil then
        error("host_requires: `pinned_zig` needs the runner's probe of the zig in the context", 0)
      end
      local key, why = ask()
      if key == nil then return absent(why) end
      return present(key)
    end },
  processors = {
    probe = function(_: string, host: host_requires.Host): Found
      local count = (host.context.cpu_count or cpu_count)()
      if count < 2 then
        return absent("this run has " .. tostring(count) .. " processor, where no copy is forked")
      end
      return present("processors")
    end },
  cpu = {
    probe = function(argument: string, host: host_requires.Host): Found
      local has: mut {string:boolean} = {}
      for _, feature in ipairs((host.context.cpu_features or cpu_features)()) do
        has[feature] = true
      end
      local lacks: mut {string} = {}
      for feature in (argument .. "+"):gmatch("([^+]*)%+") do
        if has[feature] ~= true then lacks[#lacks + 1] = feature end
      end
      if #lacks > 0 then return absent("this processor lacks " .. table.concat(lacks, ", ")) end
      return present(argument)
    end },
  root = {
    probe = function(_: string, host: host_requires.Host): Found
      if getuid() ~= 0 then
        return absent("the run's user is " .. tostring(getuid()) .. ", not root")
      end
      if host.context.sandboxed_workers == true then
        return absent("a root run sandboxes its workers as users of their own: run it with COSMIC_TEST_SANDBOX=0")
      end
      return present("root")
    end },
  path = {
    probe = function(argument: string, _: host_requires.Host): Found
      -- The worker sees the path only where its module grants it: `check`
      -- refuses a `path:` with no `host` grant of it.
      if not there(argument) then return absent(argument .. " does not exist") end
      local key, rule = file_key(argument)
      if key == nil then return absent(rule) end
      return present(key)
    end },
  env = { platform_has = function(host: host_requires.Host, argument: string): boolean
    return (host.context.getenv or getenv)(argument) ~= nil
  end,
    probe = function(_: string, _: host_requires.Host): Found
      -- Only a run that holds the variable gets here ([`platform_has`]); its
      -- value is the worker's, keyed as each passed variable is.
      return present("set")
    end },
  program = {
    probe = function(argument: string, host: host_requires.Host): Found
      -- The worker runs it only with the profile "system" and the variable
      -- PATH: `check` refuses a `program:` without both.
      local resolved, why = find_program(argument, host.context.path)
      if resolved == nil then return absent(tostring(why)) end
      -- A worker with the profile "system" sees only the system's paths
      -- ([`confine.system_paths`]): a program found elsewhere on PATH is one
      -- it cannot run, so it is absent for the test, whatever the runner finds.
      local real, trouble = realpath(resolved)
      if real == nil then error("host_requires: " .. tostring(trouble), 0) end
      if not (given(resolved, host) and given(real, host)) then
        return absent(resolved .. " is outside the system's paths a worker is given")
      end
      -- Keyed by the file it finds, as `host` keys a file: a test's output
      -- may turn on the program's version.
      local key, rule = program_key(resolved, host.context.path)
      if key == nil then return absent(rule) end
      return present(key)
    end },
}

--- A fresh set of probes for one run: `context` hands in what the table
--- cannot probe itself.
function host_requires.new(context?: host_requires.Context): host_requires.Host
  return { context = context or {}, found = {} }
end

--- The outcome of each of `names`, in order. A refused name gets
--- `refused` with the rule it breaks, whatever the host; a requirement of
--- the `platform` class a platform never has gets `na` without a probe;
--- any other asks its probe, once per `host`, and gets `present` with
--- its key text, or `skipped`. Raises where a probe cannot tell.
--- @param names requirements as written
--- @param entries the table to read in place of the real one, for a test
--- @return the outcome of each
function host_requires.answer(host: host_requires.Host, names: {string},
                              entries?: {string: host_requires.Entry}): {host_requires.Answer}
  local out: mut {host_requires.Answer} = {}
  for i, name in ipairs(names) do
    local cached = host.found[name]
    if cached == nil then
      local spec, why = host_names.parse(name)
      if spec == nil then
        cached = { name = name, class = "host", kind = "refused", key = "", why = why }
      else
        local entry = (entries or table_of)[spec.base]
        if entry == nil then
          error("host_requires: " .. spec.base .. " is a requirement host_names accepts but has no entry", 0)
        end
        local has = entry.platform_has
        if spec.class == "platform" and has == nil then
          error("host_requires: " .. spec.base .. " is a platform requirement with no platform_has", 0)
        end
        if has ~= nil and spec.class == "platform" and not has(host, spec.argument) then
          cached = { name = name, class = spec.class, kind = "na", key = "", why = if spec.base == "os" then "this is not " .. spec.argument
            elseif spec.base == "env" then "this run's environment has no " .. spec.argument
            else spec.base .. ": this platform has none" end }
        else
          local found = entry.probe(spec.argument, host)
          if found.present then
            cached = { name = name, class = spec.class, kind = "present", key = found.text, why = "" }
          else
            cached = { name = name, class = spec.class, kind = "skipped", key = "", why = found.text }
          end
        end
      end
      host.found[name] = cached
    end
    out[i] = cached
  end
  return out
end

return host_requires
