--- End to end: a test that runs the program stands, where its key misses, on the pass it reached when the program's
--- modules it read were as they are now ([`internal.build.test_key`]'s `observed_lookup`), and its verdict is kept
--- under its key. COSMIC_TEST_OBSERVED=0 runs it, as CI, a failure under its key, a module it read that moved, and
--- a read of the program's own file (every module) do.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local support = require("internal.build.test_support_fixture")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- Runs `sql` on the run records of the project at `root`, and drops the verdicts shared across checkouts kept at
--- `cache`, so that no verdict under a test's key is left but those `sql` leaves.
local function change(root: string, cache: string, sql: string)
  local db = assert(Sqlite.open(support.build_dir(root) .. "/build.db", { writable = true }))
  assert(db:exec(sql))
  assert(db:close())
  for _, suffix in ipairs({ "", "-wal", "-shm" }) do
    local _, _ = Fs.remove(cache .. suffix)
  end
end

local function test_a_test_stands_on_the_modules_it_read(tmp: string)
  tmp = assert(Fs.absolute(tmp))
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/reads_test.tl", [[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
Test.policy { profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }
local function test_starts_the_program()
  local started = Test.cosmic({ "help" },
    { stdout = "capture", stderr = "stdout", timeout_ns = 30000000000 })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end
local function test_reads_the_program_file()
  assert(Fs.read(assert(Proc.executable())))
end
]]))
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_SANDBOX"] = nil
  env["COSMIC_TEST_ALL"] = nil
  local cache = tmp .. "/cache/verdicts.db"
  env["COSMIC_VERDICT_CACHE"] = cache
  env["GITHUB_ACTIONS"] = nil
  local function run(name: string): string
    local output = tmp .. "/" .. name .. ".out"
    local fd = assert(Fs.open_write(output)):release()
    local start = Test.cosmic({ "test", "--jobs", "1", "reads_test.tl" },
      { timeout_ns = Child.FOREVER, cwd = root, env = env, stdout = fd, stderr = fd })
    local result = assert(Child.run(start.argv, start.options))
    assert(Fs.close(fd))
    local text = assert(Fs.read(output))
    assert(result.ok, text)
    return text
  end
  local first = run("first")
  assert(first:find("2 ran, 0 stood", 1, true), first)
  -- Its key misses, as it would were a module it did not read edited.
  change(root, cache, "DELETE FROM verdicts")
  local second = run("second")
  assert(second:find("1 ran, 1 stood", 1, true), second)
  assert(second:find("observed reads: 1 of 2 tests of the program stood", 1, true), second)
  assert(second:find("1 read every module: the worker: it opened the program's file (1)", 1, true), second)
  -- Kept under its key: a third run stands on that, as it would on any verdict.
  local third = run("third")
  assert(third:find("0 ran, 2 stood", 1, true) and not third:find("observed reads:", 1, true), third)
  -- A failure kept under its key is never stood over.
  change(root, cache, "UPDATE verdicts SET passed = 0")
  local failed = run("failed")
  assert(failed:find("2 ran, 0 stood", 1, true), failed)
  change(root, cache, "DELETE FROM verdicts")
  env["COSMIC_TEST_OBSERVED"] = "0"
  local off = run("off")
  assert(off:find("2 ran, 0 stood", 1, true), off)
  assert(off:find("observed reads: 1 of 2 tests of the program would have stood", 1, true), off)
  env["COSMIC_TEST_OBSERVED"] = nil
  change(root, cache, "DELETE FROM verdicts")
  env["GITHUB_ACTIONS"] = "true"
  local ci = run("ci")
  assert(ci:find("2 ran, 0 stood", 1, true), ci)
  assert(ci:find("observed reads: 1 of 2 tests of the program would have stood", 1, true), ci)
  env["GITHUB_ACTIONS"] = nil
  -- A module it read that moved: the digest of those it read is not what it was.
  change(root, cache, "DELETE FROM verdicts; UPDATE observed_verdicts SET digest = 'moved'")
  local moved = run("moved")
  assert(moved:find("2 ran, 0 stood", 1, true), moved)
end
