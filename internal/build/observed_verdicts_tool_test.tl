--- End to end: a test that runs the program stands, where its key misses, on the pass it reached when the program's
--- modules it read were as they are now ([`internal.build.test_key`]'s `observed_lookup`), and its verdict is kept
--- under its key; and so does one of a checkout with no record of its own, as each of CI's is, on the pass and the
--- reads the shared verdicts hold. COSMIC_TEST_OBSERVED=0 runs it, as a failure under its key, a module it read that
--- moved, and a read of the program's own file (every module) do.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local support = require("internal.build.test_support_fixture")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- Runs `sql` on the database at `path`.
local function edit(path: string, sql: string)
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec(sql))
  assert(db:close())
end

--- A project of its own, whose tests run the program and share verdicts at `cache`, run in `env`.
local class Project
  root: string
  cache: string
  env: mut {string:string}

  --- What a run of the project's tests prints; `name` names the file it is kept in.
  function run(self, name: string): string
    local output = self.root .. "/../" .. name .. ".out"
    local fd = assert(Fs.open_write(output)):release()
    local start = Test.cosmic({ "test", "--jobs", "1", "reads_test.tl" },
      { timeout_ns = Child.FOREVER, cwd = self.root, env = self.env, stdout = fd, stderr = fd })
    local result = assert(Child.run(start.argv, start.options))
    assert(Fs.close(fd))
    local text = assert(Fs.read(output))
    assert(result.ok, text)
    return text
  end
end

--- Runs `sql` on the run records of `project`, and drops the verdicts it shares across checkouts, so that no verdict
--- under a test's key is left but those `sql` leaves.
local function change(project: Project, sql: string)
  edit(support.build_dir(project.root) .. "/build.db", sql)
  for _, suffix in ipairs({ "", "-wal", "-shm" }) do
    local _, _ = Fs.remove(project.cache .. suffix)
  end
end

--- What `reads_test.tl` of a project holds: a test that starts the program, and one that reads the program's file.
local reads_source <const> = [[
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
]]

--- The project in `tmp` whose `reads_test.tl` is `source`. Each test below makes its own and starts the program a few
--- times: all the runs in one test took more than its 30 s on a loaded runner.
local function project_in(tmp: string, source: string): Project
  tmp = assert(Fs.absolute(tmp))
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/reads_test.tl", source))
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_SANDBOX"] = nil
  env["COSMIC_TEST_ALL"] = nil
  local cache = tmp .. "/cache/verdicts.db"
  env["COSMIC_VERDICT_CACHE"] = cache
  env["GITHUB_ACTIONS"] = nil
  env["COSMIC_TEST_OBSERVED"] = "1"
  return { root = root, cache = cache, env = env }
end

local function test_a_test_stands_on_the_modules_it_read(tmp: string)
  local project = project_in(tmp, reads_source)
  local first = project:run("first")
  assert(first:find("2 ran, 0 stood", 1, true), first)
  -- Its key misses, as it would were a module it did not read edited.
  change(project, "DELETE FROM verdicts")
  local second = project:run("second")
  assert(second:find("1 ran, 1 stood", 1, true), second)
  assert(second:find("observed reads: 1 of 2 tests of the program stood", 1, true), second)
  assert(second:find("1 read every module: the worker: it opened the program's file (1)", 1, true), second)
  -- Kept under its key: a third run stands on that, as it would on any verdict.
  local third = project:run("third")
  assert(third:find("0 ran, 2 stood", 1, true) and not third:find("observed reads:", 1, true), third)
  -- A run a test started takes no account of what its tests read, unless it is asked to.
  project.env["COSMIC_TEST_OBSERVED"] = nil
  change(project, "DELETE FROM verdicts")
  local unasked = project:run("unasked")
  assert(unasked:find("2 ran, 0 stood", 1, true) and not unasked:find("observed reads:", 1, true), unasked)
  project.env["COSMIC_TEST_OBSERVED"] = "1"
  -- A failure kept under its key is never stood over.
  change(project, "UPDATE verdicts SET passed = 0")
  local failed = project:run("failed")
  assert(failed:find("2 ran, 0 stood", 1, true), failed)
end

local function test_a_test_runs_where_told_to_or_where_a_module_it_read_moved(tmp: string)
  local project = project_in(tmp, reads_source)
  local first = project:run("first")
  assert(first:find("2 ran, 0 stood", 1, true), first)
  change(project, "DELETE FROM verdicts")
  project.env["COSMIC_TEST_OBSERVED"] = "0"
  local off = project:run("off")
  assert(off:find("2 ran, 0 stood", 1, true), off)
  assert(off:find("observed reads: 1 of 2 tests of the program would have stood", 1, true), off)
  project.env["COSMIC_TEST_OBSERVED"] = "1"
  -- A module it read that moved: the digest of those it read is not what it was.
  change(project, "DELETE FROM verdicts; UPDATE observed_verdicts SET digest = 'moved'")
  local moved = project:run("moved")
  assert(moved:find("2 ran, 0 stood", 1, true), moved)
end

local function test_a_test_stands_on_what_another_checkout_read(tmp: string)
  local project = project_in(tmp, reads_source)
  local first = project:run("first")
  assert(first:find("2 ran, 0 stood", 1, true), first)
  -- A checkout with no record of its own, and a program that is another but for the modules the test read: the shared
  -- verdicts hold its pass under another key alone, and what it read then.
  local forgotten = "DELETE FROM verdicts; DELETE FROM observed_verdicts"
  local other_key = "UPDATE declared_v1 SET key = 'was ' || key; UPDATE observed_v1 SET verdict = 'was ' || verdict"
  edit(support.build_dir(project.root) .. "/build.db", forgotten)
  edit(project.cache, other_key)
  local shared = project:run("shared")
  assert(shared:find("1 ran, 1 stood", 1, true), shared)
  assert(shared:find("observed reads: 1 of 2 tests of the program stood", 1, true), shared)
  -- And hold it under this key from there on, so the next such checkout looks no reads up.
  edit(support.build_dir(project.root) .. "/build.db", forgotten)
  local again = project:run("again")
  assert(again:find("0 ran, 2 stood", 1, true) and not again:find("observed reads:", 1, true), again)
  -- Not where a module it read moved, which that run then keeps.
  edit(support.build_dir(project.root) .. "/build.db", forgotten)
  edit(project.cache, other_key .. "; UPDATE observed_v1 SET digest = 'moved'")
  local other = project:run("other")
  assert(other:find("2 ran, 0 stood", 1, true), other)
end

--- A host cache may hold what another test's processes read to fill it.
local function test_a_test_that_declares_a_host_cache_stands_on_no_reads(tmp: string)
  local source = reads_source:gsub('letters = "rx" }', 'letters = "rx" }, { path = "/cache/bootstrap", letters = "rwxc" }')
    :gsub("local function test_reads_the_program_file.*", ""):gsub('local Fs = [^\n]*\nlocal Proc = [^\n]*\n', "")
  local project = project_in(tmp, source)
  local cached = project:run("cached")
  assert(cached:find("1 ran, 0 stood", 1, true), cached)
  change(project, "DELETE FROM verdicts")
  local cached_again = project:run("cached again")
  assert(cached_again:find("1 ran, 0 stood", 1, true), cached_again)
end
