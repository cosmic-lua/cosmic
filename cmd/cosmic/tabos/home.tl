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

  --- The string that is kept as `name`, "" for none.
  function kept(self, name: string): string
    local held, _ = self:read(name)
    return if held is string then held else "" end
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

  --- Forgets the node, and keeps the person's own secrets, the WireGuard tunnel and the stored desktop.
  function forget(self): (true) | (nil, Failure)
    return self.db:run("DELETE FROM keep WHERE name NOT LIKE 'secret.%' AND name NOT LIKE 'wireguard.%' AND name NOT LIKE 'store.%'")
  end
end

local TYPES <const>: {string: string} = {
  tl = "text/plain; charset=utf-8", lua = "text/plain; charset=utf-8", csv = "text/csv",
  html = "text/html; charset=utf-8", txt = "text/plain; charset=utf-8", md = "text/plain; charset=utf-8",
  css = "text/css", js = "text/javascript", json = "application/json", svg = "image/svg+xml",
  png = "image/png", jpg = "image/jpeg", gif = "image/gif", webp = "image/webp", pdf = "application/pdf",
}

--- How many bytes a file has at most.
local MOST <const> = 64 << 20
--- Where the version of a file that the person had is kept, once an agent changes it, and how many older ones there are.
local OLD <const>, VERSIONS <const> = ".old/", 5

--- One file.
local record File
  path: string
  type: string
  size: integer
  --- When it was written, in milliseconds since 1970.
  at: integer
  --- Its inode number, which tells it from another file that took its name.
  ino: integer
  --- Its mode bits, such as 0755; nil for those of a file that no program chose any for.
  mode?: integer
  --- Whether an agent wrote it.
  agent: boolean
end

--- A file to write.
local record Put
  path: string
  --- Its bytes, asked for once its turn comes, as many files may come at once.
  body: function(): (string) | (nil, Failure)
  mode?: integer
  --- When it changed, in milliseconds since 1970: now where nil.
  at?: integer
  --- Its inode number, where a program made it.
  ino?: integer
end

--- A file that stays as it was, and why.
local record Lost
  path: string
  why: string
end

--- What [`Files.save`] did.
local record Saved
  --- When, in milliseconds since 1970.
  at: integer
  --- The paths that are not as they were, versions from before included.
  changed: mut {string}
  --- The files of the person's that an agent changed, whose versions are kept.
  theirs: mut {string}
  lost: mut {Lost}
  --- After an [`Files.undo`] that gave one version for another: whether an agent wrote the one that is there now.
  agent?: boolean
end

--- The mode of a symbolic link, whose bytes are the path that it leads to, as git keeps one. How many links a path may go through,
--- and the directories of a program that the files, and those below .root/, are in.
local LINK <const>, LINKS <const>, HERE <const>, HOME <const> = 0xA1FF, 40, "/home/tab", "/root"

local NAME <const> = "a file's name has 1 to 200 bytes and no control characters"
--- Whether a file may have the name `path`.
local function is_name(path: string): boolean
  return #path > 0 and #path <= 200 and path:find("%c") == nil
end

