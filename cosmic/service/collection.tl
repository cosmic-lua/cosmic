--- @public
--- A folder of entries that a service keeps, in one SQLite database: conversations, notes, jobs. An entry has an id, a
--- state, a log that only grows, and files that programs write. The service says which files an entry has. This module has the rest: `clone`, the
--- listing, the ids, the archive, and what is there after the service starts again.
---
---     local notes = assert(Collection.open(path, function(entry: Collection.Entry): {string: Service.At}
---       return { ctl = ctl_of(entry), text = Service.file(entry:file()) }
---     end))
---     assert(Service.run("notes", function(): Service.At return notes.at end))
---
--- The folder has:
---
--- - `clone`: each open of it takes an id, and opens the file `ctl` of an entry with that id. The entry is kept from the
---   first change of it on. One that nobody changes is gone when the service ends, so a program that only reads the tree
---   leaves nothing there.
--- - `ID/`: the files of an entry.
--- - `archive/`: the entries that were archived ([`Entry.archive`]). The listing of the folder leaves them out, but
---   `ID/` still has the files of each one, so no path to it breaks.
--- - `event`: a read waits for the next change, and gives `{"id":"k3x9a7bq","op":"new"}` on a line. An `op` is `new`, `del`,
---   `closed` once an entry is in the archive, and `open` once it is out again.
--- - What the service puts beside the entries.
---
--- `rm -r ID` deletes an entry. [`cosmic.service.entries`] has the rules, which are those of each service.
---
--- A listing reads no state and no log. A log is read from the database at the offset that the reader asks for, so the
--- length of the logs does not count for the memory of the service. A piece is there after the service is killed. After a
--- power loss, the last ones can be missing.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Service = require("cosmic.service")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")

--- The schema, one step for each version ([`Sqlite.Handle.migrate`]). `at` is the offset of a piece in its log, and
--- `made` is when it came.
local STEPS <const>: {Sqlite.Migration} = { [[
CREATE TABLE entries (id TEXT PRIMARY KEY, made INTEGER NOT NULL, used INTEGER NOT NULL,
  archived INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL DEFAULT '');
CREATE INDEX entries_listed ON entries (archived, made);
CREATE TABLE pieces (entry TEXT NOT NULL REFERENCES entries (id), at INTEGER NOT NULL, bytes BLOB NOT NULL,
  PRIMARY KEY (entry, at));
]], "ALTER TABLE pieces ADD COLUMN made INTEGER NOT NULL DEFAULT 0;", [[
CREATE TABLE files (entry TEXT NOT NULL REFERENCES entries (id), name TEXT NOT NULL, bytes BLOB NOT NULL, PRIMARY KEY (entry, name));
]] }

