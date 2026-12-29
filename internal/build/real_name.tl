--- Finds the links of a tree that lead back into it. `apps/a/lib -> ../../lib` gives each file under `lib/` a second name.
--- A build that read both names would compile the file twice and report each of its errors twice.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record real_name
end

--- Returns an empty string if the build reads the files at `entry` as plain modules. Returns `entry` itself, which no other
--- path equals, if its place makes them something else: static assets, guides, a program or test data.
local function role(entry: string): string
  local first = entry:match("^[^/]+") or entry
  if first == "static" or first == "doc" then return entry end
  if first == "cmd" then
    -- `cmd/<name>/lib` holds plain modules; `cmd/<name>` itself holds the program and its static files.
    local below = entry:match("^cmd/[^/]+/([^/]+)")
    if below == nil or below == "static" or below == "doc" then return entry end
  end
  return if ("/" .. entry .. "/"):find("/testdata/", 1, true) ~= nil then entry else "" end
end

--- Returns the name that a walk of the tree at `root` gives to the directory that `entry` leads to, if `entry` is a
--- second name for it. `entry` is a path relative to `root` that is a link or passes through one, and `skip` is the
--- walk's own test of a path and its bare name. Returns nil if the build must read `entry` by its own name:
---
--- - It leads to a file. The name of a file sets its role beside its neighbours, such as `init.tl` or
---   `cmd/<name>/main.tl`.
--- - It leads nowhere, to `root` itself or out of `root`.
--- - The walk skips its target, so `entry` is the only name of the target.
--- - Its place gives the files another role ([`cosmic.layout`]), such as `static/icons -> ../icons`.
function real_name.of(root: string, entry: string, skip: function(string, string): boolean): string?
  local top, _ = sys.realpath(root)
  local target, _ = sys.realpath(root .. "/" .. entry)
  if top == nil or target == nil or target == top or not Fs.within(target, top) then return nil end
  local name = target:sub(if top == "/" then 2 else #top + 2 end)
  if name == entry or role(name) ~= role(entry) then return nil end
  local status, _ = Fs.stat(target)
  if status == nil or status.kind ~= "dir" then return nil end
  local above = ""
  for part in name:gmatch("[^/]+") do
    above = if above == "" then part else above .. "/" .. part end
    if skip(above, part) then return nil end
  end
  return name
end

--- Returns the name by which a walk with `skip` reads the file `entry` of the tree at `root`: each link to a directory on
--- the way that [`real_name.of`] finds to be a second name is replaced by the real one. The file does not have to exist.
function real_name.read_as(root: string, entry: string, skip: function(string, string): boolean): string
  local name = ""
  for part in entry:gmatch("[^/]+") do
    name = if name == "" then part else name .. "/" .. part end
    local target, _ = Fs.readlink(root .. "/" .. name)
    if target ~= nil then name = real_name.of(root, name, skip) or name end
  end
  return name
end

return real_name
