--- Internal: the files of a [`cosmic.volume`] as a tree that [`./internal/cosmic/ninep_server.tl`] serves. The process that
--- serves them is the only one that reads and writes the database: the others ask it.

local changes = require("internal.cosmic.changes")
local database_locks = require("internal.cosmic.database_locks")
local FileTree = require("internal.cosmic.file_tree")
local Mounts = require("internal.cosmic.mounts")
local sys = require("cosmic.sys")
local type volume_files = require("internal.cosmic.volume_files")

local type Node = volume_files.Node
local type VolumeFiles = volume_files.VolumeFiles

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

local function look_of(node: Node): FileTree.Look
  return {
    kind = if node.kind == "dir" then "dir" elseif node.kind == "link" then "link" else "file" end,
    mode = node.mode, size = node.size, steady = false, modified = node.modified, changed = node.changed, id = node.id,
    target = node.target, nameless = node.path == nil, on_disk = true,
  }
end

--- The path that the file `id` has now.
local function path_of(files: VolumeFiles, id: integer): (string) | (nil, string, integer)
  local node, why, errno = files:held(id)
  if node == nil then return nil, why, errno end
  local path = node.path
  if path == nil then return nil, refused(sys.ENOENT) end
  return path
end

--- Has the disk keep all that was written. The database's log holds it.
--- TODO: use full_fsync where the client asked for that, once a program on macOS uses a served volume: a Tfsync does not say
--- which.
local function keep(files: VolumeFiles): (true) | (false, string, integer)
  local log = files.log
  if log == nil then return true end
  local fd, why, errno = sys.open(Mounts.first(log), sys.O_RDONLY)
  if fd == nil then return false, why, errno end
  local done, sync_why, sync_errno = sys.fsync(fd)
  local _, _ = sys.close(fd)
  if not done then return false, sync_why, sync_errno end
  return true
end

--- The last number below 0 by which an open file has SQLite's locks. The descriptors of this process are not below 0.
local last_key = 0

--- An open file or directory, which stays the same one if it gets another name or loses it.
local class Opened is FileTree.Lockable
  is_dir: boolean
  files: VolumeFiles
  id: integer
  how: FileTree.How
  number: integer
  holder: volume_files.Holder
  key: integer
  --- The prefix of the lock files of the programs here, if the server must take SQLite's locks there for the client; "" if there
  --- are no such files. Nil if the client takes them itself.
  beside?: string
  --- The locks at the lock file, from the first call for one on.
  mut taken?: database_locks.Locks
  --- This file itself.
  mut locks?: FileTree.Lockable

  function look(self): (FileTree.Look) | (nil, string, integer)
    local node, why, errno = self.files:held(self.id)
    if node == nil then return nil, why, errno end
    return look_of(node)
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    if self.is_dir then return nil, refused(sys.EISDIR) end
    return self.files:read(self.id, at, count)
  end

  function write(self, at: integer, data: string): (true) | (false, string, integer)
    local ends, why, errno = self.files:write(self.id, if self.how.appends then nil else at end, data)
    if ends == nil then return false, why, errno end
    return true
  end

  function resize(self, size: integer): (true) | (false, string, integer)
    if not self.how.writes then return false, refused(sys.EINVAL) end
    return self.files:resize(self.id, size)
  end

  function where(self): (string) | (nil, string, integer)
    return path_of(self.files, self.id)
  end

  function sync(self): (true) | (false, string, integer)
    return keep(self.files)
  end

  function close(self, _: boolean): (true) | (false, string, integer)
    local _, _, _ = self.files:lock(self.id, self.holder, "unlock")
    for part = 0, 1 do
      local _, _, _ = self.files:lock_log(self.id, self.key, part, false)
    end
    local _, _, _ = self.files:lock_database(self.id, self.key, 0)
    if self.taken ~= nil then self.taken!:close() end
    return self.files:count(self.id, -1)
  end

  function set(self, mode: integer?, modified: integer?): (true) | (false, string, integer)
    return self.files:set(self.id, mode, modified)
  end

  function lock(self, how: string): (boolean) | (nil, string, integer)
    return self.files:lock(self.id, self.holder, how)
  end

  --- Returns the locks at the lock file, which it opens at the first call. Returns false if `beside` names none, or nil, the reason and
  --- its errno if the file cannot be opened.
  function locked_by(self): (database_locks.Locks | false) | (nil, string, integer)
    local known, beside = self.taken, self.beside
    if known ~= nil then return known end
    if beside == nil or beside == "" then return false end
    local made, why, errno = database_locks.at(Mounts.first(beside .. tostring(self.id) .. "-db"))
    if made == nil then return nil, why, errno end
    self.taken = made
    return made
  end

  function lock_database(self, level: integer): (boolean) | (nil, string, integer)
    local function own(to: integer): (boolean) | (nil, string, integer)
      return self.files:lock_database(self.id, self.key, to)
    end
    local taken, why, errno = self:locked_by()
    if taken == nil then return nil, why, errno end
    if taken == false then return own(level) end
    return taken:go_with(level, own)
  end

  --- A program that is far away has no memory in common with those here, so it has no open log.
  function lock_log(self, part: integer, takes: boolean): (boolean) | (nil, string, integer)
    if self.beside ~= nil then return nil, refused(sys.EOPNOTSUPP) end
    return self.files:lock_log(self.id, self.key, part, takes)
  end

  function reserved(self): (boolean) | (nil, string, integer)
    local taken, why, errno = self:locked_by()
    if taken == nil then return nil, why, errno end
    -- After a program here was killed, the server can keep the locks of that program a little longer than the system does.
    local reserved, files_why, files_errno = self.files:reserved(self.id)
    if reserved == nil then return nil, files_why, files_errno end
    if taken == false or reserved then return reserved end
    return taken:reserved()
  end
