--- What the working database holds that a build is made from, as one digest: the part of the key of a last good run
--- ([`internal.build.run_stamp`]) that a write takes while its transaction is open ([`internal.build.writer`]'s
--- `write_result`). Taken after it, the rows could be those another run staged since.

local type work_schema = require("internal.build.work_schema")
local type Database = work_schema.Database
local Stamp = require("internal.build.stamp")

local record run_inputs
  --- The digest of the rows of `db` that a stage, a boot or a refresh wrote and a build reads, and of the `derived`
  --- and the `plan` a build leaves. Nil where `db` cannot say.
  digest: function(db: Database): string?
end

--- Each row by path or name and digest. The `inputs` a build reads are a view of `files` and `derived`, whose rows stand
--- for its own: to read it works out the kind of every file. The `meta` of `db` is left out: the identities a write
--- keeps there are the running binary's, which the key holds as the binary carries them, and a build writes them after
--- the stage.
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
