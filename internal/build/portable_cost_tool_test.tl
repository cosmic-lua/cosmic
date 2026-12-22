--- Benches of a portable program, the one file `cosmic build` writes with a core for every target: how long the build
--- takes in a project nothing moved in, and how long the program takes from its start to its exit, its launcher
--- included. Its launcher is a script of the host's `sh`, and its build needs a tool that carries every core
--- (`bin/zig build boot -Dboot-cores=all`), so this file is apart from internal/build/tool_cost_tool_test.tl, which
--- times the same of a host program.

local Bench = require("cosmic.bench")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local support = require("internal.build.test_support_fixture")

--- The program itself, which writes the portable one, and the shell and tools its launcher runs.
Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" } },
  requires = { "all_cores" },
}

--- Runs `argv` with `options` and returns what it said, its two streams together.
local function said(argv: {string}, options: Child.Options): string
  local result = assert(Child.run(argv, options))
  assert(result.ok, table.concat(argv, " ") .. ": " .. tostring(result.stdout))
  return result.stdout or ""
end

--- Writes a project of the program `noop` to `dir`/program, builds it once, and returns the project's path and how to
--- build it again.
local function built(dir: string): string, Test.Start
  local root = dir .. "/program"
  assert(Fs.mkdirs(root .. "/cmd/noop"))
  assert(Fs.write(root .. "/cmd/noop/main.tl", "return function(_argv: {string}): integer return 0 end\n"))
  local start = Test.cosmic({ "build" }, { cwd = root, env = Test.environment(), stdout = "capture",
    stderr = "stdout", timeout_ns = Clock.seconds(120) })
  said(start.argv, start.options)
  return root, start
end

local function bench_build_portable_program(b: Bench.B)
  local _, start = built(b.dir)
  b.reset()
  for _ = 1, b.n do
    said(start.argv, start.options)
  end
end

--- The start and the exit of the program, past the one start that puts its core in the cache.
local function bench_portable_program_startup(b: Bench.B)
  local root = built(b.dir)
  local env = Test.environment()
  env["COSMIC_PORTABLE_CACHE"] = b.dir .. "/cores"
  local argv = { support.build_dir(root) .. "/bin/noop" }
  local options: Child.Options = { cwd = root, env = env, stdout = "capture", stderr = "stdout",
    timeout_ns = Clock.seconds(60) }
  said(argv, options)
  b.reset()
  for _ = 1, b.n do
    assert(said(argv, options) == "", "the program said something")
  end
end
