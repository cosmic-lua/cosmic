--- A file system in one SQLite database: a tree of files, directories and links whose names and bytes are stored as
--- rows.
---
--- [`Volume.open`] opens or creates a volume, and `volume:mount(directory)` mounts it under a directory in this
--- process. From then on, [`cosmic.fs`] and everything built on it reads and writes the volume's files under that
--- directory, including the shell ([`cosmic.shell`]), [`cosmic.git`] and the checker. It works the same on Linux,
--- macOS and in a web page, and the whole tree is one file to copy, keep or send.
---
---     local home <close> = assert(Volume.open("home.db"))
---     assert(home:mount("/home"))
---     assert(Fs.mkdirs("/home/notes"))
---     assert(Fs.write("/home/notes/today.txt", "hello"))
---     print(Fs.read("/home/notes/today.txt"))  -- hello
---
--- A volume has one owner: the program that opens it has it for itself, until it closes it or ends. Another program gets the
--- files from the owner. [`cosmic.machine`] makes a program the owner of a disk, which the programs that it starts have at the
--- same place, and other programs as the service `disk`. [`cosmic.fs.srv`] gives files to any program. To copy the volume while it is open,
--- the owner calls `volume:copy(path)`.
---
--- Each change is its own transaction, so a program that stops leaves no file half renamed. As on a disk, a change
--- survives a power loss once the file is synced ([`Fs.File.sync`]).
---
--- The volume keeps history in the same file. `volume:snapshot()` marks a moment, and `volume:changes(id)` lists what
--- changed since. `volume:restore(id)` reverts to that snapshot (and can itself be undone). `volume:at(id)` returns
--- the volume as it was at that snapshot, to mount and read. [`cosmic.volume.srv`] makes one each day and shows them all as
--- files.
---
--- A volume that is not encrypted has a checksum for each page of its file. A read of bytes that the disk changed then
--- fails with EIO ([`Sqlite.open`]). One that was made before volumes had checksums gets them in a copy (`volume:copy(path)`).
---
--- A volume can be encrypted. `Volume.open(path, { key = key })` takes 32 random bytes. Without them, nothing in the
--- file can be read: no name, no byte of a file, no history. The volume does not know where the key comes from. A
--- program may keep it in a keychain, seal it with a passphrase ([`cosmic.cipher`]), or get it from a passkey in a web
--- page. Closing the volume locks it. `volume:copy(path, { key = key })` makes an encrypted copy of a volume that is not
--- encrypted, history included, or a copy with a new key. [`Sqlite.open`] says what the encryption protects and what it
--- does not.
---
---     local key = assert(Rand.entropy(32))
---     do
---       local safe <close> = assert(Volume.open("safe.db", { key = key }))
---       assert(safe:mount("/safe"))
---       assert(Fs.write("/safe/plan.txt", "secret"))
---     end
---     print(Volume.open("safe.db"))  -- nil, and that it is encrypted
---
--- A file in a volume can be a SQLite database. [`cosmic.sqlite`] opens it by path,
--- including in write-ahead mode (except for an in-memory volume). Close the database before unmounting the volume. On the disk of
--- `cosmic machine FILE`, use that mode ([`Sqlite.OpenOptions.wal`]) for a database with many short transactions: it
--- takes its locks with few messages to the machine, and reads again what it has read with none.
--- If a database is open when the volume restores a snapshot, it still reads as it was. Reopen it to read the
--- restored state.
---
--- What differs from a disk:
---
--- - Only this process sees a volume, unless it serves the files. A program that it starts finds what the disk has at that place. If the
---   disk of a machine is mounted beneath the volume, the program has the
---   directories that lead there. Directories that the disk lacks hold nothing else, and each refuses a change with
---   EROFS until something is mounted there. A program that is started in a volume's directory runs in a directory where
---   it cannot create files. A program under a policy does not start in a volume's directory.
--- - A program stored in a volume runs from a copy on the disk
---   and receives that copy's path. The copy is not encrypted, even if the volume is. It is removed once the parent
---   has waited for the program or closed it. If the parent was killed, the next such start after the program ends
---   removes it. The program has one more descriptor, 10 or the next that is free, which keeps the copy.
--- - A system program, such as an editor, does not see a volume's files, though it can receive one as a standard stream.
--- - There are no hard links, named pipes or devices. Creating one fails with EPERM.
--- - A file belongs to the user running the program. Its permission bits are stored but not enforced.
--- - The time of the last access is that of the last change.
---
--- While a volume is open, the locks of the SQLite databases in it are in a folder beside it, such as `home.db-locks`. A program
--- that was killed leaves it, and the next one cleans it. Files such as `home.db-lock-7` are of an older cosmic, and can be removed once no program of it has the volume open. The database has two
--- tables: `file` holds one row per file with its `path`, and `piece` holds the file bytes in 16 KiB rows.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local Measured = require("internal.cosmic.measured")
local type MountedFiles = require("internal.cosmic.mounted_files")
local Mounts = require("internal.cosmic.mounts")
local Packed = require("internal.cosmic.packed")
local served_files = require("internal.cosmic.served_files")
local sys = require("cosmic.sys")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_files = require("internal.cosmic.volume_files")
local volume_history = require("internal.cosmic.volume_history")

