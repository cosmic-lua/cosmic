--- Test support shared by internal/build/test_sandbox_tool_test.tl and internal/build/test_sandbox_run_tool_test.tl:
--- running `cosmic test` on their own suite, and a one-module suite that grants a `host` path.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Fake = require("cosmic.fake")
local Test = require("cosmic.test")
local nested_test_fixture = require("internal.build.nested_test_fixture")
-- Required so the fake's main is in each test's closure.
local _ = require("internal.build.test_sandbox_fake")

local record test_sandbox_fixture
  --- What a run printed and whether it passed.
  record Run
    text: string
    ok: boolean
  end

  --- A run of [`test_sandbox_fixture.run_words`].
  record Words
    ok: boolean
    stdout: string
    stderr: string
  end

  --- What a run with the sandbox off printed and how it ended.
  record Unsandboxed
    --- Its stdout and stderr, in the order they were written.
    text: string
    code: integer?
  end
end

--- Runs `cosmic test --all` on `root` with `env`, returning what it
--- printed and whether it passed. `root` is the suite's tree, which the
--- run starts in. `output` is the file the run's output is written to.
function test_sandbox_fixture.run(root: string, output: string, env: {string:string}): test_sandbox_fixture.Run
  local ran = nested_test_fixture.run({ "--all" }, { cwd = root, env = env, output = output, timeout_ns = Clock.seconds(60) })
  return { text = ran.text, ok = ran.result.ok }
end

--- Runs `cosmic test` on `root` with the sandbox off (`COSMIC_TEST_SANDBOX=0`), returning what it printed and its
--- exit status. It uses this program's environment with `extra` set. `root` is the suite's tree, which the run starts
--- in. `args` are the arguments after `test`, defaulting to none.
function test_sandbox_fixture.unsandboxed(root: string, extra: {string:string}, args?: {string}): test_sandbox_fixture.Unsandboxed
  local ran = nested_test_fixture.run(args or {}, { cwd = root, unset = { "COSMIC_CI_REQUIRE_SANDBOX" },
    set = extra, timeout_ns = Clock.seconds(60) })
  return { text = ran.text, code = ran.result.code }
end

--- Writes `root`/suite/host_test.tl with one test that grants read access to the host path `path`. The test fails
--- with what it read from `product`/given.txt and `product`/sibling.txt as `read|<given>|<sibling>|end`. `product` is
--- the host directory the test reads those two files from.
function test_sandbox_fixture.host_test(root: string, product: string, path: string)
  assert(Fs.write(root .. "/suite/host_test.tl", [[
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "]] .. path .. [[", letters = "r" } } }

local function test_read()
  local given, _ = Fs.read("]] .. product .. [[/given.txt")
  local sibling, _ = Fs.read("]] .. product .. [[/sibling.txt")
  error("read|" .. tostring(given) .. "|" .. tostring(sibling) .. "|end")
end
]]))
end

--- Creates a suite tree at `root` with a fake program built from internal/build/test_sandbox_fake.tl at bin/probe for
--- its tests to start. The tests declare bin/probe rather than this program, which would require `tool`. It lives in
--- the tree because a sandboxed worker has its own /tmp over this test's. `tmp` is the test's directory, where the
--- fake is built.
function test_sandbox_fixture.suite_tree(tmp: string, root: string)
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(root .. "/bin"))
  assert(Fake.place(assert(Fake.build(tmp .. "/fake", "internal.build.test_sandbox_fake")), root .. "/bin/probe"))
end

--- Creates `root` as [`suite_tree`] does, along with a directory `hidden` outside it and a one-test suite. The test
--- declares a tree file and the fake, and fails with what it and a child process see: `seen|<cwd>|<tmp>|
--- <data>|<secret>|<hidden exists>|<declared var>|<undeclared var>|<child>|<TMPDIR>|
--- <HOME>|<XDG_DATA_HOME>|<XDG_CACHE_HOME>|<Fs.data_dir("x")>|end`. `tmp` is the
--- test's directory.
function test_sandbox_fixture.view_suite(tmp: string, root: string, hidden: string)
  test_sandbox_fixture.suite_tree(tmp, root)
  assert(Fs.mkdirs(hidden))
  assert(Fs.write(root .. "/suite/data.txt", "declared"))
  assert(Fs.write(root .. "/suite/secret.txt", "undeclared"))
  assert(Fs.write(root .. "/suite/view_test.tl", string.format([[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy {
  grants = {
    { path = "suite/data.txt", letters = "r" },
    { path = "bin/probe", letters = "rx" },
  },
  env = { "DECLARED_VAR" },
}

local function test_view(tmp: string)
  local here = assert(sys.getcwd())
  -- What a process it starts sees, with the worker's environment.
  local child = assert(Child.run({ "bin/probe", "view" },
    { timeout_ns = Child.FOREVER, stdout = "capture" }))
  local data, _ = Fs.read(here .. "/suite/data.txt")
  local secret, _ = Fs.read(here .. "/suite/secret.txt")
  error(table.concat({ "seen", here, tmp, tostring(data), tostring(secret),
    tostring(sys.stat(%q) ~= nil), tostring(sys.getenv("DECLARED_VAR")),
    tostring(sys.getenv("UNDECLARED_VAR")), (tostring(child.stdout):gsub("\n", "")),
    tostring(sys.getenv("TMPDIR")), tostring(sys.getenv("HOME")), tostring(sys.getenv("XDG_DATA_HOME")),
    tostring(sys.getenv("XDG_CACHE_HOME")), tostring((Fs.data_dir("x"))), "end" }, "|"))
end
]], hidden)))
end

--- Returns the descriptors [`Test.cosmic`] passes to its child in the form [`process.spawn`] takes. Each is a
--- descriptor of this process, as the relaunch's are, and not "capture", which only [`cosmic.child`] reads.
function test_sandbox_fixture.spawn_fds(started: Test.Start): {integer:integer}
  local fds: mut {integer:integer} = {}
  for number, fd in pairs(started.options.fds or {}) do
    if fd is integer then
      fds[number] = fd
    else
      error("descriptor " .. tostring(number) .. " is " .. fd .. ", which spawn cannot hand on")
    end
  end
  return fds
end

--- Runs `words` after this program, past its launcher, and returns whether it exited 0, and what it wrote to stdout and
--- stderr.
function test_sandbox_fixture.run_words(words: {string}): test_sandbox_fixture.Words
  local started = Test.cosmic(words, { stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  return { ok = result.ok, stdout = result.stdout or "", stderr = result.stderr or "" }
end

return test_sandbox_fixture