end

local class VolumeTree is FileTree.Disk
  files: VolumeFiles
  changes: changes.Count
  --- What `files` calls after each.
  told: function(names: {string}, id: integer?)
  --- As [`Opened.beside`].
  beside?: string
  --- The tree itself.
  mut disk?: FileTree.Disk

  function look(self, path: string): (FileTree.Look) | (nil, string, integer, boolean?)
    local node, why, errno, in_dir = self.files:find(path)
    if node == nil then return nil, why, errno, in_dir end
    return look_of(node)
  end

  function list(self, path: string): ({string: FileTree.Kind}) | (nil, string, integer)
    local found, why, errno = self.files:list(path)
    if found == nil then return nil, why, errno end
    local names: mut {string: FileTree.Kind} = {}
    for name, kind in pairs(found) do
      names[name] = if kind == "dir" then "dir" elseif kind == "link" then "link" else "file" end
    end
    return names
  end

  --- Opens `node`, which was found or made just now.
  function begin(self, node: Node, how: FileTree.How): (FileTree.Open) | (nil, string, integer)
    if node.kind == "link" then return nil, refused(sys.ELOOP) end
    if node.kind == "dir" and how.writes then return nil, refused(sys.EISDIR) end
    local id, why, errno = self.files:open(node, { ...how, empties = how.empties and how.writes })
    if id == nil then return nil, why, errno end
    local counted, count_why, count_errno = self.files:count(id, 1)
    if not counted then return nil, count_why, count_errno end
    last_key = last_key - 1
    local opened: Opened = {
      is_dir = node.kind == "dir", files = self.files, id = id, how = how, number = id, holder = { lock = -1 }, key = last_key, beside = self.beside,
      taken = nil, locks = nil,
    }
    opened.locks = opened
    return opened
  end

  function open(self, path: string, how: FileTree.How): (FileTree.Open) | (nil, string, integer)
    local node, why, errno = self.files:find(path)
    if node == nil then return nil, why, errno end
    return self:begin(node, how)
  end

  function create(self, path: string, how: FileTree.How, mode: integer, new: boolean): (FileTree.Open) | (nil, string, integer)
    while true do
      local node, why, errno = self.files:find(path)
      if node ~= nil then
        if new then return nil, refused(sys.EEXIST) end
        if node.kind == "dir" then return nil, refused(sys.EISDIR) end
        return self:begin(node, how)
      elseif errno ~= sys.ENOENT then
        return nil, why, errno
      end
      local made, make_why, make_errno = self.files:make(path, "file", mode)
      if made ~= nil then return self:begin(made, how) end
      -- Another task made it meanwhile.
      if make_errno ~= sys.EEXIST then return nil, make_why, make_errno end
    end
  end

  function store(self, path: string, mode: integer, data: string, kept: boolean): (true) | (false, string, integer)
    local done, why, errno = self.files:replace(path, mode, data)
    if not done then return false, why, errno end
    if kept then return keep(self.files) end
    return true
  end

  function make_directory(self, path: string, mode: integer): (true) | (false, string, integer)
    local made, why, errno = self.files:make(path, "dir", mode)
    if made == nil then return false, why, errno end
    return true
  end

  function make(self, path: string): (true) | (false, string, integer)
    return self:make_directory(path, 0x1ed)
  end

  function link(self, path: string, target: string): (true) | (false, string, integer)
    if target == "" then return false, refused(sys.ENOENT) end
    if target:find("\0", 1, true) ~= nil then return false, refused(sys.EINVAL) end
    local made, why, errno = self.files:make(path, "link", 0x1ff, target)
    if made == nil then return false, why, errno end
    return true
  end

  function take_away(self, path: string, what: FileTree.Removal): (true) | (false, string, integer)
    if what == "tree" then return self.files:remove_tree(path) end
    if what == "dir" then return self.files:rmdir(path) end
    return self.files:unlink(path)
  end

  function remove(self, path: string): (true) | (false, string, integer)
    local node, why, errno = self.files:find(path)
    if node == nil then return false, why, errno end
    return self:take_away(path, if node.kind == "dir" then "dir" else "file" end)
  end

  function rename(self, from: string, to: string): (true) | (false, string, integer)
    return self.files:rename(from, to, false)
  end

  function rename_new(self, from: string, to: string): (true) | (false, string, integer)
    return self.files:rename(from, to, true)
  end

  function marks(self, ids: {integer: boolean}): ({integer: FileTree.Mark}) | (nil, string, integer)
    return self.files:marks(ids)
  end

  function counted(self, seen: integer): (integer, {FileTree.Change}?) | (nil, integer)
    local count, changed = self.changes:since(seen)
    if count == nil then return nil, changed end
    return count, changed
  end

  --- Has `files` tell it of changes no more.
  function close(self)
    for i, told in ipairs(self.files.told) do
      if told == self.told then
        table.remove(self.files.told, i)
        return
      end
    end
  end

  function path_of(self, id: integer): (string) | (nil, string, integer)
    return path_of(self.files, id)
  end

  function set(self, path: string, mode: integer?, modified: integer?): (true) | (false, string, integer)
    local node, why, errno = self.files:find(path)
    if node == nil then return false, why, errno end
    return self.files:set(node.id, mode, modified)
  end
