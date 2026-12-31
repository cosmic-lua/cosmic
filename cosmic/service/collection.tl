--- @public
--- A folder of entries that a service keeps, in one SQLite database: conversations, notes, jobs. An entry has an id, a
--- state and a log that only grows. The service says which files an entry has. This module has the rest: `new/`, the
--- listing, the ids, the archive, and what is there after the service starts again.
---
---     local notes = assert(Collection.open(path, { "text" }, function(entry: Collection.Entry): {string: Service.At}
---       return { text = Service.file(entry:file()) }
---     end))
---     assert(Service.run("notes", function(): Service.At return notes.at end))
---
--- The folder has:
---
--- - `new/NAME`: each open of it makes an entry, and opens the file NAME of that one. A read makes one too, so give `new/`
---   one file, which says the id. The listing of `new/` leaves it out, so a search of the tree makes none.
--- - `ID/`: the files of an entry.
--- - `archive/`: the entries that were archived ([`Entry.archive`]). The listing of the folder leaves them out, but
---   `ID/` still has the files of each one, so no path to it breaks.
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

--- The schema, one step for each version ([`Sqlite.Handle.migrate`]). `at` is the offset of a piece in its log.
local STEPS <const>: {Sqlite.Migration} = { [[
CREATE TABLE entries (id TEXT PRIMARY KEY, made INTEGER NOT NULL, used INTEGER NOT NULL,
  archived INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL DEFAULT '');
CREATE INDEX entries_listed ON entries (archived, made);
CREATE TABLE pieces (entry TEXT NOT NULL REFERENCES entries (id), at INTEGER NOT NULL, bytes BLOB NOT NULL,
  PRIMARY KEY (entry, at));
]] }

--- One entry.
local class Entry
  --- Its id: 8 letters and digits, with a letter first and at least one digit.
  id: string
  --- What [`Entry.save`] kept, "" at first.
  mut state: string
  --- The number of bytes in its log.
  mut size: integer
  --- The database. Leave it to the functions here.
  db: Sqlite.Handle
  --- Wakes the readers that wait at the end of the log.
  grown: Poll.Notifier

  --- Keeps `state` in place of the one before it.
  function save(self, state: string): (true) | (nil, Failure)
    local kept, why = self.db:run("UPDATE entries SET state = ?2 WHERE id = ?1", { self.id, state })
    if kept == nil then return nil, why end
    self.state = state
    return true
  end

  --- Adds the piece `text` to the log, and wakes the readers that wait. With `state`, it also keeps that as `save` does:
  --- after the service is killed, both are there or none is.
  function append(self, text: string, state?: string): (true) | (nil, Failure)
    if text == "" then
      if state ~= nil then return self:save(state) end
      return true
    end
    local added, why = self.db:transact(function(): (true) | (nil, Failure)
      if state ~= nil then
        local kept, unkept = self.db:run("UPDATE entries SET state = ?2 WHERE id = ?1", { self.id, state })
        if kept == nil then return nil, unkept end
      end
      return self.db:run("INSERT INTO pieces (entry, at, bytes) VALUES (?1, ?2, ?3)",
        { self.id, { integer = self.size }, Sqlite.blob(text) })
    end)
    if added == nil then return nil, why end
    if state ~= nil then self.state = state end
    self.size = self.size + #text
    self.grown:notify_all()
    return true
  end

  --- Returns the last piece of the log, or "" if the log is empty.
  function last(self): (string) | (nil, Failure)
    local row, why = self.db:one("SELECT bytes FROM pieces WHERE entry = ?1 ORDER BY at DESC LIMIT 1", { self.id })
    if row ~= nil then return row:bytes(1) end
    if why ~= nil then return nil, why end
    return ""
  end

  --- Returns at most `count` bytes of the log from the offset `at`. At the end it waits for more.
  function read(self, at: integer, count: integer): (string) | (nil, Failure)
    while at >= self.size do
      local woken, why = self.grown:wait()
      if woken == nil then return nil, why end
    end
    return self:part(at, count)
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
    return { size = function(): integer return self.size end, open = function(_: Directory.How): Directory.Open
      return { read = function(at: integer, count: integer): (string) | (nil, Failure)
        return self:part(at, count)
      end }
    end }
  end

  --- Returns the log as a file that waits at its end for more. It has the bytes of [`Entry.file`] at the same offsets.
  --- A listing leaves it out ([`Directory.File`]).
  function follow(self): Directory.File
    return { unlisted = true, size = function(): integer return self.size end, open = function(_: Directory.How): Directory.Open
      return { read = function(at: integer, count: integer): (string) | (nil, Failure)
        return self:read(at, count)
      end }
    end }
  end

  --- Takes the entry out of the listing, and puts it in `archive/`. Nothing of it is deleted.
  function archive(self): (true) | (nil, Failure)
    return self.db:run("UPDATE entries SET archived = 1 WHERE id = ?1", { self.id })
  end

  --- Says that the entry is in use now. One that was archived is in the listing again.
  function use(self): (true) | (nil, Failure)
    return self.db:run("UPDATE entries SET used = ?2, archived = 0 WHERE id = ?1", { self.id, { integer = Clock.now_ns() } })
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

