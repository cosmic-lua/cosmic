--- A program sealed by [`Store.seal`], started by [`Child.start`] under a
--- policy whose `database` it is on macOS, where Seatbelt holds the child:
--- the profile grants the core `rx` and the database `r` and nothing of this
--- program's own file. The sealed set holds a fixture module of the test's
--- as the program's main. macOS alone has Seatbelt, so every test calls
--- [`Test.skip`] on any other host (cosmic/child_policy_database_sandboxed_test.tl
--- is Linux's).

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local fixture = require("internal.build.child_policy_database_fixture")
local SeatbeltFixture = require("internal.build.seatbelt_fixture")

--- [`Store.seal`] reads the rows of every module it carries through
--- [`Store.databases()`], which a worker without the store is not given
--- (the grant of o/cosmic.db); the core is started past its launcher (the
--- grant of o/bin). The system's own paths are what the child's core and
--- loader are read and run from.
Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" } },
  env = { "TMPDIR" },
}

--- The sealed program under `policy`, which names the database: what it
--- printed, as its fields; the program is told this program's own file.
local function ran_sealed(path: string, extra?: {string}): Child.Result
  local executable = assert(Proc.executable())
  local argv: mut {string} = { executable, executable }
  for _, word in ipairs(extra or {}) do
    argv[#argv + 1] = word
  end
  local result, why = Child.run(argv, { policy = { grants = { { profile = "system" } }, setup = { database = { path = path } } },
    stdout = "capture", stderr = "capture", stdin = "null", timeout_ns = Clock.seconds(60) })
  assert(result, why)
  if not result.ok then
    assert(false, "code " .. tostring(result.code) .. ", signal " .. tostring(result.signal) ..
        ", stdout " .. string.format("%q", result.stdout or "") ..
        ", stderr " .. string.format("%q", result.stderr or "") .. SeatbeltFixture.denials())
  end
  return result
end

--- The child is the core on the sealed file: it runs the main the database
--- names, finds the modules sealed in it (the main itself, and what it
--- requires), none outside the set, and cannot read this program's own file.
local function test_a_sealed_database_runs_its_main_and_requires_its_modules(tmp: string)
  SeatbeltFixture.macos_only()
  local path = tmp .. "/sealed.db"
  fixture.seal(tmp, path)
  local out = fixture.fields(assert(ran_sealed(path).stdout))
  assert(out.main == "fixture.main", tostring(out.main)) -- checked: map_field*2
  assert(out.context == "database-v1", tostring(out.context)) -- checked: map_field*2
  assert(out.databases == "1", tostring(out.databases)) -- checked: map_field*2
  assert(out.outside == "false", "a module outside the sealed set loaded") -- checked: map_field
  assert(out.own_file == "false", "this program's own file was read") -- checked: map_field
  local core = assert(sys.realpath(Array.at(Test.relaunch().argv, 1)))
  assert(out.relaunch == core .. "|--database|" .. assert(sys.realpath(path)), tostring(out.relaunch)) -- checked: map_field*2
end

--- The database is granted to read, and no more: the core opens it read-only
--- and immutable, so it needs no `-wal`, `-shm` or lock, and no file beside it.
local function test_the_child_may_read_the_database_and_write_nothing_beside_it(tmp: string)
  SeatbeltFixture.macos_only()
  local path = tmp .. "/sealed.db"
  fixture.seal(tmp, path)
  local before = assert(Fs.list(tmp))
  table.sort(before) -- checked: overload_none
  ran_sealed(path)
  local after = assert(Fs.list(tmp))
  table.sort(after) -- checked: overload_none
  assert(table.concat(after, "\n") == table.concat(before, "\n"),
    "the child left files beside the database: " .. table.concat(after, " "))
end

--- A database that is not there fails the start, naming it.
local function test_a_database_that_is_not_there_fails_the_start(tmp: string)
  SeatbeltFixture.macos_only()
  local executable = assert(Proc.executable())
  local result, why = Child.run({ executable, executable }, { timeout_ns = Child.FOREVER, policy = { grants = { { profile = "system" } },
    setup = { database = { path = tmp .. "/absent.db" } } }, stdout = "capture", stderr = "capture" })
  assert(result == nil and why.message:find("absent.db", 1, true) ~= nil, tostring(why))
end

--- The child may not write the database it runs on, by open or beside it:
--- the grant is `r` alone, so a write of it, of a file beside it and a new
--- file there are each refused, EPERM.
local function test_the_child_cannot_write_the_database_or_a_file_beside_it(tmp: string)
  SeatbeltFixture.macos_only()
  local path = tmp .. "/sealed.db"
  fixture.seal(tmp, path)
  local beside = tmp .. "/beside"
  assert(Fs.write(beside, "beside"))
  local out = fixture.fields(assert(ran_sealed(path, { "plain", tmp, beside }).stdout))
  local refused = tostring(sys.EPERM)
  assert(out.db_write == refused, "the database opened for writing: " .. tostring(out.db_write)) -- checked: map_field*2
  assert(out.core_write == refused, "the core opened for writing: " .. tostring(out.core_write)) -- checked: map_field*2
  assert(out.beside_write == refused, "a file beside it opened for writing: " .. tostring(out.beside_write)) -- checked: map_field*2
  assert(out.beside_create == refused, "a file beside it was made: " .. tostring(out.beside_create)) -- checked: map_field*2
  assert(assert(Fs.read(beside)) == "beside" and sys.stat(beside .. ".new") == nil)
end
