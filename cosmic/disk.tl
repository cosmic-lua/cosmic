--- Disks: Unix sockets that speak 9P2000.L, the file protocol of Plan 9 as Linux has it (doc/guides/disk.md). A program
--- serves a disk at a socket, and another mounts it at a directory. The programs that mount it, and those that they
--- start, then use its files as any others: they read and write at any offset, make, rename and remove files, lock them,
--- and keep SQLite databases in them.
---
---     Poll.run(function()
---       local volume <close> = assert(Volume.open("notes.db"))
---       local served <close> = assert(Disk.serve("/tmp/notes.sock", volume))
---       local mounted <close> = assert(Disk.mount("/tmp/notes.sock", "/tmp/notes"))
---       assert(Fs.write("/tmp/notes/today", "hello\n"))
---     end)
---
--- - [`Disk.serve`] serves a volume ([`cosmic.volume`]), as `cosmic disk` does.
--- - [`Directory.listen`] serves files that functions say ([`cosmic.directory`]). Each such file is read and written
---   whole, so no database is kept there.
--- - [`Disk.mount`] mounts a disk that any program serves, also one in another language, such as doc/guides/disk.py.
---   `cosmic machine --disk SOCKET` mounts one for a machine.
---
--- Only cosmic programs see a mounted disk, those that hold [`cosmic.volume`], as the `cosmic` tool does. A page has no
--- Unix socket, so it can neither serve nor mount a disk.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local type Volume = require("cosmic.volume")
local MountedFiles = require("internal.cosmic.mounted_files")
local disk_server = require("internal.cosmic.disk_server")
local remote_files = require("internal.cosmic.remote_files")
local volume_calls = require("internal.cosmic.volume_calls")

--- The volumes that this program serves, by the absolute path of their socket. A client here would wait for its own
--- server, so a mount of one of these mounts the volume itself.
local here: mut {string: Volume.Open} = {}

--- Returns the absolute path of `socket`, or `socket` where there is none.
local function absolute_of(socket: string): string
  local absolute, _ = Fs.absolute(socket)
  return absolute or socket
end

--- A disk that is served. Hold it in a `<close>` variable, or close it with `close`.
local class Served
  --- What answers each session. Leave it to `close`.
  server: disk_server.Served
  --- The socket, which goes with it.
  socket: string
  --- The absolute path of the socket.
  absolute: string
  --- Whether it is closed.
  mut closed: boolean

  --- Stops serving, ends each session, and removes the socket. A program that has the disk mounted finds that its files
  --- cannot be read until another serves the socket again. A second close does nothing.
  function close(self)
    if self.closed then return end
    self.closed = true
    self.server:close()
    here[self.absolute] = nil
    local _, _ = Fs.remove(self.socket)
  end

  function __close(self)
    self:close()
  end
end

--- A disk that is mounted. Hold it in a `<close>` variable, or close it with `close`.
local class Mounted
  --- The files of the disk. Leave them to `close`.
  files: MountedFiles.Files
  --- Where they are mounted.
  directory: string
  --- Whether it is closed.
  mut closed: boolean

  --- Takes the disk away from this program, and closes what it has open there. A second close does nothing.
  function close(self)
    if self.closed then return end
    self.closed = true
    local files = self.files
    local _ = volume_calls.unmount(files, self.directory)
    -- A volume of this program's own stays open for it.
    if files.disconnect ~= nil then
      volume_calls.close(files)
      files:disconnect()
    end
  end

  function __close(self)
    self:close()
  end
end

local record Disk
  --- A disk that is served, as [`Disk.serve`] gives it.
  type Served = Served
  --- A disk that is mounted, as [`Disk.mount`] gives it.
  type Mounted = Mounted
end

--- Serves the volume `volume` as a disk at the Unix socket `socket`, in a task of [`Poll.run`], until it is closed. Each
--- connection is a session: what it opened and the locks it took go when it ends, also when its program was killed. The
--- socket has mode 0600 and takes the place of a socket that nobody serves. Programs that open the volume itself agree
--- with the disk's on SQLite's locks. Close the server before the volume.
function Disk.serve(socket: string, volume: Volume.Open): (Disk.Served) | (nil, Failure)
  if not Poll.in_task() then error("disk: Disk.serve outside a task of Poll.run", 2) end
  local listener, why = Net.listen(Net.unix(socket), { mode = 0x180, stale = "replace" })
  if listener == nil then return nil, why end
  local absolute = absolute_of(socket)
  here[absolute] = volume
  return { server = disk_server.serve(volume.files, listener), socket = socket, absolute = absolute, closed = false }
end

--- Mounts the disk at the Unix socket `socket` at `directory`, an absolute path whose parent is there, for this program
--- and the programs that it then starts. What is there already is hidden meanwhile. The disk is asked for nothing until a
--- program uses a path in `directory`; if nobody serves the socket then, that use fails, and a later one tries again.
--- A file that was open when the server went away fails with EIO. A disk that [`Disk.serve`] serves in this program is
--- mounted as its volume, with no socket, as a client here would wait for its own server. That of [`Directory.listen`]
--- in this program would wait so too: [`Directory.serve`] mounts such files here.
function Disk.mount(socket: string, directory: string): (Disk.Mounted) | (nil, Failure)
  local own = here[absolute_of(socket)]
  local files: MountedFiles.Files = if own ~= nil then own.files else remote_files.at(remote_files.served(Net.unix(socket))) end
  local mounted, why, errno = volume_calls.mount(files, directory)
  if not mounted then return nil, Failure.of_errno(errno, why, directory) end
  return { files = files, directory = directory, closed = false }
end

return Disk
