--- Reads and rewrites the `built_from` row in `meta` of a tool artifact's database (a portable or host program). A
--- tool records the root of the checkout a boot or rebuild built it from. A release is not built from a checkout, so
--- it has no `built_from` row ([`internal.ci.prerelease`]). Instead, a release carries the name it is published under
--- (`released_as`), which `cosmic --version` prints. This project cannot require internal/build/artifact.tl, so this
--- module splits the artifact at its trailer directly.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")

--- An artifact read apart: everything ahead of its database (`head`), the trailer's fields, and the database.
local record Apart
  head: string
  magic: string
  version: integer
  length: integer
  manifest_offset: integer
  manifest_length: integer
  database: string
end

local record ArtifactRow
  type Apart = Apart
end

local trailer_length <const> = 48

--- Returns the byte length of the digest between the database and the trailer. In version 3 and later, this digest is
--- the SHA-256 of all preceding bytes.
local function digest_length(version: integer): integer
  return if version < 3 then 0 else 32 end
end

--- Splits artifact `bytes` at its trailer and returns its parts. Raises if `bytes` is not a valid artifact.
function ArtifactRow.apart(bytes: string): Apart
  local at = #bytes - trailer_length + 1
  local magic = bytes:sub(at, at + 7)
  assert(magic == "CosmicT1" or magic == "CosmicH1", "no artifact trailer")
  local version, length, manifest_offset, manifest_length, database_offset, database_length =
    string.unpack(">I4I4I8I8I8I8", bytes, at + 8)
  assert(length == trailer_length and database_offset + database_length == #bytes - trailer_length - digest_length(version),
    "the artifact trailer's ranges do not fit the file")
  return { head = bytes:sub(1, database_offset), magic = magic, version = version, length = length,
    manifest_offset = manifest_offset, manifest_length = manifest_length,
    database = bytes:sub(database_offset + 1, database_offset + database_length) }
end

--- Returns the `meta` rows of the database in `bytes`, by key. `scratch` is a path to write the database to while
--- reading it.
function ArtifactRow.meta(bytes: string, scratch: string): {string:string}
  assert(Fs.write(scratch, ArtifactRow.apart(bytes).database))
  local db = assert(Sqlite.open(scratch))
  local rows = assert(db:rows("SELECT key, value FROM meta"))
  local out: mut {string:string} = {}
  for _, row in ipairs(rows) do
    out[row:text(1)] = row:as_text(2) or ""
  end
  assert(db:close())
  assert(Fs.remove(scratch))
  return out
end

--- Returns artifact `bytes` with the database's `built_from` row set to `built_from` (or removed if `built_from` is
--- nil) and everything else unchanged. The database is vacuumed as the writer leaves it, so two tools built from
--- different paths differ only in that row. With the row removed they produce the same bytes, no matter how many
--- times either was rewritten. `scratch` is a path to write the database to while rewriting it. If `release` is
--- given, it is stored in the `released_as` row to name the release.
function ArtifactRow.with(bytes: string, scratch: string, built_from: string?, release?: string): string
  local parts = ArtifactRow.apart(bytes)
  -- A digest written over damage would hide it.
  local body = #parts.head + #parts.database
  local closing = digest_length(parts.version)
  assert(closing == 0 or bytes:sub(body + 1, body + closing) == Hash.sha256(bytes:sub(1, body)),
    "the artifact's bytes do not match the digest it carries")
  assert(Fs.write(scratch, parts.database))
  local db = assert(Sqlite.open(scratch, { writable = true }))
  if built_from == nil then
    assert(db:run("DELETE FROM meta WHERE key = 'built_from'"))
  else
    assert(db:run("INSERT OR REPLACE INTO meta (key, value) VALUES ('built_from', ?1)",
      { { text = built_from } }))
  end
  if release ~= nil then
    assert(db:run("INSERT OR REPLACE INTO meta (key, value) VALUES ('released_as', ?1)", { { text = release } }))
  end
  assert(db:run("VACUUM"))
  assert(db:close())
  local database = assert(Fs.read(scratch))
  assert(Fs.remove(scratch))
  -- The header counts file-write transactions (bytes 24-27, and bytes 92-95 for the version that count is valid for)
  -- and schema changes (bytes 40-43, which a vacuum increments). Without zeroing them, a database rewritten twice
  -- would differ from one rewritten once even with identical rows. Zeroing them makes the output depend on the rows
  -- alone.
  local zero = "\0\0\0\0"
  database = database:sub(1, 24) .. zero .. database:sub(29, 40) .. zero .. database:sub(45, 92) .. zero ..
    database:sub(97)
  local trailer = parts.magic .. string.pack(">I4I4I8I8I8I8", parts.version, parts.length,
    parts.manifest_offset, parts.manifest_length, #parts.head, #database)
  local rewritten = parts.head .. database
  return rewritten .. (if closing > 0 then Hash.sha256(rewritten) else "" end) .. trailer
end

return ArtifactRow
