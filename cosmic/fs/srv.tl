--- The files of a program as files for other computers: all that it has by a path, with what is mounted there. In Plan 9 this
--- is `exportfs`. [`Directory.mount`] with `disk = true` puts them at a path of another program, which then has them as a disk: it makes, renames and
--- removes files, and has links, permission bits, times and locks.
---
---     -- On the computer with the files, in a task of Poll.run:
---     local served <close> = assert(FsSrv.listen(Net.unix("/run/user/1000/names.sock")))
---
---     -- On the other one, where ssh has the socket:
---     local far <close> = assert(Directory.mount("/n/laptop", Net.unix("/tmp/laptop.sock"), { disk = true }))
---     print(assert(Fs.read("/n/laptop/home/ann/plan.md")))
---
--- Who connects can do all that this program can do with files. They can read each key that it can read, and write each
--- program that it can write. So serve only to those who may run programs as you: at a Unix socket in a folder of your own,
--- or to a peer that you checked ([`FsSrv.answer`]). To give less, give a program its own names first: [`Directory.bind`] at `/`.
---
--- - A name leads to what this program finds by it at that time, also after a later [`Directory.bind`] or [`Directory.mount`].
--- - A link is given as it is. The other program follows it among its own names, so one that begins with `/` leads to a file there.
--- - Files of a service that is mounted here, such as `/mnt/acme`, work too, and so do pipes and terminals. A read that waits for an event
---   holds neither program. But an open of a pipe to write, and a write to one that is full, go on after a cancel until somebody reads
---   the pipe or the connection ends.
--- - A lock keeps out the programs of both computers. SQLite's locks are among them, so a database there can be used from
---   both, but not by the other program if the database is in WAL mode and a program here has it open.
--- - A new file gets the permission bits that the umask of both programs leaves.
--- - The other program cannot wait for a change of a file with [`cosmic.watch`], and a file that is open there keeps the path that it was opened by.
--- @public

local type Failure = require("cosmic.failure")
local type FileTree = require("internal.cosmic.file_tree")
local name_tree = require("internal.cosmic.name_tree")
local Net = require("cosmic.net")
local ninep_server = require("internal.cosmic.ninep_server")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")

--- The files as [`FsSrv.listen`] serves them. Hold this in a `<close>` variable, or close it with `close`.
local class Served
  --- The address where it listens, with the port that the system chose if that was 0.
  address: Net.Address
  --- What answers the connections. Leave it to `close`.
  server: ninep_server.Served

  --- Ends each connection, and listens no more. A second close does nothing.
  function close(self)
    self.server:close()
  end

  function __close(self)
    self:close()
  end
end

local record FsSrv
  type Served = Served
end

--- Returns what gives the files to each user.
local function trees(): ninep_server.TreeOf
  local tree = name_tree.new()
  return function(_: string): FileTree.Tree return tree end
end

--- Serves the files to all that connect at `address`, in a task of [`Poll.run`], until what this returns is closed. Returns nil and
--- a Failure if this program cannot listen there.
function FsSrv.listen(address: Net.Address, options?: Net.ListenOptions): (FsSrv.Served) | (nil, Failure)
  if not Poll.in_task() then error("fs: FsSrv.listen outside a task of Poll.run", 2) end
  local listener, why = Net.listen(address, options)
  if listener == nil then return nil, why end
  local tree_of = trees()
  local server = ninep_server.serve(function(_: Net.Conn): ninep_server.TreeOf? return tree_of end, listener, { on_error = function(_: string)
  end })
  return { address = listener.address, server = server }
end

--- Serves the files to the other end of `conn` until it ends, in a task of [`Poll.run`]. The caller checks who that is, and closes
--- `conn`. It can be a connection of a tailnet, or any other two-way stream of bytes:
---
---     local conn <close> = assert(listener:accept())
---     if its_mine(conn:peer()) then FsSrv.answer(conn) end
function FsSrv.answer(conn: Stream.Duplex)
  ninep_server.answer(trees(), conn)
end

return FsSrv
