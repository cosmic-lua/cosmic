--- Digests the working-database rows that a build depends on. This digest is the part of the last-good-run key
--- ([`internal.build.run_stamp`]) that [`internal.build.writer`]'s `write_result` computes while its transaction is
--- open. If taken after the transaction ends, the rows could include changes staged by another run.

local type work_schema = require("internal.build.work_schema")
local type Database = work_schema.Database
local Stamp = require("internal.build.stamp")

local record run_inputs
  --- Returns the digest of the rows in `db` that a stage, boot, or refresh wrote and a build reads, along with the
  --- `derived` and `plan` rows a build leaves. Returns nil if `db` cannot be read.
  digest: function(db: Database): string?
end

--- Hashes each row by path or name and digest. The `inputs` that a build reads are a view of `files` and `derived`,
--- so the rows of those two are hashed instead: reading `inputs` would compute the kind of every file. The `meta`
--- table of `db` is omitted, because the identities a write stores there are the running binary's: the key already
--- holds them as the binary carries them, and a build writes them only after the stage.
local inputs_sql <const> = "SELECT lower(hex(sha256(" ..
  Stamp.joined("path || ' ' || sha256", "files", "path") .. " || char(10) || " ..
  Stamp.joined("path || ' ' || kind || ' ' || sha256", "linked", "path") .. " || char(10) || " ..
  Stamp.joined("path || ' ' || sha256", "tool", "path") .. " || char(10) || " ..
  Stamp.joined("name || ' ' || lower(hex(sha256(data)))", "zoneinfo", "name") .. " || char(10) || " ..
  Stamp.joined("name || ' ' || sha256", "web_assets", "name") .. " || char(10) || " ..
  Stamp.joined("file || ' ' || path || ' ' || kind || ' ' || origin || ' ' || source_hash", "derived", "file") ..
  " || char(10) || " ..
  Stamp.joined("path || ' ' || key || ' ' || graph", "plan", "path") .. ")))"

function run_inputs.digest(db: Database): string?
  local row, _ = db:one(inputs_sql)
  if row == nil then return nil end
  return row:text(1)
end

return run_inputs
