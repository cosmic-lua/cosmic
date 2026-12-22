--- Benches of a portable program, the one file `cosmic build` writes with a core for every target: how long the build
--- takes in a project built before, and how long the program takes from its start to its exit, its launcher included;
--- and the same start of this tool, which is such a program. The launcher is a script of the host's `sh`, and its build needs a tool that carries every core
--- (`bin/zig build boot -Dboot-cores=all`), so this file is apart from internal/build/tool_cost_tool_test.tl, which
--- times the same of a host program.

local Bench = require("cosmic.bench")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local caches = require("internal.build.caches")
local launcher_cache_fixture = require("internal.build.launcher_cache_fixture")
local support = require("internal.build.test_support_fixture")

--- The program itself, which writes the portable one, and the shell and the programs its launcher runs.
Test.policy{
  profiles = { "cosmic" },
  grants = {
    { path = "o/bin", letters = "rx" },
    { path = "/bin/sh", letters = "r" }, { path = "/usr/bin/sh", letters = "r" },
    { path = "/bin/uname", letters = "r" }, { path = "/usr/bin/uname", letters = "r" },
    { path = "/bin/mkdir", letters = "r" }, { path = "/usr/bin/mkdir", letters = "r" },
    { path = "/bin/stat", letters = "r" }, { path = "/usr/bin/stat", letters = "r" },
    { path = "/bin/mktemp", letters = "r" }, { path = "/usr/bin/mktemp", letters = "r" },
    { path = "/bin/head", letters = "r" }, { path = "/usr/bin/head", letters = "r" },
    { path = "/bin/rm", letters = "r" }, { path = "/usr/bin/rm", letters = "r" },
    { path = "/bin/dd", letters = "r" }, { path = "/usr/bin/dd", letters = "r" },
    { path = "/bin/chmod", letters = "r" }, { path = "/usr/bin/chmod", letters = "r" },
    { path = "/bin/id", letters = "r" }, { path = "/usr/bin/id", letters = "r" },
    { path = "/bin/ln", letters = "r" }, { path = "/usr/bin/ln", letters = "r" },
    { path = "/bin/rmdir", letters = "r" }, { path = "/usr/bin/rmdir", letters = "r" },
    { path = "/bin/sha256sum", letters = "r" }, { path = "/usr/bin/sha256sum", letters = "r" },
    { path = "/proc/sys/kernel/ostype", letters = "r" }, { path = "/proc/sys/kernel/arch", letters = "r" },
  },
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

--- Times `argv` run in `root` through its launcher, from a cache of cores as a user's is after a few starts: under HOME,
--- the one a warm start takes, with the core in it and stamped, so no timed start extracts or hashes it. The cache is
--- in the bench's own directory and not in the batch's, so one batch alone makes it.
local function launching(b: Bench.B, argv: {string}, root: string)
  local env = launcher_cache_fixture.environment()
  env["HOME"] = assert(env["TMPDIR"], "a test has a directory of its own") .. "/home"
  env["COSMIC_PORTABLE_CACHE"] = nil
  env["XDG_CACHE_HOME"] = nil
  local cache = assert(caches.cores(env), "the launcher has a cache under HOME")
  assert(Fs.mkdirs(cache))
  local options: Child.Options = { cwd = root, env = env, stdout = "capture", stderr = "stdout",
    timeout_ns = Clock.seconds(60) }
  if launcher_cache_fixture.stamps(cache) == 0 then
    said(argv, options)
    launcher_cache_fixture.settle(launcher_cache_fixture.entry_of(cache))
    said(argv, options)
  end
  assert(launcher_cache_fixture.stamps(cache) == 1, "the cache holds no stamped core")
  b.reset()
  for _ = 1, b.n do
    said(argv, options)
  end
end

local function bench_portable_program_startup(b: Bench.B)
  local root = built(b.dir)
  launching(b, { support.build_dir(root) .. "/bin/noop" }, root)
end

local function bench_tool_startup_through_its_launcher(b: Bench.B)
  launching(b, { assert(Proc.executable()), "-e", "" }, b.dir)
end
