--- The running process itself: its pid, user, exit and exec, a program found on PATH, and whether a stream is a terminal.

local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")

-- `relaunch` lives in the raw process table, under the reserved
-- `internal.cosmic.` namespace -- see cosmic/store.tl for why.
local type raw_process = require("internal.cosmic.process")

local raw = require("internal.cosmic.process")
local source_run = require("internal.cosmic.source_run")

local record Proc
  --- A named account's numeric user and primary group identifiers.
  type User = raw_process.User

  --- The message of [`Proc.user`]'s failure for a name no account has.
  NO_ACCOUNT: string

  --- The message of [`Proc.relaunch`]'s failure for a native start: a
  --- core run with no artifact, a database or a host program to start
  --- again.
  NO_ARTIFACT: string

  --- What [`Proc.exec`] reads.
  record ExecOptions
    --- The program's whole environment, by name: it replaces this
    --- process's rather than adding to it. Nil inherits this process's.
    env: {string:string}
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
    --- Under a source run (`cosmic <file.tl>`), the file's absolute path;
    --- nil in any other process: a built program, `-e`, `--standalone`, a
    --- test. `argv` starts cosmic itself, so a child given `argv` and its own
    --- words runs a verb of cosmic's; one given `argv`, then `script`, then
    --- its words and `cwd` runs this program again (see [`Proc.relaunch`]).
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
  sys.exit(status)
end

--- The process's own identifier: `getpid`, or the shell's `$$`.
function Proc.pid(): integer
  return sys.getpid()
end

--- Whether no process `pid` runs: `kill(pid, 0)` failed with `ESRCH`. A process this one may not signal (`EPERM`) runs, so
--- it is not gone, and why `kill` failed comes second; a pid the system gave again to another process is not gone either.
function Proc.gone(pid: integer): boolean, string
  local alive, why, errno = sys.kill(pid, 0)
  if alive then return false, "" end
  if errno == sys.ESRCH then return true, "" end
  return false, tostring(why)
end

--- The logical path that directly relaunches this program. A portable program
--- returns its artifact path rather than the private cached native core.
--- Nil and a [`Failure`] where the path cannot be read.
function Proc.executable(): (string) | (nil, Failure)
  local path, trouble = sys.executable()
  if path == nil then
    return nil, Failure.new(trouble)
  end
  return path
end

--- Looks up an explicitly named account, returning its uid and primary
--- gid, or nil and a [`Failure`]: of kind "other" and the message
--- [`Proc.NO_ACCOUNT`] for a name no account has, or of kind "system"
--- with the lookup's errno where it failed. Empty names and NUL bytes
--- raise.
--- This consults the host's account service in the calling process, so
--- resolve names before entering a sandbox or starting a child. The
--- caller buffer grows up to 1 MiB; that limits neither libc's own
--- allocation nor the time a directory service may take.
function Proc.user(name: string): (Proc.User) | (nil, Failure)
  local user, _, errno = raw.user(name)
  if user ~= nil then return user end
  if errno == 0 then return nil, Failure.new(Proc.NO_ACCOUNT, name) end
  return nil, Failure.system(errno, name)
end

