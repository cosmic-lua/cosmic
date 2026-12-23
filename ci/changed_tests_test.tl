--- [`ci.changed_tests`] over a projection of a few modules.
local ChangedTests = require("ci.changed_tests")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")

--- A projection at `path`: a module, the tests of two, and a fixture's test.
local function projection(path: string): Sqlite.Handle
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE modules (path TEXT, file TEXT, kind TEXT); INSERT INTO modules VALUES " ..
      "('lib.low', 'lib/low.tl', 'module'), ('lib.low_test', 'lib/low_test.tl', 'test'), " ..
      "('lib.high_test', 'lib/high_test.tl', 'test'), ('ci.fixtures.f_test', 'ci/fixtures/f_test.tl', 'test')"))
  return db
end

--- The test modules run again are the changed paths that are tests of the tree: no module, no fixture's test, nothing
--- that is no longer there or was never a module, whatever its name holds.
local function test_the_changed_test_modules_are_the_trees(tmp: string)
  local db = projection(tmp .. "/cosmic.db")
  local chosen = ChangedTests.modules(db, "lib/low_test.tl\nlib/low.tl\nci/fixtures/f_test.tl\ngone_test.tl\n" ..
      "a\"b\\c_test.tl\nlib/high_test.tl\n")
  assert(table.concat(chosen.files, " ") == "lib/high_test.tl lib/low_test.tl" and chosen.left_out == 0,
    table.concat(chosen.files, " "))
  chosen = ChangedTests.modules(db, "")
  assert(#chosen.files == 0 and chosen.left_out == 0)
  assert(db:close())
end

--- A change to more test modules than the job has time for runs the first 30 and counts the rest.
local function test_a_change_to_many_tests_runs_some(tmp: string)
  local db = projection(tmp .. "/cosmic.db")
  local listed: mut {string} = {}
  for at = 1, 33 do
    listed[at] = ("many/m%02d_test.tl"):format(at)
    assert(db:run("INSERT INTO modules VALUES (?1, ?1, 'test')", { { text = listed[at] } }))
  end
  local chosen = ChangedTests.modules(db, table.concat(listed, "\n") .. "\n")
  assert(#chosen.files == 30 and chosen.left_out == 3 and chosen.files[30] == "many/m30_test.tl",
    String.counted(#chosen.files, "file"))
  assert(db:close())
end
