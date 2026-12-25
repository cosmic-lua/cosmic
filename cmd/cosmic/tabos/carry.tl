--- Takes a desktop elsewhere: a cosmic with all that the tab keeps in it, sealed, and that sealed part opened in a new,
--- empty store. [`cmd.cosmic.tabos.store`] sends one from device to device with the same parts.
---
--- The key is random and stands for nothing else, so nobody can guess it, and the person keeps it in words of their own
--- password manager. What names one machine stays behind: the keys of the tailnet's node, since two machines cannot share
--- them, and the cookies of its sites, and so does the leave that the person gave a page to read a site: it is given anew. A
--- WireGuard tunnel comes along, down.

local Cipher = require("cosmic.cipher")
local Compress = require("cosmic.compress")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Home = require("cmd.cosmic.tabos.home")
local Rand = require("cosmic.rand")
local Sqlite = require("cosmic.sqlite")
local layout = require("internal.cosmic.artifact_layout")

local record Carry
  --- Where the sealed part lies in a cosmic, among the files of the page ([`cmd.cosmic.desktop`]).
  PATH: string
end

Carry.PATH = "desktop/state.sealed"

--- What a sealed part begins with, which its seal is bound to.
local MAGIC <const> = "cosmic desktop 1\n"
--- The letters of a key: 32 that are not taken for one another.
local LETTERS <const> = "abcdefghjkmnpqrstuvwxyz023456789"
local LENGTH <const>, GROUP <const> = 25, 5
--- The most bytes of files that go along, as some copies of them are in memory at once, the most that is unpacked, and the
--- bytes that are copied at a time.
local FILES_MOST <const>, MOST <const>, PIECE <const> = 200 * 1000 * 1000, 1 << 28, 1 << 20

--- What of the keys comes along.
local COMES <const> = "(name LIKE 'secret.%' AND name <> 'secret.reads') OR name IN ('wireguard.config', 'wireguard.relay', 'wireguard.token', 'tab.control', 'tab.key', 'tab.name')"

