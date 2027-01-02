--- The directory `/env` of a shell: a file for each variable that a program would get from it. A read gives the value, a write
--- sets and exports the variable, and a removal unsets it. No program sees the directory, but each has the variables.
---
--- The commands of the shell use the functions of [`cosmic.fs`] and [`cosmic.sys`], which [`./internal/cosmic/volume_calls.tl`]
--- answers for files that this process has. Shells run beside one another in one process, and each has variables of its own.
--- So a path in `/env` becomes one in a hidden directory that has a number for each shell.

local FileTree = require("internal.cosmic.file_tree")
local served_files = require("internal.cosmic.served_files")
local sys = require("cosmic.sys")
local volume_calls = require("internal.cosmic.volume_calls")

--- The variables of one shell, as `/env` needs them.
local interface Variables
  --- The value of each variable that has a file.
  environment: function(Variables): mut {string: string}
  --- Sets and exports a variable. Returns nil, a message and 0 if the shell cannot take it.
  set_variable: function(Variables, name: string, value: string): (true) | (nil, string, integer)
  --- Unsets a variable. Returns nil, a message and an errno if the shell cannot do so.
  drop_variable: function(Variables, name: string): (true) | (nil, string, integer)
  --- The mounts of the shell, if it has changed its own; nil if it has those of the program.
  mut names?: volume_calls.Names
end

--- The hidden directory. No path of a person begins with it.
local HIDDEN <const> = "/.cosmic-env"

--- The shells that used `/env` and have not ended, by number.
local shells: mut {integer: Variables} = {}
local numbers: mut {Variables: integer} = {}
local last = 0

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- The shell and the variable that `path` in the hidden directory names; "" for the directory of the shell.
local function named(path: string): (Variables, string) | (nil, string, integer)
  local number, name = path:match("^/(%d+)/?(.*)$")
  local shell = shells[math.tointeger(tonumber(number or "")) or 0]
  if shell == nil or name == nil then return nil, refused(sys.ENOENT) end
  return shell, name
end

local DIRECTORY <const>: FileTree.Look = { kind = "dir", mode = 0x1c0, size = 0, steady = false }

--- An open variable: its value at the open, and what is written until the close.
local class Value is FileTree.Open
  is_dir: boolean
  shell: Variables
  name: string
  appends: boolean
  bytes: FileTree.Bytes
  mut unsent: boolean

  function look(self): (FileTree.Look) | (nil, string, integer)
    if self.is_dir then return DIRECTORY end
    return { kind = "file", mode = 0x180, size = self.bytes.size, steady = true }
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    if self.is_dir then return nil, refused(sys.EISDIR) end
    return self.bytes:read(at, count)
  end

  function write(self, at: integer, data: string): (true) | (false, string, integer)
    self.unsent = true
    return self.bytes:write(if self.appends then self.bytes.size else at end, data)
  end

  function resize(self, size: integer): (true) | (false, string, integer)
    self.unsent = true
    return self.bytes:resize(size)
  end

  function sync(self): (true) | (false, string, integer)
    if not self.unsent then return true end
    self.unsent = false
    local done, why, errno = self.shell:set_variable(self.name, self.bytes:whole())
    if done == nil then return false, why, errno end
    return true
  end

  function close(self, keeps: boolean): (true) | (false, string, integer)
    if not keeps then return true end
    return self:sync()
  end
end

