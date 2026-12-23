--- Benches of cosmic's own tooling, each a run of this program as a child, timed to its exit on a warm cache, in a
--- small project of the bench's own: `cosmic check` of one file never built, `test` of one module and `test --check-types` of it;
--- and in a project of a program, its modules and their tests, `fix` of one built file, the lookups, `build --host`, the program it writes, and
--- `test` where every test runs and where an edit reruns one. Each measures the tool's fixed cost, not the cost of a
--- large tree. Each run is unsandboxed (COSMIC_TEST_SANDBOX=0), so it means the same on every host. How long the tool
--- itself takes to start is timed in cosmic/proc_tool_test.tl, and what a portable program costs in
--- internal/build/portable_cost_tool_test.tl.
---
--- The tests hold what the builds of that project read and compile, by the counts the build history keeps, which no
--- timing shows: nothing where nothing moved, and only what depends on it for an edit.

local Bench = require("cosmic.bench")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local support = require("internal.build.test_support_fixture")

--- The program itself, which its benches start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- Writes a project of one module and its test file to `dir`/project and returns its path.
local function project(dir: string): string
  local root = dir .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/tally.tl", [[
local record Tally
end

--- The sum of `a` and `b`.
function Tally.add(a: integer, b: integer): integer
  return a + b
end

return Tally
]]))
  assert(Fs.write(root .. "/tally_test.tl", [[
local Tally = require("tally")

local function test_adds()
  assert(Tally.add(1, 1) == 2)
end
]]))
  return root
end

--- Times this program run with `words` in a fresh project, after one warming run.
local function running(b: Bench.B, words: {string})
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_CI_REQUIRE_SANDBOX"] = nil
  local started = Test.cosmic(words, { cwd = project(b.dir), env = env, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(120) })
  local function run()
    local result = assert(Child.run(started.argv, started.options))
    assert(result.ok, table.concat(words, " ") .. ": " .. tostring(result.stdout) .. tostring(result.stderr))
  end
  run()
  b.reset()
  for _ = 1, b.n do
    run()
  end
end

local function bench_fix_check_one_file(b: Bench.B) running(b, { "check", "tally.tl" }) end
local function bench_test_one_module(b: Bench.B) running(b, { "test", "tally_test.tl" }) end
local function bench_check_types_one_module(b: Bench.B)
  running(b, { "test", "--check-types", "tally_test.tl" })
end

--- The modules of [`program_project`], tests and main among them.
local program_modules <const> = 6

--- Writes the leaf module of [`program_project`] at `root`, whose value is `value`.
local function write_leaf(root: string, value: integer)
  assert(Fs.write(root .. "/leaf.tl", "local record Leaf end\n" ..
      "function Leaf.value(): integer return " .. tostring(value) .. " end\nreturn Leaf\n"))
end

--- Writes a project of the program `noop` to `dir`/program and returns its path. `noop` requires `branch`, which
--- requires `leaf`, and `spare`, which requires nothing; `branch` and `spare` have a test each, so an edit of `leaf`
--- reaches one test of the two.
local function program_project(dir: string): string
  local root = dir .. "/program"
  assert(Fs.mkdirs(root .. "/cmd/noop"))
  write_leaf(root, 1)
  assert(Fs.write(root .. "/branch.tl", [[
local Leaf = require("leaf")
local record Branch end
function Branch.value(): integer return Leaf.value() end
return Branch
]]))
  assert(Fs.write(root .. "/spare.tl", [[
local record Spare end
function Spare.value(): integer return 7 end
return Spare
]]))
  assert(Fs.write(root .. "/branch_test.tl", [[
local Branch = require("branch")
local function test_value() assert(Branch.value() > 0) end
]]))
  assert(Fs.write(root .. "/spare_test.tl", [[
local Spare = require("spare")
local function test_value() assert(Spare.value() == 7) end
]]))
  assert(Fs.write(root .. "/cmd/noop/main.tl", [[
local Branch = require("branch")
local Spare = require("spare")
return function(_argv: {string}): integer
  assert(Branch.value() > 0 and Spare.value() == 7)
  return 0
end
]]))
  return root
end

