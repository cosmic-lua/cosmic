--- Takes a desktop elsewhere: a cosmic with all that the tab keeps in it, sealed, and that sealed part opened in a new,
--- empty store.
---
--- The key is random and stands for nothing else, so nobody can guess it, and the person keeps it in words of their own
--- password manager. What names one machine stays behind: the keys of the tailnet's node, since two machines cannot share
--- them, and the cookies of its sites. A WireGuard tunnel comes along, down. So does no leave that the person gave a page to
--- read a site: it is given anew. The marks that say which files agents wrote do come along ([`cmd.cosmic.tabos.main`]).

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
--- The most that is unpacked, and the bytes that are copied at a time.
local MOST <const>, PIECE <const> = 1 << 30, 1 << 20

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

--- Gives the database `into` what of `keys.db` and `home.db` in the directory `from` comes along.
local function copied(into: Sqlite.Handle, from: string): (true) | (nil, Failure)
  for _, name in ipairs({ "keys", "home" }) do
    local ok, why = into:run("ATTACH DATABASE ?1 AS " .. name, { from .. "/" .. name .. ".db" })
    if ok == nil then return nil, why end
  end
  return into:exec("BEGIN; CREATE TABLE keep AS SELECT name, value FROM keys.keep WHERE " .. COMES .. "; " ..
      "CREATE TABLE file AS SELECT path, type, body, at, mode FROM home.file; COMMIT")
end

--- All that the store in the directory `from` keeps and that comes along, sealed under `key`. It works in the directory `work`.
function Carry.sealed(from: string, work: string, key: string): (string) | (nil, Failure)
  local cipher_key, bad = read_key(key)
  if cipher_key == nil then return nil, bad end
  local path = work .. "/state.db"
  local _ <close> = Defer.new(function() local _, _ = Fs.remove(path) end)
  do
    local db_opened, why = Sqlite.open(path, { writable = true, mode = 0x180 })
    if db_opened == nil then return nil, why end
    local db <close> = db_opened
    local ok, why2 = copied(db, from)
    if ok == nil then return nil, why2 end
  end
  local whole, why = Fs.read(path)
  if whole == nil then return nil, why end
  local packed, why2 = Compress.encode("zstd", whole)
  if packed == nil then return nil, why2 end
  local nonce, why3 = Rand.entropy(Cipher.extended_nonce_length)
  if nonce == nil then return nil, why3 end
  return MAGIC .. nonce .. Cipher.seal("xchacha20-poly1305", cipher_key, nonce, packed, MAGIC)
end

--- Puts the rows of the table `name` of the database at `path` in that of `db`, all or none.
local function taken(db: Sqlite.Handle, path: string, name: string, columns: string): (true) | (nil, Failure)
  local ok, why = db:run("ATTACH DATABASE ?1 AS state", { path })
  if ok == nil then return nil, why end
  local done, why2 = db:exec("INSERT OR REPLACE INTO main." .. name .. " (" .. columns .. ") SELECT " .. columns .. " FROM state." .. name)
  local _, _ = db:exec("DETACH DATABASE state")
  if done == nil then return nil, why2 end
  return true
end

--- Opens `sealed` with `key` in the store in the directory `to`, which holds nothing of the person's yet: all of it, or none.
function Carry.open(sealed: string, key: string, to: string, work: string): (true) | (nil, Failure)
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
  local whole, why = Compress.decode("zstd", packed, { max_bytes = MOST })
  if whole == nil then return nil, why end
  local path = work .. "/state.db"
  local _ <close> = Defer.new(function() local _, _ = Fs.remove(path) end)
  local wrote, why2 = Fs.write(path, whole, 0x180)
  if wrote == nil then return nil, why2 end
  local keys, files = Home.open(to)
  if keys == nil then return nil, files end
  -- One of the two could be written and the other not, so the keys, by which a store is no longer empty, are last.
  local ok, why3 = taken(files.db, path, "file", "path, type, body, at, mode")
  if ok ~= nil then ok, why3 = taken(keys.db, path, "keep", "name, value") end
  if ok == nil then return nil, why3 end
  -- It joins its tailnet as a machine of its own, once the person asks for that.
  return keys:write("tab.down", "yes")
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
