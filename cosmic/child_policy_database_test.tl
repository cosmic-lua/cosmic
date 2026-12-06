--- A program sealed by [`Store.seal`] boots: started on the core directly
--- (`core --database <path>`), which needs no sandbox. The sealed set holds a
--- fixture module of the test's, as the program's main. The same program
--- started by [`Child.start`] under a policy whose `database` it is, which
--- needs a sandbox, is in cosmic/child_policy_database_sandboxed_test.tl.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local fixture = require("build.child_policy_database_fixture")

--- [`Store.seal`] reads the rows of every module it carries through
--- [`Store.databases()`], which a worker without the store is not given
--- (the grant of o/cosmic.db). The core is started past its launcher
--- (the grant of o/bin).
-- The `core_path() == nil` returns wait on a `relaunch` name: see the TODO in
-- cosmic/child_policy_database_sandboxed_test.tl.
Test.policy{
  profiles = { "cosmic" },
  grants = {
    { path = "o/bin", letters = "rx" },
    { path = "o/cosmic.db", letters = "r" },
  },
}

--- The core, started on the sealed file by hand, runs the main it names
--- and holds the sealed modules alone: a module the set leaves out is not
--- found, though this tree has it.
local function test_a_sealed_database_started_on_the_core_runs_its_main(tmp: string)
  local core = fixture.core_path()
  if core == nil then
    Test.skip("there is no core of this program to give a database")
    return
  end
  local path = tmp .. "/sealed.db"
  local names = fixture.seal(tmp, path)
  for _, name in ipairs(names) do
    assert(name ~= "cosmic.archive", "the fixture's set must leave cosmic.archive out")
  end
  local env = Test.environment()
  env.COSMIC_PORTABLE_STARTUP_TEST_READY = nil -- checked: map_field
  env.COSMIC_PORTABLE_STARTUP_TEST_GO = nil -- checked: map_field
  local r = assert(Child.run({ core, "--database", path, "/nowhere" }, { env = env,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(r.ok, "exit " .. tostring(r.code) .. ": " .. tostring(r.stderr))
  local out = fixture.fields(assert(r.stdout))
  assert(out.main == "fixture.main", tostring(out.main)) -- checked: map_field*2
  assert(out.context == "database-v1", tostring(out.context)) -- checked: map_field*2
  assert(out.databases == "1", tostring(out.databases)) -- checked: map_field*2
  assert(out.outside == "false", "a module outside the sealed set loaded") -- checked: map_field
end

--- A database sealed by another core is refused by this one, naming the
--- digest: what `seal` records is the core's own.
local function test_a_database_sealed_for_another_core_does_not_start(tmp: string)
  local core = fixture.core_path()
  if core == nil then
    Test.skip("there is no core of this program to give a database")
    return
  end
  local path = tmp .. "/sealed.db"
  fixture.seal(tmp, path)
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:run("UPDATE meta SET value = ?1 WHERE key = 'core_sha256'",
    { { text = string.rep("0", 64) } }))
  assert(db:close())
  local env = Test.environment()
  env.COSMIC_PORTABLE_STARTUP_TEST_READY = nil -- checked: map_field
  env.COSMIC_PORTABLE_STARTUP_TEST_GO = nil -- checked: map_field
  local r = assert(Child.run({ core, "--database", path }, { env = env,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(not r.ok and tostring(r.stderr):find("core_sha256", 1, true) ~= nil, tostring(r.stderr))
end

--- The core started on `path` with `slot` of the child naming `held`, the
--- descriptor that a parent opened on the database and handed on.
local function run_handed(core: string, path: string, held: integer, named: string): Child.Result
  local env: mut {string:string} = {}
  for name, value in pairs(Test.environment()) do
    if name ~= "COSMIC_PORTABLE_STARTUP_TEST_READY" and name ~= "COSMIC_PORTABLE_STARTUP_TEST_GO" then
      env[name] = value
    end
  end
  env["COSMIC_PORTABLE_DATABASE_FD"] = named
  return assert(Child.run({ core, "--database", path, "/nowhere" }, { env = env, fds = { [200] = held },
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
end

--- A parent that opened and checked the database hands the descriptor, and
--- the core reads that file: it starts on it as on the path. Another file
--- at the path, even with the same bytes, is not the one handed, and
--- refused, so a path swapped after the parent's check reaches nothing.
local function test_a_database_handed_as_a_descriptor_is_the_one_the_core_reads(tmp: string)
  local core = fixture.core_path()
  if core == nil then
    Test.skip("there is no core of this program to give a database")
    return
  end
  local path = tmp .. "/sealed.db"
  fixture.seal(tmp, path)
  local held = assert(sys.open(path, sys.O_RDONLY))
  local same = run_handed(core, path, held, "200")
  assert(same.ok, "exit " .. tostring(same.code) .. ": " .. tostring(same.stderr))
  assert(tostring(same.stdout):find("fixture.main", 1, true) ~= nil, tostring(same.stdout))
  -- The same bytes in another file, made as the path now names.
  local bytes = assert(Fs.read(path))
  assert(Fs.write(tmp .. "/swap.db", bytes))
  assert(Fs.rename(tmp .. "/swap.db", path))
  local swapped = run_handed(core, path, held, "200")
  assert(not swapped.ok and tostring(swapped.stderr):find("changed while it was being opened", 1, true) ~= nil,
    tostring(swapped.stderr))
  assert(sys.close(held))
end

--- A descriptor field that is not a descriptor number refuses the start.
local function test_a_malformed_database_descriptor_field_refuses_the_start(tmp: string)
  local core = fixture.core_path()
  if core == nil then
    Test.skip("there is no core of this program to give a database")
    return
  end
  local path = tmp .. "/sealed.db"
  fixture.seal(tmp, path)
  local held = assert(sys.open(path, sys.O_RDONLY))
  for _, named in ipairs({ "x", "2", "-1", "" }) do
    local r = run_handed(core, path, held, named)
    assert(not r.ok and tostring(r.stderr):find("database descriptor field is invalid", 1, true) ~= nil,
      named .. ": " .. tostring(r.stderr))
  end
  assert(sys.close(held))
end

--- A core started on a database relaunches itself handing on the
--- descriptor it reads the database through, and the variable that
--- names it: the relaunch reads the file this core checked and never
--- opens the path again, so a path swapped since, even for a file of the
--- same bytes, is refused.
local function test_a_database_cores_relaunch_hands_on_its_database_descriptor(tmp: string)
  local core = fixture.core_path()
  if core == nil then
    Test.skip("there is no core of this program to give a database")
    return
  end
  local path = tmp .. "/sealed.db"
  fixture.seal(tmp, path)
  local swap = tmp .. "/swap.db"
  assert(Fs.write(swap, assert(Fs.read(path))))
  local env = Test.environment()
  env["COSMIC_PORTABLE_STARTUP_TEST_READY"] = nil
  env["COSMIC_PORTABLE_STARTUP_TEST_GO"] = nil
  local r = assert(Child.run({ core, "--database", path, "x", "swap", swap }, { env = env,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(r.ok, "exit " .. tostring(r.code) .. ": " .. tostring(r.stderr))
  local out = fixture.fields(assert(r.stdout))
  assert(out["relaunch_env"] == "253", tostring(r.stdout))
  assert(out["relaunch_fd"] == "true", tostring(r.stdout))
  assert(out["again_code"] ~= "0", tostring(r.stdout))
  assert(tostring(out["again_stderr"]):find("changed while it was being opened", 1, true) ~= nil,
    tostring(r.stdout))
end

--- The descriptor a core is handed its database as, and the variable that
--- names it, reach none of its own children but a relaunch: the core
--- holds the descriptor close-on-exec, and its start clears the variable.
local function test_a_handed_database_descriptor_reaches_no_child_of_the_core(tmp: string)
  local core = fixture.core_path()
  if core == nil then
    Test.skip("there is no core of this program to give a database")
    return
  end
  local path = tmp .. "/sealed.db"
  fixture.seal(tmp, path)
  local held = assert(sys.open(path, sys.O_RDONLY))
  local env: mut {string:string} = {}
  for name, value in pairs(Test.environment()) do
    if name ~= "COSMIC_PORTABLE_STARTUP_TEST_READY" and name ~= "COSMIC_PORTABLE_STARTUP_TEST_GO" then
      env[name] = value
    end
  end
  env["COSMIC_PORTABLE_DATABASE_FD"] = "200"
  local r = assert(Child.run({ core, "--database", path, "x", "kids", "200" }, { env = env, fds = { [200] = held },
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(sys.close(held))
  assert(r.ok, "exit " .. tostring(r.code) .. ": " .. tostring(r.stderr))
  local out = fixture.fields(assert(r.stdout))
  assert(out["own_env"] == "none", tostring(r.stdout))
  assert(out["kid_env"] == "none", tostring(r.stdout))
  assert(out["kid_fd"] == "closed", tostring(r.stdout))
end