--- Runs this program with `words` in `root` and returns what it said. No cache another checkout shares answers it.
local function ran(root: string, words: {string}): string
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_BUILD_CACHE"] = "0"
  env["COSMIC_VERDICT_CACHE"] = "0"
  local started = Test.cosmic(words, { cwd = root, env = env, stdout = "capture", stderr = "stdout",
    timeout_ns = Clock.seconds(120) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, table.concat(words, " ") .. ": " .. tostring(result.stdout))
  return result.stdout or ""
end

--- Times this program run with `words` in a [`program_project`] built and tested once, and holds that the last run
--- said `wanted`. `add` writes what else the project holds. The project is seconds old, so a build reads its sources
--- again to find them as they were, which costs less than one run differs from the next.
local function working(b: Bench.B, words: {string}, wanted: string, add?: function(root: string))
  local root = program_project(b.dir)
  if add ~= nil then add(root) end
  ran(root, { "test" })
  ran(root, words)
  local said = ""
  b.reset()
  for _ = 1, b.n do
    said = ran(root, words)
  end
  assert(said:find(wanted, 1, true) ~= nil, table.concat(words, " ") .. ": " .. said)
end

--- Writes a module whose comment links to a symbol of the standard library to a [`program_project`] at `root`.
local function write_linked(root: string)
  assert(Fs.write(root .. "/linked.tl", "--- Reads with [`Fs.read`].\nlocal record Linked end\n" ..
      "function Linked.value(): integer return 1 end\nreturn Linked\n"))
end

local function bench_fix_one_built_file(b: Bench.B)
  working(b, { "fix", "leaf.tl" }, "1 Teal file")
end
local function bench_fix_one_file_with_a_link(b: Bench.B)
  working(b, { "fix", "linked.tl" }, "1 Teal file", write_linked)
end
local function bench_docs_one_symbol(b: Bench.B) working(b, { "docs", "Fs.read" }, "Fs.read") end
local function bench_uses_one_symbol(b: Bench.B) working(b, { "uses", "Fs.read" }, ".tl:") end
local function bench_sql_modules_that_require_one(b: Bench.B)
  working(b, { "sql", "SELECT path FROM imports WHERE requires = 'leaf' ORDER BY path" }, "branch")
end
local function bench_sql_symbols_one_module_uses(b: Bench.B)
  working(b, { "sql", "SELECT module, symbol, line FROM uses WHERE from_module = 'branch' " ..
      "ORDER BY module, symbol, line" }, "leaf")
end
local function bench_build_host_program(b: Bench.B)
  working(b, { "build", "--host" }, "/bin/noop")
end
local function bench_test_every_test_runs(b: Bench.B)
  working(b, { "test", "--all" }, "2 ran, 0 stood")
end

--- Each run follows an edit of the leaf to a text no run before it had, so one test runs and one stands. The value is
--- the clock's: every batch has the same path, whose build directory keeps the verdicts of the batches before it.
local function bench_test_after_a_leaf_edit(b: Bench.B)
  local root = program_project(b.dir)
  ran(root, { "test" })
  local said = ""
  b.reset()
  for _ = 1, b.n do
    write_leaf(root, Clock.now_ns())
    said = ran(root, { "test" })
  end
  assert(said:find("1 ran, 1 stood", 1, true) ~= nil, said)
end

--- The start and the exit of a program `cosmic build --host` wrote.
local function bench_host_program_startup(b: Bench.B)
  local root = program_project(b.dir)
  ran(root, { "build", "--host" })
  local program = support.build_dir(root) .. "/bin/noop"
  b.reset()
  for _ = 1, b.n do
    local result = assert(Child.run({ program }, { cwd = root, env = Test.environment(), stdout = "capture",
      stderr = "stdout", timeout_ns = Clock.seconds(60) }))
    assert(result.ok and result.stdout == "", tostring(result.stdout))
  end
end

--- What the build history of the project at `root` holds.
local record History
  --- How many builds it keeps.
  builds: integer
  --- What the last one read, compiled and took as it stood, and its verdict.
  read: integer
  compiled: integer
  cached: integer
  verdict: string
end

local function history(root: string): History
  local db = assert(Sqlite.open(support.build_dir(root) .. "/build.db"))
  local row = assert(db:one("SELECT (SELECT count(*) FROM builds), read, compiled, cached, verdict FROM builds " ..
      "ORDER BY run DESC LIMIT 1"))
  assert(db:close())
  return { builds = row:integer(1), read = row:integer(2), compiled = row:integer(3), cached = row:integer(4),
    verdict = row:text(5) }
end

--- A verb that builds, run in a project nothing moved in, adds one build to the history that read no source and
--- compiled no module; `sql`, which reads what the last build left, and `-e`, which reads nothing of the project, add
--- none. An edit of a leaf's body is then read, and it alone compiled, since its declaration did not move; the test
--- that reaches it runs and the other stands.
local function test_a_build_reads_and_compiles_only_what_moved(tmp: string)
  local root = program_project(tmp)
  -- A source is taken by its times, not read, only once they are two seconds old, so this waits for that. The clock
  -- is read after the last write, whose times are no later.
  local written = Clock.now_ns()
  while Clock.now_ns() <= written + Clock.seconds(2) do
    assert(Clock.sleep(math.max(1, written + Clock.seconds(2) - Clock.now_ns() + 1)))
  end
  ran(root, { "test" })
  local before = history(root)
  assert(before.compiled + before.cached == program_modules and before.verdict == "PASS", "the project did not build")
  local verbs: {{string}} = { { "test" }, { "build", "--host" }, { "docs", "Fs.read" }, { "uses", "Fs.read" } }
  for _, words in ipairs(verbs) do
    local said = ran(root, words)
    if words[1] == "test" then assert(said:find("0 ran, 2 stood", 1, true) ~= nil, said) end
    local after = history(root)
    local verb = table.concat(words, " ")
    assert(after.builds == before.builds + 1 and after.verdict == "PASS", verb .. " is not one build of the history")
    assert(after.read == 0, verb .. " read " .. tostring(after.read) .. " sources, and nothing moved")
    assert(after.compiled == 0 and after.cached == program_modules,
      verb .. " compiled " .. tostring(after.compiled) .. " modules and took " .. tostring(after.cached) .. " as they stood")
    before = after
  end
  local others: {{string}} = { { "sql", "SELECT count(*) FROM imports" }, { "-e", "" } }
  for _, words in ipairs(others) do
    ran(root, words)
    assert(history(root).builds == before.builds, assert(words[1]) .. " built the project")
  end
  write_leaf(root, 2)
  local said = ran(root, { "test" })
  assert(said:find("1 ran, 1 stood", 1, true) ~= nil, said)
  local edited = history(root)
  assert(edited.builds == before.builds + 1 and edited.verdict == "PASS", "the edit's run is not one build")
  assert(edited.read == 1, "an edit of one source read " .. tostring(edited.read))
  assert(edited.compiled == 1 and edited.cached == program_modules - 1,
    "an edit of the leaf compiled " .. tostring(edited.compiled) .. " modules and took " .. tostring(edited.cached))
end