--- How long an open waits for a program that ends now and still has the volume.
local TAKEN <const> = 2000000000

--- Count of in-memory volumes this process created, used to tell their files apart.
local in_memory = 0

--- An open volume. Hold it in a `<close>` variable, or close it with `close`.
local class Open
  --- The tree in the database. Leave it to the calls of this class.
  files: volume_files.VolumeFiles
  --- Whether the volume is closed.
  mut closed: boolean
  --- The volume whose database this one uses, and which closes it; nil for one that has its own.
  owner?: Open
  --- The open volumes that use the database of this one.
  lent: mut {Open: boolean}

  --- Returns a volume of `files` that uses the database of this one, and ends with it at the latest.
  function lend(self, files: volume_files.VolumeFiles): Open
    local owner = self.owner or self
    local volume: Open = { files = files, closed = false, owner = owner, lent = {} }
    owner.lent[volume] = true
    return volume
  end

  --- Mounts the volume's root at `directory`, an absolute path, for this process. The parent directory must exist.
  --- `directory` itself does not need to exist; if it does, it is hidden while the volume is mounted. A volume can be
  --- mounted at several directories, and within another volume.
  function mount(self, directory: string): (true) | (nil, Failure)
    if self.closed then return nil, Failure.new("the volume is closed", directory) end
    local done, why, errno = volume_calls.mount(self.files, directory)
    if not done then return nil, Failure.of_errno(errno, why, directory) end
    return true
  end

  --- Unmounts the volume from `directory`. Fails if the volume is not mounted there. Open files on the volume stay
  --- open.
  function unmount(self, directory: string): (true) | (nil, Failure)
    if volume_calls.unmount(self.files, directory) then return true end
    return nil, Failure.new("the volume is not mounted here", directory)
  end

  --- Records the volume's current state so you can inspect or restore it later. Copies nothing. Later changes keep
  --- the 16 KiB file pieces they replace until the snapshot is dropped. `name` is for a person.
  ---
  --- `without` lists files and directories of the volume, such as "/cache", that the snapshot leaves out. It has nothing of
  --- them, and keeps nothing that is later deleted or changed there. To it they are files that came later: `changes` lists
  --- them as added, and `restore` removes them.
  function snapshot(self, name?: string, without?: {string}): (Volume.Snapshot) | (nil, Failure)
    return volume_history.take(self.files.db, name or "", without)
  end

  --- Returns every snapshot, oldest first.
  function snapshots(self): ({Volume.Snapshot}) | (nil, Failure)
    return volume_history.list(self.files.db)
  end

  --- Returns the files that differ between snapshot `id` and now, by path. A directory appears only if it was
  --- created, removed, moved or given a different mode.
  function changes(self, id: integer): ({Volume.Change}) | (nil, Failure)
    return volume_history.changes(self.files.db, id)
  end

  --- Compresses the data that snapshots keep, and keeps equal pieces once. Snapshots read as before. It takes many short transactions
  --- and lets other tasks of [`Poll.run`] work between them. Call it after a snapshot, which makes the data kept until then final:
  --- [`cosmic.volume.srv`] does. The file of the volume does not get smaller, but the next changes use the room.
  function pack(self): (true) | (nil, Failure)
    local done, why = volume_history.pack(self.files, function(): boolean return self.closed end)
    -- A close while this waited for the lock could not close the database.
    if self.closed and self.owner == nil then local _, _ = self.files.db:close() end
    if not done then return nil, why end
    return true
  end

  --- Restores every file to its state at snapshot `id` in one transaction. Takes and returns a snapshot first, so
  --- restoring that snapshot undoes this restore. Fails with EROFS on a volume that [`Open.at`] returned. Open
  --- files stay open to the bytes they have at the time.
  function restore(self, id: integer): (Volume.Snapshot) | (nil, Failure)
    return volume_history.restore(self.files, id, "before a return to snapshot " .. tostring(id))
  end

  --- Drops snapshot `id` and any data kept only for it. Other snapshots stay as they are.
  function drop(self, id: integer): (true) | (nil, Failure)
    return volume_history.drop(self.files.db, id)
  end

  --- Returns the volume as it was at snapshot `id`, which you can mount beside the current volume to read. Any write
  --- fails with EROFS. Close it separately from this volume and before dropping the snapshot. Only this process can
  --- read it. The close of the volume that
  --- [`Volume.memory`] or [`Volume.open`] returned closes that snapshot too.
  function at(self, id: integer): (Volume.Open) | (nil, Failure)
    if self.closed then return nil, Failure.new("the volume is closed") end
    local files, missing = volume_history.beside(self.files, id)
    if files == nil then return nil, missing end
    return self:lend(files)
  end

  --- Writes a copy of the whole volume, including its snapshots, to the new file `path`, as of one moment
  --- ([`Sqlite.Handle.snapshot`]). The copy has this volume's key, or `opts.key`. With `opts.replace` it replaces an
  --- existing file, but not the file of an open volume. A copy that is not encrypted has checksums, also if this volume has
  --- none.
  function copy(self, path: string, opts?: Volume.CopyOptions): (true) | (nil, Failure)
    local given: Sqlite.SnapshotOptions = opts or {}
    return self.files.db:snapshot(path, { replace = given.replace, mode = given.mode, key = given.key, checksums = true })
  end

  --- Closes all open files on the volume, unmounts it from every directory, and closes its database. A second close
  --- does nothing.
  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    local owner = self.owner
    if owner ~= nil then
      owner.lent[self] = nil
      -- The mounts and the open files of today are the owner's.
      if self.files == owner.files then return true end
    end
    for volume in pairs(self.lent) do
      local _, _ = volume:close()
    end
    volume_calls.close(self.files)
    local _ = volume_calls.unmount(self.files)
    if owner ~= nil then return volume_history.leave(self.files) end
    return self.files.db:close()
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- The open volumes by their files, which [`Volume.mounted`] finds.
local own: mut {MountedFiles.Files: Open} = setmetatable({}, { __mode = "k" })

