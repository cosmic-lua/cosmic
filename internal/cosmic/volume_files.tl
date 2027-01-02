--- Internal: the files of a [`cosmic.volume`], as rows of its database.
---
--- A path here is one within the volume: absolute, `/` for the volume's root, with no empty part, `.`, `..` or slash at its
--- end, and no link above its last part. [`./internal/cosmic/volume_calls.tl`] makes such a path of what a program
--- names. Each change is one transaction, so another program sees all of it or none. A refusal is one of
--- [`cosmic.sys`]: why, and an errno.

local Failure = require("cosmic.failure")
local Measured = require("internal.cosmic.measured")
local MountedFiles = require("internal.cosmic.mounted_files")
local Mounts = require("internal.cosmic.mounts")
local Socket = require("internal.cosmic.socket")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")

--- The part of the tables that a volume does not have if it was made before kept pieces had blocks ([`Module.renew`]).
local BLOCKS <const> = [[
  CREATE TABLE block (id INTEGER PRIMARY KEY, hash BLOB NOT NULL UNIQUE, bytes BLOB NOT NULL) STRICT;
  CREATE INDEX piece_was_block ON piece_was (block) WHERE block IS NOT NULL;
  CREATE TRIGGER block_unused AFTER DELETE ON piece_was WHEN old.block IS NOT NULL BEGIN
    DELETE FROM block WHERE id = old.block AND NOT EXISTS (SELECT 1 FROM piece_was WHERE block = old.block);
  END;
]]

--- `path` is NULL for a file that has no name any more and may still be open. A file's bytes are in pieces of
--- [`PIECE`] bytes: piece N of file F has the id F * 2^24 + N. The last piece holds what there is, and one that is
--- missing or short is read as zeros up to `size`. An id is never used again.
---
--- A snapshot copies nothing when it is taken. The first change after it of a row that it holds puts the old row in `file_was`
--- or `piece_was`, by triggers, for the newest snapshot alone. So a row as it was at a snapshot is the one kept for that
--- snapshot, else for the first later one that has it, else the row of today. A kept row with no `path`, or no `bytes`,
--- says that there was none. [`History.pack`] moves the bytes of a kept piece to a row of `block`, deflated, which all
--- pieces with the same bytes share, and `block` is then its id. The last piece of it that goes takes the row with it. Files with an id past `last_file` came later. The bytes of a file that had no name at the newest
--- snapshot are kept where an older one had it by a name, as it stands on them.
local schema Files = [[
  CREATE TABLE file (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    path TEXT UNIQUE,
    kind TEXT NOT NULL CHECK (kind IN ('file', 'dir', 'link')),
    mode INTEGER NOT NULL,
    size INTEGER NOT NULL DEFAULT 0,
    modified INTEGER NOT NULL,
    changed INTEGER NOT NULL,
    target TEXT,
    directory TEXT
  ) STRICT;
  CREATE INDEX file_directory ON file (directory);
  CREATE INDEX file_unnamed ON file (changed) WHERE path IS NULL;
  CREATE TABLE piece (id INTEGER PRIMARY KEY, bytes BLOB NOT NULL) STRICT;
  CREATE TRIGGER file_deleted AFTER DELETE ON file BEGIN
    DELETE FROM piece WHERE id >= old.id << 24 AND id < (old.id + 1) << 24;
  END;

  CREATE TABLE snapshot (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    taken INTEGER NOT NULL,
    last_file INTEGER NOT NULL
  ) STRICT;
  CREATE TABLE file_was (
    id INTEGER NOT NULL,
    snapshot INTEGER NOT NULL,
    path TEXT,
    kind TEXT NOT NULL,
    mode INTEGER NOT NULL,
    size INTEGER NOT NULL,
    modified INTEGER NOT NULL,
    changed INTEGER NOT NULL,
    target TEXT,
    directory TEXT,
    PRIMARY KEY (id, snapshot)
  ) STRICT, WITHOUT ROWID;
  CREATE INDEX file_was_path ON file_was (path);
  CREATE INDEX file_was_directory ON file_was (directory);
  CREATE INDEX file_was_snapshot ON file_was (snapshot);
  CREATE TABLE piece_was (
    id INTEGER NOT NULL,
    snapshot INTEGER NOT NULL,
    bytes BLOB,
    block INTEGER,
    PRIMARY KEY (id, snapshot)
  ) STRICT;
  CREATE INDEX piece_was_snapshot ON piece_was (snapshot);
]] .. BLOCKS .. [[
  CREATE TRIGGER file_kept_at_update BEFORE UPDATE ON file BEGIN
    INSERT INTO file_was (id, snapshot, path, kind, mode, size, modified, changed, target, directory)
      SELECT old.id, s.id, old.path, old.kind, old.mode, old.size, old.modified, old.changed, old.target, old.directory
      FROM snapshot s WHERE s.id = (SELECT max(id) FROM snapshot) AND old.id <= s.last_file
        AND NOT EXISTS (SELECT 1 FROM file_was w WHERE w.id = old.id AND w.snapshot = s.id);
  END;
  CREATE TRIGGER file_kept_at_delete BEFORE DELETE ON file BEGIN
    INSERT INTO file_was (id, snapshot, path, kind, mode, size, modified, changed, target, directory)
      SELECT old.id, s.id, old.path, old.kind, old.mode, old.size, old.modified, old.changed, old.target, old.directory
      FROM snapshot s WHERE s.id = (SELECT max(id) FROM snapshot) AND old.id <= s.last_file
        AND NOT EXISTS (SELECT 1 FROM file_was w WHERE w.id = old.id AND w.snapshot = s.id);
  END;
  CREATE TRIGGER file_kept_at_insert AFTER INSERT ON file BEGIN
    INSERT INTO file_was (id, snapshot, path, kind, mode, size, modified, changed, target, directory)
      SELECT new.id, s.id, NULL, new.kind, 0, 0, 0, 0, NULL, NULL
      FROM snapshot s WHERE s.id = (SELECT max(id) FROM snapshot) AND new.id <= s.last_file
        AND NOT EXISTS (SELECT 1 FROM file_was w WHERE w.id = new.id AND w.snapshot = s.id);
  END;
  CREATE TRIGGER piece_kept_at_update BEFORE UPDATE ON piece BEGIN
    INSERT INTO piece_was (id, snapshot, bytes) SELECT old.id, s.id, old.bytes
      FROM snapshot s WHERE s.id = (SELECT max(id) FROM snapshot) AND old.id >> 24 <= s.last_file
        AND NOT EXISTS (SELECT 1 FROM piece_was w WHERE w.id = old.id AND w.snapshot = s.id)
        AND (NOT EXISTS (SELECT 1 FROM file_was w WHERE w.id = old.id >> 24 AND w.snapshot = s.id AND w.path IS NULL)
          OR EXISTS (SELECT 1 FROM file_was w WHERE w.id = old.id >> 24 AND w.path IS NOT NULL));
  END;
  CREATE TRIGGER piece_kept_at_delete BEFORE DELETE ON piece BEGIN
    INSERT INTO piece_was (id, snapshot, bytes) SELECT old.id, s.id, old.bytes
      FROM snapshot s WHERE s.id = (SELECT max(id) FROM snapshot) AND old.id >> 24 <= s.last_file
        AND NOT EXISTS (SELECT 1 FROM piece_was w WHERE w.id = old.id AND w.snapshot = s.id)
        AND (NOT EXISTS (SELECT 1 FROM file_was w WHERE w.id = old.id >> 24 AND w.snapshot = s.id AND w.path IS NULL)
          OR EXISTS (SELECT 1 FROM file_was w WHERE w.id = old.id >> 24 AND w.path IS NOT NULL));
  END;
  CREATE TRIGGER piece_kept_at_insert AFTER INSERT ON piece BEGIN
    INSERT INTO piece_was (id, snapshot, bytes) SELECT new.id, s.id, NULL
      FROM snapshot s WHERE s.id = (SELECT max(id) FROM snapshot) AND new.id >> 24 <= s.last_file
        AND NOT EXISTS (SELECT 1 FROM piece_was w WHERE w.id = new.id AND w.snapshot = s.id)
        AND (NOT EXISTS (SELECT 1 FROM file_was w WHERE w.id = new.id >> 24 AND w.snapshot = s.id AND w.path IS NULL)
          OR EXISTS (SELECT 1 FROM file_was w WHERE w.id = new.id >> 24 AND w.path IS NOT NULL));
  END;
]]

