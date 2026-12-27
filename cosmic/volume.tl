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
--- A volume can be encrypted. `Volume.open(path, { key = key })` takes 32 random bytes, and the file then holds nothing that
--- can be read without them: no name, no byte of a file, no history. The volume does not know where the key comes from. A
--- program may keep it in a keychain, seal it with a passphrase ([`cosmic.cipher`]), or get it from a passkey in a web page.
--- To close the volume locks it. `volume:copy(path, { key = key })` makes an encrypted copy of a volume that is not
--- encrypted, history included, and one with a new key. [`Sqlite.open`] tells what the encryption holds and what it does not.
---
---     local key = assert(Rand.entropy(32))
---     do
---       local safe <close> = assert(Volume.open("safe.db", { key = key }))
---       assert(safe:mount("/safe"))
---       assert(Fs.write("/safe/plan.txt", "secret"))
---     end
---     print(Volume.open("safe.db"))  -- nil, and that it is encrypted
---
--- A SQLite database can be one of the files: [`cosmic.sqlite`] opens it by its path, several programs at a time, in
--- write-ahead mode too but for a volume in memory. Close it before the volume is unmounted. One that is open as the volume
--- goes back to a snapshot is read as it was, and open it again to have the one of then.
---
--- What differs from a disk:
---
--- - Only cosmic programs see it. One that [`cosmic.child`] starts has the same volumes at the same places as its
---   parent, and the same current directory. One that lies in a volume runs from a copy beside it, whose path it is told. A volume in
---   memory is the process's own: where another is mounted beneath it, the started program has the directories that lead
---   there, empty and not to be written. A program of the system, such as an editor, does not see the files, though it can have
---   one as a standard stream; started in a directory of a volume, it is in one where it can make no file. One that a
---   policy holds has no volumes, and does not start in a directory of one. A program that is started while an encrypted
---   volume is mounted is given its key through a pipe, which the first program that holds this module reads. In another
---   one, as the second that a shell of the system starts, the volume is locked: each of its paths fails with EACCES, until that
---   program opens it with the key and mounts it there.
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
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local Mounts = require("internal.cosmic.mounts")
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
    local key = self.files.key
    local db, why = Sqlite.open(source, { writable = true, schema = volume_files.Files, key = key })
    if db == nil then return nil, why end
    local back, back_why = volume_history.go_back(db, id)
    if not back then
      local _, _ = db:close()
      return nil, back_why
    end
    -- Its files are not those of today, whatever number they share.
    return { files = volume_files.new(db, self.files.device ~ (id << 40), source, nil, id, key), closed = false }
  end

  --- Writes a copy of the whole volume, its snapshots too, to the new file `path`, as of one moment ([`Sqlite.Handle.snapshot`]).
  --- It has the key of this volume, or `opts.key`. With `opts.replace` it takes the place of a file that is there: not that of
  --- a volume that is open.
  function copy(self, path: string, opts?: Volume.CopyOptions): (true) | (nil, Failure)
    return self.files.db:snapshot(path, opts)
  end

  --- Closes the files of the volume that are open, takes it from every directory, and closes its database. A second close
  --- does nothing.
  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    volume_calls.close(self.files)
    local _ = volume_calls.unmount(self.files)
    self.files.key = nil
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
  --- How [`Volume.Open.copy`] writes its copy.
  type CopyOptions = Sqlite.SnapshotOptions
  --- How [`Volume.open`] opens a volume.
  record OpenOptions
    --- The 32 random bytes that encrypt it. Another length raises.
    key?: string
  end
  --- How one file differs, as [`Volume.Open.changes`] tells it.
  type Change = volume_history.Change
end

--- The volume in `db`, whose file is at `path`, or that is in memory.
local function volume_of(db: volume_files.Files, path: string?, log: string?, device: integer, key?: string): (Open) | (nil, Failure)
  local files = volume_files.new(db, device, path, log, nil, key)
  local begun, why = volume_files.begin(files)
  if not begun then
    local _, _ = db:close()
    return nil, why
  end
  return { files = files, closed = false }
end

--- Opens the volume in the database file `path`, and makes it where there is none. A database of anything else is refused.
--- `opts.key` encrypts a new one, and opens one that was made with it. Without its key, or with another, an encrypted volume
--- fails with [`Sqlite.NOTADB`], and so does a key for a volume that is not encrypted.
function Volume.open(path: string, opts?: Volume.OpenOptions): (Volume.Open) | (nil, Failure)
  local key = if opts ~= nil then opts.key else nil end
  local opened, why = Sqlite.open(path, { writable = true, schema = volume_files.Files, key = key })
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
  return volume_of(db, real, log, (1 << 60) | ((st.dev & 0xffffff) << 32) | (st.ino & 0xffffffff), key)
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

