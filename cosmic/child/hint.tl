--- What [`cosmic.child`] says of a start that the system refused.

local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local raw = require("internal.cosmic.process")
local Hold = require("cosmic.child.hold")
local type Held = Hold.Held
local ChildOptions = require("cosmic.child.options")
local type Options = ChildOptions.Options

local record ChildHint
  type Held = Held
  type Options = Options
end

--- Returns whether `name` has no slash and does not exist in `cwd` (or the current directory when nil), while that
--- directory exists. This usually means a program meant to be found on PATH. Returns false when the directory is
--- missing, or when the file exists and its `#!` interpreter is missing, since those fail with the same ENOENT.
local function unfound_name(name: string, cwd?: string): boolean
  if name == "" or name:find("/", 1, true) ~= nil then return false end
  local dir = cwd or "."
  local there, _ = sys.stat(dir)
  if there == nil then return false end
  local found, _ = sys.lstat(dir .. "/" .. name)
  return found == nil
end

--- Returns whether `opts.cwd` is set and missing (ENOENT or ENOTDIR, not inaccessible), indicating that a start
--- failing with ENOENT or ENOTDIR failed on `cwd`.
local function missing_cwd(opts: Options): boolean
  local cwd = opts.cwd
  if cwd == nil then return false end
  local there, _, errno = sys.stat(cwd)
  return there == nil and (errno == sys.ENOENT or errno == sys.ENOTDIR)
end

--- Returns a hint when a start failing with EINVAL or EMFILE may have hit RLIMIT_NOFILE. Spawn places extra
--- descriptors above the highest descriptor handed to the child, which fails past the soft limit (a process can raise
--- it up to the hard limit). Returns "" if the limit leaves enough room.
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

--- Returns which limit in `held`'s policy exceeds this process's hard limit, which a child cannot raise, or "" for
--- none. [`Hold.process_limit`] refuses `processes` before the start. The rest are reported by the start's refusal,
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

--- Returns what `start` appends to `trouble` (spawn's refusal with `errno`) to explain why it may have failed, or
--- "" if it has nothing to add. `path` is the file the start ran.
function ChildHint.spawn_hint(trouble: string, errno: integer, held: Held?, argv: {string}, opts: Options,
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
      name .. ") returns where a shell would find it: " .. on_path
  elseif errno == sys.EINVAL or errno == sys.EMFILE then
    return descriptor_limit_hint(slots)
  elseif (errno == sys.EACCES or errno == sys.EPERM) and not string.find(tostring(trouble), ":", 1, true) and
      opts.credentials == nil then
    -- A bare refusal with no step named means running the program or entering its directory failed. Name the file the
    -- start ran, which is not always argv[1]: a cosmic program runs by its core, and a root caller's child runs by a
    -- copy of it (cosmic/child/hold.tl's `shared_core`).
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

return ChildHint