--- How many bytes a piece holds. A write of a few bytes writes its whole piece, and a read of a large file reads a row for
--- each.
local PIECE <const> = 16384
local PIECE_BITS <const> = 24

--- How long a file with no name is kept for other programs that may read it still, in nanoseconds.
local UNNAMED_FOR <const> = 10000000000

--- How many pieces of files with no name one transaction deletes at first, and in each try after it where the disk is too full for
--- its journal: a page's disk has room for a short one (`ROOM` in core/wasm/host.mjs).
local SWEPT_AT_ONCE <const>: {integer} = { 256, 16, 1 }

--- How many pieces at most one transaction deletes if other programs have the volume from this one, and wait meanwhile.
local SWEPT_BETWEEN <const> = 32

--- The `changed` of a file of which some pieces are deleted already: nobody can read it any more. Statements below have it as it is.
local GOING <const> = -1

--- Errnos that Linux, macOS and WASI's libc agree on, or that [`cosmic.sys`] does not name.
local EIO <const> = 5
local EBUSY <const> = 16

--- The maximum number of bytes in the target of a link.
local LONGEST <const> = 4095
local EFBIG <const> = 27
local EROFS <const> = 30

--- SQLite's code for a disk or a database with no room.
local SQLITE_FULL <const> = 13

local S_IFREG <const> = 0x8000
local S_IFDIR <const> = 0x4000
local S_IFLNK <const> = 0xa000

--- A row of the table `file`.
local type Node = MountedFiles.Node

local function node_of(row: Sqlite.Row): Node
  local kind = row:text(3)
  return {
    id = row:integer(1),
    path = row:as_text(2),
    kind = if kind == "dir" then "dir" elseif kind == "link" then "link" else "file" end,
    mode = row:integer(4),
    size = row:integer(5),
    modified = row:integer(6),
    changed = row:integer(7),
    target = row:as_text(8) or "",
  }
end

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- What a call of the database that failed is as one of the system.
local function broken(why: Failure?): string, integer
  local errno = if why ~= nil and why.code == SQLITE_FULL then sys.ENOSPC else EIO end
  return sys.errno_message(errno) .. (if why ~= nil then ": " .. why.message else "" end), errno
end

--- The time now, in nanoseconds since the epoch. The column `changed` moves on with each change even where the clock does
--- not, so that a watch can tell by it.
local function now(): integer
  return (assert(sys.clock_gettime(sys.CLOCK_REALTIME)))
end

--- What the column `directory` holds for a file at `path`: the directory that it is in, with a slash at the end.
local function directory_of(path: string): string
  return (path:match("^(.*/)")!)
end

--- The path of `name` in the directory `path`.
local function joined(path: string, name: string): string
  return if path == "/" then "/" .. name else path .. "/" .. name end
end

--- The first path past every path beneath `path`: "0" is the byte after "/".
local function past(path: string): string
  return path .. "0"
end

