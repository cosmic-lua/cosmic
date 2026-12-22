--- What a checked run left in a database. Test support.

local Sqlite = require("cosmic.sqlite")
local build_paths = require("internal.build.paths")

local record checked_run_fixture
end

--- The rows of `type_violations` the last checked run of the project at `root` kept.
function checked_run_fixture.violations(root: string): Sqlite.Rows
  local db = assert(Sqlite.open(assert(build_paths.directory(root)) .. "/build.db"))
  local rows = assert(db:rows(
    "SELECT kind, site, target, declared, actual, count FROM type_violations ORDER BY site"))
  assert(db:close())
  return rows
end

--- Whether a module of the database file at `path` holds `needle` in its bytecode, which the database stores deflated:
--- the file's own bytes show none of it.
function checked_run_fixture.carries(path: string, needle: string): boolean
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows(
    "SELECT count(*) FROM modules WHERE instr(chunk(bytecode), CAST(?1 AS BLOB)) > 0", { { text = needle } }))
  assert(db:close())
  return assert(rows[1]):integer(1) ~= 0
end

return checked_run_fixture
