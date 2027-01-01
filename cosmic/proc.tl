--- The running process itself: its pid, user, exit and exec, a program found on PATH, and whether a stream is a terminal.

local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Measured = require("internal.cosmic.measured")
local Mounts = require("internal.cosmic.mounts")
local sys = require("cosmic.sys")

-- `relaunch` lives in the raw process table under the reserved `internal.cosmic.` namespace. See cosmic/store.tl for
-- why.
local type raw_process = require("internal.cosmic.process")

local raw = require("internal.cosmic.process")
local source_run = require("internal.cosmic.source_run")
local Wasm = require("internal.cosmic.wasm")

local record Proc
  --- A named account's numeric user and primary group identifiers, and its home.
  type User = raw_process.User

  --- The message of [`Proc.user`]'s failure for a name no account has.
  NO_ACCOUNT: string

  --- The message of [`Proc.relaunch`]'s failure for a native start: a core run with no artifact, database, or host
  --- program to start again.
  NO_ARTIFACT: string

  --- What [`Proc.exec`] reads.
  record ExecOptions
    --- The program's whole environment, by name: it replaces this
    --- process's rather than adding to it. Nil inherits this process's.
    env: {string:string}
    --- Descriptors the program gets, by the number it sees them as (0 to 255): each a descriptor of this process. Every
    --- other descriptor above 2 is closed in the program. Without `fds`, it has all that this process has open and not
    --- closed on exec. WebAssembly has no such exec: it fails with ENOSYS.
    fds?: {integer:integer}
  end

  --- How to start this same program again: the executable and the
  --- arguments that must lead its command line, the environment entries
  --- to add, and the descriptors to hand the child (see
  --- [`Child.Options.fds`]).
  record Relaunch
    --- The executable and the arguments that lead the command line.
    argv: {string}
    --- Entries to add to the child's environment.
    env: {string:string}
    --- Descriptors to hand the child, as [`Child.Options.fds`] takes them.
    fds: {integer:integer}
    --- The working directory this process started in, for the child's
    --- [`Child.Options.cwd`]; nil where it could not be read then.
    cwd?: string
    --- Under a source run (`cosmic <file.tl>`), the file's absolute path. Nil in any other process: a built program,
    --- `-e`, `--standalone`, or a test. Because `argv` starts cosmic itself, a child given `argv` and its own
    --- arguments runs a cosmic verb. A child given `argv`, `script`, its own arguments, and `cwd` runs this program
    --- again (see [`Proc.relaunch`]).
    script?: string
    --- The artifact this process runs (`argv` is its core, `--artifact`
    --- and this path); nil for any other start.
    artifact?: string
    --- The database this core runs against (`argv` is the core,
    --- `--database` and this path); nil for any other start.
    database?: string
  end
end

-- The descriptors a relaunched child sees its artifact and core as:
-- high, so they stay clear of any a caller hands it.
local ARTIFACT_FD <const> = 254
local CORE_FD <const> = 255
-- The descriptor a relaunched core on a database sees that database as,
-- and the variable that names it (core/startup.h).
local DATABASE_FD <const> = 253
local DATABASE_FD_NAME <const> = "COSMIC_PORTABLE_DATABASE_FD"

local record Cached
  mut relaunch?: Proc.Relaunch
end

local cached: Cached = {}

Proc.NO_ACCOUNT = "no such account"
Proc.NO_ARTIFACT = "this process has no artifact to start again"

--- Ends the process with a status. This is the explicit replacement for
--- os.exit; it does not run finalizers and does not return.
function Proc.exit(status: integer): never
  local flush = Measured.flush
  if flush ~= nil then flush() end
  sys.exit(status)
end

--- The process's own identifier: `getpid`, or the shell's `$$`.
function Proc.pid(): integer
  return sys.getpid()
end

--- Returns true when no process `pid` runs (`kill(pid, 0)` fails with `ESRCH`). A process this one may not signal
--- (`EPERM`) still runs, so it is not gone. A pid the system reused for another process is not gone either. Returns
--- nil and a [`Failure`] when the system does not say.
function Proc.gone(pid: integer): (boolean) | (nil, Failure)
  local alive, _, errno = sys.kill(pid, 0)
  if alive or errno == sys.EPERM then return false end
  if errno == sys.ESRCH then return true end
  return nil, Failure.system(errno)
end

