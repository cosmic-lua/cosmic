--- Runs the checkout's CI phases from a private snapshot and CI copy.
--- [`./run-local`] loads this file standalone on the pinned library;
--- the phase driver remains the checkout's own tool, in the build
--- directory internal/build/paths.tl names.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

--- `path` opened for reading: its descriptor, or nil and why.
-- TODO: open through Fs.open_read once ci/cosmic-driver.pin names a
-- release whose Fs.open_read returns an Fs.File: this file runs on the
-- pinned library, whose Fs.open_read returns an integer.
local function open_read(path: string): integer?, string
  local fd, why = sys.open(path, sys.O_RDONLY)
  if fd == nil then return nil, path .. ": " .. why end
  return fd, ""
end

local record Local
  --- What [`Local.unended`] is told of the process a record names: gone, still there, or not known (another
  --- user's, or this run's own number).
  enum Liveness
    "gone"
    "alive"
    "unknown"
  end
  --- The calls into the host that a test stands another in for: the new checker holds a library's functions
  --- fixed, so [`Local.calls`] hands out this record, which the run reads each call from. This file runs
  --- standalone on the pinned library and cannot require a module of its own project to hold them.
  record Calls
    mut child_run: function(argv: {string}, options?: Child.Options): Child.Result?, string
    mut env_all: function(): {string:string}
    mut fs_put: function(fd: integer, bytes: string): boolean, string
    mut fs_read: function(path: string): string?, string
    mut proc_find: function(name: string): string?, string
    mut proc_user: function(name: string): Proc.User?, string
    mut signal_guard: function(): Signal.Guard?, string
    mut sys_getuid: function(): integer
    mut sys_mkdtemp: function(template: string): (string) | (nil, string, integer)
    mut sys_pread: function(fd: integer, count: integer, offset: integer): (string) | (nil, string, integer)
  end
  --- The calls in force: the library's, until a test assigns its own to a field and puts the library's back.
  calls: function(): Calls
end

local current: Local.Calls = {
  child_run = function(argv: {string}, options?: Child.Options): Child.Result?, string
    -- In words, as the pinned release's Child.run returns them too.
    local result, why = Child.run(argv, options or { timeout_ns = Child.FOREVER })
    if result == nil then return nil, tostring(why) end
    return result, ""
  end,
  env_all = Env.all,
  fs_put = function(fd: integer, data: string): boolean, string
    local wrote, why = Fs.put(fd, data)
    if not wrote then return false, tostring(why) end
    return true, ""
  end,
  fs_read = function(path: string): string?, string
    local text, why = Fs.read(path)
    if text == nil then return nil, tostring(why) end
    return text, ""
  end,
  -- Words on both checkers: the pinned release returns a string, this checkout a Failure.
  proc_find = function(name: string): string?, string
    local path, why = Proc.find(name)
    if path == nil then return nil, tostring(why) end
    return path, ""
  end,
  proc_user = function(name: string): Proc.User?, string
    local account, why = Proc.user(name)
    if account == nil then return nil, tostring(why) end
    return account, ""
  end,
  signal_guard = function(): Signal.Guard?, string
    local guard, why = Signal.guard()
    if guard == nil then return nil, tostring(why) end
    return guard, ""
  end,
  sys_getuid = sys.getuid,
  -- Bound and given back, on both checkers: the pinned release declares one list `string?, string, integer`, this
  -- checkout two, the string alone or the failure.
  sys_mkdtemp = function(template: string): (string) | (nil, string, integer)
    local path, why, errno = sys.mkdtemp(template)
    if path == nil then return nil, why, errno end
    return path
  end,
  sys_pread = function(fd: integer, count: integer, offset: integer): (string) | (nil, string, integer)
    local read, why, errno = sys.pread(fd, count, offset)
    if read == nil then return nil, why, errno end
    return read
  end,
}

function Local.calls(): Local.Calls
  return current
end

--- The private copy of the core a dropped user runs: its directory and the descriptor that names it. A `<close>` local of
--- it closes the descriptor, then removes the directory, however its block ends.
local class Runtime
  mut path: string
  mut fd: integer

  function __close(self)
    if self.fd >= 0 then
      local _, _ = Fs.close(self.fd)
      self.fd = -1
    end
    if self.path ~= "" then
      local _, _ = Fs.remove_tree(self.path)
      self.path = ""
    end
  end
end

--- A descriptor [`execute`] opened. A `<close>` local of it closes the descriptor however its block ends, unless
--- [`Opened.close`] has.
local class Opened
  mut fd: integer

  --- Closes the descriptor now, as [`Fs.close`] does; a second close does nothing.
  function close(self): boolean, string
    local fd = self.fd
    if fd < 0 then return true, "" end
    self.fd = -1
    local closed, close_why = Fs.close(fd)
    if not closed then return false, tostring(close_why) end
    return true, ""
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- The most of a `running` record read: one holds a few short lines.
local record_limit <const> = 4096

--- The most the candidates' zig cache may hold and be kept, in bytes: zig removes nothing from it, and a full run fills
--- some 1 GB, to which each edit of the core's C adds.
local zig_kept_limit <const> = 4 * 1024 * 1024 * 1024

--- The text of the `running` record at `path`, or nil where there is none to read: the driver's user may have
--- replaced it, so it is read only as a regular file, through no link, without waiting on a FIFO, and only so much.
local function read_record(path: string): string?
  local fd, _ = sys.open(path, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_NONBLOCK)
  if fd == nil then return nil end
  local opened <close>: Opened = { fd = fd }
  local stat, _ = sys.fstat(opened.fd)
  if stat == nil or stat.kind ~= "file" then return nil end
  local read, _ = current.sys_pread(opened.fd, record_limit, 0)
  return read
