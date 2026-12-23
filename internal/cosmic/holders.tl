--- What the live processes of a host hold, by its `/proc`: the programs they run, the directories they stand in and the
--- files they have open. It is what keeps an unused path that a process still needs from going: among root's shared
--- copies of a core ([`cosmic.child.hold`]), and in the caches, for which [`internal.build.host_holders`] also asks a
--- host with no `/proc`. That takes a child, so it is not here: [`cosmic.child`] stands on this module.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record holders
  --- A file or directory a live process holds ([`holders.of_proc`]).
  record Holder
    pid: integer
    --- Its canonical path, "" where only the file is known.
    path: string
    --- The file, by its device and inode.
    dev?: integer
    ino?: integer
  end
end

--- The file the process `pid` runs, added to `into`: by its device and inode, as a process in a mount namespace of its
--- own may have it under another name.
local function add_program(process: string, pid: integer, into: mut {holders.Holder})
  local exe, _ = sys.stat(process .. "/exe")
  if exe ~= nil then into[#into + 1] = { pid = pid, path = "", dev = exe.dev, ino = exe.ino } end
end

--- What the process `pid`, whose directory of `/proc` is `process`, holds, added to `into`.
local function add_held(process: string, pid: integer, into: mut {holders.Holder})
  local function add(link: string)
    local to, _ = Fs.readlink(link)
    if to ~= nil and to:sub(1, 1) == "/" then into[#into + 1] = { pid = pid, path = to } end
  end
  add_program(process, pid, into)
  add(process .. "/exe")
  add(process .. "/cwd")
  local fds, _ = Fs.list(process .. "/fd")
  for _, fd in ipairs(fds or {}) do
    add(process .. "/fd/" .. fd)
  end
end

--- Hands `visit` each process `base`, a `/proc`, shows, by its id there and its directory. Whether it shows any.
local function each(base: string, visit: function(pid: integer, process: string)): boolean
  local seen = false
  local names, _ = Fs.list(base)
  for _, name in ipairs(names or {}) do
    local pid = if name:find("^%d+$") ~= nil then math.tointeger(tonumber(name)) else nil end
    if pid ~= nil then
      seen = true
      visit(pid, base .. "/" .. name)
    end
  end
  return seen
end

--- What the live processes but this one run, stand in and have open: a tool left running for weeks reads its modules
--- from its build directory, and starts its children from its core. Read from `procs` (default `/proc`), which shows
--- neither a process of another pid namespace, nor what one of another user, or one that may not be traced, has. Nil
--- where it shows no process.
function holders.of_proc(procs?: string): {holders.Holder}?
  local base = procs or "/proc"
  -- By its link, not by getpid(2): a `/proc` mounted for another pid namespace shows another process by that id.
  local own, _ = Fs.readlink(base .. "/self")
  local out: mut {holders.Holder} = {}
  local seen = each(base, function(pid: integer, process: string)
    if tostring(pid) ~= own then add_held(process, pid, out) end
  end)
  if not seen then return nil end
  return out
end

--- The files the live processes run, this one's too, as [`holders.of_proc`] has them: one look at each process, where
--- that reads every descriptor of each. Each is told as a file only, so it holds no directory.
function holders.programs(procs?: string): {holders.Holder}?
  local out: mut {holders.Holder} = {}
  local seen = each(procs or "/proc", function(pid: integer, process: string)
    add_program(process, pid, out)
  end)
  if not seen then return nil end
  return out
end

--- The process of `held` that runs the file at `path`, by any name, or has it, or a file under it, for its program,
--- open, or for its working directory; nil where none does.
function holders.holder_of(path: string, held: {holders.Holder}): integer?
  local real, _ = sys.realpath(path)
  local st, _ = sys.stat(path)
  if real == nil or st == nil then return nil end
  local under = real .. "/"
  for _, one in ipairs(held) do
    if one.path == real or one.path:sub(1, #under) == under or (one.ino == st.ino and one.dev == st.dev) then
      return one.pid
    end
  end
  return nil
end

return holders
