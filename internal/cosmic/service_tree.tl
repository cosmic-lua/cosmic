--- Internal: the files of all services whose sockets are in one folder, as one tree ([`Directory.mount_services`]): each
--- service is a directory at the root, with the name of its socket less an ending `.sock`. The folder is read at each call,
--- and each service has a connection of its own ([`./internal/cosmic/ninep_client.tl`]), made at the first call for a file
--- in it.

local FileTree = require("internal.cosmic.file_tree")
local Mounts = require("internal.cosmic.mounts")
local ninep_client = require("internal.cosmic.ninep_client")
local sys = require("cosmic.sys")

local ROOT <const>: FileTree.Look = { kind = "dir", mode = 0x16d, size = 0, steady = false, modified = nil }

local class Services is FileTree.Tree
  --- The path that the system has for it ([`Mounts.first_name`]).
  folder: string
  --- The name of a service that is left out; nil for none.
  without?: string
  --- The clients by the paths of the sockets.
  clients: mut {string: FileTree.Tree}

  --- The tree of the service that has `path`, and the path there.
  function service(self, path: string): (FileTree.Tree, string) | (nil, string, integer)
    local name, rest = path:match("^/([^/]+)(.*)$")
    if name ~= nil and name == self.without then
      return nil, sys.errno_message(sys.ENOENT), sys.ENOENT
    end
    for _, ending in ipairs({ ".sock", "" }) do
      local socket = self.folder .. "/" .. (name or "") .. ending
      local there, _ = sys.stat(Mounts.first(socket))
      if there ~= nil and there.kind ~= "dir" then
        local client = self.clients[socket] or ninep_client.new({ kind = "unix", path = socket }, 0)
        self.clients[socket] = client
        return client, if rest == nil or rest == "" then "/" else rest end
      end
    end
    return nil, sys.errno_message(sys.ENOENT), sys.ENOENT
  end

  function look(self, path: string): (FileTree.Look) | (nil, string, integer, boolean?)
    if path == "/" then return ROOT end
    local tree, there, errno = self:service(path)
    if tree == nil then return nil, there, errno, nil end
    -- So nobody waits for the services who only asks which there are.
    if there == "/" then return ROOT end
    return tree:look(there)
  end

  function list(self, path: string): ({string: FileTree.Kind}) | (nil, string, integer)
    if path ~= "/" then
      local tree, there, errno = self:service(path)
      if tree == nil then return nil, there, errno end
      return tree:list(there)
    end
    local entries, why, errno = sys.readdir(Mounts.first(self.folder))
    if entries == nil then return nil, why, errno end
    local names: mut {string: FileTree.Kind} = {}
    for name, kind in pairs(entries) do
      -- `cosmic machine` has the files of the computer beside its sockets.
      if kind == "dir" then continue end
      local service = name:match("^(.+)%.sock$") or name
      if service ~= self.without then names[service] = "dir" end
    end
    return names
  end

  function open(self, path: string, how: FileTree.How): (FileTree.Open) | (nil, string, integer)
    if path ~= "/" then
      local tree, there, errno = self:service(path)
      if tree == nil then return nil, there, errno end
      if there ~= "/" then return tree:open(there, how) end
    end
    if how.writes then return nil, sys.errno_message(sys.EISDIR), sys.EISDIR end
    return FileTree.directory(ROOT)
  end

  --- As [`Services.service`], for a change of `path`. The names of the services themselves are those of their sockets.
  function changed(self, path: string): (FileTree.Tree, string) | (nil, string, integer)
    if FileTree.parent_of(path) == "/" then return nil, sys.errno_message(sys.EPERM), sys.EPERM end
    return self:service(path)
  end

  function make(self, path: string): (true) | (false, string, integer)
    local tree, there, errno = self:changed(path)
    if tree == nil then return false, there, errno end
    return tree:make(there)
  end

  function remove(self, path: string): (true) | (false, string, integer)
    local tree, there, errno = self:changed(path)
    if tree == nil then return false, there, errno end
    return tree:remove(there)
  end

  function rename(self, from: string, to: string): (true) | (false, string, integer)
    local tree, there, errno = self:changed(from)
    if tree == nil then return false, there, errno end
    local other, place, why = self:changed(to)
    if other == nil then return false, place, why end
    -- Each service has files of its own.
    if other ~= tree then return false, sys.errno_message(sys.EXDEV), sys.EXDEV end
    return tree:rename(there, place)
  end
end

local record service_tree
end

--- Returns the tree of the services whose sockets are in `folder`, an absolute path, but for the service `without`. Nothing
--- is asked before the first call.
function service_tree.new(folder: string, without?: string): FileTree.Tree
  local made: Services = { folder = folder, without = without, clients = {}, disk = nil }
  return made
end

return service_tree