--- Returns at most `count` bytes from `at` on of a file whose pieces are `rows`: each has the size of the file, the number of a
--- piece and its bytes.
local function joined_pieces(rows: {Sqlite.Row}, at: integer, count: integer): string
  local most = math.min(count, rows[1]!:integer(1) - at)
  if most <= 0 then return "" end
  local parts: mut {string} = {}
  local done = 0
  -- Adds zeros up to the place `upto`, for the pieces that are missing or short.
  local function zeros(upto: integer)
    if done < upto then
      parts[#parts + 1] = ("\0"):rep(upto - done)
      done = upto
    end
  end
  for _, row in ipairs(rows) do
    if row:null(2) then break end
    local start = row:integer(2) * PIECE - at
    zeros(math.min(math.max(start, 0), most))
    local bytes = row:blob(3)
    local from = done - start
    if from < #bytes and done < most then
      local part = if from == 0 and #bytes <= most - done then bytes else bytes:sub(from + 1, from + most - done) end
      parts[#parts + 1] = part
      done = done + #part
    end
  end
  zeros(most)
  if #parts == 1 then return parts[1]! end
  return table.concat(parts)
end

--- A refusal carried out of a transaction.
local record Refusal
  why: string
  errno: integer
end

--- SQLite's levels of a database's lock.
local SHARED <const> = 1
local RESERVED <const> = 2
local PENDING <const> = 3
local EXCLUSIVE <const> = 4

local type Holder = MountedFiles.Holder

--- Whether a task deletes files with no name now ([`VolumeFiles.sweep`]).
local class Sweep
  mut going: boolean
  --- Whether another file lost its name, or was closed, after the task looked for them.
  mut again: boolean

  function __close(self)
    self.going = false
  end
end

local class VolumeFiles is MountedFiles.Files
  db: Files
  --- The number every [`sys.Stat`] of a file here has as its device.
  device: integer
  --- What the names of the files that stand for locks begin with, beside the database; nil for one that nobody but
  --- this process has: in memory, or opened with `exclusive`.
  locks: string?
  --- The file that holds the last commits; nil in memory.
  log: string?
  --- The database's own file, absolute and with no link on the way; nil for one that another program cannot open.
  source: string?
  --- Whether it only stands for a directory that leads to a volume ([`VolumeCalls.lead`]).
  mut placeholder: boolean
  --- The snapshot this is the volume of, which nothing changes; nil for the volume of today.
  snapshot: integer?
  --- What the names of the views end with by which `db`, the connection of today's volume, shows the snapshot
  --- ([`History.beside`]); "" for tables, or for a connection of its own.
  views: string
  --- What [`VolumeFiles.reads`] made of each statement.
  statements: mut {string: string}
  --- The key that its database is encrypted with, for a program or a volume that opens it again.
  mut key: string?
  --- Whether it stands for an encrypted volume whose key this program was not given: nothing in it is found, and EACCES
  --- says so.
  mut locked: boolean
  --- Who holds a lock of each file, where `locks` is nil: true for an exclusive one.
  held_locks: mut {integer: mut {Holder: boolean}}
  --- SQLite's lock levels of each database that is a file here, by descriptor, or by a number below 0 of who
  --- has it open in another program ([`./internal/cosmic/volume_tree.tl`]), where `locks` is nil.
  database_locks: mut {integer: mut {integer: integer}}
  --- Who has each lock of a database's write-ahead log, by twice the number of the database and the part.
  log_locks: mut {integer: integer}
  --- Whether the change that is made found files with no name for [`sweep`].
  mut unswept: boolean
  sweeping: Sweep
  --- How many descriptors of this process each file has.
  opens: mut {integer: integer}
  --- The locks that tell other programs of open files with no name ([`VolumeFiles.claim`]).
  claims: mut {integer: integer}

  --- Returns the statement `sql` with the names of the tables or the views of this volume in place of `@file` and `@piece`.
  function reads(self, sql: string): string
    local named = self.statements[sql]
    if named == nil then
      named = (sql:gsub("@(%l+)", "%1" .. self.views))
      self.statements[sql] = named
    end
    return named
  end

  --- Runs `work` in one transaction. It returns nothing where it is done, and why and an errno where it is refused.
  --- `names` and `id` say what changes, as [`MountedFiles.Files.told`] has it.
  function change(self, names: {string}, id: integer?, work: function(Files): (string, integer) | (nil)): (true) | (false, string, integer)
    if self.snapshot ~= nil then return false, refused(EROFS) end
    local refusal: Refusal = { why = "", errno = 0 }
    self.unswept = false
    local done, why = self.db:transact(function(): (true) | (nil, Failure)
      local said, errno = work(self.db)
      if said == nil then return true end
      refusal = { why = said, errno = errno }
      return nil, Failure.new(said)
    end)
    if done then
      self:tell(names, id)
      if self.unswept then self:sweep() end
      return true
    end
    if refusal.errno ~= 0 then return false, refusal.why, refusal.errno end
    return false, broken(why)
  end

  --- Has those who watch know of a change, as [`MountedFiles.Files.told`] has it.
  function tell(self, names: {string}, id: integer?)
    for _, told in ipairs(self.told) do
      told(names, id)
    end
  end

  function marks(self, ids: {integer: boolean}): ({integer: MountedFiles.Mark}) | (nil, string, integer)
    local marks: mut {integer: MountedFiles.Mark} = {}
    -- What wakes a watch of a volume is a write to its log, which comes before the commit is there to read. So this takes
    -- the lock of who writes, and waits until that one is through.
    local done, why = self.db:transact(function(): (true) | (nil, Failure)
      for id, whole in pairs(ids) do
        -- Each name that comes to a directory or goes changes its own time; a write to a file there changes the file's.
        local row, row_why = self.db:one(self:reads(
          "SELECT path, changed, (SELECT coalesce(sum(f.changed & 0xffffffff), 0) FROM @file f WHERE ?2 AND f.kind <> 'dir' " ..
            "AND f.directory = CASE d.path WHEN '/' THEN '/' ELSE d.path || '/' END) FROM @file d WHERE id = ?1"), { id, if whole then 1 else 0 end })
        if row == nil and row_why ~= nil then return nil, row_why end
        local name = if row ~= nil then row:as_text(1) else nil end
        if row == nil or name == nil then
          marks[id] = { name = "", state = "" }
          continue
        end
        marks[id] = { name = name, state = ("%d %d"):format(row:integer(2), row:integer(3)) }
      end
      return true
    end, if self.snapshot ~= nil then "deferred" else "immediate" end)
    if not done then return nil, broken(why) end
    return marks
  end

  --- What is at `path`, or nil and ENOENT.
  function find(self, path: string): (Node) | (nil, string, integer, boolean?)
    local lost, errno = refused(if self.locked then sys.EACCES else sys.ENOENT end)
    if not self.locked then
      local row, why = self.db:one(self:reads("SELECT id, path, kind, mode, size, modified, changed, target FROM @file WHERE path = ?1"), { path })
      if row ~= nil then return node_of(row) end
      if why ~= nil then lost, errno = broken(why) end
    end
    return nil, lost, errno, nil
  end

  --- The file `id`, which may have lost its name; ENOENT where it is gone for good.
  function held(self, id: integer): (Node) | (nil, string, integer)
    local row, why = self.db:one(self:reads("SELECT id, path, kind, mode, size, modified, changed, target FROM @file WHERE id = ?1 AND changed <> ?2"), { id, GOING })
    if row ~= nil then return node_of(row) end
    if why ~= nil then return nil, broken(why) end
    return nil, refused(sys.ENOENT)
  end

  function stat(self, node: Node): sys.Stat
    local kind_bits = if node.kind == "dir" then S_IFDIR elseif node.kind == "link" then S_IFLNK else S_IFREG end
    local modified, modified_ns = node.modified // 1000000000, node.modified % 1000000000
    return {
      size = node.size,
      mode = kind_bits | node.mode,
      kind = node.kind,
      mtime = modified,
      mtime_ns = modified_ns,
      atime = modified,
      atime_ns = modified_ns,
      ctime = node.changed // 1000000000,
      ctime_ns = node.changed % 1000000000,
      ino = node.id,
      dev = self.device,
      nlink = if node.path == nil then 0 else 1 end,
      uid = sys.geteuid(),
      gid = sys.getegid(),
    }
  end

  --- The names in the directory `path` and what each is.
  function list(self, path: string): (mut {string: sys.Kind}) | (nil, string, integer)
    local prefix = joined(path, "")
    local rows, why = self.db:rows(self:reads("SELECT CAST(path AS BLOB), kind FROM @file WHERE directory = ?1"), { prefix })
    if rows == nil then return nil, broken(why) end
    local names: mut {string: sys.Kind} = {}
    for _, row in ipairs(rows) do
      local kind = row:text(2)
      names[row:bytes(1):sub(#prefix + 1)] = if kind == "dir" then "dir" elseif kind == "link" then "link" else "file" end
    end
    return names
  end

  function open_new(self, path: string, _: MountedFiles.Opening, mode: integer, _: boolean): (integer) | (nil, string, integer)
    local node, why, errno = self:make(path, "file", mode)
    if node == nil then return nil, why, errno end
    return node.id
  end

  function open(self, node: Node, how: MountedFiles.Opening): (integer) | (nil, string, integer)
    if how.empties then
      local cut, why, errno = self:resize(node.id, 0)
      if not cut then return nil, why, errno end
    end
    return node.id
  end

  function settle(self, _: integer): (true) | (false, string, integer)
    return true
  end

  --- Marks the directory that holds `path` changed at `at`. Nothing where it is one; else why there can be nothing at `path`.
  function touch(self, path: string, at: integer): (string, integer) | (nil)
    local directory = path:match("^(.+)/[^/]*$") or "/"
    local done, why = self.db:run("UPDATE file SET modified = ?2, changed = max(?2, changed + 1) WHERE path = ?1 AND kind = 'dir'", { directory, at })
    if not done then return broken(why) end
    if self.db:changes() == 1 then return nil end
    local there, said, errno = self:find(directory)
    if there == nil then return said, errno end
    return refused(sys.ENOTDIR)
  end

  --- Makes `path` a new, empty `kind`; EEXIST where something is there.
  function make(self, path: string, kind: sys.Kind, mode: integer, target?: string): (Node) | (nil, string, integer)
    -- As Linux has it. 9P has no place for one of 64 KiB.
    if target ~= nil and #target > LONGEST then return nil, refused(Socket.ENAMETOOLONG) end
    local made: Node? = nil
    local done, said, code = self:change({ path }, nil, function(db: Files): (string, integer) | (nil)
      local there, find_why, find_errno = self:find(path)
      if there ~= nil then return refused(sys.EEXIST) end
      if find_errno ~= sys.ENOENT then return find_why, find_errno end
      local at = now()
      local lost, errno = self:touch(path, at)
      if lost ~= nil then return lost, errno end
      local size = if target ~= nil then #target else 0 end
      local values: {Sqlite.Param} = { path, kind, mode & 0xfff, size, at, target or Sqlite.NULL, directory_of(path) }
      local put, why = db:run("INSERT INTO file (path, kind, mode, size, modified, changed, target, directory) " ..
          "VALUES (?1, ?2, ?3, ?4, ?5, ?5, ?6, ?7)", values)
      if not put then return broken(why) end
      made = {
        id = db:last_insert_rowid(),
        path = path,
        kind = kind,
        mode = mode & 0xfff,
        size = size,
        modified = at,
        changed = at,
        target = target or "",
      }
      return nil
    end)
    if not done then return nil, said, code end
    return made!
  end

  --- Makes a file with the bytes `data` at `path`, in the place of the file that is there. Who has that one open keeps it.
  function replace(self, path: string, mode: integer, data: string): (true) | (false, string, integer)
    return self:change({ path }, nil, function(db: Files): (string, integer) | (nil)
      if #data > (PIECE << PIECE_BITS) then return refused(EFBIG) end
      local at = now()
      local there, find_why, find_errno = self:find(path)
      if there ~= nil then
        if there.kind == "dir" then return refused(sys.EISDIR) end
        if there.kind == "link" then return refused(sys.ELOOP) end
        local gone, gone_errno = self:unname(path, false, at)
        if gone ~= nil then return gone, gone_errno end
      elseif find_errno ~= sys.ENOENT then
        return find_why, find_errno
      end
      local lost, errno = self:touch(path, at)
      if lost ~= nil then return lost, errno end
      local put, why = db:run("INSERT INTO file (path, kind, mode, size, modified, changed, directory) VALUES (?1, 'file', ?2, ?3, ?4, ?4, ?5)",
        { path, mode & 0xfff, #data, at, directory_of(path) })
      if not put then return broken(why) end
      local base = db:last_insert_rowid() << PIECE_BITS
      for from = 1, #data, PIECE do
        local bytes = if #data <= PIECE then data else data:sub(from, from + PIECE - 1) end
        local wrote, write_why = db:run("INSERT INTO piece (id, bytes) VALUES (?1, ?2)", { base + from // PIECE, Sqlite.blob(bytes) })
        if not wrote then return broken(write_why) end
      end
      return nil
    end)
  end

  --- As [`MountedFiles.Files.store`] has it, in one transaction. What single calls can do better or tell better is an ELOOP here
  --- too: they find a link, and say what is wrong with the path.
  function store(self, path: string, mode: integer, data: string, kept: boolean): (true) | (false, string, integer)
    -- A snapshot refuses the change before it looks at the path, which a link can lead out of.
    if self.snapshot ~= nil then return false, refused(sys.ELOOP) end
    local done, why, errno = self:replace(path, mode, data)
    if not done then
      if errno == sys.ENOENT or errno == sys.ENOTDIR or errno == sys.EISDIR then
        return false, refused(sys.ELOOP)
      end
      return false, why, errno
    end
    if kept then return self:keep() end
    return true
  end

  --- Has the disk keep all that was written. The database's log holds it.
  --- TODO: use full_fsync where the client asked for that, once a program on macOS uses a served volume: a Tfsync does not say
  --- which.
  function keep(self): (true) | (false, string, integer)
    local log = self.log
    if log == nil then return true end
    local fd, why, errno = sys.open(Mounts.first(log), sys.O_RDONLY)
    if fd == nil then return false, why, errno end
    local done, sync_why, sync_errno = sys.fsync(fd)
    local _, _ = sys.close(fd)
    if not done then return false, sync_why, sync_errno end
    return true
  end

  --- Takes the name off what is at `path`, and with `tree` off all under it. [`change`] then deletes what nobody can have open.
  function unname(self, path: string, tree: boolean, at: integer): (string, integer) | (nil)
    local db = self.db
    local done, why = db:run("UPDATE file SET path = NULL, directory = NULL, changed = max(?2, changed + 1) WHERE path = ?1", { path, at })
    if not done then return broken(why) end
    if tree then
      local under, under_why = db:run("UPDATE file SET path = NULL, directory = NULL, changed = max(?3, changed + 1) WHERE path > ?1 AND path < ?2",
        { joined(path, ""), past(path), at })
      if not under then return broken(under_why) end
    end
    local lost, errno = self:claim_all()
    if lost ~= nil then return lost, errno end
    local due, due_why = db:one("SELECT 1 FROM file WHERE path IS NULL AND changed < ?1 LIMIT 1", { self:unnamed_before(at) })
    if due == nil and due_why ~= nil then return broken(due_why) end
    self.unswept = due ~= nil
    return nil
  end

  --- Claims each file that is open here and has no name.
  function claim_all(self): (string, integer) | (nil)
    for id in pairs(self.opens) do
      local lost, errno = self:claim(id)
      if lost ~= nil then return lost, errno end
    end
    return nil
  end

  --- Tells other programs, by a lock beside the database, that this one has the file `id` open, where that has no name.
  function claim(self, id: integer): (string, integer) | (nil)
    local locks = self.locks
    if locks == nil or self.claims[id] ~= nil then return nil end
    local node, why, errno = self:held(id)
    if node == nil then
      if errno == sys.ENOENT then return nil end
      return why, errno
    end
    if node.path ~= nil then return nil end
    local fd, open_why, open_errno = sys.open(Mounts.first(locks .. tostring(id) .. "-open"), sys.O_RDWR | sys.O_CREAT, 0x180)
    if fd == nil then return open_why, open_errno end
    self.claims[id] = fd
    local locked, lock_why, lock_errno = sys.flock(fd, "shared", 0)
    if not locked then return lock_why, lock_errno end
    return nil
  end

  --- Whether some program has told that it has the file `id` open.
  function claimed(self, id: integer): boolean
    local locks = self.locks
    if locks == nil then return false end
    local fd, _, _ = sys.open(Mounts.first(locks .. tostring(id) .. "-open"), sys.O_RDWR)
    if fd == nil then return false end
    local alone, _, _ = sys.flock(fd, "exclusive", 0)
    local _, _ = sys.close(fd)
    return not alone
  end

  --- Up to when a file must have lost its name, for it to go at the time `at`.
  function unnamed_before(self, at: integer): integer
    return if self.locks == nil then math.maxinteger else at - UNNAMED_FOR end
  end

  --- Deletes `most` pieces at most of the files `ids` from the one at `first` on, in one transaction, and each file that has none
  --- left. Returns the place of the next to go on with. A file that did not lose its name before `before` is left alone, and so is
  --- one that this program has open, or that another has told that it has open, but for one that is half gone.
  function delete_some(self, ids: {integer}, before: integer, first: integer, most: integer): (integer) | (nil, Failure)
    local db = self.db
    local deleted: mut {integer} = {}
    local at = first
    local done, why = db:transact(function(): (true) | (nil, Failure)
      local left = most
      while left > 0 and at <= #ids do
        local id = ids[at]!
        if self.opens[id] ~= nil or self:claimed(id) then
          local whole, _, _ = self:held(id)
          if whole ~= nil then
            at = at + 1
            continue
          end
        end
        -- Before its pieces go, so that the newest snapshot keeps the file, and not pieces, where it had no name there either.
        local marked, mark_why = db:run("UPDATE file SET changed = ?2 WHERE id = ?1 AND path IS NULL AND changed < ?3", { id, GOING, before })
        if not marked then return nil, mark_why end
        if db:changes() == 0 then
          at = at + 1
          continue
        end
        local base = id << PIECE_BITS
        local cut, cut_why = db:run("DELETE FROM piece WHERE id IN (SELECT id FROM piece WHERE id >= ?1 AND id < ?2 ORDER BY id LIMIT ?3)",
          { base, base + (1 << PIECE_BITS), left })
        if not cut then return nil, cut_why end
        local pieces = db:changes()
        -- There may be more.
        if pieces >= left then return true end
        local gone, gone_why = db:run("DELETE FROM file WHERE id = ?1", { id })
        if not gone then return nil, gone_why end
        deleted[#deleted + 1] = id
        left = left - math.max(pieces, 1)
        at = at + 1
      end
      return true
    end)
    if not done then return nil, why end
    if self.locks ~= nil then
      for _, id in ipairs(deleted) do
        for _, suffix in ipairs({ "", "-open", "-db", "-db-shm" }) do
          local _, _ = sys.unlink(Mounts.first(self.locks .. tostring(id) .. suffix))
        end
      end
    end
    return at
  end

  --- Deletes the files that lost their name long enough ago, but for those that a program has open. It takes a few pieces in each
  --- transaction, so that a full disk has room for the journal of one. What it cannot delete now goes with a later change.
  --- If another task does this already, that one deletes the new files too, and this returns at once.
  function sweep(self)
    if self.sweeping.going then
      self.sweeping.again = true
      return
    end
    local sweeping <close> = self.sweeping
    sweeping.going = true
    repeat
      sweeping.again = false
      self:sweep_once()
    until not sweeping.again
  end

  --- Deletes the files that [`VolumeFiles.sweep`] finds at its start.
  function sweep_once(self)
    local before = self:unnamed_before(now())
    local rows, _ = self.db:rows("SELECT id FROM file WHERE path IS NULL AND changed < ?1", { before })
    local ids: mut {integer} = {}
    for _, row in ipairs(rows or {}) do
      local id = row:integer(1)
      if self.opens[id] == nil then ids[#ids + 1] = id end
    end
    local first, try = 1, 1
    while first <= #ids do
      -- The programs that have the volume from this one ask meanwhile. The volume can be closed after that.
      local give_way = Waits.give_way
      if self.served ~= nil and give_way ~= nil then
        give_way()
        if self.served == nil then return end
      end
      -- A volume in memory has no journal on a disk.
      local most = if self.log == nil then math.maxinteger else SWEPT_AT_ONCE[try] end
      if most ~= nil and self.served ~= nil then most = math.min(most, SWEPT_BETWEEN) end
      if most == nil then return end
      local next_one, why = self:delete_some(ids, before, first, most)
      if next_one ~= nil then
        first = next_one
      elseif why.code == SQLITE_FULL then
        try = try + 1
      else
        return
      end
    end
  end

  --- Removes the file or the link at `path`.
  function unlink(self, path: string): (true) | (false, string, integer)
    return self:change({ path }, nil, function(_: Files): (string, integer) | (nil)
      local node, why, errno = self:find(path)
      if node == nil then return why, errno end
      if node.kind == "dir" then return refused(sys.EISDIR) end
      local at = now()
      local lost, lost_errno = self:touch(path, at)
      if lost ~= nil then return lost, lost_errno end
      return self:unname(path, false, at)
    end)
  end

  --- Whether the directory `path` holds nothing; nil and why where that cannot be read.
  function empty(self, path: string): (boolean) | (nil, string, integer)
    local row, why = self.db:one("SELECT 1 FROM file WHERE directory = ?1 LIMIT 1", { joined(path, "") })
    if row ~= nil then return false end
    if why ~= nil then return nil, broken(why) end
    return true
  end

  --- Removes the empty directory at `path`.
  function rmdir(self, path: string): (true) | (false, string, integer)
    return self:change({ path }, nil, function(_: Files): (string, integer) | (nil)
      if path == "/" then return refused(EBUSY) end
      local node, why, errno = self:find(path)
      if node == nil then return why, errno end
      if node.kind ~= "dir" then return refused(sys.ENOTDIR) end
      local empty, empty_why, empty_errno = self:empty(path)
      if empty == nil then return empty_why, empty_errno end
      if not empty then return refused(sys.ENOTEMPTY) end
      local at = now()
      local lost, lost_errno = self:touch(path, at)
      if lost ~= nil then return lost, lost_errno end
      return self:unname(path, false, at)
    end)
  end

  --- Removes `path` and everything beneath it; one that is not there is removed already.
  function remove_tree(self, path: string): (true) | (false, string, integer)
    return self:change({ path }, nil, function(_: Files): (string, integer) | (nil)
      if path == "/" then return refused(EBUSY) end
      local node, why, errno = self:find(path)
      if node == nil then
        if errno == sys.ENOENT then return nil end
        return why, errno
      end
      local at = now()
      local lost, lost_errno = self:touch(path, at)
      if lost ~= nil then return lost, lost_errno end
      return self:unname(path, node.kind == "dir", at)
    end)
  end

  --- Moves `from` to `to`, in place of what is there unless `new`.
  function rename(self, from: string, to: string, new: boolean): (true) | (false, string, integer)
    return self:change({ from, to }, nil, function(db: Files): (string, integer) | (nil)
      if from == "/" or to == "/" then return refused(EBUSY) end
      local node, why, errno = self:find(from)
      if node == nil then return why, errno end
      local there, there_why, there_errno = self:find(to)
      if there == nil and there_errno ~= sys.ENOENT then return there_why, there_errno end
      if there ~= nil and new then return refused(sys.EEXIST) end
      if from == to then return nil end
      if node.kind == "dir" and to:sub(1, #from + 1) == from .. "/" then
        return refused(sys.EINVAL)
      end
      if from:sub(1, #to + 1) == to .. "/" then return refused(sys.ENOTEMPTY) end
      local at = now()
      if there ~= nil then
        if node.kind == "dir" and there.kind ~= "dir" then return refused(sys.ENOTDIR) end
        if node.kind ~= "dir" and there.kind == "dir" then return refused(sys.EISDIR) end
        if there.kind == "dir" then
          local empty, empty_why, empty_errno = self:empty(to)
          if empty == nil then return empty_why, empty_errno end
          if not empty then return refused(sys.ENOTEMPTY) end
        end
        local gone, gone_errno = self:unname(to, false, at)
        if gone ~= nil then return gone, gone_errno end
      end
      for _, path in ipairs({ from, to }) do
        local lost, lost_errno = self:touch(path, at)
        if lost ~= nil then return lost, lost_errno end
      end
      local done, run_why = db:run("UPDATE file SET path = ?2, directory = ?4, changed = max(?3, changed + 1) WHERE path = ?1", { from, to, at, directory_of(to) })
      if not done then return broken(run_why) end
      if node.kind == "dir" then
        -- `substr` counts characters, and a path may hold bytes that are no UTF-8.
        local under, under_why = db:run(
          "UPDATE file SET path = CAST(CAST(?3 AS BLOB) || substr(CAST(path AS BLOB), ?4) AS TEXT), " ..
            "directory = CAST(CAST(?3 AS BLOB) || substr(CAST(directory AS BLOB), ?4) AS TEXT) WHERE path > ?1 AND path < ?2",
          { from .. "/", past(from), to, #from + 1 })
        if not under then return broken(under_why) end
      end
      return nil
    end)
  end

  --- Sets what is given of the file `id`: its permission bits, and its time of change in nanoseconds.
  function set(self, id: integer, mode: integer?, modified: integer?, _?: string): (true) | (false, string, integer)
    return self:change({}, id, function(db: Files): (string, integer) | (nil)
      local values: {Sqlite.Param} = { id, mode or Sqlite.NULL, modified or Sqlite.NULL, now() }
      local done, why = db:run(
        "UPDATE file SET mode = coalesce(?2, mode), modified = coalesce(?3, modified), changed = max(?4, changed + 1) WHERE id = ?1 AND changed <> -1", values)
      if not done then return broken(why) end
      if db:changes() == 0 then return refused(sys.ENOENT) end
      return nil
    end)
  end

  --- At most `count` bytes of the file `id` from `at` on; "" at its end.
  function read(self, id: integer, at: integer, count: integer): (string) | (nil, string, integer)
    -- One statement, so what it reads is of one moment.
    local first = at // PIECE
    local base = id << PIECE_BITS
    local final = math.min(first + (at % PIECE + count - 1) // PIECE, (1 << PIECE_BITS) - 1)
    local rows, why = self.db:rows(
      self:reads("SELECT size, piece.id - ?2, bytes FROM @file file LEFT JOIN @piece piece ON piece.id BETWEEN ?3 AND ?4 WHERE file.id = ?1 AND changed <> -1 ORDER BY piece.id"),
      { id, base, base + first, base + final })
    if rows == nil then return nil, broken(why) end
    if rows[1] == nil then return nil, refused(sys.ENOENT) end
    return joined_pieces(rows, at, count)
  end

  --- As [`MountedFiles.Files.whole`] has it, in one statement. Whatever is no file is an ELOOP here too: single calls find a link,
  --- and say what is wrong with the path.
  function whole(self, path: string, most: integer): (string) | (nil, string, integer)
    -- The pieces of a snapshot are a view, which SQLite reads in whole to join it.
    if self.locked or self.snapshot ~= nil or most <= 0 then return nil, refused(sys.ELOOP) end
    local final = math.min((most - 1) // PIECE, (1 << PIECE_BITS) - 1)
    local rows, why = self.db:rows(
      self:reads("SELECT size, piece.id - (file.id << 24), bytes FROM @file file LEFT JOIN @piece piece ON piece.id BETWEEN file.id << 24 AND (file.id << 24) + ?2 WHERE path = ?1 AND kind = 'file' ORDER BY piece.id"),
      { path, final })
    if rows == nil then return nil, broken(why) end
    if rows[1] == nil then return nil, refused(sys.ELOOP) end
    return joined_pieces(rows, 0, most)
  end

  --- Writes all of the file `node` to the empty file `fd` of the system.
  function copy(self, node: Node, fd: integer): (true) | (nil, string, integer)
    local id = node.id
    local base = id << PIECE_BITS
    -- One statement, so what it reads is of one moment. A zero as the last byte comes first, as SQLite runs the parts of a
    -- UNION ALL in order, and gives the file its size: the pieces go over it, and one that is missing is a hole.
    local put, why = self.db:write_rows(fd,
      self:reads("SELECT size - 1, x'00' FROM @file WHERE id = ?1 AND size > 0 AND changed <> -1 UNION ALL SELECT (id - ?2) * ?4, bytes FROM @piece WHERE id BETWEEN ?2 AND ?3 AND EXISTS (SELECT 1 FROM @file WHERE id = ?1 AND changed <> -1)"),
      { id, base, base + (1 << PIECE_BITS) - 1, PIECE })
    if put then return true end
    if why.kind == "system" then return nil, refused(why.errno) end
    return nil, broken(why)
  end

  --- Writes `data` in the file `id`, at `at` or at its end where that is nil, and returns the place after it.
  function write(self, id: integer, at: integer?, data: string): (integer) | (nil, string, integer)
    local ends = 0
    local done, why, errno = self:change({}, id, function(db: Files): (string, integer) | (nil)
      local node, held_why, held_errno = self:held(id)
      if node == nil then return held_why, held_errno end
      local start = at or node.size
      if start > (PIECE << PIECE_BITS) - #data then return refused(EFBIG) end
      ends = start + #data
      local base = id << PIECE_BITS
      local place = start
      while place < ends do
        local number = place // PIECE
        local offset = place % PIECE
        local count = math.min(PIECE - offset, ends - place)
        local from = place - start
        local bytes = if from == 0 and count == #data then data else data:sub(from + 1, from + count) end
        local there = node.size - number * PIECE
        if there > 0 and (offset > 0 or count < there) then
          local row, row_why = db:one("SELECT bytes FROM piece WHERE id = ?1", { base + number })
          if row == nil and row_why ~= nil then return broken(row_why) end
          local old = if row ~= nil then row:blob(1) else "" end
          bytes = old:sub(1, offset) .. ("\0"):rep(offset - #old) .. bytes .. old:sub(offset + count + 1)
        elseif offset > 0 then
          bytes = ("\0"):rep(offset) .. bytes
        end
        local put, put_why = db:run("INSERT INTO piece (id, bytes) VALUES (?1, ?2) ON CONFLICT (id) DO UPDATE SET bytes = excluded.bytes",
          { base + number, Sqlite.blob(bytes) })
        if not put then return broken(put_why) end
        place = place + count
      end
      local set, set_why = db:run("UPDATE file SET size = ?2, modified = ?3, changed = max(?3, changed + 1) WHERE id = ?1",
        { id, math.max(node.size, ends), now() })
      if not set then return broken(set_why) end
      return nil
    end)
    if not done then return nil, why, errno end
    return ends
  end

  --- Makes the file `id` `size` bytes long, with zeros where it grows.
  function resize(self, id: integer, size: integer): (true) | (false, string, integer)
    return self:change({}, id, function(db: Files): (string, integer) | (nil)
      local node, held_why, held_errno = self:held(id)
      if node == nil then return held_why, held_errno end
      if size > (PIECE << PIECE_BITS) then return refused(EFBIG) end
      if size < node.size then
        local base = id << PIECE_BITS
        local kept = size // PIECE
        local cut, cut_why = db:run("DELETE FROM piece WHERE id >= ?1 AND id < ?2",
          { base + (size + PIECE - 1) // PIECE, base + (1 << PIECE_BITS) })
        if not cut then return broken(cut_why) end
        if size % PIECE > 0 then
          local short, short_why = db:run("UPDATE piece SET bytes = substr(bytes, 1, ?2) WHERE id = ?1", { base + kept, size % PIECE })
          if not short then return broken(short_why) end
        end
      end
      local set, set_why = db:run("UPDATE file SET size = ?2, modified = ?3, changed = max(?3, changed + 1) WHERE id = ?1", { id, size, now() })
      if not set then return broken(set_why) end
      return nil
    end)
  end

  function number_of(self, id: integer): integer
    return id
  end

  function lock(self, id: integer, owner: Holder, how: string): (boolean) | (nil, string, integer)
    local holders = self.held_locks[id] or {}
    if how ~= "unlock" then
      for other, exclusive in pairs(holders) do
        if other ~= owner and (exclusive or how == "exclusive") then return false end
      end
    end
    if how == "unlock" then
      holders[owner] = nil
    else
      holders[owner] = how == "exclusive"
    end
    self.held_locks[id] = holders
    if next(holders) == nil then self.held_locks[id] = nil end
    return true
  end

  function lock_database(self, id: integer, fd: integer, level: integer): (boolean) | (nil, string, integer)
    local levels = self.database_locks[id] or {}
    self.database_locks[id] = levels
    local highest = 0
    for other, held in pairs(levels) do
      if other ~= fd and held > highest then highest = held end
    end
    if level > (levels[fd] or 0) then
      if level == SHARED and highest >= PENDING then return false end
      if level > SHARED and highest >= RESERVED then return false end
      if level == EXCLUSIVE and highest > 0 then
        -- No reader more comes in, and those that are there finish.
        levels[fd] = PENDING
        return false
      end
    end
    if level > 0 then
      levels[fd] = level
    else
      levels[fd] = nil
    end
    if next(levels) == nil then self.database_locks[id] = nil end
    return true
  end

  function lock_log(self, id: integer, fd: integer, part: integer, takes: boolean): (boolean) | (nil, string, integer)
    local key = 2 * id + part
    local holder = self.log_locks[key]
    if holder ~= nil and holder ~= fd then return not takes end
    if takes then
      self.log_locks[key] = fd
    else
      self.log_locks[key] = nil
    end
    return true
  end

  function reserved(self, id: integer): (boolean) | (nil, string, integer)
    for _, level in pairs(self.database_locks[id] or {}) do
      if level >= RESERVED then return true end
    end
    return false
  end

  --- Counts a descriptor of the file `id` more, or less where `by` is -1. The last of a file with no name deletes it.
  function count(self, id: integer, by: integer): (true) | (false, string, integer)
    local left = (self.opens[id] or 0) + by
    if left > 0 then
      self.opens[id] = left
      return true
    end
    self.opens[id] = nil
    local claim = self.claims[id]
    self.claims[id] = nil
    if claim ~= nil then local _, _ = sys.close(claim) end
    local node, _, _ = self:held(id)
    if node == nil or node.path ~= nil then return true end
    self:sweep()
    return true
  end
end

local record Module
  type Node = Node
  type Holder = Holder
  type Files = Files
  type VolumeFiles = VolumeFiles
  EBUSY: integer
  EIO: integer
end

Module.EBUSY = EBUSY
Module.EIO = EIO

--- The files of `db`, which is the file `source` or in memory, with the other fields as given. A task that waits for the lock of
--- `db` holds no transaction, so others go past it: SQLite's calls for a database in the volume cannot wait their turn.
function Module.new(db: Files, device: integer, source: string?, log: string?, snapshot?: integer, key?: string, views?: string): VolumeFiles
  db.connection:runs_whole()
  return { db = db, key = key, device = device, source = source, snapshot = snapshot, views = views or "", statements = {}, locked = false, placeholder = false, is_file = nil, locks = if source ~= nil then source .. "-lock-" else nil end, log = log, served = nil, here = true, takes_locks = true, told = {}, listen = nil, unswept = false, sweeping = { going = false, again = false }, held_locks = {}, database_locks = {}, log_locks = {}, beside = nil, opens = {}, claims = {}, steady = nil, open_path = nil, begin_in = nil, where = nil, given = nil, cut = nil }
end

--- What stands for the encrypted volume in the file `source`, or its `snapshot`, where this program has no key of it.
function Module.locked(source: string, snapshot?: integer): VolumeFiles
  local db = assert(Sqlite.memory({ schema = Files }))
  local files = Module.new(db, 1 << 61, source, nil, snapshot)
  files.locked = true
  return files
end

--- Makes the root of a new volume. One that has its root is only read: a program opens its volumes as it starts, and a
--- write would wait for every other one.
function Module.begin(files: VolumeFiles): (true) | (nil, Failure)
  local there, why = files.db:one("SELECT 1 FROM file WHERE path = '/'")
  if there ~= nil then return true end
  if why ~= nil then return nil, why end
  local at = now()
  return files.db:run("INSERT INTO file (path, kind, mode, modified, changed) SELECT '/', 'dir', 493, ?1, ?1 " ..
      "WHERE NOT EXISTS (SELECT 1 FROM file WHERE path = '/')", { at })
end

--- Adds [`BLOCKS`] to the volume in `db` if it lacks them. Returns false if `db` is no volume.
function Module.renew(db: Sqlite.Handle): (boolean) | (nil, Failure)
  local volume = false
  local done, why = db:transact(function(): (true) | (nil, Failure)
    local row, unread = db:one("SELECT count(*), count(*) FILTER (WHERE name = 'block') FROM main.sqlite_schema WHERE name IN ('piece_was', 'block')")
    if row == nil then return nil, unread! end
    volume = row:integer(1) > 0
    -- Another program can have added them just now.
    if not volume or row:integer(2) > 0 then return true end
    return db:exec("ALTER TABLE piece_was ADD COLUMN block INTEGER; " .. BLOCKS)
  end, "immediate")
  if not done then return nil, why end
  return volume
end

--- The database of every [`Module.placeholder`], and how many there were.
local nothing: Files? = nil
local placeholders = 0

--- Returns a directory that nothing is in. It refuses a change, because what is written there would be lost.
function Module.placeholder(): VolumeFiles
  placeholders = placeholders + 1
  local db = nothing or assert(Sqlite.memory({ schema = Files }))
  local files = Module.new(db, (1 << 61) | (1 << 40) | placeholders, nil, nil, 0)
  if nothing == nil then
    Measured.silent[db.connection] = true
    assert(Module.begin(files))
    nothing = db
  end
  files.placeholder = true
  return files
end

return Module