local class Environments is FileTree.Tree
  function look(self, path: string): (FileTree.Look) | (nil, string, integer, boolean?)
    if path == "/" then return DIRECTORY end
    local shell, name, errno = named(path)
    if shell == nil then return nil, name, errno, nil end
    if name == "" then return DIRECTORY end
    local value = shell:environment()[name]
    if value == nil then
      local absent, absent_errno = refused(sys.ENOENT)
      return nil, absent, absent_errno, nil
    end
    return { kind = "file", mode = 0x180, size = #value, steady = true }
  end

  function list(self, path: string): ({string: FileTree.Kind}) | (nil, string, integer)
    if path == "/" then return {} end
    local shell, name, errno = named(path)
    if shell == nil then return nil, name, errno end
    if name ~= "" then return nil, refused(sys.ENOTDIR) end
    local names: mut {string: FileTree.Kind} = {}
    for one in pairs(shell:environment()) do
      if FileTree.is_name(one) then names[one] = "file" end
    end
    return names
  end

  function open(self, path: string, how: FileTree.How): (FileTree.Open) | (nil, string, integer)
    local shell, name, errno = named(path)
    if shell == nil then return nil, name, errno end
    if name == "" then
      if how.writes then return nil, refused(sys.EISDIR) end
      local directory: Value = { is_dir = true, shell = shell, name = "", appends = false, bytes = FileTree.bytes(""), unsent = false, set = nil, asked = nil, where = nil, locks = nil }
      return directory
    end
    if name:find("/", 1, true) ~= nil then return nil, refused(sys.ENOTDIR) end
    local value = shell:environment()[name]
    if value == nil and not how.writes then return nil, refused(sys.ENOENT) end
    local opened: Value = {
      is_dir = false, shell = shell, name = name, appends = how.appends,
      bytes = FileTree.bytes(if how.empties then "" else value or "" end), unsent = how.writes and (how.empties or value == nil), set = nil, asked = nil, where = nil, locks = nil,
    }
    return opened
  end

  function make(self, _: string): (true) | (false, string, integer)
    return false, refused(sys.EPERM)
  end

  function remove(self, path: string): (true) | (false, string, integer)
    local shell, name, errno = named(path)
    if shell == nil then return false, name, errno end
    if name == "" then return false, refused(sys.EPERM) end
    if shell:environment()[name] == nil then return false, refused(sys.ENOENT) end
    local done, why, number = shell:drop_variable(name)
    if done == nil then return false, why, number end
    return true
  end

  --- No name moves here: `mv` copies the value and unsets the old variable.
  function rename(self, _: string, _: string): (true) | (false, string, integer)
    return false, refused(sys.EXDEV)
  end
end

local files: served_files.ServedFiles? = nil

local record Environment
  type Variables = Variables
  type Names = volume_calls.Names
end

--- Returns the path that the system's calls take for the absolute `path` in `names`, or in those of the program if that is nil.
function Environment.reached(names: volume_calls.Names?, path: string): string
  if names == nil then return path end
  return names.before .. (if path == "/" then "" else path end)
end

--- Returns `path`, which a call of the system gave, less what [`Environment.reached`] put before it.
local function told(path: string): string
  local rest = path:match("^/%.cosmic%-names/%d+(.*)$")
  if rest == nil then return path end
  return if rest == "" then "/" else rest end
end

--- Whether `path`, as far as it goes, is the root of the system: "" is.
local function is_root(names: volume_calls.Names?, path: string): boolean
  if path:find("%.%.") == nil then return path:find("[^/.]") == nil end
  local at, _ = sys.realpath(Environment.reached(names, path))
  return at ~= nil and told(at) == "/"
end

--- Returns the path that the system's calls take for the absolute `path`, as `shell` sees it: another one if it is in
--- `/env`, or if the shell has mounts of its own.
function Environment.place(shell: Variables, path: string): string
  local at = Environment.passed(shell, path)
  return if at:sub(1, #HIDDEN) == HIDDEN then at else Environment.reached(shell.names, at) end
end

--- Returns the absolute `path` as [`Environment.place`] does, but one that is not in `/env` as the shell's mounts have it. It is
--- another path if it goes through `/env`, as `/env/../etc` does.
function Environment.passed(shell: Variables, path: string): string
  if path:find("/env", 1, true) == nil then return path end
  local before = ""
  local passed = false
  local steps: (mut {string})? = nil
  for step in path:gmatch("[^/]+") do
    if steps == nil then
      if step == "env" and is_root(shell.names, before) then
        steps, passed = {}, true
      else
        before = before .. "/" .. step
      end
    elseif step == ".." then
      if #steps > 0 then
        steps[#steps] = nil
      else
        steps, before = nil, ""
      end
    elseif step ~= "." then
      steps[#steps + 1] = step
    end
  end
  if steps == nil then
    return if passed then before .. (if before == "" or path:sub(-1) == "/" then "/" else "" end) else path end
  end
  local number = numbers[shell]
  if number == nil then
    if files == nil then
      local tree: Environments = { disk = nil }
      local made = served_files.own(tree)
      local mounted, _, _ = volume_calls.mount(made, HIDDEN, true)
      -- Without the mount, the path is the system's, which has no such file.
      if mounted == nil then return path end
      files = made
    end
    last = last + 1
    number = last
    numbers[shell], shells[number] = number, shell
  end
  return HIDDEN .. "/" .. tostring(number) .. (if #steps > 0 then "/" .. table.concat(steps, "/") else "" end)
end

--- Returns `path`, which a call of the system gave, as the shell shows it.
function Environment.shown(path: string): string
  local rest = path:match("^/%.cosmic%-env/%d+(.*)$")
  return if rest ~= nil then "/env" .. rest else told(path) end
end

--- Takes `/env` away from `shell`, which has ended.
function Environment.close(shell: Variables)
  local number = numbers[shell]
  if number == nil then return end
  numbers[shell], shells[number] = nil, nil
  local held = files
  if held ~= nil and next(shells) == nil then
    files = nil
    volume_calls.close(held)
    local _ = volume_calls.unmount(held)
  end
end

return Environment
