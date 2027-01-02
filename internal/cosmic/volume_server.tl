--- Internal: the storage program's part. It serves the files of a [`cosmic.volume`] that this process has open to each
--- program that it starts, which then opens no database and needs no key. It serves them to any other program too ([`Served.listen`]). This process reads and writes them by itself. Where it shares a database there, it uses what lets its tasks run
--- at a lock (`db:run`, `db:transact`): `db:exec` holds the thread, and who has the lock cannot give it up then.

local Failure = require("cosmic.failure")
local type FileTree = require("internal.cosmic.file_tree")
local Net = require("cosmic.net")
local ninep_server = require("internal.cosmic.ninep_server")
local Poll = require("cosmic.poll")
local private_socket = require("internal.cosmic.private_socket")
local served_files = require("internal.cosmic.served_files")
local sys = require("cosmic.sys")
local type volume_files = require("internal.cosmic.volume_files")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_tree = require("internal.cosmic.volume_tree")

--- Serves `tree` to all that connect to `listener`.
local function answers(tree: FileTree.Tree, listener: Net.Listener): ninep_server.Served
  local function tree_of(_: string): FileTree.Tree return tree end
  return ninep_server.serve(function(_: Net.Conn): ninep_server.TreeOf? return tree_of end, listener, { on_error = function(_: string)
  end })
end

--- A volume that is served.
local class Served
  files: volume_files.VolumeFiles
  tree: volume_tree.VolumeTree
  server: ninep_server.Served
  --- What answers other programs than those that this one starts.
  mut others: mut {ninep_server.Served}
  --- nil where the caller has the listener.
  socket?: private_socket.Private

  --- Serves the files to all that connect at `address` too: a program of another computer, or one that this program did not start.
  --- Returns the address, with the port that the system chose if that was 0, or nil and a Failure if this program cannot listen there.
  function listen(self, address: Net.Address, options?: Net.ListenOptions): (Net.Address) | (nil, Failure)
    local listener, why = Net.listen(address, options)
    if listener == nil then return nil, why end
    local server = answers(volume_tree.far(self.tree, volume_calls.beside(self.files, true)), listener)
    self.others[#self.others + 1] = server
    return listener.address
  end

  --- Ends the connections. The programs that have the files cannot use them any more. A second close does nothing.
  function close(self)
    self.files.served = nil
    self.tree:close()
    local tasks: mut {Poll.Task} = {}
    for _, server in ipairs({ self.server, table.unpack(self.others) }) do
      for task in pairs(server.tasks) do
        tasks[#tasks + 1] = task
      end
      server:close()
    end
    if self.socket ~= nil then self.socket!:close() end
    -- They let go of the files that are open, for which the volume must be open too.
    Poll.shielded(function()
      for _, task in ipairs(tasks) do
        local _, _ = task:join()
      end
    end)
  end

  function __close(self)
    self:close()
  end
end

local record volume_server
  type Served = Served
end

--- Serves `files` in tasks of [`Poll.run`], until what it returns is closed. Close it before the volume. Raises for a volume
--- that another program can open: that one and this would not see each other's locks. The programs that this one starts ask at
--- `listener`, which the caller closes, or at a socket of its own.
function volume_server.serve(files: volume_files.VolumeFiles, listener?: Net.Listener): (Served) | (nil, Failure)
  if not Poll.in_task() then error("volume_server: serve outside a task of Poll.run", 2) end
  if files.locks ~= nil then error("volume_server: the volume is opened without `exclusive`", 2) end
  local socket: private_socket.Private? = nil
  local at = listener
  if at == nil then
    local made, why = private_socket.listen()
    if made == nil then return nil, why end
    socket, at = made, made.listener
  end
  local tree = volume_tree.new(files)
  local server = answers(tree, at)
  files.served = served_files.of_disk(at.address, sys.getpid(), volume_calls.beside(files, true))
  return { files = files, tree = tree, server = server, others = {}, socket = socket }
end

return volume_server
