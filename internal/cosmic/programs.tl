--- Internal: the programs that run on this computer, or in this page or app, for [`cosmic.proc.srv`]. Linux has them
--- in /proc, macOS says them by calls of its own, and the host of a page or an app by files of /dev/process.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Mounts = require("internal.cosmic.mounts")
local Owners = require("internal.cosmic.owners")
local Packed = require("internal.cosmic.packed")
local String = require("cosmic.string")
local Wasm = require("internal.cosmic.wasm")
local sys = require("cosmic.sys")

--- One program.
local record About
  parent: integer
  group: integer
  --- Whether it has ended, and the program that started it has not asked how.
  ended: boolean
  --- The name that the system has for it, cut to 15 or 16 bytes, and the number of its user. A page or an app has neither.
  name?: string
  uid?: integer
  --- The words that it was started with, and its environment then, each as NAME=VALUE. Both are empty for a program of
  --- another user, and for one that has ended.
  words: {string}
  env: {string}
  --- Its directory, if this program can know it.
  dir?: string
end

--- What a program was started with.
local record Start
  words: {string}
  env: {string}
end

--- One of the directories that a program had at its start, and from where.
local record Mounted
  path: string
  --- The database of a volume; or for files that a program serves, its socket, its address or its URL, or with a slash at
  --- the end the folder with the sockets of several.
  from: string
  --- The snapshot of the volume.
  snapshot?: integer
  --- What of the served files is there, if it is not all.
  part?: string
end

--- The same with what a command needs that makes it.
local record Bound
  path: string
  from: string
  snapshot?: integer
  part?: string
  --- "system" for a directory of the system, "served", "volume" or "empty".
  kind: string
  --- Whether a new name of a union is made in it.
  creates: boolean
end

--- What `PID/status` of [`cosmic.proc.srv`] says.
local record Status
  pid: integer
  parent: integer
  group: integer
  state: string
  user?: string
  name?: string
  dir?: string
  words: {string}
end

local record programs
  type About = About
  type Mounted = Mounted
  type Bound = Bound
  type Status = Status
end

local ON_MACOS <const> = not Wasm.here and assert(sys.uname()).sysname == "Darwin"

