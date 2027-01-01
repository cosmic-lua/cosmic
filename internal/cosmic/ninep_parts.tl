--- Internal: the parts of a server's files that one connection has. A host that connects a program to a server, and is to
--- give it only some directories there, writes a message first, before the program can write anything: a limit. It holds for
--- all that the connection asks for ([`./internal/cosmic/ninep_server.tl`]). More than one limit can come, each within
--- those before it, so a program can only have less by writing one itself.
---
--- A limit is no message of 9P: in place of a size it has one that no message can have. So another server, which would not
--- keep to it, ends the connection instead.

local FileTree = require("internal.cosmic.file_tree")
local sys = require("cosmic.sys")

--- What a limit begins with. The size of what follows comes next, in 4 bytes, and then the paths with a zero between them.
local MARK <const> = "\xff\xff\xff\xffonly"
--- The bytes before the paths.
local HEAD <const> = #MARK + 4
--- The most bytes of the paths.
local MOST <const> = 1 << 20

--- Returns whether `path` is `above`, or beneath it.
local function is_in(path: string, above: string): boolean
  return above == "/" or path == above or path:sub(1, #above + 1) == above .. "/"
end

local function missing(): string, integer
  return sys.errno_message(sys.ENOENT), sys.ENOENT
end

--- The files of `tree` that are in `parts`. Of a directory above a part only the way to it is there. No part can itself be
--- removed or moved, unless it lies in another one.
---
--- If `tree` is a disk, these are too, and an open file keeps to its path: one that is moved out of the parts has none any more. Who
--- has it open can still read and write it, as on a disk.
local class Limited is FileTree.Disk
  tree: FileTree.Tree
  parts: {string}
  --- `tree` as a disk. Nil for another tree, and then only what each [`FileTree.Tree`] has is asked for here.
  whole_disk?: FileTree.Disk
  --- These files themselves, if they are a disk.
  mut disk?: FileTree.Disk

  --- Returns whether `path` is in a part; `beneath` leaves out the part itself.
  function has(self, path: string, beneath: boolean): boolean
    for _, part in ipairs(self.parts) do
      if is_in(path, part) and not (beneath and path == part) then return true end
    end
    return false
  end

  --- Returns whether `path` is a directory above a part.
  function leads(self, path: string): boolean
    for _, part in ipairs(self.parts) do
      if is_in(part, path) then return true end
    end
    return false
  end

  function look(self, path: string): (FileTree.Look) | (nil, string, integer, boolean?)
    if not self:has(path, false) and not self:leads(path) then
      local why, errno = missing()
      return nil, why, errno, nil
    end
    return self.tree:look(path)
  end

  function list(self, path: string): ({string: FileTree.Kind}) | (nil, string, integer)
    if self:has(path, false) then return self.tree:list(path) end
    if not self:leads(path) then return nil, missing() end
    local all, why, errno = self.tree:list(path)
    if all == nil then return nil, why, errno end
    local names: mut {string: FileTree.Kind} = {}
    for name, kind in pairs(all) do
      if self:leads((if path == "/" then "" else path end) .. "/" .. name) then
        names[name] = kind
      end
    end
    return names
  end

  function open(self, path: string, how: FileTree.How): (FileTree.Open) | (nil, string, integer)
    if self:has(path, false) then return self.tree:open(path, how) end
    if not self:leads(path) then return nil, missing() end
    if how.writes then return nil, sys.errno_message(sys.EISDIR), sys.EISDIR end
    local look, why, errno = self.tree:look(path)
    if look == nil then return nil, why, errno end
    return FileTree.directory(look)
  end

  --- Returns nil if what is at `path` can be made, moved or removed, and otherwise why not.
  function fixed(self, path: string): (string, integer) | (nil)
    if self:has(path, true) then return nil end
    if self:leads(path) then return sys.errno_message(sys.EPERM), sys.EPERM end
    return missing()
  end

  function make(self, path: string): (true) | (false, string, integer)
    local why, errno = self:fixed(path)
    if why ~= nil then return false, why, errno end
    return self.tree:make(path)
  end

  function remove(self, path: string): (true) | (false, string, integer)
    local why, errno = self:fixed(path)
    if why ~= nil then return false, why, errno end
    return self.tree:remove(path)
  end

  function rename(self, from: string, to: string): (true) | (false, string, integer)
    for _, path in ipairs({ from, to }) do
      local why, errno = self:fixed(path)
      if why ~= nil then return false, why, errno end
    end
    return self.tree:rename(from, to)
  end

  --- As `fixed`, for what is to be made at `path`: a directory above a part is there already. A
  --- part that is gone is not made again, as the directory that it was in is not given.
  function taken(self, path: string): (string, integer) | (nil)
    local why, errno = self:fixed(path)
    if why == nil then return nil end
    if errno == sys.EPERM then
      local there, _, _ = self.tree:look(path)
      if there ~= nil then return sys.errno_message(sys.EEXIST), sys.EEXIST end
    end
    return why, errno
  end

  function create(self, path: string, how: FileTree.How, mode: integer, new: boolean): (FileTree.Open) | (nil, string, integer)
    local why, errno = self:taken(path)
    if errno == sys.EEXIST and not new then
      return nil, sys.errno_message(sys.EISDIR), sys.EISDIR
    end
    if why ~= nil then return nil, why, errno end
    return self.whole_disk!:create(path, how, mode, new)
  end

  function store(self, path: string, mode: integer, data: string, kept: boolean): (true) | (false, string, integer)
    local why, errno = self:taken(path)
    if errno == sys.EEXIST then return false, sys.errno_message(sys.EISDIR), sys.EISDIR end
    if why ~= nil then return false, why, errno end
    return self.whole_disk!:store(path, mode, data, kept)
  end

  function make_directory(self, path: string, mode: integer): (true) | (false, string, integer)
    local why, errno = self:taken(path)
    if why ~= nil then return false, why, errno end
    return self.whole_disk!:make_directory(path, mode)
  end

  function link(self, path: string, target: string): (true) | (false, string, integer)
    local why, errno = self:taken(path)
    if why ~= nil then return false, why, errno end
    return self.whole_disk!:link(path, target)
  end

  function take_away(self, path: string, what: FileTree.Removal): (true) | (false, string, integer)
    local why, errno = self:fixed(path)
    if why ~= nil then
      if errno == sys.EPERM then
        local there, gone_why, gone = self:look(path)
        if there == nil then return false, gone_why, gone end
        if what == "file" and there.kind == "dir" then
          return false, sys.errno_message(sys.EISDIR), sys.EISDIR
        end
      end
      return false, why, errno
    end
    return self.whole_disk!:take_away(path, what)
  end

  function rename_new(self, from: string, to: string): (true) | (false, string, integer)
    local why, errno = self:fixed(from)
    if why == nil then why, errno = self:taken(to) end
    if why ~= nil then return false, why, errno! end
    return self.whole_disk!:rename_new(from, to)
  end

  --- Sets what is given also for a part itself, but not for a directory above one.
  function set(self, path: string, mode: integer?, modified: integer?): (true) | (false, string, integer)
    if not self:has(path, false) then
      if self:leads(path) then return false, sys.errno_message(sys.EPERM), sys.EPERM end
      return false, missing()
    end
    return self.whole_disk!:set(path, mode, modified)
  end

  function path_of(self, id: integer): (string) | (nil, string, integer)
    local disk = self.whole_disk!
    if disk.path_of == nil then return nil, missing() end
    local path, why, errno = disk:path_of(id)
    if path == nil then return nil, why, errno end
    if not self:has(path, false) and not self:leads(path) then return nil, missing() end
    return path
  end

  --- A file that is in no part has the mark of one that is gone. That of a directory above a part is always the
  --- same, so that no watch tells of what is beside the part.
  function marks(self, ids: {integer: boolean}): ({integer: FileTree.Mark}) | (nil, string, integer)
    local all, why, errno = self.whole_disk!:marks(ids)
    if all == nil then return nil, why, errno end
    local marks: mut {integer: FileTree.Mark} = {}
    for id, mark in pairs(all) do
      local inside = self:has(mark.name, false)
      marks[id] = if inside then mark else { name = if self:leads(mark.name) then mark.name else "" end, state = "" } end
    end
    return marks
  end

  --- Counts the changes of the whole disk: a watch then looks at the marks, and finds if one of its files changed. What is in no
  --- part is not named.
  function counted(self, seen: integer): (integer, {FileTree.Change}?) | (nil, integer)
    local disk = self.whole_disk!
    if disk.counted == nil then return nil, sys.EOPNOTSUPP end
    local count, changes = disk:counted(seen)
    if count == nil then return nil, changes end
    if changes == nil then return count, nil end
    local named: mut {FileTree.Change} = {}
    for _, change in ipairs(changes) do
      if self:has(change.path, false) or self:leads(change.path) then named[#named + 1] = change end
    end
    return count, named
  end
end

local record ninep_parts
end

--- Returns the limit to `parts`, each an absolute path as [`./internal/cosmic/file_tree.tl`] has it.
function ninep_parts.limit(parts: {string}): string
  local body = table.concat(parts, "\0")
  return MARK .. string.pack("<I4", #body) .. body
end

--- Returns the size of the limit that `bytes` begins with: 0 if it begins with something else, and false if more bytes must
--- come first. Returns nil if it is too long.
function ninep_parts.size(bytes: string): (integer | false)?
  local begins = bytes:sub(1, #MARK)
  if begins ~= MARK:sub(1, #begins) then return 0 end
  if #bytes < HEAD then return false end
  local size = string.unpack("<I4", bytes, #MARK + 1)
  if size > MOST then return nil end
  return if #bytes < HEAD + size then false else HEAD + size end
end

--- Returns the files of `tree` that the whole limit `bytes` leaves. A limit with no path, or with one that is none, leaves
--- nothing there. Its paths begin at the directory `folder` of `tree`.
function ninep_parts.limited(tree: FileTree.Tree, bytes: string, folder: string): FileTree.Tree
  local parts: mut {string} = {}
  for part in bytes:sub(HEAD + 1):gmatch("[^\0]+") do
    if part:byte(1) == 47 then
      parts[#parts + 1] = if folder == "/" then part elseif part == "/" then folder else folder .. part end
    end
  end
  -- A disk that is itself asked for over a connection is not served on as one.
  local disk = if tree.disk ~= nil and tree.disk!.path_of ~= nil and tree.disk!.counted ~= nil then tree.disk else nil end
  local limited: Limited = { tree = tree, parts = parts, whole_disk = disk, disk = nil, whole = nil, hear = nil, fetch = nil, listen = nil }
  if disk ~= nil then limited.disk = limited end
  return limited
end

return ninep_parts
