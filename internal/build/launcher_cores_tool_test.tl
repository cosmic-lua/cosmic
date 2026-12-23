--- `cosmic test` removes the launcher's cores no start used ([`internal.build.launcher_cores`]): the pass itself is
--- internal/build/launcher_cores_test.tl's.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local launcher_cache_fixture = require("internal.build.launcher_cache_fixture")

--- The program is started through its launcher, whose cache the run then looks in, so its shell and the programs that
--- shell runs are given, as core/launcher_cache_warm_test.tl gives them.
Test.policy{ profiles = { "cosmic" }, grants = {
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
  { path = "o/bin", letters = "rx" } },
  requires = { "os:linux" } }

local function test_a_test_run_removes_the_cores_no_start_used(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/ok_test.tl", "local function test_ok()\n  assert(true)\nend\n"))
  local cores = assert(sys.realpath(tmp)) .. "/cores"
  assert(sys.mkdir(cores, 0x1c0))
  local old = cores .. "/core-1-2-300-" .. ("a"):rep(64)
  assert(Fs.write(old, "", 0x140))
  assert(sys.utimensat(old, nil, nil, Clock.now_ns() // Clock.seconds(1) - 40 * 24 * 3600, 0))
  local env = launcher_cache_fixture.environment()
  launcher_cache_fixture.name_leaf(env, cores)
  env["COSMIC_BUILD_HOME"] = tmp .. "/builds"
  env["COSMIC_BUILD_CACHE"] = "0"
  env["COSMIC_VERDICT_CACHE"] = "0"
  env["COSMIC_TEST_SANDBOX"] = "0"
  local ran = assert(Child.run({ assert(Proc.executable()), "test" }, { cwd = root, env = env, stdout = "capture",
    stderr = "stdout", timeout_ns = Clock.seconds(60) }))
  local text = ran.stdout or ""
  assert(ran.ok, text)
  assert(text:find("test: removed 1 cached core no start used for thirty days", 1, true) ~= nil, text)
  assert(not assert(Fs.status(old)).exists, "a core no start used stayed")
  assert(assert(Fs.status(launcher_cache_fixture.entry_of(cores))).exists, "the run's own core went")
end
