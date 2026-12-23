--- Which tests a pull request's `check` job runs besides the native suite's,
--- so that what else only a train runs, or macOS alone, fails in the pull request at fault
--- (ci/orchestration.tl's `changed-types` and `changed-unsandboxed`):
--- the test modules it changed, on a checked run (`cosmic test --check-types`)
--- and once more unsandboxed, as macOS runs them. They are read from the
--- projection of the tree the job booted (`cosmic.db` of its build directory)
--- and the paths `changed-paths` listed. They are a share of what a train runs,
--- chosen to be cheap, and pass for none of it.
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")

local record ChangedTests
  --- The test modules a change is run on.
  record Chosen
    files: {string}
    --- How many more it changed, past the most that are run.
    left_out: integer
  end
end

--- How many changed test modules are run again. More of the slow ones than this
--- would not end within the bound on each run (ci/orchestration.tl), which
--- would fail a change, such as a new name in every test, for its size alone.
local MOST <const> = 30

--- The paths a list names, one a line.
local function lines_of(listed: string): {string}
  local paths: mut {string} = {}
  for path in listed:gmatch("[^\n]+") do
    paths[#paths + 1] = path
  end
  return paths
end

--- The files `listed` names, one a line, that are test modules of the tree
--- projected in `db` by name, at most [`MOST`]. A test under `ci/fixtures/` is
--- none: it runs under the CI driver alone.
function ChangedTests.modules(db: Sqlite.Handle, listed: string): ChangedTests.Chosen
  local rows = assert(db:rows("SELECT file FROM modules WHERE kind = 'test' AND file NOT LIKE 'ci/fixtures/%' " ..
      "AND file IN (SELECT value FROM json_each(?1)) ORDER BY file", { { text = Json.encode(lines_of(listed)) } }))
  local files: mut {string} = {}
  for _, row in ipairs(rows) do
    if #files < MOST then files[#files + 1] = row:text(1) end
  end
  return { files = files, left_out = #rows - #files }
end

return ChangedTests
