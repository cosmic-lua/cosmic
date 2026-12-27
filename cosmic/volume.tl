--- A file system in one SQLite database: a tree of files, directories and links whose names and bytes are rows.
---
--- [`Volume.open`] opens one, or makes it, and `volume:mount(directory)` puts it under a directory of this process. From
--- then on [`cosmic.fs`], and all that stands on it, reads and writes the volume's files by their paths there: the shell
--- ([`cosmic.shell`]), [`cosmic.git`], the checker. It is the same on Linux, on macOS and in a web page, and the whole
--- tree is one file to copy, to keep or to send.
---
---     local home <close> = assert(Volume.open("home.db"))
---     assert(home:mount("/home"))
---     assert(Fs.mkdirs("/home/notes"))
---     assert(Fs.write("/home/notes/today.txt", "hello"))
---     print(Fs.read("/home/notes/today.txt"))  -- hello
---
--- Several programs can have one volume open at a time. Each change is a transaction of its own, so what one wrote the
--- others read at once, and a program that stops leaves no file half renamed. As on a disk, a change is sure to outlast a
--- loss of power once the file is synced ([`Fs.File.sync`]).
---
--- It keeps history in the same file. `volume:snapshot()` marks a moment, `volume:changes(id)` tells what changed since,
--- `volume:restore(id)` goes back to it, which can itself be undone, and `volume:at(id)` is the volume of then, to mount and
--- read.
---
--- A SQLite database can be one of the files: [`cosmic.sqlite`] opens it by its path, several programs at a time, in
--- write-ahead mode too but for a volume in memory. Close it before the volume is unmounted. One that is open as the volume
--- goes back to a snapshot is read as it was, and open it again to have the one of then.
---
--- What differs from a disk:
---
--- - Only cosmic programs see it. One that [`cosmic.child`] starts has the same volumes at the same places as its
---   parent, and the same current directory. One that lies in a volume runs from a copy beside it, whose path it is told. A volume in
---   memory is the process's own. A program of the system, such as an editor, does not see the files, though it can have
---   one as a standard stream; started in a directory of a volume, it is in one where it can make no file. One that a
---   policy holds has no volumes, and does not start in a directory of one.
--- - There are no hard links, named pipes or devices: to make one fails with EPERM.
--- - A file belongs to the user that runs the program, and its permission bits are kept but refuse nobody.
--- - The time of the last access is that of the last change.
--- - A file that one program removes while another has it open can be used there for 10 seconds more.
---
--- Files whose names begin as the database's, such as `home.db-lock-7`, hold the locks of the volume's files for other
--- programs. They are empty, and can go once no program has the volume open.
---
--- The database's tables are `file`, a row for each with its `path`, and `piece`, the bytes, 16 KiB in each row.

local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local Mounts = require("internal.cosmic.mounts")
local Packed = require("internal.cosmic.packed")
local served_files = require("internal.cosmic.served_files")
local sys = require("cosmic.sys")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_files = require("internal.cosmic.volume_files")
local volume_history = require("internal.cosmic.volume_history")
local Wasm = require("internal.cosmic.wasm")

--- How many volumes in memory this process made, which tells their files apart.
local in_memory = 0

--- An open volume. Hold it in a `<close>` variable, or close it with `close`.
local class Open
  --- The tree in the database. Leave it to the calls of this class.
  files: volume_files.VolumeFiles
  --- Whether the volume is closed.
  mut closed: boolean

  --- Puts the volume's root at `directory`, an absolute path, for this process. The directory above it must be there; one
  --- at `directory` itself need not be, and is hidden while the volume is mounted. A volume can be mounted at several
  --- directories, and within another volume.
  function mount(self, directory: string): (true) | (nil, Failure)
    if self.closed then return nil, Failure.new("the volume is closed", directory) end
    local done, why, errno = volume_calls.mount(self.files, directory)
    if not done then return nil, Failure.of_errno(errno, why, directory) end
    return true
  end

  --- Takes the volume from `directory`; a failure where it is not mounted there. A file of it that is open stays so.
  function unmount(self, directory: string): (true) | (nil, Failure)
    if volume_calls.unmount(self.files, directory) then return true end
    return nil, Failure.new("the volume is not mounted here", directory)
  end

  --- Marks what the volume holds now, so that it can be looked at and gone back to later. It copies nothing: a change made
  --- after it keeps what it replaces, 16 KiB of a file at a time, until the snapshot is dropped. `name` is for a person.
  function snapshot(self, name?: string): (Volume.Snapshot) | (nil, Failure)
    return volume_history.take(self.files.db, name or "")
  end

  --- Every snapshot, the oldest first.
  function snapshots(self): ({Volume.Snapshot}) | (nil, Failure)
    return volume_history.list(self.files.db)
  end

  --- The files that differ between the snapshot `id` and now, by path. A directory is one only where it was made, removed,
  --- moved or given another mode.
  function changes(self, id: integer): ({Volume.Change}) | (nil, Failure)
    return volume_history.changes(self.files.db, id)
  end

  --- Makes every file what it was at the snapshot `id`, in one transaction. It takes a snapshot first and returns it, so
  --- that to restore that one undoes this. A file that is open stays open to the bytes it has then.
  function restore(self, id: integer): (Volume.Snapshot) | (nil, Failure)
    return volume_history.restore(self.files, id, "before a return to snapshot " .. tostring(id))
  end

  --- Forgets the snapshot `id`, and what was kept for it alone. Other snapshots stay as they are.
  function drop(self, id: integer): (true) | (nil, Failure)
    return volume_history.drop(self.files.db, id)
  end

  --- The volume as it was at the snapshot `id`, to mount beside the one of today and read. What would change it fails with
  --- EROFS. It is closed apart from this one, and before the snapshot is dropped. A volume in memory has none.
  function at(self, id: integer): (Volume.Open) | (nil, Failure)
    local source = self.files.source
    if source == nil then
      return nil, Failure.new("a volume in memory is not shown as it was: restore the snapshot")
    end
    local db, why = Sqlite.open(source, { writable = true, schema = volume_files.Files })
    if db == nil then return nil, why end
    local back, back_why = volume_history.go_back(db, id)
    if not back then
      local _, _ = db:close()
      return nil, back_why
    end
    -- Its files are not those of today, whatever number they share.
    return { files = volume_files.new(db, self.files.device ~ (id << 40), source, nil, id), closed = false }
  end

  --- Closes the files of the volume that are open, takes it from every directory, and closes its database. A second close
  --- does nothing.
  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    volume_calls.close(self.files)
    local _ = volume_calls.unmount(self.files)
    return self.files.db:close()
  end

  function __close(self)
    local _, _ = self:close()
  end
