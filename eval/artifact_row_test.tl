--- [`artifact_row.tl`] over an artifact made here: a database of `meta` rows between a head and the trailer.
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local ArtifactRow = require("eval.artifact_row")

Test.policy{}

--- An artifact of `version` whose database holds `boot_hash` and, where given, `built_from`.
local function artifact(scratch: string, built_from: string?, version: integer): string
  local db = assert(Sqlite.open(scratch, { writable = true }))
  assert(db:run("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID"))
  assert(db:run("INSERT INTO meta (key, value) VALUES ('boot_hash', 'kept')"))
  if built_from ~= nil then
    assert(db:run("INSERT INTO meta (key, value) VALUES ('built_from', ?1)", { { text = built_from } }))
  end
  assert(db:close())
  local database = assert(Fs.read(scratch))
  assert(Fs.remove(scratch))
  local head = "the launcher and the manifest"
  local digest = if version < 3 then "" else Hash.sha256(head .. database) end
  return head .. database .. digest .. "CosmicT1" .. string.pack(">I4I4I8I8I8I8", version, 48, 3, 4, #head, #database)
end

--- A rewrite sets `built_from` or removes it, keeps the other rows, the head and the trailer's version, and from
--- version 3 on writes the digest of the new bytes. The tool under test can be of either version.
local function test_a_rewrite_sets_or_removes_built_from(tmp: string)
  for _, version in ipairs({ 2, 3 }) do
    local bytes = artifact(tmp .. "/a.db", "/here", version)
    assert(ArtifactRow.meta(bytes, tmp .. "/m.db")["built_from"] == "/here")
    local moved = ArtifactRow.with(bytes, tmp .. "/b.db", "/elsewhere")
    local rows = ArtifactRow.meta(moved, tmp .. "/m.db")
    assert(rows["built_from"] == "/elsewhere" and rows["boot_hash"] == "kept")
    assert(ArtifactRow.apart(moved).version == version and ArtifactRow.apart(moved).head == ArtifactRow.apart(bytes).head)
    assert(version == 2 or moved:sub(-80, -49) == Hash.sha256(moved:sub(1, -81)), "the digest is not of the new bytes")
    if version > 2 then
      local changed = "T" .. bytes:sub(2)
      Test.raises(function() local _ = ArtifactRow.with(changed, tmp .. "/d.db", nil) end, "do not match the digest")
    end
    local none = ArtifactRow.with(bytes, tmp .. "/c.db", nil)
    assert(ArtifactRow.meta(none, tmp .. "/m.db")["built_from"] == nil)
  end
end
