--- What the tab keeps: files in `home.db`, and the node's keys in `keys.db`, which no query reaches.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local type Store = require("cosmic.tailnet.store")

--- The node's keys and settings: strings by name.
local class Keys is Store.State
  db: Sqlite.Handle

  function read(self, name: string): (string | false) | (nil, Failure)
    local rows, why = self.db:rows("SELECT value FROM keep WHERE name = ?1", { name })
    if rows == nil then return nil, why end
    local row = rows[1]
    if row == nil then return false end
    return row:blob(1)
  end

  function write(self, name: string, value: string): (true) | (nil, Failure)
    return self.db:run("INSERT INTO keep (name, value) VALUES (?1, ?2) ON CONFLICT (name) DO UPDATE SET value = excluded.value",
      { name, Sqlite.blob(value) })
  end

  --- Writes all of `values`, by their names, or none.
  function write_all(self, values: {string: string}): (true) | (nil, Failure)
    return self.db:transact(function(): (true) | (nil, Failure)
      for name, value in pairs(values) do
        local ok, why = self:write(name, value)
        if ok == nil then return nil, why end
      end
      return true
    end)
  end

  --- Forgets the node, and keeps the person's own secrets and the WireGuard tunnel.
  function forget(self): (true) | (nil, Failure)
    return self.db:run("DELETE FROM keep WHERE name NOT LIKE 'secret.%' AND name NOT LIKE 'wireguard.%'")
  end
end

--- One file.
local record File
  path: string
  type: string
  size: integer
  --- When it was written, in milliseconds since 1970.
  at: integer
  --- Its mode bits, such as 0755; nil for those of a file that no program chose any for.
  mode?: integer
end

--- The files.
local class Files
  db: Sqlite.Handle

  function list(self): ({File}) | (nil, Failure)
    local rows, why = self.db:rows("SELECT path, type, length(body), at, mode FROM file ORDER BY path")
    if rows == nil then return nil, why end
    local out: mut {File} = {}
    for _, row in ipairs(rows) do
      out[#out + 1] = { path = row:text(1), type = row:text(2), size = row:integer(3), at = row:integer(4),
        mode = if row:null(5) then nil else row:integer(5) end }
    end
    return out
  end

  --- A file's bytes and type.
  function read(self, path: string): (string, string) | (nil, Failure)
    local rows, why = self.db:rows("SELECT body, type FROM file WHERE path = ?1", { path })
    if rows == nil then return nil, why end
    local row = rows[1]
    if row == nil then return nil, Failure.new("no file " .. path) end
    return row:blob(1), row:text(2)
  end

  --- Writes a file. It keeps the mode that it has where `mode` is nil.
  function write(self, path: string, body: string, kind: string, mode?: integer): (true) | (nil, Failure)
    if #path == 0 or #path > 200 or path:find("%c") ~= nil then
      return nil, Failure.new("a file's name has 1 to 200 bytes and no control characters")
    end
    return self.db:run("INSERT INTO file (path, type, body, at, mode) VALUES (?1, ?2, ?3, ?4, ?5) ON CONFLICT (path) DO UPDATE SET type = excluded.type, body = excluded.body, at = excluded.at, mode = coalesce(excluded.mode, mode)",
      { path, kind, Sqlite.blob(body), Clock.now_ns() // 1000000, mode or Sqlite.NULL })
  end

  function remove(self, path: string): (true) | (nil, Failure)
    local ok, why = self.db:run("DELETE FROM file WHERE path = ?1", { path })
    if ok == nil then return nil, why end
    if self.db:changes() == 0 then return nil, Failure.new("no file " .. path) end
    return true
  end
end

local record Home
  type Keys = Keys
  type Files = Files
  type File = File
end

--- Opens both databases in the directory `dir`.
function Home.open(dir: string): (Keys, Files) | (nil, Failure)
  local keys, why = Sqlite.open(dir .. "/keys.db", { writable = true })
  if keys == nil then return nil, why end
  -- What is forgotten is overwritten, and not only unlinked.
  local ok, why2 = keys:exec("PRAGMA secure_delete = ON; CREATE TABLE IF NOT EXISTS keep (name TEXT PRIMARY KEY, value BLOB NOT NULL)")
  if ok == nil then return nil, why2 end
  local files, why3 = Sqlite.open(dir .. "/home.db", { writable = true })
  if files == nil then return nil, why3 end
  local ok2, why4 = files:exec("CREATE TABLE IF NOT EXISTS file (path TEXT PRIMARY KEY, type TEXT NOT NULL, body BLOB NOT NULL, at INTEGER NOT NULL, mode INTEGER)")
  if ok2 == nil then return nil, why4 end
  local modes, why5 = files:rows("SELECT 1 FROM pragma_table_info('file') WHERE name = 'mode'")
  if modes == nil then return nil, why5 end
  if #modes == 0 then
    -- A store of before had no modes, and git asks whether a script is a program.
    local ok3, why6 = files:exec("BEGIN; ALTER TABLE file ADD COLUMN mode INTEGER; UPDATE file SET mode = 493 WHERE substr(body, 1, 2) = x'2321'; COMMIT")
    if ok3 == nil then return nil, why6 end
  end
  local held: Keys = { db = keys }
  local kept: Files = { db = files }
  return held, kept
end

return Home
