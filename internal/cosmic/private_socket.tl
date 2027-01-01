--- Internal: a socket for the programs that this one starts, which are told where it is.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Mounts = require("internal.cosmic.mounts")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

--- A socket that this program listens at.
local class Private
  listener: Net.Listener
  --- The directory that it is in, which no other user can enter; nil in a page, where it is a port.
  folder: string?

  --- Closes it. A second close does nothing.
  function close(self)
    local _, _ = self.listener:close()
    local folder = self.folder
    if folder ~= nil then local _, _ = Fs.remove_tree(Mounts.first(folder)) end
  end
end

local record private_socket
  type Private = Private
end

--- Listens at a new socket.
function private_socket.listen(): (Private) | (nil, Failure)
  local folder: string? = nil
  local address = Net.tcp("127.0.0.1", 0)
  if not Wasm.here then
    -- The socket has the system's name, and the folder is found by it however the names here change.
    local template = Fs.temp_dir() .. "/cosmic-directory-XXXXXX"
    local made, why, errno = sys.mkdtemp(Mounts.first(template))
    if made == nil then return nil, Failure.of_errno(errno, why, template) end
    local named = Mounts.first_name(made)
    folder = named
    address = Net.unix(named .. "/socket")
  end
  local listener, why = Net.listen(address)
  if listener == nil then
    if folder ~= nil then local _, _ = Fs.remove_tree(Mounts.first(folder)) end
    return nil, why
  end
  return { listener = listener, folder = folder }
end

return private_socket
