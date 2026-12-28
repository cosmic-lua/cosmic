--- Records a `cosmic check` run over the whole of cosmic's own tree that found nothing, as a key of everything the
--- run read. A later run with the same key would find the same, so it is skipped.
---
--- A run's result depends on what it reads, and the key includes every input so no change can hide behind it:
---
--- - every entry under the root except `.git`: its path, its kind, and a file's mode and bytes or a link's target;
--- - every byte of the running tool, its core and its own database of modules;
--- - the command line and the environment, except the variables a shell sets for itself ([`NOISE`]);
--- - what git reports about the tree: the paths it ignores ([`internal.build.fix.ignored`]).
---
--- Everything else the run reads is derived from those inputs: the build directory's databases, the memoed verdicts
--- of single files, and the tools named by the tree's pins ([`bin/zig.pin`], [`internal/ci/cosmic-driver.pin`]). A
--- key is kept only when a run exits 0 without changing anything, and only when the key read after the run matches
--- the key read before it, so a file changed during the run is never recorded as passed. Setting [`OFF`] to `0`
--- forces a full run.
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local sys = require("cosmic.sys")

local record verdict
  --- Inputs used to compute a run's key: the root directory, command line, environment, path of the running tool, and
  --- what git reports about the tree ([`internal.build.fix.ignored`]'s `answer`). Each is passed explicitly so a test
  --- can supply its own.
  record Inputs
    root: string
    argv: {string}
    environment: {string: string}
    tool: string
    git: string
  end

  --- Returns the key for a run with `inputs` as hexadecimal SHA-256. Returns nil and an error message if any input
  --- cannot be read.
  key: function(inputs: Inputs): string?, string
  --- Returns true if the file at `path` is owned by this user, writable by no one else, and holds `key` as a run that
  --- passed.
  held: function(path: string, key: string): boolean
  --- Stores `key` in the file at `path` as a run that passed, keeping the last [`KEPT`] keys before it so switching
  --- between branches finds each. Returns true on success, or false and an error message if writing fails.
  keep: function(path: string, key: string): boolean, string
  --- Returns true if `environment` disables verdict reuse ([`OFF`]).
  off: function(environment: {string: string}): boolean
end

--- Changes when what a key holds would mean something else.
local VERSION <const> = "fix verdict 1"

--- Environment variable that, when set to `0`, forces a full run.
local OFF <const> = "COSMIC_FIX_VERDICT"

--- Number of keys the file keeps.
local KEPT <const> = 8

--- Environment variables a shell sets for itself, which no check reads (the root stands for `PWD`). [`OFF`] is
--- included too: it disables reuse and does not change what a check finds.
local NOISE <const>: {string: boolean} = { PWD = true, OLDPWD = true, SHLVL = true, _ = true, [OFF] = true }

--- Returns the key part for a file in the tree at `root`: its path, its mode, and the digest of its bytes.
local function file_part(root: string, path: string): string?, string
  local st, why = sys.lstat(root .. "/" .. path)
  if st == nil then return nil, path .. ": " .. why end
  local digest, trouble = Hash.file("sha256", root .. "/" .. path)
  if digest == nil then return nil, path .. ": " .. tostring(trouble) end
  return "f\0" .. path .. "\0" .. tostring(st.mode) .. "\0" .. Codec.hex(digest), ""
end

--- Returns the sorted key parts for the entries in the tree at `root`: each file as [`file_part`] formats it, each
--- directory by its path, each link by its target, and anything else by its kind. Skips `.git` at the root.
local function tree_parts(root: string): {string}?, string
  local others: mut {string} = {}
  local files, trouble = Fs.walk(root, { skip = function(entry: string, _: string, kind: string): boolean
    if entry == ".git" then return true end
    if kind == "dir" then
      others[#others + 1] = "d\0" .. entry
    elseif kind == "link" then
      local target, _ = Fs.readlink(root .. "/" .. entry)
      others[#others + 1] = "l\0" .. entry .. "\0" .. (target or "?")
    elseif kind ~= "file" then
      others[#others + 1] = "o\0" .. entry .. "\0" .. kind
    end
    return false
  end })
  if files == nil then return nil, tostring(trouble) end
  local parts: mut {string} = {}
  for _, path in ipairs(files) do
    local part, why = file_part(root, path)
    if part == nil then return nil, why end
    parts[#parts + 1] = part
  end
  for _, part in ipairs(others) do
    parts[#parts + 1] = part
  end
  table.sort(parts)
  return parts, ""
end

function verdict.key(inputs: verdict.Inputs): string?, string
  local tool, tool_trouble = Hash.file("sha256", inputs.tool)
  if tool == nil then return nil, inputs.tool .. ": " .. tostring(tool_trouble) end
  local tree, tree_trouble = tree_parts(inputs.root)
  if tree == nil then return nil, tree_trouble end
  local names: mut {string} = {}
  for name in pairs(inputs.environment) do
    if NOISE[name] == nil then names[#names + 1] = name end
  end
  table.sort(names)
  local hasher <close> = assert(Hash.hasher("sha256"))
  -- Each part is prefixed with its length, so no two lists of parts hash alike.
  local function add(part: string)
    hasher:update(tostring(#part) .. ":" .. part)
  end
  add(VERSION)
  add("root\0" .. inputs.root)
  add("tool\0" .. Codec.hex(tool))
  add("argv " .. tostring(#inputs.argv))
  for _, word in ipairs(inputs.argv) do
    add(word)
  end
  add("environment " .. tostring(#names))
  for _, name in ipairs(names) do
    add(name .. "=" .. assert(inputs.environment[name]))
  end
  add("git\0" .. inputs.git)
  add("tree " .. tostring(#tree))
  for _, part in ipairs(tree) do
    add(part)
  end
  local digest, why = hasher:digest()
  if digest == nil then return nil, tostring(why) end
  return Codec.hex(digest), ""
end

--- Returns the keys stored in the file at `path`, oldest first, or an empty list if the file cannot be read.
local function keys_of(path: string): {string}
  local text, _ = Fs.read(path)
  local out: mut {string} = {}
  for line in (text or ""):gmatch("[^\n]+") do
    if line:match("^%x+$") ~= nil and #line == 64 then out[#out + 1] = line end
  end
  return out
end

--- Returns true if `path` is a regular file (not a symlink) owned by this user and writable by no one else. A key
--- planted by another user would pass a run unchecked.
local function private(path: string): boolean
  local st, _ = sys.lstat(path)
  if st == nil or st.kind ~= "file" then return false end
  return st.uid == sys.getuid() and (st.mode & 0x12) == 0
end

function verdict.held(path: string, key: string): boolean
  if not private(path) then return false end
  for _, kept in ipairs(keys_of(path)) do
    if kept == key then return true end
  end
  return false
end

function verdict.keep(path: string, key: string): boolean, string
  local kept: mut {string} = {}
  for _, old in ipairs(keys_of(path)) do
    if old ~= key then kept[#kept + 1] = old end
  end
  kept[#kept + 1] = key
  while #kept > KEPT do table.remove(kept, 1) end
  local wrote, trouble = Fs.write(path, table.concat(kept, "\n") .. "\n", 0x180)
  if wrote == nil then return false, tostring(trouble) end
  return true, ""
end

function verdict.off(environment: {string: string}): boolean
  return environment[OFF] == "0"
end

return verdict
