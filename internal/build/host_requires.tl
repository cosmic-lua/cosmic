--- Probes the closed table of host requirements that [`Test.policy`]'s `requires` can list. Each entry has a probe, a
--- class and the text stored in a verdict key while the requirement is met. The build checks declarations against
--- this table (`check`), and the runner probes the host once per run, before any worker starts.
---
--- [`internal.build.host_names`] defines the names, parsing and declaration rules without reading the host. This
--- module probes each name:
---
--- - `sandbox`: this host can run a worker under a policy (the runner's probe,
---   [`internal.build.test_sandbox_probe`]'s `available`, passed in as [`host_requires.Context`]'s `sandbox`);
--- - `landlock` or `landlock:N`: Landlock of ABI version N or later ([`confine.landlock_abi`]);
--- - `seccomp`: a child started under `spawn`'s `promises` receives its filter ([`confine.seccomp_available`], which
---   starts one);
--- - `userns`: kernel settings allow a user namespace (a sysctl that a container or distribution can turn off), and
---   creating one is not refused: a seccomp filter or security module may refuse it even if the settings allow it
---   ([`confine.userns_available`]);
--- - `nest`: a sandboxed process can build a sandbox of its own: `userns`, and for root, CAP_SETUID, CAP_SETGID and
---   CAP_SETFCAP to map the user its child runs as ([`confine.may_map_ids`]). It does not need Landlock: the `nest`
---   promise is for a program with no ruleset, and a ruleset would refuse the mounts that build its own root;
--- - `own_proc`: a sandbox gets a procfs of its own ([`confine.own_proc_given`]);
--- - `proc`: /proc is mounted;
--- - `portable`: this run is a portable artifact (`runtime_context` "portable-v1", which the runner passes in as
---   `portable`), not a native start or a core with a database;
--- - `relaunch`: this program can start itself again ([`Proc.relaunch`]): a portable artifact, a core run on a
---   database, or a host program. A native start (a core run with no artifact) has nothing to start again
---   ([`Proc.NO_ARTIFACT`]), and the outcome there is `na`. A program that has an artifact and cannot reopen it is a
---   defect, which raises;
--- - `checked`: this core is the checked build (`checked`, which the runner reads from [`internal.cosmic.testing`]'s
---   `configuration`). Other cores lack the instruments such a test uses, so the outcome is n/a there;
--- - `all_cores`: the tool carries a core for every release target, which `bin/zig build boot -Dboot-cores=all`
---   produces and a bare boot does not (a placeholder stands in for each other core: [`host_only`], which the runner
---   reads from the tool's prefix). Only such a tool makes a portable program. A test for a portable program skips if
---   `all_cores` is absent, saying so, and a leg that promises `all_cores` fails a run that skips;
--- - `pinned_zig`: a test's worker can start the zig used to check the core's C code (the runner's probe, passed in
---   as [`Context`]'s [`pinned_zig`], which reads the zig pin and cache that this module cannot). If it is not
---   installed, a check falls back to bin/zig, which a sandboxed worker cannot start or allow to fetch;
--- - `root`: a test's worker runs as root: the run's user is root, and its workers run unsandboxed, because a root
---   run that sandboxes workers starts each as its own user;
--- - `processors`: the run has more than one processor ([`Proc.cpu_count`]), so a copy of the process can be forked
---   ([`internal.build.compile_fanout`]). A test of the copies skips by naming it ([`Test.skip`]'s `need`), and a leg
---   that promises it fails such a skip;
--- - `cpu:<feature>[+<feature>...]`: the processor has each feature ([`cosmic.sys`]'s `cpu_features`);
--- - `unix_socket`: this host permits creating a Unix stream socket, without asserting permission to bind a path or
---   connect to a peer;
--- - `loopback`: this host permits loopback sockets, a TCP listener and a UDP socket bound to 127.0.0.1
---   ([`confine.loopback_available`]). Only a permission refusal means absent; any other probe failure raises,
---   because the probe cannot tell. A module declares this by declaring loopback addresses, not by writing the name:
---   the runner derives it ([`internal.build.test_key`]'s `ask_host`). When this run's workers run sandboxed, each
---   gets its own loopback in its own network namespace ([`internal.build.test_sandbox`]), so the requirement is
---   present (`worker`) even if the runner process's own namespace has no loopback up, and absent if a filter
---   inherited by the workers refuses this process;
--- - `path:<absolute path>`: a file or directory on the host;
--- - `program:<name>`: a program found on PATH ([`Proc.find`]);
--- - `env:<NAME>`: a worker's environment holds NAME ([`Context`]'s `getenv`), which `check` requires the module to
---   pass. Without it, the outcome is `na`.
---
--- Every probe runs in the calling process (the runner's), not in a worker. `path:` and `program:` use the runner's
--- filesystem, which a sandboxed worker may see differently. `program:` searches the worker's PATH ([`Context`]'s
--- `path`). `nest` and `userns` report what the runner's process may do. A worker confined by a Landlock ruleset with
--- no `nest` promise is refused the mounts needed for its own root.

--- A name's class ([`internal.build.host_names`]) determines what an absence means. If the platform never has a
--- `platform` requirement, the outcome is `na`; otherwise it is `skipped`. The platform itself declares whether it
--- has a requirement ([`confine.sandbox_platform`] for Linux), never a probe. Whether a run has an `env:` variable
--- depends on its workers' environment.
---
--- A CI leg run (`COSMIC_TEST_LEG`) or a held run (`COSMIC_TEST_SANDBOX=1`, `COSMIC_CI_REQUIRE_SANDBOX=1`) fails a
--- module for a missing requirement only if its leg promises that requirement. COSMIC_TEST_PROMISES carries those
--- promises; internal/ci/capabilities.tl lists them per leg and `promised` in [`internal.build.host_names`] reads
--- them. Failing every `program:` or `path:` absence would fail hosts that never promised a tool such as `jq`. Beyond
--- those promises, a held run also requires the sandbox.
---
--- Each probe runs once per [`host_requires.Host`], in the requesting process (the runner, never a test). A probe
--- that cannot determine the result raises instead of reporting present or absent, because a wrong "present" would
--- run a test that fails for the host and a wrong "absent" would pass a test that checked nothing.
---
--- This is a harness module (internal/build/harness_epoch.tl). The runner reads it before any worker starts, and its
--- results are part of a verdict's key. It reaches the host through the raw bindings and the libraries `library`
--- lists, and binds what it calls from them as locals when it loads.

local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local confine = require("internal.build.confine")
local digest = require("internal.build.digest")
local host_names = require("internal.build.host_names")

local find_program, status = Proc.find, Fs.status
local relaunch, getuid, realpath, getenv = Proc.relaunch, sys.getuid, Fs.absolute, sys.getenv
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
  --- The outcome of probing one requirement.
  enum Kind
    "present"
    "na"
    "skipped"
    "refused"
  end

  --- The result a probe returns: whether the requirement is present, and either the key text or the reason it is
  --- absent.
  record Found
    present: boolean
    text: string
  end

  --- A requirement's table entry.
  record Entry
    --- For a `platform` entry, reports whether this platform ever has the requirement, decided by the platform rather
    --- than a probe. If it returns false, the outcome is `na`. Called with the host and the argument ("" if none).
    platform_has?: function(host: host_requires.Host, argument: string): boolean
    --- The probe function, called with its argument ("" if none) and the host.
    probe: function(argument: string, host: host_requires.Host): Found
  end

  --- One requirement's outcome.
  record Answer
    --- The requirement as written.
    name: string
    --- The requirement's class, or "host" for a refused name, which no platform decides.
    class: host_names.Class
    kind: Kind
    --- The value recorded in a verdict key if `present` (such as the kernel's Landlock ABI or a program's digest); ""
    --- otherwise.
    key: string
    --- The reason if not `present`: what the probe found, or the rule a refused name breaks; "" if `present`.
    why: string
  end

  --- The result of reading a file.
  record Read
    --- The file's bytes when `why` is "".
    data: string
    --- The reason the file could not be read, or "" if it was read.
    why: string
    --- True if reading failed because the file does not exist, which indicates the setting is absent, not a defect.
    missing: boolean
  end

  --- The result of the runner's sandbox probe. It has the shape of [`internal.build.test_sandbox_probe`]'s
  --- [`Answer`], which this module cannot name because the analyzer reads this module and that module reads the
  --- analyzer.
  record Sandbox
    ok: boolean
    --- The reason the sandbox is unavailable, or "" when `ok` is true.
    why: string
    --- True if the failure is a defect rather than a limit of the host.
    broken: boolean
  end

  --- Inputs supplied by the caller that the table cannot probe itself.
  record Context
    --- A stand-in for the Unix stream socket creation probe. If nil, probes the host.
    unix_socket?: function(): boolean, string
    --- A stand-in for the loopback probe ([`confine.loopback_available`]), called with whether workers have their own
    --- loopback. If nil, probes the host.
    loopback?: function(own_namespace: boolean): boolean, string
    --- A stand-in for the seccomp probe ([`confine.seccomp_available`]). If nil, probes the host.
    seccomp?: function(): boolean, string
    --- A stand-in for the processor features ([`cosmic.sys`]'s `cpu_features`), read by `cpu:`. If nil, queries the
    --- processor.
    cpu_features?: function(): {string}
    --- A stand-in for the run's processor count, read by `processors`. Defaults to [`Proc.cpu_count`].
    cpu_count?: function(): integer
    --- Whether this run's workers run sandboxed, each with its own loopback in its own network namespace. When true,
    --- `loopback` is present (`worker`) even if this process's namespace has no loopback up (such as a sandboxed
    --- runner's), and absent if this process is refused the sockets. A sandboxed worker is never root, so `root` is
    --- absent.
    sandboxed_workers?: boolean
    --- Reports whether a worker can run sandboxed here, using the runner's [`internal.build.test_sandbox_probe`]'s
    --- `available` result. If nil, `sandbox` is refused because no cheaper probe gives the same answer.
    sandbox?: function(): host_requires.Sandbox
    --- Whether this run is a portable artifact, read by the runner from the program's `runtime_context`
    --- ("portable-v1", as its launcher key does). This module cannot read the store because the harness would carry
    --- it. Nil means a native start.
    portable?: boolean
    --- How this program restarts itself, called by `relaunch`. Defaults to [`Proc.relaunch`]; tests may supply a
    --- stand-in.
    relaunch?: function(): (Proc.Relaunch) | (nil, Failure)
    --- Whether this core is the checked build, read by the runner from `configuration` ("sanitized"). Defaults to
    --- false.
    checked?: boolean
    --- Reports whether the tool lacks a core for some target (such as a boot without `-Dboot-cores=all`) or has no
    --- portable prefix at all. Called only for a module that requires `all_cores`, because checking reads the whole
    --- prefix, which this module cannot reach. If nil, the tool is assumed to carry every core.
    host_only?: function(): boolean
    --- Returns the verdict key text for the zig binary used to check the core's C if a worker can start it, or nil
    --- and the reason if not ([`pinned_zig`]). If nil, [`pinned_zig`] raises because a false "present" fails every
    --- check it runs.
    pinned_zig?: function(): string?, string
    --- Whether the platform is Linux. Defaults to [`confine.sandbox_platform`]. A runner test sets this to false to
    --- make every Linux requirement not applicable on a host that has them; `os:` then matches none of
    --- [`host_names`]'s systems, making every `os:` requirement not applicable as well.
    linux?: boolean
    --- The paths granted to a worker with the "system" profile, which a `program:` must be under. Defaults to
    --- [`confine.system_paths`].
    system?: {string}
    --- The search path that `program:` looks in. Defaults to PATH ([`Proc.find`]). A run with sandboxed workers
    --- passes their search path ([`internal.build.test_sandbox`]'s `path`), which differs from the runner's.
    path?: string
    --- Reads an environment variable from a worker's environment for `env:`. The runner passes its view of the worker
    --- environment ([`internal.build.test_key`]'s `worker_view`), which omits variables not given to workers.
    --- Defaults to [`cosmic.sys`]'s `getenv`.
    getenv?: function(name: string): string?
    --- Reads a file for the settings checked by `userns` and `nest`. Tests may supply a stand-in.
    read?: function(path: string): host_requires.Read
    --- A stand-in for the user namespace start that `userns` performs when the settings allow it
    --- ([`confine.userns_available`]). If nil, starts a real user namespace, unless `read` is set to stand in for the
    --- settings (in which case the host is synthetic).
    userns_start?: function(): boolean, string
  end

  --- Cached probe results for one run: each requirement is probed on the host once.
  record Host
    context: Context
    found: mut {string:host_requires.Answer}
  end

end

--- Returns true if this platform is Linux, which has every platform requirement except a portable artifact.
local function linux(host: host_requires.Host): boolean
  local stood_in = host.context.linux
  if stood_in ~= nil then return stood_in end
  return sandbox_platform()
end

--- Returns the `os:` name for this host's operating system ([`host_names`]'s `systems`), or "" if it matches none.
--- Under the context's `linux` stand-in, returns "linux" when true and "" when false.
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

--- Returns true if `path` exists. Raises if the host cannot inspect it, such as inside a directory it cannot search.
local function there(path: string): boolean
  local found, trouble = status(path)
  if found == nil then
    error("host_requires: " .. path .. " cannot be inspected: " .. tostring(trouble), 0)
  end
  return found.exists
end

--- Returns true if `path` exists and is a directory.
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

--- The maximum number of bytes a probe reads from a file. A key's digest or a setting never needs more.
local MOST_BYTES <const> = 64 << 20

--- The result of opening a path once.
local record Opened
  --- The file type reported by fstat on the open descriptor ("file", "dir", "fifo", ...), or "" if the path could not
  --- be opened.
  mut kind: string
  --- The file's bytes if it is a regular file within `MOST_BYTES`.
  mut data: string
  --- The reason no data was read, or "" on success; and the errno of a failed open.
  mut why: string
  mut errno: integer
end

--- Opens `path` once with O_NONBLOCK so a FIFO with no writer cannot block, checks the descriptor's type, and reads
--- from that descriptor if it is a regular file. Swapping `path` for a FIFO between the check and the read cannot
--- hang the probe. A file larger than `MOST_BYTES` is too large for a verdict key to hold.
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

--- Returns the bytes of `path`, or nil and the reason if it is not a regular file or is too large. Raises if `path`
--- cannot be opened or read, because a key that could not hold the file would depend on whatever it held.
local function bytes_of(path: string): string?, string
  local opened = slurp(path)
  if opened.kind == "" then error("host_requires: " .. opened.why, 0) end
  if opened.why ~= "" then return nil, opened.why end
  return opened.data, ""
end

--- Returns the reader function for setting probes: `host.context.read` if set, otherwise a reader that opens a
--- regular file.
local function reader(host: host_requires.Host): function(string): host_requires.Read
  return host.context.read or function(path: string): host_requires.Read
    local opened = slurp(path)
    return { data = opened.data, why = opened.why,
      missing = opened.errno == sys.ENOENT or opened.errno == sys.ENOTDIR }
  end
end

--- Returns the sysctl value at `path` as an integer, or nil if the file does not exist. Any other read failure or
--- non-numeric text raises, because neither means the setting is absent.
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

--- Returns true if this process has CAP_SYS_ADMIN in its effective capabilities. Raises if /proc/self/status has no
--- `CapEff`, because nothing else reports it.
local function admin(host: host_requires.Host): boolean
  local read = reader(host)("/proc/self/status")
  if read.why ~= "" then
    error("host_requires: /proc/self/status cannot be read: " .. read.why, 0)
  end
  local effective = read.data:match("\nCapEff:%s*(%x+)")
  if effective == nil then error("host_requires: /proc/self/status has no CapEff", 0) end
  local bits = math.tointeger(tonumber(effective:sub(-8), 16)) or 0 -- the low 32 bits hold bit 21
  return (bits & (1 << CAP_SYS_ADMIN)) ~= 0
end

--- Probes whether this process can create a user namespace. The kernel settings must allow one (a limit above 0 and,
--- unless the process holds CAP_SYS_ADMIN, neither of the distribution or container switches set against it), and
--- starting one must not be refused ([`confine.userns_available`]).
---
--- Whether the switches apply depends on CAP_SYS_ADMIN, not the user: a root process that has dropped the capability
--- (such as in a container) is bound by them like any other user. The settings show only what the kernel is
--- configured for, not what a seccomp filter or security module may refuse. Also, CapEff reflects capabilities in
--- this process's own user namespace, which checks in the initial namespace may still refuse. The start probe gives
--- the final answer, once for each name that asks (`userns`, `nest`), and only when the settings allow one. Setting
--- refusals are reported first because they name the setting to change.
---
--- The verdict key holds "allowed" rather than the limit, which differs by host and would split verdicts across hosts
--- that all allow user namespaces.
local function userns_allowed(host: host_requires.Host): Found
  local limit = sysctl(host, "/proc/sys/user/max_user_namespaces")
  if limit == nil then
    -- If this file is missing, either the kernel has no user namespaces built in or /proc hides it.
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

--- Returns the key for the program at `path`: the digest of its bytes, read once. For a script, the key also includes
--- the digest of its interpreter (the first word of its `#!` line), and if that interpreter is `env`, the digest of
--- the program `env` runs (skipping its options and NAME=value words). Shared libraries and data files that a binary
--- loads are not keyed, so changing a library under an unchanged program does not change the key. Returns nil and the
--- rule if the file is not a regular file or is too large.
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
  --- Returns the interpreter digest for the file at `named`, or a marker if it cannot be keyed.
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

--- Returns the key for `path`, following links: its digest for a regular file, "dir" for a directory, and "present"
--- for /proc and /sys (checked after resolving links), whose files change as they are read. Returns nil and the rule
--- if `path` is a device, a FIFO, a socket or a file that is too large. The prefix check classifies only /proc and
--- /sys. A procfs or other virtual filesystem mounted elsewhere is caught by the regular-file check and the size cap
--- (which a file that never ends or changes as it is read breaks), not by its path.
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

--- Returns true if `path` is under a "system" profile path given to a worker.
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
      -- A sandboxed worker has a loopback of its own, but a filter that
      -- holds this process (seccomp, a security module) holds it too.
      local sandboxed = host.context.sandboxed_workers == true
      local ok, why = (host.context.loopback or loopback_available)(sandboxed)
      if ok then return present(if sandboxed then "worker" else "tcp+udp" end) end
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
        -- A defect, not a limit of the host: the run fails, as it does for a defect in the runner's own probe.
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
      -- Only a portable artifact reaches this probe ([`platform_has`]), so failing to reopen it to start again is a
      -- defect, not an absence.
      local found, trouble = relaunch()
      if found == nil then
        error("host_requires: a portable artifact cannot start again: " .. tostring(trouble), 0)
      end
      return present("artifact")
    end },
  relaunch = { platform_has = function(host: host_requires.Host): boolean
    -- A native start never has a program to start again. A start that has a program to start again and fails to
    -- reopen it reaches the probe, which raises.
    local found, trouble = (host.context.relaunch or relaunch)()
    return found ~= nil or trouble.errno ~= sys.ENOSYS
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
        return absent("this tool carries only the host's core; boot it with bin/zig build boot -Dboot-cores=all")
      end
      return present("all")
    end },
  pinned_zig = {
    probe = function(_: string, host: host_requires.Host): Found
      local ask = host.context.pinned_zig
      if ask == nil then
        error("host_requires: `pinned_zig` needs the runner's zig probe in the context", 0)
      end
      local key, why = ask()
      if key == nil then return absent(why) end
      return present(key)
    end },
  processors = {
    probe = function(_: string, host: host_requires.Host): Found
      local count = (host.context.cpu_count or cpu_count)()
      if count < 2 then
        return absent("this run has " .. tostring(count) .. " processor, so no copy is forked")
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
      -- The worker sees the path only if its module grants it: `check` refuses a `path:` without a `host` grant for
      -- it.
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
      -- A worker with the profile "system" sees only the system paths ([`confine.system_paths`]). The worker cannot
      -- run a program found elsewhere on PATH, so that program is absent for the test regardless of what the runner
      -- finds.
      local real, trouble = realpath(resolved)
      if real == nil then error("host_requires: " .. tostring(trouble), 0) end
      if not (given(resolved, host) and given(real, host)) then
        return absent(resolved .. " is outside the system paths given to a worker")
      end
      -- Keyed by the file it finds, as `host` keys a file: a test's output
      -- may turn on the program's version.
      local key, rule = program_key(resolved, host.context.path)
      if key == nil then return absent(rule) end
      return present(key)
    end },
}

--- Returns a fresh set of probes for one run. `context` supplies what the table cannot probe itself.
function host_requires.new(context?: host_requires.Context): host_requires.Host
  return { context = context or {}, found = {} }
end

--- Returns the outcome of each name in `names`, in order. A refused name gets `refused` with the rule it breaks,
--- whatever the host. A requirement of the `platform` class that a platform never has gets `na` without a probe. Any
--- other name asks its probe once per `host` and gets `present` with its key text, or `skipped`. Raises if a probe
--- cannot tell. `entries` is the table to read in place of the real table, for a test.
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