--- A new key, as a person keeps it: 125 bits in groups of 5 letters.
function Carry.key(): (string) | (nil, Failure)
  local bytes, why = Rand.entropy(LENGTH)
  if bytes == nil then return nil, why end
  local out: mut {string} = {}
  for i = 1, LENGTH do
    local at = bytes:byte(i)! % #LETTERS + 1
    out[#out + 1] = LETTERS:sub(at, at) .. (if i % GROUP == 0 and i < LENGTH then "-" else "" end)
  end
  return table.concat(out)
end

--- The key of the cipher that `typed` stands for, however its groups are written, or nil where it is no such key.
local function read_key(typed: string): (string) | (nil, Failure)
  local letters = typed:lower():gsub("[%s-]", "")
  if #letters ~= LENGTH or letters:find("[^" .. LETTERS .. "]") ~= nil then
    return nil, Failure.new("a key has 5 groups of 5 letters and digits")
  end
  return Hash.hkdf("sha256", letters, "", MAGIC, Cipher.key_length)
end

--- What of the keys comes along and changes as the desktop is only looked at: where its windows are, and what its story has told.
local PASSING <const> = "name LIKE 'secret.story.%' OR name IN ('secret.desk', 'secret.seen', 'secret.painting', 'secret.trying', 'secret.prompt.keyed', 'secret.carried')"

--- Gives the database `into` what of `keys.db` and `home.db` in the directory `from` comes along. The file that changed last comes last, so
--- that two of these begin the same as far as the files did not change.
local function copied(into: Sqlite.Handle, from: string): (true) | (nil, Failure)
  for _, name in ipairs({ "keys", "home" }) do
    local ok, why = into:run("ATTACH DATABASE ?1 AS " .. name, { from .. "/" .. name .. ".db" })
    if ok == nil then return nil, why end
  end
  local rows, why = into:rows("SELECT length(body) FROM home.file")
  if rows == nil then return nil, why end
  local size = 0
  for _, row in ipairs(rows) do
    size = size + row:integer(1)
  end
  if size > FILES_MOST then
    return nil, Failure.new(string.format("the files here are %d MB, and %d MB of them can go along at most", size // 1000000, FILES_MOST // 1000000))
  end
  return into:exec("BEGIN; CREATE TABLE file AS SELECT path, type, body, at, mode, agent FROM home.file ORDER BY at, path; " ..
      "CREATE TABLE keep AS SELECT name, value FROM keys.keep WHERE " .. COMES .. " ORDER BY name; COMMIT")
end

--- Puts all that the store in the directory `from` keeps and that comes along in a new database, the file `path`: how many bytes it
--- has. Whoever calls removes that file, also after a Failure.
function Carry.gather(from: string, path: string): (integer) | (nil, Failure)
  do
    local db_opened, why = Sqlite.open(path, { writable = true, mode = 0x180 })
    if db_opened == nil then return nil, why end
    local db <close> = db_opened
    local ok, why2 = copied(db, from)
    if ok == nil then return nil, why2 end
  end
  local about, why = Fs.stat(path)
  if about == nil then return nil, why end
  -- Many small files take more room than their bytes, and what is more than this could not be unpacked.
  if about.size > MOST then
    return nil, Failure.new(string.format("the files here take %d MB with their names, and %d MB can go along at most", about.size // 1000000, MOST // 1000000))
  end
  return about.size
end

--- What stands for all that `keys` and `files` have and that comes along, but for what changes as the desktop is only looked at: it is
--- another once any of it changed.
function Carry.mark(keys: Home.Keys, files: Home.Files): (string) | (nil, Failure)
  local kept, why = keys.db:rows("SELECT name, value FROM keep WHERE (" .. COMES .. ") AND NOT (" .. PASSING .. ") ORDER BY name")
  if kept == nil then return nil, why end
  local there, why2 = files.db:rows("SELECT path, at, length(body), coalesce(mode, -1), agent FROM file ORDER BY path")
  if there == nil then return nil, why2 end
  local parts: mut {string} = {}
  for _, row in ipairs(kept) do
    parts[#parts + 1] = string.pack(">s4s4", row:text(1), row:blob(2))
  end
  parts[#parts + 1] = "\n"
  for _, row in ipairs(there) do
    parts[#parts + 1] = string.pack(">s4i8i8i8i8", row:text(1), row:integer(2), row:integer(3), row:integer(4), row:integer(5))
  end
  return Hash.hex_sha256(table.concat(parts))
end

--- All that the store in the directory `from` keeps and that comes along, sealed under `key`. It works in the directory `work`.
function Carry.sealed(from: string, work: string, key: string): (string) | (nil, Failure)
  local cipher_key, bad = read_key(key)
  if cipher_key == nil then return nil, bad end
  local path = work .. "/state.db"
  local _ <close> = Defer.new(function() local _, _ = Fs.remove(path) end)
  local size, why0 = Carry.gather(from, path)
  if size == nil then return nil, why0 end
  local whole, why = Fs.read(path)
  if whole == nil then return nil, why end
  local packed, why2 = Compress.encode("zstd", whole)
  if packed == nil then return nil, why2 end
  local nonce, why3 = Rand.entropy(Cipher.extended_nonce_length)
  if nonce == nil then return nil, why3 end
  return MAGIC .. nonce .. Cipher.seal("xchacha20-poly1305", cipher_key, nonce, packed, MAGIC)
end

--- What `sealed` holds, still packed, where `key` opens it.
local function unsealed(sealed: string, key: string): (string) | (nil, Failure)
  local cipher_key, bad = read_key(key)
  if cipher_key == nil then return nil, bad end
  if sealed:sub(1, #MAGIC) ~= MAGIC then
    return nil, Failure.new("this is no desktop that this cosmic can open")
  end
  local nonce = sealed:sub(#MAGIC + 1, #MAGIC + Cipher.extended_nonce_length)
  if #nonce < Cipher.extended_nonce_length then
    return nil, Failure.new("the desktop in this file is cut off")
  end
  local packed = Cipher.open("xchacha20-poly1305", cipher_key, nonce, sealed:sub(#MAGIC + #nonce + 1), MAGIC)
  if packed == nil then
    return nil, Failure.mismatch("the key does not open this desktop, or the file is damaged")
  end
  return packed
end

--- Whether `key` opens `sealed`: true, or why not.
function Carry.opens(sealed: string, key: string): (true) | (nil, Failure)
  local packed, why = unsealed(sealed, key)
  if packed == nil then return nil, why end
  return true
end

--- Puts the rows of the table `name` of the database at `path` in that of `db`, with `more` rows, all or none.
local function taken(db: Sqlite.Handle, path: string, name: string, columns: string, more: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
  local ok, why = db:run("ATTACH DATABASE ?1 AS state", { path })
  if ok == nil then return nil, why end
  local done, why2 = db:transact(function(): (true) | (nil, Failure)
    local put, why3 = db:exec("INSERT OR REPLACE INTO main." .. name .. " (" .. columns .. ") SELECT " .. columns .. " FROM state." .. name)
    if put == nil then return nil, why3 end
    return more()
  end)
  local _, _ = db:exec("DETACH DATABASE state")
  if done == nil then return nil, why2 end
  return true
end

--- Opens `sealed`, which `name` names, with `key` in the store in the directory `to`, which holds nothing of the person's yet: all
--- of it, or none.
function Carry.open(sealed: string, key: string, name: string, to: string, work: string): (true) | (nil, Failure)
  local packed, bad = unsealed(sealed, key)
  if packed == nil then return nil, bad end
  local whole, why = Compress.decode("zstd", packed, { max_bytes = MOST })
  if whole == nil then return nil, why end
  local path = work .. "/state.db"
  local _ <close> = Defer.new(function() local _, _ = Fs.remove(path) end)
  local wrote, why2 = Fs.write(path, whole, 0x180)
  if wrote == nil then return nil, why2 end
  local keys, files = Home.open(to)
  if keys == nil then return nil, files end
  -- Where the files do not come, the keys go again, at once or with the next start. It joins its tailnet as a machine of its own, once
  -- the person asks for that.
  local ok, why3 = taken(keys.db, path, "keep", "name, value", function(): (true) | (nil, Failure)
    for key_name, value in pairs({ ["tab.down"] = "yes", ["secret.carried"] = name, [Home.OPENING] = "yes" }) do
      local put, why4 = keys:write(key_name, value)
      if put == nil then return nil, why4 end
    end
    return true
  end)
  if ok ~= nil then
    ok, why3 = taken(files.db, path, "file", "path, type, body, at, mode, agent", function(): (true) | (nil, Failure)
      return true
    end)
  end
  if ok == nil then
    local _, _ = Home.settle(keys, files)
    return nil, why3
  end
  return keys.db:run("DELETE FROM keep WHERE name = ?1", { Home.OPENING })
end

--- What [`Carry.replace`] does with two desktops that both changed.
local record Replace
  --- Whether the other one goes on here, in the place of this one; otherwise this one stays.
  theirs: boolean
  --- The folder that gets the files, of the one that does not go on, that changed after `since`, in milliseconds since 1970, and that the
  --- other does not have as they are.
  folder: string
  since: integer
end

--- Brings together the desktop of `keys` and `files` and the one in the database `path`, which [`Carry.gather`] made elsewhere: one of
--- them goes on, whole, and what only the other had is kept in a folder. What names this machine stays as it is. The files come first, and
--- where the keys then do not, nothing of the files is lost and doing it again is right. It returns the files that the folder got.
function Carry.replace(keys: Home.Keys, files: Home.Files, path: string, how: Replace): ({string}) | (nil, Failure)
  local db = files.db
  local ok, why = db:run("ATTACH DATABASE ?1 AS state", { path })
  if ok == nil then return nil, why end
  local kept: mut {string} = {}
  local lost, wins = if how.theirs then "main" else "state" end, if how.theirs then "state" else "main" end
  local done, why2 = db:transact(function(): (true) | (nil, Failure)
    local made, why3 = db:exec("CREATE TEMP TABLE aside AS SELECT path, type, body, at, mode, agent FROM main.file WHERE 0")
    if made == nil then return nil, why3 end
    made, why3 = db:run("INSERT INTO aside SELECT ?1 || path, type, body, at, mode, agent FROM " .. lost .. ".file AS mine WHERE at > ?2 " ..
        "AND path NOT LIKE '%/' AND path NOT LIKE '.old/%' AND path NOT LIKE '.old.%' AND path NOT LIKE '.root/%' " ..
        "AND NOT EXISTS (SELECT 1 FROM " .. wins .. ".file AS theirs WHERE theirs.path = mine.path AND theirs.body = mine.body)", { how.folder, how.since })
    if made == nil then return nil, why3 end
    local rows, why4 = db:rows("SELECT path FROM aside ORDER BY path")
    if rows == nil then return nil, why4 end
    local names: mut {string} = {}
    for _, row in ipairs(rows) do
      names[#names + 1] = row:text(1)
    end
    kept = names
    if how.theirs then
      made, why3 = db:exec("DELETE FROM main.file; INSERT INTO main.file (path, type, body, at, mode, agent) SELECT path, type, body, at, mode, agent FROM state.file")
      if made == nil then return nil, why3 end
    end
    return db:exec("INSERT OR REPLACE INTO main.file (path, type, body, at, mode, agent) SELECT path, type, body, at, mode, agent FROM aside")
  end)
  local _, _ = db:exec("DROP TABLE IF EXISTS temp.aside")
  local _, _ = db:exec("DETACH DATABASE state")
  if done == nil then return nil, why2 end
  if not how.theirs then return kept end
  -- The network that this machine is on stays, and where it is on none, that of the other comes, down.
  local OURS <const> = "name LIKE 'secret.%' AND name NOT IN ('secret.reads', 'secret.carried')"
  ok, why = keys.db:run("ATTACH DATABASE ?1 AS state", { path })
  if ok == nil then return nil, why end
  done, why2 = keys.db:transact(function(): (true) | (nil, Failure)
    local rows, why3 = keys.db:rows("SELECT 1 FROM main.keep WHERE name = 'tab.control'")
    if rows == nil then return nil, why3 end
    local put, why4 = keys.db:exec("DELETE FROM main.keep WHERE " .. OURS .. "; INSERT INTO main.keep (name, value) SELECT name, value FROM state.keep WHERE " .. OURS)
    if put == nil then return nil, why4 end
    if #rows > 0 then
      return keys.db:exec("INSERT OR IGNORE INTO main.keep (name, value) SELECT name, value FROM state.keep WHERE name LIKE 'wireguard.%'")
    end
    put, why4 = keys.db:exec("INSERT OR IGNORE INTO main.keep (name, value) SELECT name, value FROM state.keep WHERE name NOT LIKE 'secret.%'")
    if put == nil then return nil, why4 end
    return keys:write("tab.down", "yes")
  end)
  local _, _ = keys.db:exec("DETACH DATABASE state")
  if done == nil then return nil, why2 end
  return kept
end

--- Copies the rest of `from` to `into`, and to `hasher`.
local function poured(from: Fs.File, into: Fs.File, hasher: Hash.Hasher): (integer) | (nil, Failure)
  local size = 0
  while true do
    local piece, why = from:read(PIECE)
    if piece == nil then return nil, why end
    if piece == false then return size end
    hasher:update(piece)
    local ok, why2 = into:write(piece)
    if ok == nil then return nil, why2 end
    size = size + #piece
  end
end

--- Writes the portable cosmic of the file `head`, all that lies before the database of one ([`internal.build.artifact`]), and
--- of `database`, that of cosmic, to `path`, with `sealed` in it. It changes the file `database`.
function Carry.program(head: string, database: string, sealed: string, path: string): (true) | (nil, Failure)
  do
    local db_opened, why = Sqlite.open(database, { writable = true, create = false })
    if db_opened == nil then return nil, why end
    local db <close> = db_opened
    local ok, why2 = db:run("INSERT OR REPLACE INTO payload (program, path, data, sha256, type) VALUES ('cosmic', ?1, ?2, ?3, 'application/octet-stream')",
      { Carry.PATH, Sqlite.blob(sealed), Hash.hex_sha256(sealed) })
    if ok == nil then return nil, why2 end
  end
  local out_opened, why = Fs.open_write(path)
  if out_opened == nil then return nil, why end
  local out <close> = out_opened
  local hasher, why2 = Hash.hasher("sha256")
  if hasher == nil then return nil, why2 end
  local sizes: mut {integer} = {}
  for i, name in ipairs({ head, database }) do
    local from_opened, why3 = Fs.open_read(name)
    if from_opened == nil then return nil, why3 end
    local from <close> = from_opened
    local size, why4 = poured(from, out, hasher)
    if size == nil then return nil, why4 end
    sizes[i] = size
  end
  local ok, why5 = out:write(hasher:digest()! .. layout.trailer(layout.trailer_magic, sizes[1]!, sizes[2]!))
  if ok == nil then return nil, why5 end
  return true
end

return Carry
