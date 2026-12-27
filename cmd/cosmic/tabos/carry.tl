--- Takes a desktop elsewhere: a cosmic with all that the tab keeps in it, sealed, and that sealed part opened in a new,
--- empty store. [`cmd.cosmic.tabos.store`] sends one from device to device with the same parts.
---
--- The key is random and stands for nothing else, so nobody can guess it, and the person keeps it in words of their own
--- password manager. What names one machine stays behind: the keys of the tailnet's node, since two machines cannot share
--- them, the sign-in to GitHub, as what renews it serves once, and the cookies of its sites, and so does the leave that the person gave a page to read a site: it is given anew. A
--- WireGuard tunnel comes along, down.

local Cipher = require("cosmic.cipher")
local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local Rand = require("cosmic.rand")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local Ways = require("cmd.cosmic.tabos.ways")
local layout = require("internal.cosmic.artifact_layout")

--- What [`Carry.replace`] put aside.
local record Aside
  folder: string
  paths: {string}
  --- The services for which each side had another key. That of the one that goes on is used, and the other is kept beside it: [`Carry.OTHER`].
  services: {string}
  --- Whether this desktop is now the other one, as it is, with nothing more in it.
  same: boolean
end

local record Carry
  type Aside = Aside
  --- Where the sealed part lies in a cosmic, among the files of the page ([`cmd.cosmic.desktop`]).
  PATH: string
  --- What follows the name of a service's key for those of other devices that gave way to it, one in each line.
  OTHER: string
end

Carry.PATH = "desktop/state.sealed"
Carry.OTHER = ".other"

--- What a sealed part begins with, which its seal is bound to.
local MAGIC <const> = "cosmic desktop 2\n"
--- The letters of a key: 32 that are not taken for one another.
local LETTERS <const> = "abcdefghjkmnpqrstuvwxyz023456789"
local LENGTH <const>, GROUP <const> = 25, 5
--- How many of them a desktop's id has.
local ID <const> = 4
--- The most bytes of files that go along, as some copies of them are in memory at once, the most that is unpacked, and the
--- bytes that are copied at a time.
local FILES_MOST <const>, MOST <const>, PIECE <const> = 200 * 1000 * 1000, 1 << 28, 1 << 20

--- What of the keys comes along.
local COMES <const> = "(name LIKE 'secret.%' AND name NOT IN ('secret.hosts', 'secret.github')) OR name IN ('wireguard.config', 'wireguard.relay', 'wireguard.token', 'tab.control', 'tab.key', 'tab.name')"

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
local PASSING <const> = "name LIKE 'secret.story.%' OR name IN ('secret.id', 'secret.desk', 'secret.seen', 'secret.painting', 'secret.trying', 'secret.prompt.keyed', 'secret.carried')"
--- What of the secrets belongs to this machine: the sites that a page may read, the names of its tailnet, its sign-in to GitHub, and which cosmic brought it.
local MACHINE <const> = "name IN ('secret.hosts', 'secret.suffix', 'secret.github', 'secret.carried')"

--- Which files stay behind and count for nothing: what programs keep to be faster, and make again.
local CACHE <const> = "substr(path, 1, 7) = '.cache/'"