end

local record volume_tree
  type VolumeTree = VolumeTree
end

--- Returns the tree of `files`, for the tasks of a [`Poll.run`].
function volume_tree.new(files: VolumeFiles): volume_tree.VolumeTree
  local tree: VolumeTree? = nil
  local function told(names: {string}, id: integer?)
    local its = tree!.changes
    local changed: mut {FileTree.Change} = {}
    for _, name in ipairs(names) do
      changed[#changed + 1] = { path = name, what = "name" }
    end
    if id ~= nil then
      local path, _, errno = path_of(files, id)
      if path ~= nil then
        changed[#changed + 1] = { path = path, what = "file" }
      elseif errno ~= sys.ENOENT then
        its:add()
        return
      end
    end
    its:add(changed)
  end
  local made: VolumeTree = { files = files, disk = nil, changes = changes.new(), told = told, beside = nil, whole = nil, hear = nil, fetch = nil, listen = nil }
  tree, made.disk = made, made
  files.told[#files.told + 1] = told
  return made
end

--- Returns `tree` for programs that do not take SQLite's locks at the files here whose names begin with `beside`
--- ([`./internal/cosmic/volume_calls.tl`]), such as those of another computer. It takes them for each. It ends with `tree`.
function volume_tree.far(tree: volume_tree.VolumeTree, beside: string): volume_tree.VolumeTree
  local made: VolumeTree = {
    files = tree.files, disk = nil, changes = tree.changes, told = tree.told, beside = beside, whole = nil, hear = nil, fetch = nil, listen = nil,
  }
  made.disk = made
  return made
end

return volume_tree
