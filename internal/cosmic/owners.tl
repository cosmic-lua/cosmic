--- Internal: the names of users and groups, and the numbers they stand for.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local record Owners
end

--- Names by number of a file such as /etc/passwd, read once.
local function read(path: string): {integer: string}
  local out: mut {integer: string} = {}
  local text, _ = Fs.read(path)
  for line in (text or ""):gmatch("[^\n]+") do
    local name, id = line:match("^([^:#]+):[^:]*:(%d+)")
    local number = math.tointeger(tonumber(id or ""))
    if name ~= nil and number ~= nil and out[number] == nil then out[number] = name end
  end
  return out
end

local kept: mut {string: {integer: string}} = {}

local function names(path: string): {integer: string}
  local held = kept[path]
  if held == nil then
    held = read(path)
    kept[path] = held
  end
  return held
end

function Owners.user(uid: integer): string
  local name = names("/etc/passwd")[uid]
  if name == nil and uid == sys.getuid() then name = Env.get("USER") end
  return name or tostring(uid)
end

function Owners.group(gid: integer): string
  local name = names("/etc/group")[gid]
  if name == nil and gid == sys.getgid() and names("/etc/group")[0] == nil then
    name = Env.get("USER")
  end
  return name or tostring(gid)
end

--- The number of the user `name`, or nil where there is none.
function Owners.uid(name: string): integer?
  if name:find("^%d+$") ~= nil then return math.tointeger(tonumber(name)) end
  local user, _ = Proc.user(name)
  return if user ~= nil then user.uid else nil end
end

function Owners.gid(name: string): integer?
  if name:find("^%d+$") ~= nil then return math.tointeger(tonumber(name)) end
  for gid, one in pairs(names("/etc/group")) do
    if one == name then return gid end
  end
  return nil
end

return Owners