end

local record Volume
  --- An open volume, as [`Volume.open`] gives it.
  type Open = Open
  --- A moment of a volume, as [`Volume.Open.snapshot`] takes it.
  type Snapshot = volume_history.Snapshot
  --- How one file differs, as [`Volume.Open.changes`] tells it.
  type Change = volume_history.Change
end

--- The volume in `db`, whose file is at `path`, or that is in memory.
local function volume_of(db: volume_files.Files, path: string?, log: string?, device: integer): (Open) | (nil, Failure)
  local files = volume_files.new(db, device, path, log)
  local begun, why = volume_files.begin(files)
  if not begun then
    local _, _ = db:close()
    return nil, why
  end
  return { files = files, closed = false }
end

--- Opens the volume in the database file `path`, and makes it where there is none. A database of anything else is refused.
function Volume.open(path: string): (Volume.Open) | (nil, Failure)
  local opened, why = Sqlite.open(path, { writable = true, schema = volume_files.Files })
  if opened == nil then return nil, why end
  local db = opened
  local function refused(trouble: Failure): (nil, Failure)
    local _, _ = db:close()
    return nil, trouble
  end
  local real, real_why, real_errno = sys.realpath(path)
  if real == nil then return refused(Failure.of_errno(real_errno, real_why, path)) end
  local st, stat_why, stat_errno = sys.stat(real)
  if st == nil then return refused(Failure.of_errno(stat_errno, stat_why, path)) end
  -- A commit is whole whenever the program stops, and `sync` of a file of the volume is what has the disk keep it.
  local log = real
  if Wasm.here then
    -- A page has no shared memory for a write-ahead log. Its files change on the storage only as the program waits or
    -- syncs, all at once, so the journal is for a program that stops in a transaction.
    local set, set_why = db:exec("PRAGMA journal_mode = PERSIST; PRAGMA synchronous = OFF")
    if not set then return refused(set_why) end
  else
    log = real .. "-wal"
    local set, set_why = db:wal()
    if not set then return refused(set_why) end
    local eased, eased_why = db:exec("PRAGMA synchronous = NORMAL")
    if not eased then return refused(eased_why) end
  end
  return volume_of(db, real, log, (1 << 60) | ((st.dev & 0xffffff) << 32) | (st.ino & 0xffffffff))
end

--- A new volume in memory, gone once it is closed.
function Volume.memory(): (Volume.Open) | (nil, Failure)
  local db, why = Sqlite.memory({ schema = volume_files.Files })
  if db == nil then return nil, why end
  in_memory = in_memory + 1
  return volume_of(db, nil, nil, (1 << 61) | in_memory)
end

--- The volumes that the program that started this one had mounted, open while this one runs.
local inherited: mut {string: Volume.Open} = {}

--- Mounts what the variable of [`./internal/cosmic/mounts.tl`] names, and goes to the directory that it names. A program loads
--- this module before its main one where it has that variable (core/main.c).
local function inherit(text: string)
  local fields = Packed.unpack(text)
  for i = 2, #fields - 2, 3 do
    local directory, path, snapshot = fields[i], fields[i + 1], fields[i + 2]
    if directory == nil or path == nil or snapshot == nil then break end
    if snapshot == "served" then
      local mounted, why, errno = volume_calls.mount(served_files.at(path), directory)
      if not mounted then error(tostring(Failure.of_errno(errno, why, directory))) end
      continue
    end
    local volume = inherited[path .. ":" .. snapshot]
    if volume == nil then
      volume = assert(Volume.open(path))
      local id = math.tointeger(tonumber(snapshot))
      if id ~= nil then
        local past = assert(volume:at(id))
        assert(volume:close())
        volume = past
      end
      inherited[path .. ":" .. snapshot] = volume
    end
    assert(volume:mount(directory))
  end
  local directory = fields[1]
  if directory ~= nil and directory ~= "" then assert(sys.chdir(directory)) end
end

local handed = sys.getenv(Mounts.VARIABLE)
if handed ~= nil then
  -- A program that this one starts is given its own, by cosmic.child.
  assert(sys.setenv(Mounts.VARIABLE, nil))
  inherit(handed)
end

return Volume
