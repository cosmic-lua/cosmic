--- The one row of a tool's database that names the tree it was built from (`built_from`, in `meta`), read and
--- rewritten in an artifact (a portable or a host program). A tool records the root of the checkout a boot or a
--- rebuild built it from; a release is built from no checkout, so it carries none ([`internal.ci.prerelease`]).
--- A release carries the name it is published under instead (`released_as`), which `cosmic --version` prints.
--- This project cannot require internal/build/artifact.tl, so the artifact is read apart at its trailer here.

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

--- The bytes between the database and the trailer: the SHA-256 of all ahead of it, since version 3.
local function digest_length(version: integer): integer
  return if version < 3 then 0 else 32 end
end

--- `bytes`, an artifact, read apart at its trailer. Raises where it is none.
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

--- The `meta` rows of the database `bytes` carries, by key. `scratch` is a path to write it at while it is read.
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

--- `bytes`, an artifact, with the database's `built_from` row set to `built_from`, or removed where that is nil,
--- and everything else as it was. The database is vacuumed, as the writer leaves it, so what two tools built from
--- different paths differ in is that row alone: with the row removed they are the same bytes, however many times
--- either was rewritten.
--- `scratch` is a path to write the database at while it is rewritten. `release`, where given, is set as the
--- `released_as` row, which names the release the bytes are.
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
  -- The header counts the transactions that wrote the file (bytes 24-27, and 92-95 for the version that count is
  -- valid for) and the schema's changes (40-43, which a vacuum is), so a database rewritten twice would differ
  -- from one rewritten once in nothing that is a row. They are set to zero, so what comes out depends on the rows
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
