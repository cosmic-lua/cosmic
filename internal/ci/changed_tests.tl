-- Selects extra tests for a pull request beyond the native suite, so failures that would otherwise appear only on a
-- train or on macOS are caught in the pull request itself (internal/ci/orchestration.tl):
--
-- - Test modules the pull request changed ([`ChangedTests.modules`]). The `check` job runs them with type checking
--   (`cosmic test --check-types`, `changed-types`) and again unsandboxed, as macOS runs them (`changed-unsandboxed`).
-- - Test modules that require the checked core if the pull request changed a module they `require`
--   ([`ChangedTests.checked`]). The `product` job runs them on the checked core (`changed-core`); the native suite
--   marks them n/a. A test that reaches a changed file only by running the built tool or reading it as a file is not
--   found this way, and runs first on a train.
--
-- Both sets come from the tree projection in `cosmic.db` (in the job's build directory) and the paths listed by
-- `changed-paths`. They are a cheap subset of what a train runs and do not replace it.
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local TrainSuites = require("internal.ci.train_suites")

local record ChangedTests
  --- The test modules selected to run for a change.
  record Chosen
    files: {string}
    --- Number of changed test modules left out past the maximum.
    left_out: integer
  end
end

--- Maximum number of changed test modules to rerun. More slow tests than this would exceed the per-run limit
--- (internal/ci/orchestration.tl) and fail a large change, such as a rename across every test, for its size alone.
local MOST <const> = 30

--- Returns the paths in `listed`, one per line.
local function lines_of(listed: string): {string}
  local paths: mut {string} = {}
  for path in listed:gmatch("[^\n]+") do
    paths[#paths + 1] = path
  end
  return paths
end

--- Returns up to [`MOST`] test modules in `db` whose paths appear in `listed` (one per line), ordered by file name.
--- Tests under `internal/ci/fixtures/` are excluded; they run only under the CI driver.
function ChangedTests.modules(db: Sqlite.Handle, listed: string): ChangedTests.Chosen
  local rows = assert(db:rows("SELECT file FROM modules WHERE kind = 'test' AND file NOT LIKE 'internal/ci/fixtures/%' " ..
      "AND file IN (SELECT value FROM json_each(?1)) ORDER BY file", { { text = Json.encode(lines_of(listed)) } }))
  local files: mut {string} = {}
  for _, row in ipairs(rows) do
    if #files < MOST then files[#files + 1] = row:text(1) end
  end
  return { files = files, left_out = #rows - #files }
end

--- Returns true if `source` declares that it requires the checked core in a [`Test.policy`] call at the start of a
--- line.
local function requires_checked(source: string): boolean
  for policy in ("\n" .. source):gmatch("\nTest%.policy%s*%(?%s*(%b{})") do
    for names in policy:gmatch("requires%s*=%s*(%b{})") do
      if names:find('"checked"', 1, true) ~= nil then return true end
    end
  end
  return false
end

--- Returns the files of test modules in `db` that require the checked core and transitively require any module in
--- `listed`. If `listed` includes a file the core is built from, returns all test modules that require the checked
--- core.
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
