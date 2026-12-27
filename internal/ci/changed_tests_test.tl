--- [`internal.ci.changed_tests`] over a projection of a few modules, its columns as internal/build/schema.tl has them: a source is
--- a deflated blob.
local ChangedTests = require("internal.ci.changed_tests")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")

--- A projection at `path`: `lib.low`, which `lib.high` requires, a test of each, one of them needing the checked core,
--- and a fixture's test.
local function projection(path: string): Sqlite.Handle
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE modules (path TEXT, file TEXT, kind TEXT, source BLOB); " ..
      "CREATE TABLE imports (path TEXT, requires TEXT); CREATE TABLE decl_imports (path TEXT, requires TEXT)"))
  local checked = 'Test.policy{ grants = { { path = "a" } }, requires = { "nest", "checked" } }'
  for _, row in ipairs({
      { "lib.low", "lib/low.tl", "module", "" },
      { "lib.typed", "lib/typed.tl", "module", "" },
      { "lib.apart", "lib/apart.tl", "module", "" },
      { "lib.high", "lib/high.tl", "module", "" },
      { "lib.high_checked_test", "lib/high_checked_test.tl", "test", checked },
      { "lib.low_test", "lib/low_test.tl", "test", 'Test.policy { requires = { "nest" } }\nlocal s = \'' .. checked .. "'" },
      { "internal.ci.fixtures.f_test", "internal/ci/fixtures/f_test.tl", "test", checked },
  }) do
    assert(db:run("INSERT INTO modules VALUES (?1, ?2, ?3, deflate(?4))",
      { { text = row[1] }, { text = row[2] }, { text = row[3] }, { text = row[4] } }))
  end
  assert(db:exec("INSERT INTO imports VALUES ('lib.high_checked_test', 'lib.high'), ('lib.high', 'lib.low'), " ..
      "('lib.low', 'lib.high'), ('lib.low_test', 'lib.low'), ('internal.ci.fixtures.f_test', 'lib.low'); " ..
      "INSERT INTO decl_imports VALUES ('lib.high', 'lib.typed')"))
  return db
end

--- The test modules run again are the changed paths that are tests of the tree: no module, no fixture's test, nothing
--- that is no longer there or was never a module, whatever its name holds.
local function test_the_changed_test_modules_are_the_trees(tmp: string)
  local db = projection(tmp .. "/cosmic.db")
  local chosen = ChangedTests.modules(db, "lib/low_test.tl\nlib/low.tl\nci/fixtures/f_test.tl\ngone_test.tl\n" ..
      "a\"b\\c_test.tl\nlib/high_checked_test.tl\n")
  assert(table.concat(chosen.files, " ") == "lib/high_checked_test.tl lib/low_test.tl" and chosen.left_out == 0,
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
    assert(db:run("INSERT INTO modules VALUES (?1, ?1, 'test', deflate(''))", { { text = listed[at] } }))
  end
  local chosen = ChangedTests.modules(db, table.concat(listed, "\n") .. "\n")
  assert(#chosen.files == 30 and chosen.left_out == 3 and chosen.files[30] == "many/m30_test.tl",
    String.counted(#chosen.files, "file"))
  assert(db:close())
end

--- A test that needs the checked core runs where the change is to a module it loads, through any chain of requires, for
--- a type alone too, to itself, or to what the core is built from; one that needs no such core never does.
local function test_the_checked_tests_are_those_the_change_reaches(tmp: string)
  local db = projection(tmp .. "/cosmic.db")
  for _, path in ipairs({ "lib/high.tl", "lib/low.tl", "lib/typed.tl", "lib/high_checked_test.tl", "core/net.c", "patch/lua.tl" }) do
    local files = ChangedTests.checked(db, "doc/a.md\n" .. path .. "\n")
    assert(table.concat(files, " ") == "lib/high_checked_test.tl", path .. ": " .. table.concat(files, " "))
  end
  for _, path in ipairs({ "lib/apart.tl", "lib/low_test.tl", "internal/ci/fixtures/f_test.tl", "core/net_test.tl", "doc/a.md" }) do
    local files = ChangedTests.checked(db, path .. "\n")
    assert(#files == 0, path .. ": " .. table.concat(files, " "))
  end
  assert(db:close())
end