end

--- The record of a run in progress, `<state>/running`, which a `<close>` local of it removes however the run ends,
--- while the record is still this run's. A run killed outright (SIGKILL, the host's out-of-memory killer, a container
--- restarted under it) leaves it, and the next run says why the last did not end ([`Local.unended`]): its logs just
--- stop.
local class Running
  mut path: string
  pid: integer

  function __close(self)
    if self.path == "" then return end
    local text = read_record(self.path)
    if text ~= nil and text:find("\npid " .. tostring(self.pid) .. "\n", 1, true) ~= nil then
      local _, _ = Fs.remove(self.path)
    end
    self.path = ""
  end
end

--- This boot of the host: Linux's boot id, or "" where none can be read.
local function boot_id(): string
  local text, _ = current.fs_read("/proc/sys/kernel/random/boot_id")
  return ((text or ""):gsub("%s+$", ""))
end

--- What a `running` record says of a run that did not end, or "" where it names no run whole: `record` is the file's
--- text, `boot` this boot's id ("" where none is known), `now_s` the time in seconds since 1970, and `liveness` what
--- the process the record names is now. A boot id that changed says the host restarted; a process that is gone says
--- it was killed. A process still there may be another's, its number used again (a container restarted under the
--- run starts its processes at the same numbers), so that says only what is known.
function Local.unended(record: string, boot: string, now_s: integer, liveness: function(integer): Local.Liveness): string
  local pid = math.tointeger(tonumber(record:match("\npid (%d+)\n") or ""))
  local started = math.tointeger(tonumber(record:match("\nstarted (%d+)\n") or ""))
  local phases = record:match("\nphases ([%w_ -]*)\n")
  local was_boot = record:match("\nboot ([%w-]*)\n")
  if pid == nil or started == nil or phases == nil or was_boot == nil then return "" end
  local head = "the last run here (phases " .. (if phases == "" then "all" else phases end) .. ", started " ..
    tostring((now_s - started) // 60) .. " min ago) did not end: "
  if was_boot ~= "" and boot ~= "" and was_boot ~= boot then
    return head .. "the host restarted under it (its boot id is not this boot's), so its logs stop where it was cut off"
  end
  if liveness(pid) == "gone" then
    return head .. "its process " .. tostring(pid) .. " is gone, killed before it could end (SIGKILL or out of memory)"
  end
  return head .. "it was cut off, or its process " .. tostring(pid) .. " still runs it"
end

--- What [`execute`] returned, kept where the function that runs it under `pcall` can read it.
local record Ended
  mut status: integer
end

--- What the snapshot of the checkout is, kept where the function that makes it under `pcall` can read it.
local record Snapshot
  mut commit: string
end

local function fallback_value(values: {string:string}, name: string, fallback: string): string
  local found = values[name]
  if found == nil or found == "" then return fallback end
  return found
end

--- The user a root caller's driver runs as: `COSMIC_CI_LOCAL_USER`, else
--- the user `sudo` came from, else "daemon", an account of every host this
--- runs on. Never "nobody": Linux gives it the overflow id, which a sandbox
--- refuses for its user (cosmic/sandbox/policy.tl).
local function dropped_user(values: {string:string}): string
  local named = values["COSMIC_CI_LOCAL_USER"]
  if named ~= nil and named ~= "" then return named end
  local sudo = values["SUDO_USER"]
  if sudo ~= nil and sudo ~= "" and sudo ~= "root" then return sudo end
  return "daemon"
end

--- Adds the entries of `from` to `into`.
local function fill(into: mut {string:string}, from: {string:string})
  for name, value in pairs(from) do
    into[name] = value
  end
end

local function say(text: string)
  assert(current.fs_put(Fs.stderr, "run-local: " .. text .. "\n"))
end

local function successful(result: Child.Result, program: string)
  local signal = result.signal
  assert(result.ok, program .. ": " .. (result.stderr or "") ..
      (if signal then "signal " .. tostring(signal) else "exit " .. tostring(result.code) end))
end

local function present(path: string): boolean
  return assert(Fs.status(path)).exists
end

--- The bytes of the files under `path`, links not followed; what cannot be read counts for none.
local function tree_bytes(path: string): integer
  local stat, _ = sys.lstat(path)
  if stat == nil then return 0 end
  if stat.kind ~= "dir" then return stat.size end
  local total = 0
  local names, _ = Fs.list(path)
  for _, name in ipairs(names or {}) do
    total = total + tree_bytes(path .. "/" .. name)
  end
  return total
end

--- Resolve the existing prefix before appending missing components.
--- Containment checks must also hold when a parent is a symbolic link.
local function resolved(path: string): string
  local actual, _ = Fs.absolute(path)
  if actual ~= nil then return actual end
  local stat, why, errno = sys.lstat(path)
  assert(stat == nil and errno == sys.ENOENT, path .. ": " .. tostring(why))
  local parent = Fs.dirname(path)
  assert(parent ~= path, "cannot resolve " .. path)
  local base, leaf = resolved(parent), Fs.basename(path)
  if leaf == "." then return base end
  if leaf == ".." then return Fs.dirname(base) end
  return (if base == "/" then "" else base end) .. "/" .. leaf
end

local function owned_root(path: string)
  local st, why, errno = sys.lstat(path)
  assert(st == nil and errno == sys.ENOENT or st ~= nil and st.kind == "dir",
    path .. ": owned root must be a directory, never a symbolic link: " .. tostring(why))
end

--- Why another user than root could change what `path` leads to, or "": it is no link, nor is a directory above it, all
--- are root's, and no other user can write there or, further up in one like /tmp, replace what is root's. Opening a
--- database makes files beside it, and a copy of one is the driver's to read, so another user must not choose it.
local function not_roots_alone(path: string): string
  if path:sub(1, 1) ~= "/" then return path .. ": not an absolute path" end
  local at = path
  while true do
    local st, why = sys.lstat(at)
    if st == nil then return at .. ": " .. tostring(why) end
    local sticky = st.mode & 0x200 ~= 0 and at ~= path and at ~= Fs.dirname(path)
    if st.uid ~= 0 or st.kind == "link" or st.mode & 0x12 ~= 0 and not sticky then
      return at .. ": a link, or another user than root can change it"
    end
    if at == "/" then return "" end
    at = Fs.dirname(at)
  end
end

--- Refuses the default base unless it is a directory of `uid`'s, no link,
--- that neither its group nor others can write: its name is known to every
--- local user, and another's directory there could hold the driver this runs.
local function private_base(path: string, uid: integer)
  local st, why = sys.lstat(path)
  assert(st ~= nil and st.kind == "dir", path .. ": the base must be a directory, never a symbolic link: " ..
      tostring(why))
  assert(st.uid == uid, path .. ": the base belongs to uid " .. tostring(st.uid) .. ", not " .. tostring(uid) ..
      "; remove it or set COSMIC_CI_LOCAL")
  assert(st.mode & 0x12 == 0, path .. ": the base is writable by its group or others; remove it or set " ..
      "COSMIC_CI_LOCAL")
end

--- Removes each state of the default base whose `<key>.source` names a
--- checkout that is gone, and then that record: a state holds a candidate,
--- its build and the phases' outputs, often over 10 GB. `kept` is this run's
--- own key. A state with no record is left, since nothing says whose it is.
--- A record that cannot be read and a checkout whose status cannot be read
--- are left; a state that cannot be removed is said and left. No later run
--- stops on them, and the record stays until a removal succeeds. A run of a
--- checkout removed while it runs can lose its state to another checkout's
--- run: nothing holds a state for the length of a run.
local function remove_abandoned(base: string, kept: string)
  local names, unlisted = Fs.list(base)
  if names == nil then
    say("could not list " .. base .. ": " .. tostring(unlisted))
    return
  end
  for _, name in ipairs(names) do
    local key = name:match("^(%d+)%.source$")
    if key ~= nil and key ~= kept then
      local record = base .. "/" .. name
      local text, _ = Fs.read(record)
      local source = if text ~= nil then (text:gsub("\n$", "")) else "" end
      local status: Fs.Status? = nil
      if source:sub(1, 1) == "/" then
        local found, _ = Fs.status(source)
        status = found
      end
      if status ~= nil and not status.exists then
        local removed, why = Fs.remove_tree(base .. "/" .. key)
        if not removed then
          say("could not remove the state of " .. source .. ", which is gone: " .. tostring(why))
        else
          local forgot, unforgot = Fs.remove(record)
          if forgot then
            say("removed the state of " .. source .. ", which is gone")
          else
            say("removed the state of " .. source .. ", which is gone, but not its record: " .. tostring(unforgot))
          end
        end
      end
    end
  end
end

--- Whether `phase` starts a candidate: `build`, or `boot`, which is `build` without the suite.
local function makes_candidate(phase: string): boolean
  return phase == "build" or phase == "boot"
end

local function execute(argv: {string}, program: string): integer
  -- Before anything is copied, made or built.
  local out_of_order = Local.missing_phase(argv)
  if out_of_order ~= "" then error(out_of_order, 0) end
  local root = Fs.dirname(Fs.dirname((assert(Fs.absolute(program)))))
  local caller_env = current.env_all()
  local relaunch = assert(Proc.relaunch())
  local resolver_argv, resolver_env, resolver_fds = Proc.relaunch_command(
    { "--standalone", root .. "/internal/build/paths.tl", root }, caller_env, nil, false)
  if resolver_argv == nil then error(tostring(resolver_env)) end
  local named = assert(current.child_run(resolver_argv, { env = resolver_env, fds = resolver_fds,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  successful(named, "build directory")
  local build_directory = assert((named.stdout or ""):match("^([^\n]+)\n$"),
    "build directory resolver did not print one path")
  local cosmic = build_directory .. "/bin/cosmic"
  local runnable, _ = sys.access(cosmic, sys.X_OK)
  assert(runnable, "no " .. cosmic .. "; run bin/zig build boot")
  local platform = assert(sys.uname())
  local target: string
  if platform.sysname == "Linux" and platform.machine == "x86_64" then
    target = "x86_64-linux-musl"
  elseif platform.sysname == "Linux" and platform.machine == "aarch64" then
    target = "aarch64-linux-musl"
  elseif platform.sysname == "Darwin" and platform.machine == "arm64" then
    target = "aarch64-macos"
  else
    error("unsupported host: " .. platform.sysname .. " " .. platform.machine)
  end
  local env: mut {string:string} = {}
  fill(env, caller_env)
  local uid = current.sys_getuid()
  local cache = fallback_value(env, "XDG_CACHE_HOME", (env["HOME"] or "") .. "/.cache") .. "/cosmic"
  local zig_global = fallback_value(env, "COSMIC_ZIG_GLOBAL_CACHE", cache .. "/zig-global")
  local seed = fallback_value(env, "COSMIC_ZIG_CACHE", cache .. "/zig-project")
  local git = assert(current.proc_find("git"))
  local cksum = assert(current.proc_find("cksum"))
  local sum = assert(current.child_run({ cksum }, { timeout_ns = Child.FOREVER, input = root, stdout = "capture", stderr = "capture" }))
  successful(sum, "cksum")
  local key = assert((sum.stdout or ""):match("^(%d+) %d+\n$"), "cksum returned an invalid checksum")
  local credentials: Child.Credentials? = nil
  local user = ""
  if uid == 0 then
    user = dropped_user(env)
    local account, why = current.proc_user(user)
    local reason = why
    if reason == "" then reason = "no user " .. user end
    reason = reason .. "; set COSMIC_CI_LOCAL_USER"
    assert(account ~= nil, reason)
    assert(account.uid ~= 0 and account.gid ~= 0, "COSMIC_CI_LOCAL_USER must have nonzero user and group IDs")
    -- Refused now, as the build takes minutes to reach the tests that would fail.
    for _, id in ipairs({ account.uid, account.gid }) do
      assert(id ~= 65534 and id ~= 65535, user .. " has the id " .. tostring(id) .. ", an overflow id, " ..
          "which a sandbox refuses for its user, so the suite's sandbox tests fail; set COSMIC_CI_LOCAL_USER to another user, " ..
          "such as daemon")
    end
    credentials = { user = account.uid, group = account.gid }
  end
  local base = fallback_value(env, "TMPDIR", "/tmp") .. "/cosmic-ci-local-" .. tostring(uid)
  local state = env["COSMIC_CI_LOCAL"]
  if state == nil or state == "" then
    owned_root(base)
    -- Made first and checked after, so a directory another user makes in
    -- between is still the one checked.
    local made, why, errno = sys.mkdir(base, 0x1c0)
    assert(made or errno == sys.EEXIST, base .. ": " .. tostring(why))
    private_base(base, uid)
    base = resolved(base)
    state = base .. "/" .. key
    remove_abandoned(base, key)
    local recorded, unrecorded = Fs.write(base .. "/" .. key .. ".source", root .. "\n", 0x180)
    if not recorded then
      say("could not record this checkout beside its state: " .. tostring(unrecorded))
    end
  end
  assert(state:sub(1, 1) == "/", "COSMIC_CI_LOCAL must be absolute")
  owned_root(state)
  state = resolved(state)
  assert(state ~= "/" and not Fs.within(state, root) and not Fs.within(root, state),
    "state must be outside and not contain the checkout")
  local candidate, project = state .. "/candidate", state .. "/ci"
  -- The candidates' own project cache, which each leaves for the next. zig keys what it compiles by the paths of its
  -- cache and its sources, and both stay the same from candidate to candidate.
  local zig_kept = state .. "/zig-build"
  -- There while a candidate boots on it, and after a boot that did not end well ([`ci.orchestration`]'s `boot`).
  local zig_unfinished = zig_kept .. ".unfinished"

  -- A dropped user cannot execute root's private cached core (0500).
  -- Grant one nonwritable copy for this run without changing that cache.
  -- Its retained descriptor must name the executing copy: startup checks
  -- both its digest against the artifact and its physical inode.
  -- Declared before any [`Opened`] of `execute`, so that it closes after them: the directory goes last.
  local runtime <close>: Runtime = { path = "", fd = -1 }
  local core_slot: integer? = nil
  if credentials then
    runtime.path = assert(current.sys_mkdtemp("/tmp/cosmic-local-runtime.XXXXXX"))
    local source <close>: Opened = { fd = -1 }
    local from: integer
    if relaunch.env["COSMIC_PORTABLE_CORE_FD"] then
      core_slot = assert(math.tointeger(tonumber(relaunch.env["COSMIC_PORTABLE_CORE_FD"])))
      from = assert(relaunch.fds[core_slot], "relaunch names no core descriptor")
    else
      local core_path = assert(relaunch.argv[1], "relaunch names no program")
      source.fd = assert(open_read(core_path))
      from = source.fd
    end
    local native = runtime.path .. "/core"
    local output <close>: Opened = { fd = assert(sys.open(native, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, 0x180)) }
    local offset = 0
    while true do
      local bytes = assert(current.sys_pread(from, 65536, offset))
      if #bytes == 0 then break end
      assert(current.fs_put(output.fd, bytes))
      offset = offset + #bytes
    end
    assert(Fs.chmod(native, 0x16d))
    assert(output:close())
    local _, _ = source:close()
    runtime.fd = assert(open_read(native))
    -- Nor can it reach root's build directory, its user's alone (0700):
    -- it runs a copy of the tool beside the core.
    local tool = runtime.path .. "/cosmic"
    assert(Fs.write(tool, assert(current.fs_read(cosmic)), 0x1ed))
    cosmic = tool
    assert(Fs.chmod(runtime.path, 0x1c9))
  end
  local function driven(tail: {string}, values?: {string:string}, input?: string, timeout_ns?: integer): Child.Result
    local command, child_env, command_fds = Proc.relaunch_command(tail, values or env, nil, false)
    if command == nil then error(tostring(child_env)) end
    local words: mut {string} = { table.unpack(command) }
    local fds: mut {integer:integer | string} = {}
    for destination, given in pairs(command_fds) do
      fds[destination] = given
    end
    -- The user the driver runs as reaches the copy of the core, not the one this process runs.
    if runtime.fd >= 0 then
      words[1] = runtime.path .. "/core"
      if core_slot ~= nil then fds[core_slot] = runtime.fd end
    end
    local answer, why = current.child_run(words, { cwd = "/", env = child_env, fds = fds,
      credentials = credentials, input = input, stdout = "capture", stderr = "capture", timeout_ns = timeout_ns or Child.FOREVER })
    return (assert(answer, why))
  end
  local function probe(code: string, values?: {string:string}, input?: string): Child.Result
    return driven({ "-e", code }, values, input)
  end
  local function privileged(words: {string}, options?: Child.Options): Child.Result
    local answer, why = current.child_run(words, options)
    return (assert(answer, why))
  end
  local chown: string? = nil
  if credentials then
    chown = assert(current.proc_find("chown"))
    successful(probe("local s = require('cosmic.sys') assert(s.getuid() == " ..
        tostring(credentials.user) .. " and s.getgid() == " .. tostring(credentials.group) ..
        " and #assert(s.getgroups()) == 0)"), "credential preflight")
    say("running as root; the driver runs as " .. user .. " (uid " .. tostring(credentials.user) .. ")")
  end
  local function reown(path: string, recursive: boolean)
    owned_root(path)
    if credentials then
      if recursive then
        successful(privileged({ assert(chown), "-h", "-R", "-P",
          tostring(credentials.user) .. ":" .. tostring(credentials.group), path }), "chown")
      else
        assert(sys.chown(path, assert(credentials.user), assert(credentials.group)))
      end
    end
  end
  assert(Fs.mkdirs(state))
  local running_path = state .. "/running"
  local boot, now_s = boot_id(), Clock.now_ns() // Clock.seconds(1)
  local own_pid = sys.getpid()
  local last_record = read_record(running_path)
  -- Another run may be building on what this one would clear.
  local shared_state = false
  if last_record ~= nil then
    local said = Local.unended(last_record, boot, now_s, function(pid: integer): Local.Liveness
      if pid == own_pid then return "unknown" end
      local alive, _, errno = sys.kill(pid, 0)
      shared_state = alive or errno ~= sys.ESRCH
      if alive then return "alive" end
      return if errno == sys.ESRCH then "gone" else "unknown" end
    end)
    if said ~= "" then say(said) end
  end
  -- Whatever stands there goes first, a link or a FIFO included, which a write would refuse to replace.
  local _, _ = Fs.remove(running_path)
  assert(Fs.write(running_path, "run-local\npid " .. tostring(own_pid) .. "\nstarted " .. tostring(now_s) ..
      "\nboot " .. boot .. "\nphases " .. table.concat(argv, " ") .. "\n", 0x180))
  local _running <close>: Running = { path = running_path, pid = own_pid }
  if credentials then
    if env["COSMIC_CI_LOCAL"] == nil or env["COSMIC_CI_LOCAL"] == "" then
      assert(Fs.chmod(base, 0x1ed))
    end
    if assert(Fs.stat(state)).uid ~= credentials.user then reown(state, true) end
  end
  owned_root(zig_kept)
  -- A boot that failed or was cut off may have been failed by its cache, and one past its limit only grows: a new
  -- candidate, which a named phase does not make, starts another from the seed. Its driver's user removes it.
  local builds = #argv == 0
  for _, phase in ipairs(argv) do
    builds = builds or makes_candidate(phase)
  end
  if builds and not shared_state and present(zig_kept) and
      (present(zig_unfinished) or tree_bytes(zig_kept) > zig_kept_limit) then
    say("removing the candidates' zig cache " .. zig_kept .. ": " ..
        (if present(zig_unfinished) then "the last boot on it did not end well" else "it is past its limit" end))
    -- Marked first, so that a removal cut off is made again, and what it left is not built on.
    successful(probe("local F = require('cosmic.fs') assert(F.write(" .. string.format("%q", zig_unfinished) ..
        ", '')) assert(F.remove_tree(" .. string.format("%q", zig_kept) ..
        ")) assert(F.remove_tree(" .. string.format("%q", zig_unfinished) .. "))"), "zig cache removal")
  end
  -- Only the start of that cache ([`ci.orchestration`]'s `boot`) reads the seed, and its copy below.
  if present(zig_kept .. "/zig-cache") then
    seed = ""
    assert(Fs.remove_tree(state .. "/zig-seed"))
  end
  if credentials then
    for _, path in ipairs({ state .. "/home", state .. "/tmp" }) do
      owned_root(path)
      assert(Fs.mkdirs(path))
      reown(path, false)
    end
    env["HOME"], env["TMPDIR"] = state .. "/home", state .. "/tmp"
    for _, name in ipairs({ "SSL_CERT_FILE", "CURL_CA_BUNDLE", "GIT_SSL_CAINFO" }) do
      local path = env[name]
      if path ~= nil and path ~= "" and present(path) then
        local readable = probe("assert(require('cosmic.fs').open_read(" .. string.format("%q", path) .. "))")
        if not readable.ok then
          local ca = state .. "/ca"
          owned_root(ca)
          assert(Fs.mkdirs(ca))
          assert(Fs.chmod(ca, 0x1ed))
          local to = ca .. "/" .. name .. ".pem"
          assert(Fs.write(to, assert(current.fs_read(path)), 0x1a4))
          assert(Fs.chmod(to, 0x1a4))
          env[name] = to
        end
      end
    end
    local count = env["GIT_CONFIG_COUNT"] or "0"
    assert(count:match("^%d+$"), "invalid GIT_CONFIG_COUNT")
    local n = math.tointeger(tonumber(count))
    assert(n ~= nil and n >= 0 and n < math.maxinteger, "invalid GIT_CONFIG_COUNT")
    env["GIT_CONFIG_COUNT"] = tostring(n + 1)
    env["GIT_CONFIG_KEY_" .. tostring(n)] = "safe.directory"
    env["GIT_CONFIG_VALUE_" .. tostring(n)] = candidate
    successful(probe("local s = require('cosmic.sys') assert(s.access(" .. string.format("%q", state) ..
        ", s.W_OK)) assert(s.access(" .. string.format("%q", cosmic) .. ", s.X_OK)) assert(s.access(" ..
        string.format("%q", root .. "/ci/driver.tl") .. ", s.R_OK))", env), "driver access")
    if seed ~= "" and present(seed) and not probe("local s = require('cosmic.sys') assert(s.access(" ..
          string.format("%q", seed) .. ", s.R_OK | s.X_OK))", env).ok then
      -- Root reads the seed where the driver's user cannot (a private home
      -- directory), so hand that user a copy; without one the candidate
      -- builds cold, minutes slower.
      local copy = state .. "/zig-seed"
      say(user .. " cannot read " .. seed .. "; copying it to " .. copy)
      local ok, why = pcall(function()
        assert(Fs.remove_tree(copy))
        assert(Fs.copy_tree(resolved(seed), copy))
        reown(copy, true)
      end)
      if ok then
        seed = copy
      else
        say("could not copy the seed (" .. tostring(why) .. "); the candidate builds without it")
        local _, _ = Fs.remove_tree(copy)
        seed = ""
      end
    end
    local named_state = env["COSMIC_CI_LOCAL"]
    if named_state ~= nil and named_state ~= "" then
      zig_global = state .. "/zig-global"
    else
      zig_global = base .. "/zig-global-" .. tostring(credentials.user)
    end
    owned_root(zig_global)
    assert(Fs.mkdirs(zig_global))
    if assert(Fs.stat(zig_global)).uid ~= credentials.user then reown(zig_global, true) end
  end

  -- A compile is keyed by content, so those of this checkout's own builds stand in a candidate. Says why there is no
  -- copy, which costs time alone and does not end the run. The driver's user alone writes in the state's cache, as a
  -- link of its making there would lead root elsewhere.
  local function take_compiles(from: string, to: string): string
    local there, unseen = Fs.status(from)
    if there == nil then return tostring(unseen) end
    local kept, hidden = Fs.status(to)
    if kept == nil then return tostring(hidden) end
    if not there.exists or kept.exists then return "" end
    local readable = from
    if credentials then
      local changeable = not_roots_alone(from)
      if changeable ~= "" then return changeable end
      readable = runtime.path .. "/compiles.db"
      local db, unopened = Sqlite.open(from)
      if db == nil then return tostring(unopened) end
      -- A child's run ends at a signal caught while it runs, and this copy, made here, is no child.
      local held <close> = assert(current.signal_guard())
      local copied, uncopied = db:snapshot(readable)
      local _, _ = db:close()
      local signal = held:cancelled()
      if signal ~= 0 then error("cancelled by signal " .. tostring(signal), 0) end
      if not copied then return tostring(uncopied) end
      local given, ungiven = sys.chown(readable, assert(credentials.user), assert(credentials.group))
      if not given then return tostring(ungiven) end
    end
    local placed = probe(string.format("local from, to = %q, %q local F = require('cosmic.fs') " ..
        "assert(F.mkdirs(F.dirname(to), 448)) local db = assert(require('cosmic.sqlite').open(from)) " ..
        "assert(db:snapshot(to))", readable, to))
    if credentials then
      local _, _ = Fs.remove(readable)
    end
    return if placed.ok then "" else placed.stderr or "" end
  end
  if builds and env["COSMIC_BUILD_CACHE"] == nil then
    local from = cache .. "/build/cache.db"
    local why = take_compiles(from, state .. "/cache/cosmic/build/cache.db")
    if why ~= "" then say("could not copy " .. from .. ": " .. why) end
  end

  -- The phase project belongs to the driver, which runs on the
  -- checkout's own tool from a copy of ci/ at the project's ci/ (laid
  -- out as CI stages it for the pinned release,
  -- .github/scripts/cosmic-driver.sh) and builds it in a build directory
  -- under the phases' XDG_CACHE_HOME, kept from run to run. Refresh every
  -- entry of the project, even on named-phase reruns; an o/ in ci/, where
  -- a driver older than the pinned one built it, is no input and is not copied.
  owned_root(project)
  assert(Fs.mkdirs(project))
  reown(project, false)
  successful(probe("local F = require('cosmic.fs') local p = " .. string.format("%q", project) ..
      " local old = assert(F.list(p)) for _, n in ipairs(old) do assert(F.remove_tree(p .. '/' .. n)) end " ..
      "local s = " .. string.format("%q", root .. "/ci") ..
      " local names = assert(F.list(s)) assert(F.mkdirs(p .. '/ci')) " ..
      "for _, n in ipairs(names) do if n ~= 'o' then assert(F.copy_tree(s .. '/' .. n, p .. '/ci/' .. n)) end end", env),
    "CI copy")
  local phases: mut {string} = {}
  for _, word in ipairs(argv) do
    phases[#phases + 1] = word
  end
  if #phases == 0 then
    phases = { "build", "local-boundary", "darwin-suite", "sandbox", "assemble",
      "fixtures", "portable", "portable-boundary" }
  end
  local function git_run(words: {string}, values?: {string:string}, input?: string): string
    local args = { git, "-C", root }
    for _, word in ipairs(words) do
      args[#args + 1] = word
    end
    local environment = values or caller_env
    local result = privileged(args, { timeout_ns = Child.FOREVER, env = environment, input = input, stdout = "capture", stderr = "capture" })
    successful(result, "git")
    return ((result.stdout or ""):gsub("\n$", ""))
  end
  -- What every phase's driver is given.
  local driver_env: mut {string:string} = {}
  fill(driver_env, env)
  driver_env["GITHUB_WORKSPACE"], driver_env["RUNNER_TEMP"] = candidate, state .. "/runner"
  driver_env["GITHUB_RUN_ID"], driver_env["GITHUB_RUN_ATTEMPT"], driver_env["COSMIC_WORKER"] = "local", "1", "local"
  -- `cosmic check` then checks as it does on CI: every file, on the exact core.
  driver_env["COSMIC_CORE_SALT"] = "bytes"
  driver_env["TARGET"], driver_env["XDG_CACHE_HOME"] = target, state .. "/cache"
  driver_env["COSMIC_ZIG_CACHE_FROM"], driver_env["COSMIC_ZIG_GLOBAL_CACHE"] = seed, zig_global
  driver_env["COSMIC_ZIG_CACHE_SEED"] = zig_kept
  -- The caller's is the seed, never what a candidate builds in.
  driver_env["COSMIC_ZIG_CACHE"] = ""
  -- What a run of this checkout reached stands for the next, as main's verdicts stand for a pull request's run: a test
  -- is keyed by what it declares, and runs again where any of it moved. Where no worker can be sandboxed nothing holds
  -- a test to that, as CI's Linux legs hold it for the macOS one, so there every test runs. A caller's values are kept:
  -- COSMIC_CI_EVENT= (empty) stands on nothing and runs every test.
  for name, value in pairs({ COSMIC_CI_EVENT = "local", COSMIC_CI_DECLARED_KEYS = "1",
      COSMIC_TEST_NO_SHARED = "unsandboxed",
      COSMIC_VERDICT_CACHE = state .. "/cache/verdicts/verdicts.db" }) do
    if env[name] == nil then driver_env[name] = value end
  end
  -- Gating CI skips the fixed-point regression, its slowest fixture (ci.yml's
  -- COSMIC_CI_FIXED_POINT). On a small host its compiles also outlast the per-test
  -- bound. A caller's value, even "", is kept: any value but "skip" runs it.
  if env["COSMIC_CI_FIXED_POINT"] == nil then driver_env["COSMIC_CI_FIXED_POINT"] = "skip" end
  for _, phase in ipairs(phases) do
    assert(phase:match("^[%w_-]+$"), "invalid phase: " .. phase)
    if makes_candidate(phase) then
      local index_dir = assert(current.sys_mkdtemp(fallback_value(caller_env, "TMPDIR", "/tmp") .. "/cosmic-ci-local-index.XXXXXX"))
      local taken: Snapshot = { commit = "" }
      local worked, raised = pcall(function()
        local values: mut {string:string} = {}
        fill(values, caller_env)
        local index_file = index_dir .. "/index"
        values["GIT_INDEX_FILE"] = index_file
        -- Keep the caller's tracked set, including force-added ignored files.
        -- A blank index would silently drop them when add applies ignores.
        local original = git_run({ "rev-parse", "--git-path", "index" })
        if original:sub(1, 1) ~= "/" then original = root .. "/" .. original end
        if present(original) then
          assert(Fs.write(index_file, assert(current.fs_read(original)), 0x180))
        end
        git_run({ "add", "-A" }, values)
        local tree = git_run({ "write-tree" }, values)
        taken.commit = git_run({ "commit-tree", tree, "-p", "HEAD" }, nil, "ci/run-local snapshot\n")
      end)
      local removed, why = Fs.remove_tree(index_dir)
      if not worked then error(raised) end
      assert(removed, tostring(why))
      local snapshot = taken.commit
      owned_root(candidate)
      if present(candidate) then
        local removed_worktree = privileged({ git, "-C", root, "worktree", "remove", "--force", candidate },
          { timeout_ns = Child.FOREVER, stdout = "null", stderr = "null" })
        if not removed_worktree.ok then assert(Fs.remove_tree(candidate)) end
      end
      -- Always: a run stopped before it removed its worktree, or a candidate removed by hand, leaves one git
      -- still names, at whose path `worktree add` refuses to add another.
      git_run({ "worktree", "prune" })
      assert(Fs.remove_tree(state .. "/runner"))
      git_run({ "worktree", "add", "--quiet", "--detach", candidate, snapshot })
      reown(candidate, true)
      -- The candidate is a fresh checkout at the path the last one had, so
      -- the driver names it the build directory the last one built in,
      -- outside the worktree and kept with the phases' cache: a build.db
      -- there is the last candidate's, which the build phase refuses
      -- ("build requires fresh working database"). It goes with the
      -- worktree it was built from. The candidate's own resolver names
      -- it, under the driver's environment and user but on the pinned
      -- library, which names a build directory as the tree's does
      -- (internal/build/paths.tl runs standalone on it for bin/cosmic too). A
      -- candidate whose old build could not be cleared is removed, so no
      -- named phase runs it on that build.
      local cleared, clear_trouble = pcall(function()
        local named_build = driven({ "--standalone", candidate .. "/internal/build/paths.tl", candidate }, driver_env, nil,
          Clock.seconds(30))
        successful(named_build, "candidate build directory")
        local candidate_build = assert((named_build.stdout or ""):match("^(/[^\n]+)\n$"),
          "candidate build directory resolver did not print one absolute path")
        for _, kept in ipairs({ root, state, candidate, build_directory }) do
          assert(not Fs.within(kept, candidate_build),
            "the candidate's build directory " .. candidate_build .. " holds " .. kept)
        end
        assert(not Fs.within(candidate_build, root), "the candidate's build directory is inside the checkout")
        successful(probe("assert(require('cosmic.fs').remove_tree(" .. string.format("%q", candidate_build) .. "))",
          driver_env), "candidate build directory removal")
      end)
      if not cleared then
        local dropped = privileged({ git, "-C", root, "worktree", "remove", "--force", candidate },
          { timeout_ns = Child.FOREVER, stdout = "null", stderr = "null" })
        if not dropped.ok then
          local _, _ = Fs.remove_tree(candidate)
        end
        error(clear_trouble)
      end
      say("candidate " .. snapshot .. " at " .. candidate)
    end
    assert(present(candidate), "no candidate; run the build or boot phase first")
    owned_root(state .. "/runner")
    owned_root(state .. "/logs")
    owned_root(zig_kept)
    successful(probe("local F = require('cosmic.fs') assert(F.mkdirs(" ..
        string.format("%q", state .. "/runner") .. ")) assert(F.mkdirs(" ..
        string.format("%q", state .. "/logs") .. ")) assert(F.mkdirs(" ..
        string.format("%q", zig_kept) .. "))", env), "phase directories")
    local path = state .. "/logs/" .. phase .. ".log"
    local fd, open_why = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_NOFOLLOW, 0x1a4)
    local log <close>: Opened = { fd = assert(fd, path .. ": " .. tostring(open_why)) }
    local start = Clock.monotonic_ns()
    local result, why = current.child_run({ cosmic, "ci/driver.tl", "platform", phase, "success" },
      { timeout_ns = Child.FOREVER, cwd = project, env = driver_env, credentials = credentials, stdout = log.fd, stderr = log.fd })
    local closed, close_why = log:close()
    assert(result, why)
    assert(closed, close_why)
    local status = Child.shell_status(result)
    say(phase .. ": status " .. tostring(status) .. ", " ..
        tostring((Clock.monotonic_ns() - start) // Clock.seconds(1)) .. " s, log " .. path)
    if status ~= 0 then
      -- Diagnostics must not replace the phase status, or retain an entire
      -- internal/build/fuzzer log in memory. Stop at an overlong line as well.
      local opened, read_why = open_read(path)
      if opened then
        local reading <close>: Opened = { fd = opened }
        local reader = Stream.lines(Stream.from_fd(opened), 65536)
        local lines = 0
        -- `each`, which returns alike on the pinned release and this
        -- tree, whose reads end differently.
        for line in reader:each() do
          -- A complaint names the trouble; a failing test says FAIL.
          if line:match("^FAIL") ~= nil or line:find(" FAIL", 1, true) ~= nil or line:match("^cosmic: ") ~= nil or
              line:find("timed out", 1, true) ~= nil or line:find("error", 1, true) ~= nil then
            local _, _ = current.fs_put(Fs.stderr, line .. "\n")
            lines = lines + 1
            if lines >= 20 then break end
          end
        end
        -- The pinned release answers "" for none, and this tree nil.
        local stopped = tostring(reader:failure())
        if stopped ~= "" and stopped ~= "nil" then
          say("log diagnostics stopped: " .. stopped)
        end
        local _, _ = reading:close()
      else
        say("cannot read phase log: " .. tostring(read_why))
      end
      return status
    end
  end
  return 0
end

--- Why the named `phases` would stop part way, or "": a phase that runs the native suite (`build`, `local-suite`)
--- leaves a snapshot whose boundary `local-boundary` checks, and a later `assemble` or `format` stops at once
--- without it (ci/orchestration.tl's `format_check`). Refused before anything runs: the build takes minutes.
--- Only this order is checked; a phase that needs the products of an earlier run's phase fails as it runs.
-- TODO: check the other orders a named run can get wrong before it starts (`portable-boundary` after
-- `portable`, `portable` and `fixtures` after `assemble`), and an `assemble` alone whose last run left a
-- suite's snapshot with no boundary, from one table of what each phase needs.
function Local.missing_phase(phases: {string}): string
  local suite: string? = nil
  for _, phase in ipairs(phases) do
    if phase == "build" or phase == "local-suite" then
      suite = phase
    elseif phase == "local-boundary" or phase == "boot" then
      -- A fresh candidate holds no suite's snapshot.
      suite = nil
    elseif (phase == "assemble" or phase == "format") and suite ~= nil then
      return "phases: " .. phase .. " after " .. suite .. " needs local-boundary after " .. suite .. " and before " ..
        phase .. ", which checks the snapshot " .. suite .. " leaves: name it, as in `ci/run-local build " ..
        "local-boundary assemble`"
    end
  end
  return ""
end

--- @param argv the phases to run
--- @param program this script's own path
function Local.run(argv: {string}, program: string): integer
  local ended: Ended = { status = 0 }
  do
    -- Keep cancellation caught until private-index/log cleanup completes.
    local _guard <close> = assert(current.signal_guard())
    local ok, answer = pcall(function()
      ended.status = execute(argv, program)
    end)
    if not ok then
      say(tostring(answer))
      ended.status = 2
    end
  end
  -- The last line, once a signal caught while it ran has been passed on: a log without it is of a run cut off.
  say("exit " .. tostring(ended.status))
  return ended.status
end

--- The entry point: [`Local.run`] with this script's path, Lua's `arg[0]`.
function Local.main(argv: {string}): integer
  return Local.run(argv, (assert(arg[0], "run_local: no script path")))
end

return Local
