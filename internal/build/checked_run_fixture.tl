--- Test helpers for inspecting what a checked run writes to a database.

local Sqlite = require("cosmic.sqlite")
local build_paths = require("internal.build.paths")

local record checked_run_fixture
end

--- Returns the `type_violations` rows recorded by the last checked run of the project at `root`.
function checked_run_fixture.violations(root: string): Sqlite.Rows
  local db = assert(Sqlite.open(assert(build_paths.directory(root)) .. "/build.db"))
  local rows = assert(db:rows(
    "SELECT kind, site, target, declared, actual, count FROM type_violations ORDER BY site"))
  assert(db:close())
  return rows
end

--- Returns true if any module in the database file at `path` contains `needle` in its bytecode. The database stores
--- bytecode deflated, so `needle` does not appear in the raw file bytes.
function checked_run_fixture.carries(path: string, needle: string): boolean
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows(
    "SELECT count(*) FROM modules WHERE instr(chunk(bytecode), CAST(?1 AS BLOB)) > 0", { { text = needle } }))
  assert(db:close())
  return assert(rows[1]):integer(1) ~= 0
end

return checked_run_fixture