--- Whether `path` is of the versions from before.
local function is_old(path: string): boolean
  return path == ".old" or path:sub(1, #OLD) == OLD
end

--- Whether an agent's change to `path` keeps the version from before: what git and the programs keep for themselves has none.
local function is_kept(path: string): boolean
  return path:find("^%.root/") == nil and not ("/" .. path):find("/.git/", 1, true) and path:sub(-1) ~= "/"
end

--- All files but their bytes. The index `listed` holds the whole answer.
local LIST <const> = "SELECT path, type, length(body), at, mode, agent, coalesce(ino, rowid) FROM file ORDER BY path"

--- The files.
local class Files
  db: Sqlite.Handle

  function list(self): ({File}) | (nil, Failure)
    local rows, why = self.db:rows(LIST)
    if rows == nil then return nil, why end
    local out: mut {File} = {}
    for _, row in ipairs(rows) do
      out[#out + 1] = { path = row:text(1), type = row:text(2), size = row:integer(3), at = row:integer(4),
        mode = if row:null(5) then nil else row:integer(5) end, agent = row:integer(6) == 1, ino = row:integer(7) }
    end
    return out
  end

  --- A file's bytes, its type, its mode where one was chosen, when it was written, and its inode number.
  function read(self, path: string): (string, string, integer?, integer, integer) | (nil, Failure)
    local rows, why = self.db:rows("SELECT body, type, mode, at, coalesce(ino, rowid) FROM file WHERE path = ?1", { path })
    if rows == nil then return nil, why end
    local row = rows[1]
    if row == nil then return nil, Failure.new("no file " .. path) end
    return row:blob(1), row:text(2), if row:null(3) then nil else row:integer(3) end, row:integer(4), row:integer(5)
  end

  --- The path of the file that `path` leads to once its links are followed, whether or not there is one.
  function real(self, path: string): (string) | (nil, Failure)
    local rows, why = self.db:rows("SELECT path, body FROM file WHERE mode = " .. tostring(LINK))
    if rows == nil then return nil, why end
    if #rows == 0 then return path end
    local links: mut {string: string} = {}
    for _, row in ipairs(rows) do
      links[row:text(1)] = row:blob(2)
    end
    --- The name of the file that a program finds at `at`, or nil where that is none of these.
    local function named(at: string): string?
      if at:sub(1, #HERE + 1) == HERE .. "/" then return at:sub(#HERE + 2) end
      return if at:sub(1, #HOME + 1) == HOME .. "/" then ".root/" .. at:sub(#HOME + 2) else nil end
    end
    local own = path:sub(1, 6) == ".root/"
    local at, rest, followed = if own then HOME else HERE end, if own then path:sub(7) else path end, 0
    while rest ~= "" do
      local part, more = rest:match("^([^/]*)/*(.*)$")
      rest = more or ""
      if part == ".." then
        at = at:match("^(.*)/[^/]*$") or ""
      elseif part ~= nil and part ~= "" and part ~= "." then
        at = at .. "/" .. part
        local target = links[named(at) or ""]
        if target ~= nil then
          followed = followed + 1
          if followed > LINKS then
            return nil, Failure.new(path .. " goes through too many links")
          end
          at = if target:sub(1, 1) == "/" then "" else at:match("^(.*)/[^/]*$") or "" end
          rest = target .. "/" .. rest
        end
      end
    end
    local name = named(at)
    if name == nil then return nil, Failure.new(path .. " leads out of the files") end
    -- The name of an empty directory ends in a slash.
    return if path:sub(-1) == "/" then name .. "/" else name end
  end

  --- Writes a file `at` that time, now where nil, for an `agent` or somebody else. It keeps the mode that it has where `mode`
  --- is nil, but becomes a file where it was a link, and the inode number where `ino` is.
  function write(self, path: string, body: string, mode?: integer, agent?: boolean, at?: integer, ino?: integer): (true) | (nil, Failure)
    if not is_name(path) then return nil, Failure.new(NAME) end
    return self.db:run("INSERT INTO file (path, type, body, at, mode, agent, ino) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) ON CONFLICT (path) DO UPDATE SET type = excluded.type, body = excluded.body, at = excluded.at, mode = coalesce(excluded.mode, nullif(mode, " .. tostring(LINK) .. ")), agent = excluded.agent, ino = coalesce(excluded.ino, ino)",
      { path, TYPES[path:match("%.(%w+)$") or ""] or "application/octet-stream", Sqlite.blob(body), at or (Clock.now_ns() // 1000000),
        mode or Sqlite.NULL, if agent == true then 1 else 0 end, ino or Sqlite.NULL })
  end

  --- Gives the file `from` the name `to`, in place of what has that name: whether there is such a file.
  function move(self, from: string, to: string): (boolean) | (nil, Failure)
    local there, why = self.db:rows("SELECT 1 FROM file WHERE path = ?1", { from })
    if there == nil then return nil, why end
    if #there == 0 then return false end
    local ok, why2 = self.db:run("DELETE FROM file WHERE path = ?1", { to })
    if ok == nil then return nil, why2 end
    ok, why2 = self.db:run("UPDATE file SET path = ?2 WHERE path = ?1", { from, to })
    if ok == nil then return nil, why2 end
    return true
  end

  --- Whether the file `path` is there already as it would be written.
  function has(self, path: string, body: string, mode?: integer): (boolean) | (nil, Failure)
    local rows, why = self.db:rows("SELECT 1 FROM file WHERE path = ?1 AND body = ?2 AND (mode = ?3 OR ?3 IS NULL AND mode IS NOT " .. tostring(LINK) .. ")", { path, Sqlite.blob(body), mode or Sqlite.NULL })
    if rows == nil then return nil, why end
    return #rows > 0
  end

  --- Keeps what is in `path` before an agent changes it, once until somebody else writes it: older versions move on. It adds to
  --- what `saved` has.
  function keep(self, path: string, saved: Saved, changed: function(path: string)): (true) | (nil, Failure)
    if not is_kept(path) then return true end
    local rows, why = self.db:rows("SELECT agent FROM file WHERE path = ?1", { path })
    if rows == nil then return nil, why end
    local row = rows[1]
    if row == nil or row:integer(1) == 1 then return true end
    local function version(number: integer): string
      return if number == 0 then OLD .. path else ("%s.%d/%s"):format(OLD, number, path) end
    end
    for number = VERSIONS - 1, 0, -1 do
      local moved, why2 = self:move(version(number), version(number + 1))
      if moved == nil then return nil, why2 end
      if moved then changed(version(number + 1)) end
    end
    local ok, why3 = self.db:run("INSERT INTO file (path, type, body, at, mode) SELECT ?2, type, body, at, mode FROM file WHERE path = ?1", { path, version(0) })
    if ok == nil then return nil, why3 end
    changed(version(0))
    saved.theirs[#saved.theirs + 1] = path
    return true
  end

  --- Writes the files `put` and removes those of `gone`, for an `agent` or somebody else: all of them, but for each that is
  --- refused by itself. One that is there as it is stays whose it was. Where one is refused, none is removed, as a file that moved to a refused name stays where it was.
  function save(self, put: {Put}, gone: {string}, agent: boolean): (Saved) | (nil, Failure)
    local saved: Saved = { at = Clock.now_ns() // 1000000, changed = {}, theirs = {}, lost = {} }
    local seen: mut {string: boolean} = {}
    local function changed(path: string)
      if seen[path] ~= true then
        seen[path] = true
        saved.changed[#saved.changed + 1] = path
      end
    end
    local function lose(path: string, why: string)
      saved.lost[#saved.lost + 1] = { path = path, why = why }
    end
    local OURS <const> = ".old/ keeps what was there before: copy from it, and leave it as it is"
    local ok, why = self.db:transact(function(): (true) | (nil, Failure)
      for _, one in ipairs(put) do
        -- An empty directory of the old versions says that a program removed them: they stay.
        if agent and one.path == OLD then continue end
        if agent and is_old(one.path) then
          lose(one.path, OURS)
        elseif not is_name(one.path) then
          lose(one.path, NAME)
        else
          local body, unread = one.body()
          if body == nil then return nil, unread end
          if #body > MOST then
            lose(one.path, "a file here holds 64 MB at most")
            continue
          end
          local there: boolean? = nil
          there, unread = self:has(one.path, body, one.mode)
          if there == nil then return nil, unread end
          if there then continue end
          if agent then
            local kept, why2 = self:keep(one.path, saved, changed)
            if kept == nil then return nil, why2 end
          end
          local wrote, why3 = self:write(one.path, body, one.mode, agent, one.at or saved.at, one.ino)
          if wrote == nil then return nil, why3 end
          changed(one.path)
        end
      end
      local none: {string} = {}
      for _, path in ipairs(if #saved.lost > 0 then none else gone end) do
        if agent and is_old(path) then
          if path:sub(-1) ~= "/" then lose(path, OURS) end
          continue
        end
        if agent then
          local kept, why2 = self:keep(path, saved, changed)
          if kept == nil then return nil, why2 end
        end
        local removed, why3 = self.db:run("DELETE FROM file WHERE path = ?1", { path })
        if removed == nil then return nil, why3 end
        if self.db:changes() > 0 then changed(path) end
      end
      -- What stays though it moved is another file than the one at its new name, which has its number.
      for _, path in ipairs(if #saved.lost > 0 then gone else none end) do
        local anew, why4 = self.db:run("UPDATE file SET ino = NULL WHERE path = ?1", { path })
        if anew == nil then return nil, why4 end
      end
      return true
    end)
    if ok == nil then return nil, why end
    return saved
  end

  --- Gives `path` and the version from before each other's place. Where it was gone, it is back.
  function undo(self, path: string): (Saved) | (nil, Failure)
    -- A name that no file has.
    local HELD <const> = "\n"
    local agent: boolean? = nil
    local ok, why = self.db:transact(function(): (true) | (nil, Failure)
      local held, why2 = self:move(path, HELD)
      if held == nil then return nil, why2 end
      local back, why3 = self:move(OLD .. path, path)
      if back == nil then return nil, why3 end
      if not back then
        return nil, Failure.new("there is no version of " .. path .. " from before")
      end
      local ok2, why4 = self:move(HELD, OLD .. path)
      if ok2 == nil then return nil, why4 end
      if held then
        local rows, why5 = self.db:rows("SELECT agent FROM file WHERE path = ?1", { path })
        if rows == nil then return nil, why5 end
        agent = rows[1]!:integer(1) == 1
      end
      return true
    end)
    if ok == nil then return nil, why end
    return { at = Clock.now_ns() // 1000000, changed = { path, OLD .. path }, theirs = {}, lost = {}, agent = agent }
  end
end

local record Home
  type Keys = Keys
  type Files = Files
  type File = File
  type Put = Put
  type Lost = Lost
  type Saved = Saved
  --- The name of the key that is there while a desktop from elsewhere is put in the store.
  OPENING: string
  --- What [`Files.list`] asks the store.
  LIST: string
end

Home.OPENING = "tab.opening"
Home.LIST = LIST

--- Ends what a desktop that came from elsewhere left where it did not come whole ([`cmd.cosmic.tabos.carry`]): its keys come first
--- and its files at once, so keys alone go again.
function Home.settle(keys: Keys, files: Files): (true) | (nil, Failure)
  local opening, why = keys:read(Home.OPENING)
  if opening == nil then return nil, why end
  if opening == false then return true end
  local rows, why2 = files.db:rows("SELECT 1 FROM file LIMIT 1")
  if rows == nil then return nil, why2 end
  if #rows == 0 then return keys.db:exec("DELETE FROM keep") end
  -- All is there, so a store that takes no change now opens all the same, and the next start tries again.
  local _, _ = keys.db:run("DELETE FROM keep WHERE name = ?1", { Home.OPENING })
  return true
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
  local ok2, why4 = files:exec("CREATE TABLE IF NOT EXISTS file (path TEXT PRIMARY KEY, type TEXT NOT NULL, body BLOB NOT NULL, at INTEGER NOT NULL, mode INTEGER, agent INTEGER NOT NULL DEFAULT 0, ino INTEGER)")
  if ok2 == nil then return nil, why4 end
  -- A store of a desktop from before these columns has the person's files in it.
  for name, sort in pairs({ agent = "INTEGER NOT NULL DEFAULT 0", ino = "INTEGER" }) do
    local has, why6 = files:rows("SELECT 1 FROM pragma_table_info('file') WHERE name = ?1", { name })
    if has == nil then return nil, why6 end
    if #has == 0 then
      ok2, why4 = files:exec("DROP INDEX IF EXISTS listed; ALTER TABLE file ADD COLUMN " .. name .. " " .. sort)
      if ok2 == nil then return nil, why4 end
    end
  end
  -- What a list needs, by itself: a row has some of it after the file's bytes, all of which are read on the way there.
  -- A store that has no room for it opens without, and the next start tries again.
  local _, _ = files:exec("CREATE INDEX IF NOT EXISTS listed ON file (path, type, length(body), at, mode, agent, ino)")
  local _, _ = files:exec("CREATE INDEX IF NOT EXISTS links ON file (path) WHERE mode = " .. tostring(LINK))
  local held: Keys = { db = keys }
  local kept: Files = { db = files }
  local settled, why5 = Home.settle(held, kept)
  if settled == nil then return nil, why5 end
  return held, kept
end

return Home