--- How many processors this process may run on, at least one: on Linux
--- the processors of its CPU affinity (what `nproc` prints, so a run under
--- `taskset -c 0,1` or in a container's cpuset counts two), elsewhere those
--- online. The natural bound on how many children to run at once for
--- CPU-bound work.
function Proc.cpu_count(): integer
  return sys.cpu_count()
end

--- The start [`Proc.relaunch`] returns, before a source run's script is
--- added to it.
local function started(): (Proc.Relaunch) | (nil, Failure)
  local found, _, errno = raw.relaunch(ARTIFACT_FD, CORE_FD)
  if found == nil then
    if errno == sys.ENOSYS then return nil, Failure.new(Proc.NO_ARTIFACT) end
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

--- How to start this same program again exactly: the same native core,
--- artifact, and database this process runs, executed directly with the
--- private startup contract its launcher would give it, so the child
--- skips the launcher and cannot land on another core -- a checked build
--- relaunches as a checked build. A host program is executed again as it
--- is: `argv` is just its path, and `env` and `fds` are empty. A core run
--- against a database (`core --database <path>`) is started again on that
--- database: `argv` is the core, `--database` and the database's absolute
--- path, and `fds` hands the child the descriptor this process reads that
--- database through, which `env` names, so a child stays on the file this
--- process checked and never opens the path again. Append the
--- child's own arguments to `argv`, add `env` to its environment, and
--- pass `fds` to [`Child.start`]; [`Proc.relaunch_command`] does all of
--- that. Returns nil and a [`Failure`] when this process cannot start
--- again: [`Proc.NO_ARTIFACT`] for a native start, a
--- core run with no artifact, which a caller may take for the absence it
--- is, and one of kind "system" where its executable or core cannot be
--- reopened, which is a defect.
---
--- Under a source run (`cosmic <file.tl>`) the program is cosmic: `argv`
--- starts cosmic, as a script that drives cosmic's verbs needs, and
--- `script` names the file. To run the script again, put `script` after
--- `argv` and before the child's own arguments, and start the child in
--- `cwd`: a file run builds the working directory's tree when the file is
--- under it, else the file's own directory, so a child started elsewhere
--- builds another tree, where the project's modules may not be. Each such
--- child checks the tree and runs the source as it is when the child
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

--- The command line, environment, descriptors and directory that start
--- this same program again with `words` after it, past its launcher
--- ([`Proc.relaunch`]): the relaunch's `argv`, then under a source run its
--- `script`, then `words`. With no artifact to relaunch
--- ([`Proc.NO_ARTIFACT`]) the program is as [`Proc.executable`] names it.
--- With `script` false a source run's script is left out, and the command
--- starts cosmic itself, whose verbs a script drives (a script that starts
--- this program for a verb would otherwise start itself).
---
--- The environment is a copy of `env` or, where it is nil, of the whole of
--- this process's (a child given none inherits them, and nothing can be
--- added to an inherited environment), with the relaunch's added. The
--- descriptors are a copy of `fds` with the relaunch's beside them, as
--- [`Child.Options.fds`] takes them; `fds` naming a number the relaunch
--- hands the child its artifact, core or database as raises. The
--- directory is the relaunch's `cwd` where the script leads the words, so
--- the child runs the same file in the same tree, and nil otherwise.
---
--- With `held` true the command is the one a start under a policy takes,
--- which relaunches the program itself ([`Child.start`]): the command line
--- leads with [`Proc.executable`], the environment is nil (the policy's
--- `env` and `set_env` are the child's whole environment, so an `env`
--- beside it raises), and the descriptors are a copy of `fds` alone.
--- [`Child.relaunch_command`] makes [`Child.Options`] of all this.
---
--- Returns nil and a [`Failure`] of kind "system" where this program's
--- executable or core cannot be reopened, as [`Proc.relaunch`] does.
--- @param words the words after the program (and a source run's script)
--- @param env the child's environment before the relaunch's is added; nil for this process's
--- @param fds the child's descriptors before the relaunch's are added
--- @param script false to leave a source run's script out
--- @param held true for the command of a start under a policy
--- @return the command line, environment, descriptors and directory to start the child with
function Proc.relaunch_command(words: {string}, env?: {string:string}, fds?: {integer:integer | string},
                               script?: boolean, held?: boolean): ({string}, {string:string}?, {integer:integer | string}, string?) | (nil, Failure)
  if held == true and env ~= nil then
    error("proc: relaunch_command: env beside a policy: the policy's env and set_env are the " ..
        "child's whole environment", 2)
  end
  local relaunch, trouble = Proc.relaunch()
  if relaunch == nil and trouble.message ~= Proc.NO_ARTIFACT then
    return nil, trouble
  end
  local argv: mut {string} = {}
  if relaunch ~= nil and held ~= true then
    for _, word in ipairs(relaunch.argv) do
      argv[#argv + 1] = word
    end
  else
    local executable, why = Proc.executable()
    if executable == nil then return nil, why end
    argv[1] = executable
  end
  local file = if relaunch ~= nil and script ~= false then relaunch.script else nil end
  if file ~= nil then
    argv[#argv + 1] = file
  end
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local cwd = if relaunch ~= nil and file ~= nil then relaunch.cwd else nil end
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
  if relaunch ~= nil then
    for name, value in pairs(relaunch.env) do
      merged_env[name] = value
    end
    for number, fd in pairs(relaunch.fds) do
      if merged_fds[number] ~= nil then
        error("proc: relaunch_command: descriptor " .. tostring(number) ..
            " is the one the relaunch hands the program its artifact, core or database as", 2)
      end
      merged_fds[number] = fd
    end
  end
  return argv, merged_env, merged_fds, cwd
end

-- The search list `find` uses when PATH is unset, as execvp does.
local DEFAULT_PATH <const> = "/bin:/usr/bin"

--- Where a shell's `which` or `command -v` finds the program `name`:
--- itself when it holds a slash, otherwise the first executable regular
--- file in `path`, a colon-separated list that defaults to PATH (or
--- /bin:/usr/bin when PATH is unset). Empty entries search the working
--- directory; relative entries give relative results. A slash-containing
--- name is resolved without checking that it exists or can execute.
---
--- With no executable match it returns nil and a system [`Failure`], as
--- a shell's 127 and 126 tell apart: `EACCES` about the first regular
--- file this process cannot execute, else `ENOENT` about `name`. A
--- directory or a path that cannot be inspected is not a candidate. An
--- empty name raises.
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
function Proc.is_tty(fd: integer): boolean
  return sys.isatty(fd)
end

--- Replaces this process with the program `argv[1]` names, run with
--- `argv` -- its first element the path, and the program's own name --
--- and `opts.env` as its whole environment, by default this process's
--- own; the process id stays the same. As [`Child.start`] takes
--- `argv` and `opts.env`. No shell is involved, and no `PATH` is
--- searched. It returns only when it fails, with a [`Failure`] about the
--- path.
function Proc.exec(argv: {string}, opts?: Proc.ExecOptions): Failure
  local path = argv[1]
  if path == nil then error("proc: argv is empty", 2) end
  local environment = if opts ~= nil then opts.env else nil end
  local _, _, errno = sys.execve(path, argv, environment or sys.environ())
  return Failure.system(errno, path)
end

return Proc