--- Returns a new id.
local function new_id(): (string) | (nil, Failure)
  local letters = "abcdefghijklmnopqrstuvwxyz0123456789"
  while true do
    local bytes, why = Rand.entropy(8)
    if bytes == nil then return nil, why end
    local id = tostring(bytes):gsub(".", function(byte: string): string
      local i = byte:byte()! % #letters + 1
      return letters:sub(i, i)
    end)
    if id:find("^%l") ~= nil and id:find("%d") ~= nil then return id end
  end
end

--- Opens the collection in the database file `path`, in a task of [`Poll.run`]. Makes the file and its folder if they are
--- missing. `files` says which files an entry has, and `fresh` has the names of those that `new/` has. Each of these must
--- have the function `open` ([`Directory.File`]). Returns nil and a Failure if the database cannot be opened, or if it is not one of this
--- module.
function Collection.open(path: string, fresh: {string}, files: Collection.Files): (Collection.Open) | (nil, Failure)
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

  --- Returns the entry `id`, or nil if there is none. Raises if the database fails.
  local function entry_of(id: string): Entry?
    local known = used[id]
    if known ~= nil then return known end
    local row, unread = db:one([[SELECT state, coalesce((SELECT at + length(bytes) FROM pieces WHERE entry = id ORDER BY at DESC LIMIT 1), 0)
      FROM entries WHERE id = ?1]], { id })
    if row == nil and unread ~= nil then error(tostring(unread), 0) end
    if row == nil then return nil end
    local entry: Entry = { id = id, state = row:text(1), size = row:integer(2), db = db, grown = Poll.notifier() }
    used[id] = entry
    return entry
  end

  local function begin(): (Entry) | (nil, Failure)
    local now = Clock.now_ns()
    while true do
      local id, undrawn = new_id()
      if id == nil then return nil, undrawn end
      local added, unadded = db:run("INSERT OR IGNORE INTO entries (id, made, used) VALUES (?1, ?2, ?2)", { id, { integer = now } })
      if added == nil then return nil, unadded end
      -- Another entry can have the id already.
      if db:changes() == 1 then return assert(entry_of(id)) end
    end
  end

  --- Returns the folder of the entry `id`, which reads nothing of the entry until a path in it is used.
  local function folder_of(id: string): Service.At
    return function(inner: string): Directory.File?
      if inner == "" then
        return { names = function(): ({string}) | (nil, Failure)
          return assert(Service.folder(files(assert(entry_of(id))))("")).names!()
        end }
      end
      return Service.folder(files(assert(entry_of(id))))(inner)
    end
  end

  --- Returns the entries that are archived, or those that are not. `finds` says which of them have a folder.
  local function listed(archived: integer, finds: string): Service.Others
    return {
      names = function(): ({string}) | (nil, Failure)
        return db:map("SELECT id FROM entries WHERE archived = ?1 ORDER BY made", { { integer = archived } },
          function(row: Sqlite.Row): string return row:text(1) end)
      end,
      find = function(id: string): Service.At?
        local row, unread = db:one(finds, { id })
        if row == nil and unread ~= nil then error(tostring(unread), 0) end
        return if row ~= nil then folder_of(id) else nil end
      end,
    }
  end

  local new: mut {string: Service.At} = {}
  for _, name in ipairs(fresh) do
    new[name] = Service.file({ unlisted = true, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
      local entry, unbegun = begin()
      if entry == nil then return nil, unbegun end
      local file = assert(assert(files(entry)[name], "collection: an entry has no file " .. name)(""))
      return assert(file.open, "collection: the file " .. name .. " has no `open`")(how)
    end })
  end
  return {
    at = Service.folder({
      new = Service.folder(new),
      archive = Service.folder({}, listed(1, "SELECT 1 FROM entries WHERE id = ?1 AND archived = 1")),
    }, listed(0, "SELECT 1 FROM entries WHERE id = ?1")),
    close = function(): (true) | (nil, Failure) return db:close() end,
  }
end

return Collection
