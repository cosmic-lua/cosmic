-- Which tests a pull request runs besides the native suite's, so that what else only a train runs, or macOS
-- alone, fails in the pull request at fault (internal/ci/orchestration.tl):
--
-- - the test modules it changed ([`ChangedTests.modules`]), which its `check`
--   job runs on a checked run (`cosmic test --check-types`, `changed-types`)
--   and once more unsandboxed, as macOS runs them (`changed-unsandboxed`);
-- - the test modules that require the checked core, where it changed a
--   module they `require` ([`ChangedTests.checked`]), which its `product` job
--   runs on that core (`changed-core`): the native suite finds them n/a. One
--   that reaches what changed only by running the built tool, or as a file
--   it reads, is not found so, and a train runs it first.
--
-- Both are read from the projection of the tree the job booted (`cosmic.db`
-- of its build directory) and the paths `changed-paths` listed. They are a
-- share of what a train runs, chosen to be cheap, and pass for none of it.
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local TrainSuites = require("internal.ci.train_suites")

local record ChangedTests
  --- The test modules a change is run on.
  record Chosen
    files: {string}
    --- How many more it changed, past the most that are run.
    left_out: integer
  end
end

--- How many changed test modules are run again. More of the slow ones than this
--- would not end within the bound on each run (internal/ci/orchestration.tl), which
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
--- projected in `db` by name, at most [`MOST`]. A test under `internal/ci/fixtures/` is
--- none: it runs under the CI driver alone.
function ChangedTests.modules(db: Sqlite.Handle, listed: string): ChangedTests.Chosen
  local rows = assert(db:rows("SELECT file FROM modules WHERE kind = 'test' AND file NOT LIKE 'internal/ci/fixtures/%' " ..
      "AND file IN (SELECT value FROM json_each(?1)) ORDER BY file", { { text = Json.encode(lines_of(listed)) } }))
  local files: mut {string} = {}
  for _, row in ipairs(rows) do
    if #files < MOST then files[#files + 1] = row:text(1) end
  end
  return { files = files, left_out = #rows - #files }
end

--- Whether a test module's text says it requires the checked core, in a [`Test.policy`] that starts a line.
local function requires_checked(source: string): boolean
  for policy in ("\n" .. source):gmatch("\nTest%.policy%s*%(?%s*(%b{})") do
    for names in policy:gmatch("requires%s*=%s*(%b{})") do
      if names:find('"checked"', 1, true) ~= nil then return true end
    end
  end
  return false
end

--- The files of the test modules in `db` that require the checked core and load, for
--- however long a chain of requires, a module `listed` names; each such
--- test module where it names a file the core is built from.
function ChangedTests.checked(db: Sqlite.Handle, listed: string): {string}
  local changed = lines_of(listed)
  local core = false
  for _, path in ipairs(changed) do
    if TrainSuites.builds_core(path) then core = true end
  end
  local out: mut {string} = {}
  for _, test in ipairs(assert(db:rows("SELECT path, file, CAST(inflate(source) AS TEXT) FROM modules WHERE kind = 'test' " ..
        "AND file NOT LIKE 'internal/ci/fixtures/%' ORDER BY file"))) do
    if requires_checked(test:text(3)) then
      local reached = core
      if not reached then
        local rows = assert(db:rows("WITH RECURSIVE needs(path, requires) AS (SELECT path, requires FROM imports " ..
            "UNION SELECT path, requires FROM decl_imports), " ..
            "loads(path) AS (SELECT ?1 UNION SELECT needs.requires FROM loads JOIN needs ON needs.path = loads.path) " ..
            "SELECT 1 FROM loads JOIN modules ON modules.path = loads.path " ..
            "WHERE modules.file IN (SELECT value FROM json_each(?2)) LIMIT 1",
          { { text = test:text(1) }, { text = Json.encode(changed) } }))
        reached = #rows > 0
      end
      if reached then out[#out + 1] = test:text(2) end
    end
  end
  return out
end

return ChangedTests
