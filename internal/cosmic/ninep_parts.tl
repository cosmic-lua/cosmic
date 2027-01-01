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
--- removed or moved.
local class Limited is FileTree.Tree
  tree: FileTree.Tree
  parts: {string}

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
--- nothing there.
function ninep_parts.limited(tree: FileTree.Tree, bytes: string): FileTree.Tree
  local parts: mut {string} = {}
  for part in bytes:sub(HEAD + 1):gmatch("[^\0]+") do
    if part:byte(1) == 47 then parts[#parts + 1] = part end
  end
  -- TODO: limit what only a disk can do too, before a served disk ([`./internal/cosmic/volume_server.tl`]) has a program under
  -- a new root. Until then the server refuses that here.
  local limited: Limited = { tree = tree, parts = parts, disk = nil }
  return limited
end

return ninep_parts