local record Volume
  --- An open volume returned by [`Volume.open`].
  type Open = Open
  --- A snapshot of a volume returned by [`Volume.Open.snapshot`].
  type Snapshot = volume_history.Snapshot
  --- How [`Volume.Open.copy`] writes its copy.
  type CopyOptions = Sqlite.SnapshotOptions
  --- How [`Volume.open`] opens a volume.
  record OpenOptions
    --- The 32 random bytes that encrypt the volume. Raises for any other length.
    key?: string
  end
  --- A single file change returned by [`Volume.Open.changes`].
  type Change = volume_history.Change
end

--- Returns an open volume for `db`, whose last commits are in the file `log`; nil for one in memory.
local function volume_of(db: volume_files.Files, log: string?, device: integer): (Open) | (nil, Failure)
  Measured.silent[db.connection] = true
  local files = volume_files.new(db, device, log)
  local begun, why = volume_files.begin(files)
  if not begun then
    local _, _ = db:close()
    return nil, why
  end
  local volume: Open = { files = files, closed = false, owner = nil, lent = {} }
  own[files] = volume
  return volume
end

--- Adds the tables that the volume in the file `path` lacks because an older cosmic made it ([`volume_files.renew`]). Returns false if it is
--- no volume.
local function renewed(path: string, key: string?): (boolean) | (nil, Failure)
  local opened, why = Sqlite.open(path, {
    writable = true, create = false, exclusive = true, key = key, busy_timeout_ns = 0,
  })
  if opened == nil then return nil, why end
  local db <close> = opened
  return volume_files.renew(db)
end

--- Opens the volume at `path` once, for this process alone. Returns nil and a Failure if it cannot, and then has nothing
--- open.
local function opened_once(path: string, key: string?): (Open) | (nil, Failure)
  -- A new database gets its tables in the log, as each later change. Before that switch they would take a journal and two
  -- more rounds of syncs. A database that has something in it is not switched until it is known to be a volume.
  local found, _, _ = sys.stat(path)
  local logs = found == nil or found.size == 0
  local function open(): (volume_files.Files) | (nil, Failure)
    return Sqlite.open(path, {
      writable = true, wal = logs, synchronous = if logs then "normal" else nil end, exclusive = true, schema = volume_files.Files, key = key, checksums = true, busy_timeout_ns = 0,
    })
  end
  local opened, why = open()
  if opened == nil and why.code == nil then
    local volume, unrenewed = renewed(path, key)
    if volume == nil then return nil, unrenewed end
    if volume then opened, why = open() end
  end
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
  -- Commits stay whole if the program stops, and `sync` on a file in the volume flushes it to disk.
  local set, set_why = db:wal()
  if not set then return refused(set_why) end
  local eased, eased_why = db:exec("PRAGMA synchronous = NORMAL")
  if not eased then return refused(eased_why) end
  return volume_of(db, Mounts.first_name(real) .. "-wal", (1 << 60) | ((st.dev & 0xffffff) << 32) | (st.ino & 0xffffffff))