--- Returns the logical path that directly relaunches this program. A portable program returns its artifact path
--- rather than the private cached native core. Returns nil and a [`Failure`] when the path cannot be read.
function Proc.executable(): (string) | (nil, Failure)
  local path, trouble = sys.executable()
  if path == nil then
    return nil, Failure.new(trouble)
  end
  return path
end

--- Looks up the account `name` and returns its uid, primary gid and home. Returns nil and a [`Failure`] of kind
--- "other" with message [`Proc.NO_ACCOUNT`] when no account has that name, or of kind "system" with the lookup's
--- errno when the lookup fails. Empty names and NUL bytes raise. The lookup consults the host's account service in
--- the calling process, so resolve names before entering a sandbox or starting a child. The caller buffer grows up to
--- 1 MiB. That limits neither libc's own allocation nor the time a directory service may take.
function Proc.user(name: string): (Proc.User) | (nil, Failure)
  local user, _, errno = raw.user(name)
  if user ~= nil then return user end
  if errno == 0 then return nil, Failure.new(Proc.NO_ACCOUNT, name) end
  return nil, Failure.system(errno, name)
end

--- Returns how many processors this process may run on, at least one. On Linux, this is its CPU affinity (what
--- `nproc` prints, so a run under `taskset -c 0,1` or in a container's cpuset counts two). Elsewhere, it is the
--- online processors. This is the natural bound on how many children to run at once for CPU-bound work.
function Proc.cpu_count(): integer
  return sys.cpu_count()
end

--- The start [`Proc.relaunch`] returns, before a source run's script is
--- added to it.
local function started(): (Proc.Relaunch) | (nil, Failure)
  local found, _, errno = raw.relaunch(ARTIFACT_FD, CORE_FD)
  if found == nil then
    if errno == sys.ENOSYS then return nil, Failure.system(errno, nil, Proc.NO_ARTIFACT) end
    return nil, Failure.system(errno)
  end
  local database = found.database
  if database ~= nil then
    -- The descriptor this core reads its database through, which it
    -- checked: the child reads that file and never opens the path again.
    local held = found.database_fd
    if held == nil then
      return { argv = { found.path, "--database", database }, env = {}, fds = {}, cwd = found.cwd, database = database }
    end
    return { argv = { found.path, "--database", database }, env = { [DATABASE_FD_NAME] = tostring(DATABASE_FD) },
      fds = { [DATABASE_FD] = held }, cwd = found.cwd, database = database }
  end
  if found.host == true then
    return { argv = { found.path }, env = {}, fds = {}, cwd = found.cwd }
  end
  -- One core descriptor serves every relaunch; it is closed on exec, so
  -- nothing but a child it is handed to ever inherits it.
  local artifact = assert(found.artifact)
  return {
    argv = { found.path, "--artifact", artifact },
    env = assert(found.environment),
    fds = { [ARTIFACT_FD] = assert(found.artifact_fd), [CORE_FD] = assert(found.core_fd) },
    cwd = found.cwd,
    artifact = artifact,
  }
end

--- Returns how to start exactly this program again: the same native core, artifact, and database this process runs,
--- executed directly. The child gets the private startup contract its launcher would give it, so it skips the
--- launcher and cannot land on another core. A checked build relaunches as a checked build. A host program runs again
--- as it is: `argv` holds only its path, and `env` and `fds` are empty. A core run against a database
--- (`core --database <path>`) starts again on that database. Its `argv` holds the core, `--database`, and the
--- database's absolute path. Its `fds` hands the child the descriptor this process reads that database through, and
--- `env` names it, so the child stays on the file this process checked and never opens the path again. Append the
--- child's own arguments to `argv`, add `env` to its environment, and pass `fds` to [`Child.start`].
--- [`Proc.relaunch_command`] does all of that. Returns nil and a [`Failure`] when this process cannot start again.
--- Errno `ENOSYS` with message [`Proc.NO_ARTIFACT`] marks a native start (a core run with no artifact), which a
--- caller may treat as absent. Any other errno means the executable or core cannot be reopened, which is a defect.
---
--- Under a source run (`cosmic <file.tl>`), the program is cosmic: `argv` starts cosmic, as a script that drives
--- cosmic's verbs needs, and `script` names the file. To run the script again, put `script` after `argv` and before
--- the child's own arguments, and start the child in `cwd`. A file run finds its modules in the working directory
--- when that directory is not `/` and holds the file, or in the file's own directory otherwise. A child started
--- elsewhere may not find the project's modules. Each such child checks and runs the source as it is when the child
--- starts.
function Proc.relaunch(): (Proc.Relaunch) | (nil, Failure)
  local relaunch = cached.relaunch
  if relaunch == nil then
    local found, trouble = started()
    if found == nil then return nil, trouble end
    relaunch = found
  end
  -- Read on each call: one the tool makes before it loads the file finds
  -- no script yet.
  local script = source_run.script
  if relaunch.script ~= script then
    relaunch = { argv = relaunch.argv, env = relaunch.env, fds = relaunch.fds, cwd = relaunch.cwd, script = script,
      artifact = relaunch.artifact, database = relaunch.database }
  end
  cached.relaunch = relaunch
  return relaunch
end

--- Returns the command line, environment, descriptors and directory that start this same program again with `words`
--- after it, past its launcher ([`Proc.relaunch`]). The command line is the relaunch's `argv`, then under a source
--- run its `script`, then `words`. When `script` is false, a source run's script is left out and the command starts
--- cosmic itself, whose verbs a script drives (otherwise a script starting this program for a verb would start
--- itself).
---
--- The environment is a copy of `env` with the relaunch's entries added. When `env` is nil, it copies this process's
--- full environment instead, because a child given no environment inherits it and nothing can be added to an
--- inherited environment. The descriptors are a copy of `fds` with the relaunch's descriptors added, as
--- [`Child.Options.fds`] takes them. Passing a number in `fds` that the relaunch uses for its artifact, core or
--- database raises. The directory is the relaunch's `cwd` when the script leads `words`, so the child runs the same
--- file in the same tree, and nil otherwise.
---
--- When `held` is true, the command is shaped for a start under a policy, which relaunches the program itself
--- ([`Child.start`]). The command line leads with [`Proc.executable`], the environment is nil, and the descriptors
--- are a copy of `fds` alone. Because the policy's `env` and `set_env` are the child's whole environment, passing
--- `env` with `held` true raises.
---
--- Returns nil and [`Proc.relaunch`]'s [`Failure`] when this program cannot start again. One such failure is
--- [`Proc.NO_ARTIFACT`]: a core with no artifact or database runs only a tree's `--boot`, so its path and `words`
--- would start no program. A caller that can do the work in this process does it here.
function Proc.relaunch_command(words: {string}, env?: {string:string}, fds?: {integer:integer | string},
                               script?: boolean, held?: boolean): ({string}, {string:string}?, {integer:integer | string}, string?) | (nil, Failure)
  if held == true and env ~= nil then
    error("proc: relaunch_command: env beside a policy: the policy's env and set_env are the " ..
        "child's whole environment", 2)
  end
  local relaunch, trouble = Proc.relaunch()
  if relaunch == nil then return nil, trouble end
  local argv: mut {string} = {}
  if held ~= true then
    for _, word in ipairs(relaunch.argv) do
      argv[#argv + 1] = word
    end
  else
    local executable, why = Proc.executable()
    if executable == nil then return nil, why end
    argv[1] = executable
  end
  local file = if script ~= false then relaunch.script else nil end
  if file ~= nil then
    argv[#argv + 1] = file
  end
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local cwd = if file ~= nil then relaunch.cwd else nil end
  local merged_fds: mut {integer:integer | string} = {}
  for number, fd in pairs(fds or {}) do
    merged_fds[number] = fd
  end
  if held == true then
    return argv, nil, merged_fds, cwd
  end
  local merged_env: mut {string:string} = {}
  for name, value in pairs(env or Env.all()) do
    merged_env[name] = value
  end
  for name, value in pairs(relaunch.env) do
    merged_env[name] = value
  end
  for number, fd in pairs(relaunch.fds) do
    if merged_fds[number] ~= nil then
      error("proc: relaunch_command: descriptor " .. tostring(number) ..
          " is used by the relaunch to pass the artifact, core or database", 2)
    end
    merged_fds[number] = fd
  end
  return argv, merged_env, merged_fds, cwd
end

-- The search list `find` uses when PATH is unset, as execvp does.
local DEFAULT_PATH <const> = "/bin:/usr/bin"

--- Returns the path where a shell's `which` or `command -v` finds `name`. When `name` holds a slash, it returns
--- `name` without checking that the file exists or can execute. Otherwise it returns the first executable regular
--- file in `path`, a colon-separated list that defaults to PATH (or /bin:/usr/bin when PATH is unset). Empty entries
--- search the working directory, and relative entries give relative results.
---
--- With no executable match, it returns nil and a system [`Failure`], as a shell's 127 and 126 tell apart: `EACCES`
--- for the first regular file this process cannot execute, or `ENOENT` for `name`. A directory or a path that cannot
--- be inspected is not a candidate. An empty name raises.
---
---     local git, why = Proc.find("git")
---     if git == nil and why.errno == sys.ENOENT then print("no git") end
function Proc.find(name: string, path?: string): (string) | (nil, Failure)
  if name == "" then
    error("proc: find's name is empty", 2)
  end
  if name:find("/", 1, true) ~= nil then
    return name
  end
  local search = path or Env.read("PATH") or DEFAULT_PATH
  local unrunnable: string? = nil
  for dir in (search .. ":"):gmatch("([^:]*):") do
    local candidate = (if dir == "" then "." else dir end) .. "/" .. name
    local st, _ = sys.stat(candidate)
    if st ~= nil and st.kind == "file" then
      -- Asked of this process, as execvp asks: an execute bit only
      -- others hold is no use to it.
      local runnable, _ = sys.access(candidate, sys.X_OK)
      if runnable then
        return candidate
      end
      unrunnable = unrunnable or candidate
    end
  end
  if unrunnable ~= nil then
    return nil, Failure.system(sys.EACCES, unrunnable)
  end
  return nil, Failure.system(sys.ENOENT, name)
end

--- Whether a stream is a terminal: `isatty`, or the shell's `test -t`.
function Proc.tty(fd: integer): boolean
  return sys.isatty(fd)
end

--- The terminals that read the kitty graphics protocol, by the TERM_PROGRAM they set. "cosmic" is the terminal of
--- cosmic's own desktop in a browser.
local DRAWS <const>: {string: boolean} = { ghostty = true, WezTerm = true, ["iTerm.app"] = true, WarpTerminal = true,
  cosmic = true }

--- Returns whether a stream is a terminal that draws pictures (what [`Image.text`] makes): kitty, Ghostty, iTerm2,
--- WezTerm, Konsole, Warp or the terminal of cosmic's own desktop, as named by the environment. Returns false for any
--- other terminal, inside tmux, screen or Zellij, or when the terminal's name is absent, as over most ssh
--- connections.
function Proc.draws(fd: integer): boolean
  if not sys.isatty(fd) then return false end
  local term = Env.get("TERM") or ""
  if term == "dumb" or term:match("^tmux") ~= nil or term:match("^screen") ~= nil then
    return false
  end
  for _, within in ipairs({ "TMUX", "STY", "ZELLIJ" }) do
    if Env.get(within) ~= nil then return false end
  end
  if term == "xterm-kitty" or term == "xterm-ghostty" then return true end
  local program = Env.get("TERM_PROGRAM")
  -- Konsole names itself by this alone, and a terminal started from it inherits that.
  if program == nil then return Env.get("KONSOLE_VERSION") ~= nil end
  return DRAWS[program] == true
end

--- Whether to color what is printed to a stream: it is a terminal, not one that says it is `dumb`, and the person has not
--- set `NO_COLOR` (https://no-color.org).
function Proc.color(fd: integer): boolean
  return Proc.tty(fd) and (Env.get("NO_COLOR") or "") == "" and Env.get("TERM") ~= "dumb"
end

--- Copies `fd` to a descriptor that stays open after another program replaces this one. The copy gets number 10 or the
--- next that is free and not in `asked`, because a script names only descriptors of one digit. Returns nil and a Failure if
--- the copy fails.
local function passed_on(fd: integer, asked: {integer:integer}?): (integer) | (nil, Failure)
  local number = 10
  while true do
    local taken, _ = sys.fstat(number)
    if taken == nil and (asked == nil or asked[number] == nil) then break end
    number = number + 1
  end
  -- A descriptor closes when another program starts, unless dup2 made it.
  local made, why, errno = sys.dup2(fd, number)
  if not made then return nil, Failure.of_errno(errno, why) end
  return number
end

--- Returns a pipe that holds `keys`, the keys of the mounted volumes, and stays open for the next program
--- ([`passed_on`]). Returns nil and a Failure if it cannot be made.
local function keys_passed_on(keys: string, asked: {integer:integer}?): (integer) | (nil, Failure)
  local reader, trouble = Mounts.pipe_of(keys)
  if reader == nil then
    return nil, Failure.new("the keys of the mounted volumes: " .. trouble)
  end
  local kept, why = passed_on(reader, asked)
  local _, _ = sys.close(reader)
  if kept == nil then return nil, why end
  return kept
end

--- Has the host of the page or the app hold the next program of this process ([`Proc.exec`]) to the policy `text`, or to
--- none if it is "". Returns an errno, 0 if it does.
local function confined(text: string): integer
  local fd, _, errno = sys.open(Mounts.first("/dev/process/confine"), sys.O_RDWR, 0)
  if fd == nil then return errno end
  local wrote, _, write_errno = sys.write(fd, text)
  local answer, _, read_errno = sys.read(fd, 16)
  local _, _ = sys.close(fd)
  if wrote == nil then return write_errno end
  if answer == nil then return read_errno end
  return 0
end

--- Replaces this process with the program named by `argv[1]`, keeping the same process id. `argv` and `opts.env` work
--- as in [`Child.start`]: `argv[1]` is both the path and the program's own name, and `opts.env` is the whole
--- environment (defaulting to this process's own). No shell is involved, and no `PATH` is searched. Returns only when
--- it fails, with a [`Failure`] about the path. `opts.fds` gives the program descriptors by number.
---
--- The program has the mounted volumes ([`cosmic.volume`]) and the current directory, as one started by
--- [`Child.start`] has, but no file of a volume that is open here. A program stored in a volume runs from a copy. The
--- next start from a volume after that program ends removes the copy.
function Proc.exec(argv: {string}, opts?: Proc.ExecOptions): Failure
  local named = argv[1]
  if named == nil then error("proc: argv is empty", 2) end
  local path = named
  local environment = (if opts ~= nil then opts.env else nil end) or sys.environ()
  local asked = if opts ~= nil then opts.fds else nil end
  local mounted = Mounts.now
  -- What is open to be passed on: the pipe with the keys of the volumes, and the lock of the copy.
  local passed: mut {integer} = {}
  local copy: Mounts.Copied? = nil
  local before: string? = nil
  local reach: (function(programs: {string}): Mounts.Reach)? = nil
  local function undo()
    local back, made = before, copy
    if back ~= nil then local _, _ = sys.chdir(back) end
    local remove = if made ~= nil then made.remove else nil end
    if remove ~= nil then local _, _ = remove() end
    for _, fd in ipairs(passed) do
      local _, _ = sys.close(fd)
    end
  end
  if mounted ~= nil then
    local handed = mounted.handed()
    if handed.refused ~= nil then return Failure.new("exec: cwd: " .. handed.refused) end
    reach = handed.reach
    local told = ""
    if handed.keys ~= nil then
      local kept, why = keys_passed_on(handed.keys, asked)
      if kept == nil then return why end
      passed[1] = kept
      told = Mounts.told(kept) or ""
    end
    local given: mut {string: string} = {}
    for name, value in pairs(environment) do
      given[name] = value
    end
    given[Mounts.VARIABLE] = told .. ";" .. handed.text
    environment = given
    local copied, why, code = mounted.program(path)
    if copied ~= nil then
      copy, path = copied, copied.path
      if copied.lock ~= nil then
        -- Without it the copy still runs, but the next start may remove it.
        local lock, _ = passed_on(copied.lock, asked)
        if lock ~= nil then passed[#passed + 1] = lock end
      end
    elseif why ~= "" then
      for _, fd in ipairs(passed) do
        local _, _ = sys.close(fd)
      end
      return Failure.of_errno(code, why, named)
    end
    -- The system has another directory for one in a volume.
    if handed.cwd ~= nil then
      local current, _ = sys.getcwd()
      before = current
      local _, _ = sys.chdir(handed.cwd)
    end
  end
  local reach_text = ""
  if reach ~= nil and Wasm.here then
    local text, why = require("internal.cosmic.reach").text(reach({ path }))
    local errno = if text ~= nil then confined(text) else sys.EINVAL end
    if text == nil or errno ~= 0 then
      undo()
      return if text == nil then Failure.new("proc: " .. named .. ": the mounts: " .. why) else Failure.system(errno, named) end
    end
    reach_text = text
  end
  local fds: mut {integer:integer}? = nil
  if asked ~= nil then
    local given: mut {integer:integer} = {}
    for number, fd in pairs(asked) do
      given[number] = fd
    end
    for _, fd in ipairs(passed) do
      given[fd] = fd
    end
    fds = given
  end
  local _, _, errno = sys.execve(path, argv, environment, fds)
  if reach_text ~= "" then local _ = confined("") end
  undo()
  return Failure.system(errno, named)
end

return Proc