--- Gives the database `into` what of `keys.db` and `home.db` in the directory `from` comes along. The file that changed last comes last, so
--- that two of these begin the same as far as the files did not change.
local function copied(into: Sqlite.Handle, from: string): (true) | (nil, Failure)
  for _, name in ipairs({ "keys", "home" }) do
    local ok, why = into:run("ATTACH DATABASE ?1 AS " .. name, { from .. "/" .. name .. ".db" })
    if ok == nil then return nil, why end
  end
  local rows, why = into:rows("SELECT length(body) FROM home.file WHERE NOT " .. CACHE)
  if rows == nil then return nil, why end
  local size = 0
  for _, row in ipairs(rows) do
    size = size + row:integer(1)
  end
  if size > FILES_MOST then
    return nil, Failure.new(string.format("the files here are %d MB, and %d MB of them can go along at most", size // 1000000, FILES_MOST // 1000000))
  end
  return into:exec("BEGIN; CREATE TABLE file AS SELECT path, type, body, at, mode, agent FROM home.file WHERE NOT " .. CACHE .. " ORDER BY at, path; " ..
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

--- What was typed in an editor and not saved, by the file's path, in `desk`, the windows as the page keeps them.
local function drafts(desk: string): {string: string}
  local held, _ = Json.decode_object(desk)
  local out: mut {string: string} = {}
  for _, one in ipairs(Json.array_of((held or {})["all"]) or {}) do
    local window = Json.object_of(one) or {}
    local path = (Json.string_of(window["key"]) or ""):match("^edit (.+)$")
    local text = Json.string_of(window["draft"])
    if path ~= nil and text ~= nil then out[path] = text end
  end
  return out
end

--- The value of `name` in the table `from` of `db`, "" for none.
local function value_of(db: Sqlite.Handle, from: string, name: string): (string) | (nil, Failure)
  local rows, why = db:rows("SELECT value FROM " .. from .. " WHERE name = ?1", { name })
  if rows == nil then return nil, why end
  local row = rows[1]
  return if row ~= nil then row:blob(1) else "" end
end

--- What tells this desktop from the person's others: 4 letters, the same on each device that has it. It is no secret, and the server never hears it.
function Carry.id(keys: Home.Keys): (string) | (nil, Failure)
  local held, why = value_of(keys.db, "keep", "secret.id")
  if held == nil then return nil, why end
  if held ~= "" then return held end
  local on, why4 = value_of(keys.db, "keep", "store.on")
  if on == nil then return nil, why4 end
  local stored, why2 = value_of(keys.db, "keep", "store.key")
  if stored == nil then return nil, why2 end
  -- One that was stored before it had an id gets the same one on every device.
  local bytes: string
  if on ~= "" and stored ~= "" then
    bytes = Hash.hkdf("sha256", stored, "", "cosmic desktop id", ID)
  else
    local random, why3 = Rand.entropy(ID)
    if random == nil then return nil, why3 end
    bytes = random
  end
  local id = bytes:gsub(".", function(one: string): string
    local at = one:byte()! % #LETTERS + 1
    return LETTERS:sub(at, at)
  end)
  local ok, why5 = keys:write("secret.id", id)
  if ok == nil then return nil, why5 end
  return id
end

--- What stands for all that `keys` and `files` have and that comes along, but for what changes as the desktop is only looked at: it is
--- another once any of it changed. What is typed in an editor and not saved counts.
function Carry.mark(keys: Home.Keys, files: Home.Files): (string) | (nil, Failure)
  local kept, why = keys.db:rows("SELECT name, value FROM keep WHERE (" .. COMES .. ") AND NOT (" .. PASSING .. ") AND NOT (" .. MACHINE .. ") ORDER BY name")
  if kept == nil then return nil, why end
  local there, why2 = files.db:rows("SELECT path, at, length(body), coalesce(mode, -1), agent FROM file WHERE NOT " .. CACHE .. " ORDER BY path")
  if there == nil then return nil, why2 end
  local parts: mut {string} = {}
  for _, row in ipairs(kept) do
    parts[#parts + 1] = string.pack(">s4s4", row:text(1), row:blob(2))
  end
  local desk, why3 = value_of(keys.db, "keep", "secret.desk")
  if desk == nil then return nil, why3 end
  local typed = drafts(desk)
  local paths: mut {string} = {}
  for path in pairs(typed) do
    paths[#paths + 1] = path
  end
  table.sort(paths)
  parts[#parts + 1] = "\n"
  for _, path in ipairs(paths) do
    parts[#parts + 1] = string.pack(">s4s4", path, typed[path]!)
  end
  parts[#parts + 1] = "\n"
  for _, row in ipairs(there) do
    parts[#parts + 1] = string.pack(">s4i8i8i8i8", row:text(1), row:integer(2), row:integer(3), row:integer(4), row:integer(5))
  end
  return Hash.hex_sha256(table.concat(parts))
end

--- All that the store in the directory `from` keeps and that comes along, sealed under `key`, after the desktop's `id`. It works in the directory `work`.
function Carry.sealed(from: string, work: string, key: string, id: string): (string) | (nil, Failure)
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
  return MAGIC .. nonce .. Cipher.seal("xchacha20-poly1305", cipher_key, nonce, id .. packed, MAGIC)
end

--- The id of the desktop that `sealed` holds, and all of it, still packed, where `key` opens it.
local function unsealed(sealed: string, key: string): (string, string) | (nil, Failure)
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
  return packed:sub(1, ID), packed:sub(ID + 1)
end

--- The id of the desktop in `sealed`, where `key` opens it.
function Carry.opens(sealed: string, key: string): (string) | (nil, Failure)
  local id, why = unsealed(sealed, key)
  if id == nil then return nil, why end
  return id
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
  local id, packed = unsealed(sealed, key)
  if id == nil then return nil, packed end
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

--- What this desktop and the stored one had in common, where `agreed`: a file by its time and size, a key and a text that is not saved by its hash.
local STORED <const> = "CREATE TABLE IF NOT EXISTS stored (agreed INTEGER, what TEXT, name TEXT, sum TEXT, PRIMARY KEY (agreed, what, name)) WITHOUT ROWID"

--- Notes in `keys` which files and keys the database `path` has, which [`Carry.gather`] made: with that, [`Carry.replace`] knows later what changed
--- since. It counts once [`Carry.agreed`] says so.
function Carry.note(keys: Home.Keys, path: string): (true) | (nil, Failure)
  local db = keys.db
  local ok, why = db:exec(STORED)
  if ok == nil then return nil, why end
  ok, why = db:run("ATTACH DATABASE ?1 AS state", { path })
  if ok == nil then return nil, why end
  local done, why2 = db:transact(function(): (true) | (nil, Failure)
    local put, why3 = db:exec("DELETE FROM stored WHERE NOT agreed; INSERT INTO stored SELECT 0, 'file', path, at || ' ' || length(body) FROM state.file")
    if put == nil then return nil, why3 end
    local rows, why4 = db:rows("SELECT name, value FROM state.keep")
    if rows == nil then return nil, why4 end
    for _, row in ipairs(rows) do
      put, why3 = db:run("INSERT INTO stored VALUES (0, 'key', ?1, ?2)", { row:text(1), Hash.hex_sha256(row:blob(2)) })
      if put == nil then return nil, why3 end
    end
    local desk, why5 = value_of(db, "state.keep", "secret.desk")
    if desk == nil then return nil, why5 end
    for of, text in pairs(drafts(desk)) do
      put, why3 = db:run("INSERT INTO stored VALUES (0, 'text', ?1, ?2)", { of, Hash.hex_sha256(text) })
      if put == nil then return nil, why3 end
    end
    return true
  end)
  local _, _ = db:exec("DETACH DATABASE state")
  if done == nil then return nil, why2 end
  return true
end

--- From now on, what was noted last is what this desktop and the stored one had in common.
function Carry.agreed(keys: Home.Keys): (true) | (nil, Failure)
  return keys.db:exec(STORED .. "; DELETE FROM stored WHERE agreed; UPDATE stored SET agreed = 1")
end

--- Forgets what was noted: from now on, this desktop has nothing in common with a stored one.
function Carry.apart(keys: Home.Keys): (true) | (nil, Failure)
  return keys.db:exec(STORED .. "; DELETE FROM stored")
end

--- The secrets that go from device to device, by name, in the table `from`.
local function secrets(db: Sqlite.Handle, from: string): ({string: string}) | (nil, Failure)
  local rows, why = db:rows("SELECT name, value FROM " .. from .. " WHERE name LIKE 'secret.%' AND NOT (" .. PASSING .. ") AND NOT (" .. MACHINE .. ")")
  if rows == nil then return nil, why end
  local out: mut {string: string} = {}
  for _, row in ipairs(rows) do
    out[row:text(1)] = row:blob(2)
  end
  return out
end

--- The lines of `first`, then those of `second` that are not among them.
local function lines_of(first: string, second: string): string
  local seen: mut {string: boolean} = {}
  local out: mut {string} = {}
  for line in (first .. "\n" .. second):gmatch("[^\n]+") do
    if seen[line] == nil then out[#out + 1] = line end
    seen[line] = true
  end
  return table.concat(out, "\n")
end

--- Brings the keys of the database `state` into `keys`, where `theirs` go on. A key that only one side changed is as that side has it. Where both
--- changed it, it is as the side has it that goes on, but for one that was removed there and is another here; and the key of a service that gives
--- way is kept beside it. It returns how many keys came from the side that does not go on, and the services with a key that gave way.
local function keyed(keys: Home.Keys, theirs: boolean): (integer, {string}) | (nil, Failure)
  local db = keys.db
  local mine, why = secrets(db, "main.keep")
  if mine == nil then return nil, why end
  local other, why2 = secrets(db, "state.keep")
  if other == nil then return nil, why2 end
  local noted, why3 = db:rows("SELECT name, sum FROM stored WHERE agreed AND what = 'key'")
  if noted == nil then return nil, why3 end
  local common: mut {string: string} = {}
  for _, row in ipairs(noted) do
    common[row:text(1)] = row:text(2)
  end
  local wins, lost = if theirs then other else mine end, if theirs then mine else other end
  local more = 0
  local out: mut {string: string} = {}
  for name, held in pairs(wins) do
    out[name] = held
  end
  for name, held in pairs(lost) do
    local won = wins[name] or ""
    if held == won or common[name] == Hash.hex_sha256(held) then continue end
    if won == "" or common[name] == Hash.hex_sha256(won) then
      out[name] = held
      more = more + 1
    elseif String.ends_with(name, Carry.OTHER) then
      out[name] = lines_of(won, held)
      more = more + 1
    end
  end
  local services: mut {string} = {}
  local all: mut {string} = {}
  for _, one in ipairs(Ways.COMPANIES) do
    all[#all + 1] = one.id
  end
  for _, id in ipairs(all) do
    local name = "secret." .. id
    local held, now = lost[name] or "", out[name] or ""
    if held == "" or held == now or common[name] == Hash.hex_sha256(held) then continue end
    out[name .. Carry.OTHER] = lines_of(held, out[name .. Carry.OTHER] or "")
    services[#services + 1] = id
    more = more + 1
  end
  for name, held in pairs(out) do
    local ok, why4 = keys:write(name, held)
    if ok == nil then return nil, why4 end
  end
  if not theirs then return more, services end
  local ok, why5 = db:exec("DELETE FROM main.keep WHERE (" .. PASSING .. ") AND NOT (" .. MACHINE .. "); " ..
      "INSERT INTO main.keep (name, value) SELECT name, value FROM state.keep WHERE (" .. PASSING .. ") AND NOT (" .. MACHINE .. ")")
  if ok == nil then return nil, why5 end
  -- The networks that this machine is on stay. Where it is on none, that of the other comes, down.
  local tunnel, why6 = value_of(db, "main.keep", "wireguard.config")
  if tunnel == nil then return nil, why6 end
  if tunnel == "" then
    ok, why5 = db:exec("INSERT OR REPLACE INTO main.keep (name, value) SELECT name, value FROM state.keep WHERE name LIKE 'wireguard.%'")
    if ok == nil then return nil, why5 end
  end
  local control, why7 = value_of(db, "main.keep", "tab.control")
  if control == nil then return nil, why7 end
  if control ~= "" then return more, services end
  ok, why5 = db:exec("INSERT OR REPLACE INTO main.keep (name, value) SELECT name, value FROM state.keep WHERE name LIKE 'tab.%' OR name = 'secret.suffix'")
  if ok == nil then return nil, why5 end
  ok, why5 = keys:write("tab.down", "yes")
  if ok == nil then return nil, why5 end
  return more, services
end

--- The two sides of [`Carry.replace`].
local record Replace
  --- Whether the other desktop goes on here, in the place of this one; otherwise this one stays.
  theirs: boolean
  --- What the folder is called that gets the files of the one that does not go on, with no `/`: a number follows where there is such a folder.
  folder: string
  --- Called with what was put aside as the keys change: where it fails, they do not.
  done: function(aside: Aside): (true) | (nil, Failure)
end

--- Brings together the desktop in the directory `dir`, which `keys` and `files` have open, and the one in the database `path`, which
--- [`Carry.gather`] made elsewhere: one of them goes on, whole. Where they had nothing in common, all that differs counts as changed. Of the files of the other, those that changed since both were the same ([`Carry.note`]) and
--- that the one that goes on does not have as they are, are kept in a folder, and so is what was typed there and not saved. The files come first,
--- and where the tab ends before the keys, nothing is lost: the person is asked again.
function Carry.replace(keys: Home.Keys, files: Home.Files, dir: string, path: string, how: Replace): (Aside) | (nil, Failure)
  local db = files.db
  local desks: mut {string} = {}
  local _ <close> = Defer.new(function()
    local _, _ = db:exec("DROP TABLE IF EXISTS temp.aside")
    local _, _ = db:exec("DETACH DATABASE state")
    local _, _ = db:exec("DETACH DATABASE kept")
  end)
  for _, name in ipairs({ "state", "kept" }) do
    local ok, why = db:run("ATTACH DATABASE ?1 AS " .. name, { if name == "state" then path else dir .. "/keys.db" end })
    if ok == nil then return nil, why end
  end
  for _, from in ipairs(if how.theirs then { "kept.keep", "state.keep" } else { "state.keep", "kept.keep" } end) do
    local desk, why = value_of(db, from, "secret.desk")
    if desk == nil then return nil, why end
    desks[#desks + 1] = desk
  end
  local lost, wins = if how.theirs then "main" else "state" end, if how.theirs then "state" else "main" end
  local folder = how.folder .. "/"
  local number = 1
  while true do
    local rows, why = db:rows("SELECT 1 FROM main.file WHERE substr(path, 1, length(?1)) = ?1 UNION SELECT 1 FROM state.file WHERE substr(path, 1, length(?1)) = ?1", { folder })
    if rows == nil then return nil, why end
    if #rows == 0 then break end
    number = number + 1
    folder = how.folder .. "-" .. tostring(number) .. "/"
  end
  local paths: mut {string} = {}
  local done, why2 = db:transact(function(): (true) | (nil, Failure)
    local made, why3 = db:exec("CREATE TEMP TABLE aside AS SELECT path, type, body, at, mode, agent FROM main.file WHERE 0")
    if made == nil then return nil, why3 end
    made, why3 = db:run("INSERT INTO aside SELECT ?1 || path, type, body, at, mode, agent FROM " .. lost .. ".file AS mine " ..
        "WHERE path NOT LIKE '%/' AND NOT " .. CACHE .. " " ..
        "AND NOT EXISTS (SELECT 1 FROM kept.stored WHERE agreed = 1 AND what = 'file' AND name = mine.path AND sum = mine.at || ' ' || length(mine.body)) " ..
        "AND NOT EXISTS (SELECT 1 FROM " .. wins .. ".file AS theirs WHERE theirs.path = mine.path AND theirs.body = mine.body)", { folder })
    if made == nil then return nil, why3 end
    local typed = drafts(desks[2]!)
    for of, text in pairs(drafts(desks[1]!)) do
      if typed[of] == text then continue end
      local name = folder .. of .. ".unsaved"
      while true do
        local there, why5 = db:rows("SELECT 1 FROM aside WHERE path = ?1", { name })
        if there == nil then return nil, why5 end
        if #there == 0 then break end
        name = name .. ".unsaved"
      end
      made, why3 = db:run("INSERT INTO aside SELECT ?1, 'text/plain; charset=utf-8', ?2, ?3, NULL, 0 WHERE NOT EXISTS (SELECT 1 FROM " .. wins .. ".file WHERE path = ?4 AND body = ?2) " ..
          "AND NOT EXISTS (SELECT 1 FROM kept.stored WHERE agreed = 1 AND what = 'text' AND name = ?4 AND sum = ?5)",
        { name, Sqlite.blob(text), Clock.now_ns() // 1000000, of, Hash.hex_sha256(text) })
      if made == nil then return nil, why3 end
    end
    local rows, why4 = db:rows("SELECT path FROM aside ORDER BY path")
    if rows == nil then return nil, why4 end
    local names: mut {string} = {}
    for _, row in ipairs(rows) do
      names[#names + 1] = row:text(1)
    end
    paths = names
    if how.theirs then
      made, why3 = db:exec("DELETE FROM main.file WHERE NOT " .. CACHE .. "; INSERT INTO main.file (path, type, body, at, mode, agent) SELECT path, type, body, at, mode, agent FROM state.file WHERE NOT " .. CACHE)
      if made == nil then return nil, why3 end
    end
    return db:exec("INSERT OR REPLACE INTO main.file (path, type, body, at, mode, agent) SELECT path, type, body, at, mode, agent FROM aside")
  end)
  if done == nil then return nil, why2 end
  local ok, why5 = keys.db:run("ATTACH DATABASE ?1 AS state", { path })
  if ok == nil then return nil, why5 end
  local put_aside: Aside? = nil
  done, why2 = keys.db:transact(function(): (true) | (nil, Failure)
    local count, gave = keyed(keys, how.theirs)
    if count == nil then return nil, gave end
    local aside: Aside = { folder = folder, paths = paths, services = gave, same = how.theirs and count == 0 and #paths == 0 }
    put_aside = aside
    return how.done(aside)
  end)
  local _, _ = keys.db:exec("DETACH DATABASE state")
  if done == nil then return nil, why2 end
  return put_aside!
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