end

--- Opens the volume in the database file `path`, creating it if it does not exist. Refuses a database used for
--- anything else. `opts.key` encrypts a new volume, and opens one that was made with that key. An encrypted volume
--- fails with [`Sqlite.NOTADB`] without its key or with another key. So does a key for a volume that is not encrypted.
---
--- No other program, and no second open in this one, can open the volume until it is closed. An open of a volume that is open waits 2 s, for a program that
--- ends now, and then fails with [`Sqlite.BUSY`].
function Volume.open(path: string, opts?: Volume.OpenOptions): (Volume.Open) | (nil, Failure)
  local key = if opts ~= nil then opts.key else nil end
  local last = Clock.monotonic_ns() + TAKEN
  while true do
    local volume, why = opened_once(path, key)
    if volume ~= nil then return volume end
    if why.code ~= Sqlite.BUSY then return nil, why end
    if Clock.monotonic_ns() >= last then
      return nil, Failure.coded("the volume is open already, and has one owner: ask that program for its files (a `cosmic machine` has them at /dev/machine/disk)", Sqlite.BUSY, nil, nil, path)
    end
    -- Two programs that open it at once can each have a lock that the other needs. Each lets go of its lock, and the waits
    -- differ, so that one of them gets both.
    local slept, unslept = Clock.sleep(Clock.ms(math.random(5, 50)))
    if slept == nil then return nil, unslept end
  end
end

--- Returns a new in-memory volume that is discarded when closed.
function Volume.memory(): (Volume.Open) | (nil, Failure)
  local db, why = Sqlite.memory({ schema = volume_files.Files })
  if db == nil then return nil, why end
  in_memory = in_memory + 1
  return volume_of(db, nil, (1 << 61) | in_memory)
end

--- Returns the volume of this process that is mounted at `directory` once more. It uses the open one, and ends with it. Close
--- it, as one of [`Volume.open`]: the mount stays. Returns nil and a Failure if no volume of this process is mounted there, or if it is a snapshot.
--- It also fails for a volume that another program serves, as `cosmic machine FILE` does: its snapshots are the service at
--- `/dev/machine/dump`.
function Volume.mounted(directory: string): (Volume.Open) | (nil, Failure)
  local files = volume_calls.mounted(directory)
  local volume = if files ~= nil then own[files] else nil end
  if volume == nil or volume.closed then
    return nil, Failure.new("no volume of this program is mounted here (the snapshots of a machine's disk are the service at /dev/machine/dump)", directory)
  end
  return volume:lend(volume.files)
end

--- Mounts what the variable from [`./internal/cosmic/mounts.tl`] lists and changes to the directory it
--- names. When that variable is set, a program loads this module before its main module (core/main.c).
local function inherit(text: string)
  local fields = Packed.unpack(text:match("^[^;]*;(.*)$") or "")
  for i = 2, #fields - 6, 7 do
    local directory, resolved, path = fields[i]!, fields[i + 1]!, fields[i + 2]!
    local kind, base, creates = fields[i + 4]!, fields[i + 5]!, fields[i + 6] == "c"
    if kind == "first" then
      -- The mounts so far are only where the sockets of the others lie.
      volume_calls.begin_anew()
    elseif kind == "served" then
      volume_calls.adopt(served_files.at(path), directory, resolved, base, creates)
    elseif kind == "system" then
      volume_calls.adopt(nil, directory, resolved, path, creates)
    elseif kind == "empty" then
      volume_calls.adopt(volume_files.placeholder(), directory, resolved, "/", creates)
    end
  end
  volume_calls.lead()
  local directory = fields[1]
  if directory ~= nil then
    local there, why, _ = volume_calls.begin_in(directory)
    if not there then error(why) end
  end
end

local handed = sys.getenv(Mounts.VARIABLE)
if handed ~= nil then
  -- Child processes get their own value from cosmic.child. Another program can still read this one (cosmic.proc.srv).
  assert(sys.unsetenv(Mounts.VARIABLE))
  inherit(handed)
end

return Volume
