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

--- Returns the name that a walk of the tree at `root` gives to what `entry` leads to, if that is a second name for the
--- same input. `entry` is a path relative to `root` that is a link or passes through one, and `skip` is the walk's own
--- test of a path and its bare name. Returns nil if the build must read `entry` by its own name:
---
--- - It leads nowhere, to `root` itself or out of `root`.
--- - The walk skips its target, so `entry` is the only name of the target.
--- - Its place gives the files another role ([`cosmic.layout`]), such as `static/icon.svg -> ../icon.svg`.
--- - It is a file with another name than its target, such as `one_test.tl -> one.tl`.
function real_name.of(root: string, entry: string, skip: function(string, string): boolean): string?
  local top, _ = sys.realpath(root)
  local target, _ = sys.realpath(root .. "/" .. entry)
  if top == nil or target == nil or target == top or not Fs.within(target, top) then return nil end
  local name = target:sub(if top == "/" then 2 else #top + 2 end)
  if name == entry or role(name) ~= role(entry) then return nil end
  if Fs.basename(name) ~= Fs.basename(entry) then
    local status, _ = Fs.stat(target)
    if status == nil or status.kind ~= "dir" then return nil end
  end
  local above = ""
  for part in name:gmatch("[^/]+") do
    above = if above == "" then part else above .. "/" .. part end
    if skip(above, part) then return nil end
  end
  return name
end

return real_name