--- One entry.
local class Entry
  --- Its id: 8 letters and digits, with a letter first and at least one digit.
  id: string
  --- What [`Entry.save`] kept, "" at first.
  mut state: string
  --- The number of bytes in its log.
  mut size: integer
  --- When [`Entry.use`] was called last, in nanoseconds since 1970, or when the entry began.
  mut used: integer
  --- When its log grew last, in nanoseconds since 1970, or `used` if it never did.
  mut changed: integer
  --- Whether the database has it. Leave it to the functions here.
  mut kept: boolean
  --- Whether it was deleted.
  mut deleted: boolean
  --- The database. Leave it to the functions here.
  db: Sqlite.Handle
  --- Wakes those that wait for more of the log.
  grown: Poll.Notifier
  --- Is told what happens to the entry. Leave it to the functions here.
  changes: Service.Changes

  --- Puts the entry in the database, if it is not there.
  function keep(self): (true) | (nil, Failure)
    if self.deleted then return nil, Failure.new(self.id .. " was deleted") end
    if self.kept then return true end
    local added, why = self.db:run("INSERT INTO entries (id, made, used) VALUES (?1, ?2, ?2)", { self.id, { integer = self.used } })
    if added == nil then return nil, why end
    self.kept = true
    self.changes:tell(self.id, "new")
    return true
  end

  --- Keeps `state` in place of the one before it.
  function save(self, state: string): (true) | (nil, Failure)
    local there, absent = self:keep()
    if there == nil then return nil, absent end
    local kept, why = self.db:run("UPDATE entries SET state = ?2 WHERE id = ?1", { self.id, state })
    if kept == nil then return nil, why end
    self.state = state
    return true
  end

  --- Adds the piece `text` to the log, and wakes the readers that wait. With `state`, it also keeps that as `save` does:
  --- after the service is killed, both are there or none is.
  function append(self, text: string, state?: string): (true) | (nil, Failure)
    return self:extend({ text }, state)
  end

  --- Adds each of `pieces` to the log, and keeps `state`, as `append` does: all of it or nothing.
  function extend(self, pieces: {string}, state?: string): (true) | (nil, Failure)
    local there, absent = self:keep()
    if there == nil then return nil, absent end
    local now = Clock.now_ns()
    local size = self.size
    local added, why = self.db:transact(function(): (true) | (nil, Failure)
      if state ~= nil then
        local kept, unkept = self.db:run("UPDATE entries SET state = ?2 WHERE id = ?1", { self.id, state })
        if kept == nil then return nil, unkept end
      end
      for _, piece in ipairs(pieces) do
        if piece ~= "" then
          local put, unput = self.db:run("INSERT INTO pieces (entry, at, bytes, made) VALUES (?1, ?2, ?3, ?4)",
            { self.id, { integer = size }, Sqlite.blob(piece), { integer = now } })
          if put == nil then return nil, unput end
          size = size + #piece
        end
      end
      return true
    end)
    if added == nil then return nil, why end
    if state ~= nil then self.state = state end
    if size > self.size then
      self.size, self.changed = size, now
      self.grown:notify_all()
    end
    return true
  end

  --- Returns the last piece of the log, or "" if the log is empty.
  function last(self): (string) | (nil, Failure)
    local row, why = self.db:one("SELECT bytes FROM pieces WHERE entry = ?1 ORDER BY at DESC LIMIT 1", { self.id })
    if row ~= nil then return row:bytes(1) end
    if why ~= nil then return nil, why end
    return ""
  end

  --- Waits until the log has more than `at` bytes, and returns true, or false once the entry is deleted.
  function more(self, at: integer): (boolean) | (nil, Failure)
    while at >= self.size do
      if self.deleted then return false end
      local woken, why = self.grown:wait()
      if woken == nil then return nil, why end
    end
    return true
  end

  --- Returns at most `count` bytes of the log from the offset `at`, "" at the end.
  function part(self, at: integer, count: integer): (string) | (nil, Failure)
    if at >= self.size then return "" end
    local query_opened, unasked = self.db:query([[SELECT at, bytes FROM pieces WHERE entry = ?1
      AND at >= (SELECT max(at) FROM pieces WHERE entry = ?1 AND at <= ?2) ORDER BY at]], { self.id, { integer = at } })
    if query_opened == nil then return nil, unasked end
    local query <close> = query_opened
    local out: mut {string} = {}
    local left = count
    while left > 0 do
      local row, why = query:next()
      if row == nil then return nil, why end
      if row == false then break end
      local skip = math.max(at - row:integer(1), 0)
      local part = row:bytes(2):sub(skip + 1, skip + left)
      out[#out + 1] = part
      left = left - #part
    end
    return table.concat(out)
  end

  --- Returns the log as a file that ends where the log ends now. An offset has the same bytes after the service starts
  --- again.
  function file(self): Directory.File
    return { mode = 0x124, modified = function(): integer return self.changed end, size = function(): integer
      return self.size
    end, open = function(_: Directory.How): Directory.Open
      return { read = function(at: integer, count: integer): (string) | (nil, Failure)
        return self:part(at, count)
      end }
    end }
  end

  --- Returns the file `event` for the log, which is the file `name` ([`Service.event`]). It ends once the entry is deleted.
  function event(self, name: string): Directory.File
    return Service.event(name, function(): integer return self.size end, function(at: integer): (boolean) | (nil, Failure)
      return self:more(at)
    end)
  end

  --- Returns the bytes of the file `name` of the entry, or false if there is none.
  function read_file(self, name: string): (string | false) | (nil, Failure)
    local row, why = self.db:one("SELECT bytes FROM files WHERE entry = ?1 AND name = ?2", { self.id, name })
    if row ~= nil then return row:bytes(1) end
    if why ~= nil then return nil, why end
    return false
  end

  --- Keeps `bytes` as the file `name` of the entry, in place of what it had.
  function write_file(self, name: string, bytes: string): (true) | (nil, Failure)
    local there, absent = self:keep()
    if there == nil then return nil, absent end
    return self.db:run("INSERT OR REPLACE INTO files (entry, name, bytes) VALUES (?1, ?2, ?3)", { self.id, name, Sqlite.blob(bytes) })
  end

  --- Returns a folder with the files of the entry, which takes more ([`Service.files`]).
  function files(self): Service.At
    return Service.files({
      names = function(): ({string}) | (nil, Failure)
        return self.db:map("SELECT name FROM files WHERE entry = ?1 ORDER BY name", { self.id },
          function(row: Sqlite.Row): string return row:text(1) end)
      end,
      read = function(name: string): (string | false) | (nil, Failure)
        return self:read_file(name)
      end,
      write = function(name: string, bytes: string): (true) | (nil, Failure)
        return self:write_file(name, bytes)
      end,
    })
  end

  --- Takes the entry out of the listing, and puts it in `archive/`. Nothing of it is deleted.
  function archive(self): (true) | (nil, Failure)
    local there, absent = self:keep()
    if there == nil then return nil, absent end
    return self:away(1)
  end

  --- Puts the entry in the archive if `archived` is 1, or takes it out if that is 0.
  function away(self, archived: integer): (true) | (nil, Failure)
    local set, why = self.db:run("UPDATE entries SET archived = ?2 WHERE id = ?1 AND archived <> ?2", { self.id, { integer = archived } })
    if set == nil then return nil, why end
    if self.db:changes() > 0 then
      self.changes:tell(self.id, if archived == 1 then "closed" else "open" end)
    end
    return true
  end

  --- Says that the entry is in use now. One that was archived is in the listing again.
  function use(self): (true) | (nil, Failure)
    local there, absent = self:keep()
    if there == nil then return nil, absent end
    local now = Clock.now_ns()
    local set, why = self.db:run("UPDATE entries SET used = ?2 WHERE id = ?1", { self.id, { integer = now } })
    if set == nil then return nil, why end
    self.used = now
    return self:away(0)
  end

  --- Deletes the entry, with its state, its log and its files. Its paths are gone, a reader of `event` finds the end, and nothing can
  --- be added. It cannot be undone.
  function delete(self): (true) | (nil, Failure)
    if self.deleted then return true end
    local gone, why = self.db:transact(function(): (true) | (nil, Failure)
      local cut, uncut = self.db:run("DELETE FROM pieces WHERE entry = ?1", { self.id })
      if cut == nil then return nil, uncut end
      local emptied, unemptied = self.db:run("DELETE FROM files WHERE entry = ?1", { self.id })
      if emptied == nil then return nil, unemptied end
      return self.db:run("DELETE FROM entries WHERE id = ?1", { self.id })
    end)
    if gone == nil then return nil, why end
    self.deleted, self.size, self.state = true, 0, ""
    if self.kept then self.changes:tell(self.id, "del") end
    self.grown:notify_all()
    return true
  end
end

local record Collection
  --- One entry of a collection.
  type Entry = Entry

  --- Says which files an entry has, by their names. It is called at each use of a path in the entry, and always with the
  --- same `entry` for one id.
  type Files = function(entry: Entry): {string: Service.At}

  --- A collection that is open.
  record Open
    --- The folder, for [`Service.run`] or [`Service.folder`].
    at: Service.At
    --- Closes the database. The entries take nothing after that.
    close: function(): (true) | (nil, Failure)
  end
end

--- Opens the collection in the database file `path`, in a task of [`Poll.run`]. Makes the file and its folder if they are
--- missing. `files` says which files an entry has. They must include `ctl`, which `clone` opens. `ctl` must have the function `open` ([`Directory.File`]), or an open of `clone` raises. `beside` are
--- parts of the service itself, by names that are no ids: with no digit, say. `deletes` is what `rm -r` of an entry does:
--- [`Entry.delete`] if nil, which it must call in the end. Returns nil and a Failure if the database cannot be opened, or if it is not one of this
--- module.
function Collection.open(path: string, files: Collection.Files, beside?: {string: Service.At}, deletes?: function(entry: Entry): (true) | (nil, Failure)): (Collection.Open) | (nil, Failure)
  local made, unmade = Fs.mkdirs(Fs.dirname(path), 0x1c0)
  if made == nil then return nil, unmade end
  local db, why = Sqlite.open(path, { writable = true, mode = 0x180, wal = true, synchronous = "normal" })
  if db == nil then return nil, why end
  local version, old = db:migrate(STEPS)
  if version == nil then
    local _, _ = db:close()
    return nil, old
  end

  --- The entries that were used since the collection was opened.
  --- TODO: let go of an entry that nobody uses, once the open files of an entry are counted. The conversations of
  --- cosmic.agent.service go with them.
  local used: mut {string: Entry} = {}

  local changes = Service.changes()

  --- Returns the entry `id`, or nil if there is none. Raises if the database fails.
  local function entry_of(id: string): Entry?
    local known = used[id]
    if known ~= nil then return if known.deleted then nil else known end end
    local row, unread = db:one([[SELECT state, coalesce((SELECT at + length(bytes) FROM pieces WHERE entry = id ORDER BY at DESC LIMIT 1), 0), used,
      coalesce((SELECT made FROM pieces WHERE entry = id ORDER BY at DESC LIMIT 1), 0) FROM entries WHERE id = ?1]], { id })
    if row == nil and unread ~= nil then error(tostring(unread), 0) end
    if row == nil then return nil end
    local entry: Entry = { id = id, state = row:text(1), size = row:integer(2), used = row:integer(3), changed = if row:integer(4) > 0 then row:integer(4) else row:integer(3) end, kept = true, deleted = false, db = db, grown = Poll.notifier(), changes = changes }
    used[id] = entry
    return entry
  end

  local function begin(): (Entry) | (nil, Failure)
    while true do
      local id, undrawn = Rand.id()
      if id == nil then return nil, undrawn end
      -- Another entry can have the id already.
      if used[id] == nil and entry_of(id) == nil then
        local now = Clock.now_ns()
        local entry: Entry = { id = id, state = "", size = 0, used = now, changed = now, kept = false, deleted = false, db = db, grown = Poll.notifier(), changes = changes }
        used[id] = entry
        return entry
      end
    end
  end

  --- Returns the folder of the entry `id`, which was used at `last`. It reads nothing of the entry until a path in it is
  --- used.
  local function folder_of(id: string, last: integer): Service.At
    return function(inner: string, user: string): Directory.File?
      if inner == "" then
        return { names = function(): ({string}) | (nil, Failure)
          return assert(Service.folder(files(assert(entry_of(id))))("", user)).names!()
        end, modified = function(): integer return last end }
      end
      return Service.folder(files(assert(entry_of(id))))(inner, user)
    end
  end

  --- Returns the entries that are archived, or those that are not. `finds` says which of them have a folder.
  local function listed(archived: integer, finds: string): Service.Others
    local function find(id: string): Service.At?
      local known = used[id]
      if known ~= nil and known.deleted then return nil end
      if known ~= nil and not known.kept then
        return if archived == 0 then folder_of(id, known.used) else nil end
      end
      local row, unread = db:one(finds, { id })
      if row == nil and unread ~= nil then error(tostring(unread), 0) end
      return if row ~= nil then folder_of(id, row:integer(1)) else nil end
    end
    return {
      names = function(): ({string}) | (nil, Failure)
        return db:map("SELECT id FROM entries WHERE archived = ?1 ORDER BY made", { { integer = archived } },
          function(row: Sqlite.Row): string return row:text(1) end)
      end,
      find = find,
      remove = function(id: string): (true) | (nil, Failure)
        local entry = if find(id) ~= nil then entry_of(id) else nil end
        if entry == nil then return nil, Failure.system(sys.ENOENT, id) end
        if deletes ~= nil then return deletes(entry) end
        return entry:delete()
      end,
    }
  end

  --- Returns the file `clone`: each open of it begins an entry, and opens the `ctl` of that entry.
  local function clone(inner: string, user: string): Directory.File?
    if inner ~= "" then return nil end
    return { mode = 0x180, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
      local entry, unbegun = begin()
      if entry == nil then return nil, unbegun end
      local ctl = assert(assert(files(entry)["ctl"], "collection: an entry has no file ctl")("", user))
      return assert(ctl.open, "collection: the file ctl has no `open`")(how)
    end }
  end
  local parts: mut {string: Service.At} = {
    clone = clone,
    event = Service.file(changes:event()),
    archive = Service.folder({}, listed(1, "SELECT used FROM entries WHERE id = ?1 AND archived = 1")),
  }
  for name, part in pairs(beside or {}) do
    parts[name] = part
  end
  return {
    at = Service.folder(parts, listed(0, "SELECT used FROM entries WHERE id = ?1")),
    close = function(): (true) | (nil, Failure) return db:close() end,
  }
end

return Collection