--- The parts of `text`, each before a zero.
local function parts_of(text: string): mut {string}
  local parts: mut {string} = {}
  for part in text:gmatch("([^\0]*)\0") do
    parts[#parts + 1] = part
  end
  return parts
end

--- The words and the environment in what macOS keeps of the start of a program: how many words there are, the path of the
--- program, zeros, the words, and then the environment, with more texts of the system after it.
function programs.of_macos(memory: string): Start
  local words, env: mut {string}, mut {string} = {}, {}
  if #memory < 4 then return { words = words, env = env } end
  local count = string.unpack("<i4", memory)
  local from = memory:match("^[^\0]*\0+()", 5)
  for part in memory:gmatch("([^\0]*)\0", math.tointeger(tonumber(from)) or (#memory + 1)) do
    if #words < count then
      words[#words + 1] = part
    else
      -- A value that the program has unset is zeros now.
      if part ~= "" then env[#env + 1] = part end
    end
  end
  return { words = words, env = env }
end

--- The program with the text of /proc/PID/stat, which has a name of any bytes in parentheses.
function programs.of_linux(stat: string, words: string, env: string, dir?: string, uid?: integer): About?
  local name, state, parent, group = stat:match("^%d+ %((.*)%) (%a) (%d+) (%d+) ")
  if name == nil or state == nil or parent == nil or group == nil then return nil end
  return {
    name = name, uid = uid,
    parent = assert(math.tointeger(tonumber(parent))), group = assert(math.tointeger(tonumber(group))),
    ended = state == "Z" or state == "X", words = parts_of(words), env = parts_of(env), dir = dir,
  }
end

--- What the host of a page or an app says to `question`.
local function asked(question: string): (string) | (nil, Failure)
  return Fs.read("/dev/process/" .. question)
end

--- Returns the number of each program, in no order.
function programs.list(): ({integer}) | (nil, Failure)
  if ON_MACOS then
    local pids, why, errno = sys.processes()
    if pids == nil then return nil, Failure.of_errno(errno, why) end
    return pids
  end
  local pids: mut {integer} = {}
  if Wasm.here then
    local text, why = asked("list")
    if text == nil then return nil, why end
    for pid in text:gmatch("%d+") do
      pids[#pids + 1] = math.tointeger(tonumber(pid))!
    end
    return pids
  end
  local names, why, errno = sys.readdir("/proc")
  if names == nil then return nil, Failure.of_errno(errno, why, "/proc") end
  for name in pairs(names) do
    if name:find("^%d+$") ~= nil then pids[#pids + 1] = math.tointeger(tonumber(name))! end
  end
  return pids
end

--- Returns what the program `pid` is, or nil and a Failure with ESRCH if there is none.
function programs.about(pid: integer): (About) | (nil, Failure)
  if Wasm.here then
    local text, why = asked("about:" .. tostring(pid))
    if text == nil then return nil, why end
    local parts = parts_of(text)
    local count = math.tointeger(tonumber(parts[4])) or 0
    local words, env: mut {string}, mut {string} = {}, {}
    local dir: string? = nil
    for i, part in ipairs(parts) do
      if i > 4 + count then
        env[#env + 1] = part
        dir = part:match("^PWD=(.*)$") or dir
      elseif i > 4 then
        words[#words + 1] = part
      end
    end
    return {
      parent = math.tointeger(tonumber(parts[1])) or 0, group = math.tointeger(tonumber(parts[2])) or 0, ended = parts[3] == "1",
      name = nil, uid = nil, words = words, env = env, dir = dir,
    }
  elseif ON_MACOS then
    local about, why, errno = sys.process_about(pid)
    if about == nil then return nil, Failure.of_errno(errno, why) end
    local memory, _ = sys.process_memory(pid)
    local start = programs.of_macos(memory or "")
    return {
      parent = about.parent, group = about.group, ended = about.ended, name = about.name, uid = about.uid,
      words = start.words, env = start.env, dir = about.dir,
    }
  end
  local at = "/proc/" .. tostring(pid)
  local stat, _ = Fs.read(at .. "/stat")
  -- Another user's are known without these.
  local words, _ = Fs.read(at .. "/cmdline")
  local env, _ = Fs.read(at .. "/environ")
  local dir, _ = sys.readlink(at .. "/cwd")
  local entry, _ = Fs.stat(at)
  local about = programs.of_linux(stat or "", words or "", env or "", dir, if entry ~= nil then entry.uid else nil end)
  if about == nil then return nil, Failure.system(sys.ESRCH) end
  return about
end

--- The number that a process has for itself, in the text of /proc/PID/status: Linux has the numbers of a process in each pid
--- namespace, its own last. nil if the text has none.
function programs.own_number(text: string): string?
  return text:match("\nNSpid:[^\n]*\t(%d+)\n")
end

--- Whether the process `pid` has the number `number` for itself. In a pid namespace of its own, as in a container, that is not
--- `pid`.
function programs.has_number(pid: integer, number: string): boolean
  if number == tostring(pid) then return true end
  if ON_MACOS or Wasm.here then return false end
  local text, _ = Fs.read("/proc/" .. tostring(pid) .. "/status")
  return programs.own_number(text or "") == number
end

--- What a program with the environment `env` was handed ([`Mounts.Handed`]).
local function handed(env: {string}): string
  for _, one in ipairs(env) do
    local text = one:match("^" .. Mounts.VARIABLE .. "=[^;]*;(.*)$")
    if text ~= nil then return text end
  end
  return ""
end

--- Returns the directory that a program with the environment `env` began in, if it is one of a volume or of served files,
--- of which the system does not know.
function programs.began(env: {string}): string?
  local began = Packed.unpack(handed(env))[1]
  return if began ~= nil and began ~= "" then began else nil end
end

--- Returns what `PID/status` says of the program `pid`, or nil and a Failure with ESRCH if there is none.
function programs.status(pid: integer): (Status) | (nil, Failure)
  local about, why = programs.about(pid)
  if about == nil then return nil, why end
  local words: mut {string} = {}
  for i, word in ipairs(about.words) do
    words[i] = String.as_utf8(word)
  end
  local dir, name, uid = programs.began(about.env) or about.dir, about.name, about.uid
  return {
    pid = pid, parent = about.parent, group = about.group, state = if about.ended then "ended" else "running" end,
    user = if uid ~= nil then Owners.user(uid) else nil end, name = if name ~= nil then String.as_utf8(name) else nil end,
    dir = if dir ~= nil then String.as_utf8(dir) else nil end, words = Json.array(words),
  }
end

--- Returns the directories that the text `handed` of [`Mounts.Handed`] has: for a union, each one in the order in which a name is looked for.
function programs.bound(text: string): {Bound}
  local mounted: mut {Bound} = {}
  local fields = Packed.unpack(text)
  for i = 2, #fields - 6, 7 do
    local path, source, snapshot, kind, base, creates = fields[i]!, fields[i + 2]!, fields[i + 3]!, fields[i + 4]!, fields[i + 5]!, fields[i + 6] == "c"
    if kind == "first" then
      -- The program does not find those before by a path.
      mounted = {}
      continue
    end
    -- A name of its own that a mount has for the programs that this one starts.
    if path:find("/.cosmic-mount/", 1, true) == 1 then continue end
    local below = if base ~= "/" then base:sub(2) else nil end
    if kind ~= "served" then
      mounted[#mounted + 1] = { path = path, from = source, snapshot = math.tointeger(tonumber(snapshot)), part = below, creates = creates,
        kind = if kind == "system" or kind == "empty" then kind else "volume" end }
      continue
    end
    local served = Packed.unpack(source)
    if served[1] == "volume" then served = Packed.unpack(served[2] or "") end
    local from, port, part = served[2] or "", served[3] or "0", served[5] or ""
    mounted[#mounted + 1] = {
      path = path, snapshot = nil, kind = "served", creates = creates, part = if part == "" then below elseif below ~= nil then part .. "/" .. below else part end,
      from = if served[1] == "services" then from .. "/" elseif port ~= "0" then from .. ":" .. port else from end,
    }
  end
  return mounted
end

--- Returns the directories that a program with the environment `env` had at its start, as [`programs.bound`] does.
function programs.mounts(env: {string}): {Mounted}
  local mounted: mut {Mounted} = {}
  for i, one in ipairs(programs.bound(handed(env))) do
    mounted[i] = { path = one.path, from = one.from, snapshot = one.snapshot, part = one.part }
  end
  return mounted
end

return programs
