--- Internal: what a program under a new root ([`Directory.bind`]) is to reach, in the words of the host of a page or an app
--- (core/wasm/host.mjs, `Policy`), which holds it to that. [`./internal/cosmic/volume_calls.tl`] asks for each mount.

local type Mounts = require("internal.cosmic.mounts")
local Packed = require("internal.cosmic.packed")
local page_policy = require("internal.cosmic.page_policy")

local record Module
end

--- Returns the path `rest`, which begins with a slash, in the directory `part`: "" and "/" are the whole.
local function part_of(part: string, rest: string): string
  local whole = "/" .. part .. "/" .. rest
  local clean = whole:gsub("//+", "/"):gsub("(.)/$", "%1")
  return clean
end

--- Adds what gives the directory `base` of the files that `served` names ([`./internal/cosmic/served_files.tl`]). Each path in it was real
--- as it was mounted. It is given as it is: a program can have made a link there since, which the host does not take for the
--- same path.
function Module.served(reach: Mounts.Reach, served: string, base: string)
  local fields = Packed.unpack(served)
  local kind, place = fields[1], fields[2] or ""
  if kind == "volume" then
    -- Where `base` is a directory, the server refuses what only a disk can do: see the TODO in ./internal/cosmic/ninep_parts.tl.
    Module.served(reach, place, base)
    return
  end
  local function mount(url: string, part: string)
    reach.mounts[#reach.mounts + 1] = url .. "\n" .. part
  end
  if kind == "services" then
    local name, rest = base:match("^/([^/]+)(.*)$")
    if name == nil then
      -- A service that comes later is there too.
      reach.paths[#reach.paths + 1] = { path = place, letters = "r" }
      mount("unix:" .. place, "/")
      return
    end
    for _, ending in ipairs({ ".sock", "" }) do
      mount("unix:" .. place:gsub("/$", "") .. "/" .. name .. ending, part_of("", rest or ""))
    end
    return
  end
  local part = part_of(fields[5] or "", base)
  local address = place:match("^[tT][cC][pP]://(.*)$")
  if kind == "unix" then
    mount("unix:" .. place, part)
  elseif kind == "tcp" then
    mount("tcp:" .. (if place:find(":", 1, true) ~= nil then "[" .. place .. "]" else place end) .. ":" .. (fields[3] or ""), part)
  elseif address ~= nil then
    mount("tcp:" .. address, part)
  else
    -- TODO: an app has no such URL, and its program makes the WebSocket itself over `tcp:`, which the host refuses it.
    mount(place, part)
  end
end

--- Returns the text of the policy for a program that reaches `reach` and nothing else.
function Module.text(reach: Mounts.Reach): (string) | (nil, string)
  return page_policy.text({ paths = reach.paths, caps = {}, calls = { "fork", "fattr" }, connect = {}, mounts = reach.mounts })
end

return Module