--- The keys that the pipe `pipe` holds ([`Mounts.told`]), for this program alone: "" where that is not open here, or where
--- another program read it.
local function keys_in(pipe: string): string
  local fd = math.tointeger(tonumber(pipe:match("^%d+")))
  if fd == nil or Mounts.told(fd) ~= pipe then return "" end
  local from = Stream.from_fd(fd)
  local keys = assert(Stream.read_all(from))
  assert(from:close())
  return keys
end

--- The database, with no files, of the volumes that [`lead_to`] mounts.
local nothing: Volume.Open? = nil

--- Makes the directories above `directory` that are not there: the program that started this one had them in a volume in
--- memory. Each is a volume with nothing in it, which refuses a change, as what is written there would be lost.
local function lead_to(directory: string)
  local above = Fs.dirname(directory)
  local st, _, errno = sys.stat(above)
  if st ~= nil and st.kind == "dir" then return end
  -- In a volume that is locked nothing is found.
  if st == nil and errno == sys.EACCES then return end
  lead_to(above)
  local empty = nothing or assert(Volume.memory())
  nothing = empty
  in_memory = in_memory + 1
  assert(volume_calls.mount(volume_files.new(empty.files.db, (1 << 61) | in_memory, nil, nil, 0), above))
end

--- Mounts what the variable of [`./internal/cosmic/mounts.tl`] names, and goes to the directory that it names. A program loads
--- this module before its main one where it has that variable (core/main.c).
local function inherit(text: string)
  local pipe, rest = text:match("^([^;]*);(.*)$")
  local fields = volume_calls.unpacked(rest or "")
  local keys = keys_in(pipe or "")
  local at = 1
  local locked = false
  for i = 2, #fields - 4, 5 do
    local directory, resolved, path, snapshot, sealed = fields[i], fields[i + 1], fields[i + 2], fields[i + 3], fields[i + 4]
    if directory == nil or resolved == nil or path == nil or snapshot == nil then break end
    local key: string? = nil
    if sealed == "key" then
      key = keys:sub(at, at + 31)
      at = at + 32
    end
    local volume = inherited[path .. ":" .. snapshot]
    local id = math.tointeger(tonumber(snapshot))
    local bare = sealed == "locked" or (key ~= nil and #key < 32)
    -- One that is mounted twice can be locked at one place alone, where the program that passed it on opened it itself.
    if volume ~= nil and volume.files.locked and not bare then volume = nil end
    if volume == nil then
      local opened, why = nil, nil
      if not bare then opened, why = Volume.open(path, { key = key }) end
      -- The file of one can lie in another that is locked.
      if opened == nil and not bare and not locked then error(why) end
      locked = locked or opened == nil
      volume = opened or { files = volume_files.locked(path, id), closed = false }
      if opened ~= nil and id ~= nil then
        local past = assert(volume:at(id))
        assert(volume:close())
        volume = past
      end
      inherited[path .. ":" .. snapshot] = volume
    end
    lead_to(directory)
    local names: mut {string} = { directory }
    -- A mount at a name that leads through a link gives the name without it too, but the link may not be here.
    local above, _, _ = sys.realpath(Fs.dirname(directory))
    if resolved ~= directory and above ~= nil and above ~= Fs.dirname(resolved) then
      lead_to(resolved)
      names[#names + 1] = resolved
    end
    for _, name in ipairs(names) do
      local mounted, unmounted = volume:mount(name)
      -- Beneath a volume that is locked nothing is found, and so nothing needs to be mounted.
      if not mounted and not (locked and unmounted.errno == sys.EACCES) then error(unmounted) end
    end
  end
  local directory = fields[1]
  if directory ~= nil and directory ~= "" then
    local there, why, errno = sys.chdir(directory)
    -- In a volume that is locked it stays where the system started it, where nothing can be made.
    if not there and not (locked and errno == sys.EACCES) then error(why) end
  end
end

local handed = sys.getenv(Mounts.VARIABLE)
if handed ~= nil then
  -- A program that this one starts is given its own, by cosmic.child.
  assert(sys.setenv(Mounts.VARIABLE, nil))
  inherit(handed)
end

return Volume
