--- Processes a test starts report the core's C they ran (see
--- [`Coverage.children`]): the core carries the directory to each process
--- it starts, whatever environment the program gives it, and the
--- process never sees it. Run a level down, in a process of its own, so
--- the directory is this test's rather than its worker's.

local Child = require("cosmic.child")
local Coverage = require("cosmic.coverage")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")
local child_policy = require("internal.build.child_policy_fixture")

--- /proc, where a confined child's coverage is found; the program
--- itself, which its tests start; and `nests`, for the child it confines
--- in a root of its own.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
}

local function test_a_started_process_reports_its_c(tmp: string)
  if next(Coverage.native_lines()) == nil then
    Test.skip("this core reports no native coverage")
    return
  end
  local reports = tmp .. "/reports"
  assert(Fs.mkdirs(reports))
  assert(Fs.mkdirs(tmp .. "/parent"))
  assert(Fs.mkdirs(tmp .. "/child"))
  assert(Fs.write(tmp .. "/child/child.tl", [[
local Env = require("cosmic.env")
return function(): integer
  print(if Env.get("COSMIC_COVERAGE_CHILDREN") == nil then "unseen" else "seen" end)
  return 0
end
]]))
  assert(Fs.write(tmp .. "/parent/parent.tl", [[
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Coverage = require("cosmic.coverage")
local Env = require("cosmic.env")
local Test = require("cosmic.test")
return function(argv: {string}): integer
  Coverage.children((argv[1] or ""))
  -- This program again, past its launcher, in an empty environment but
  -- for how to start the core and where to build its file: only the
  -- core can carry the directory.
  local started = Test.cosmic({ (argv[2] or "") }, {
    env = { COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) }, cwd = (argv[3] or ""),
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, tostring(r.stderr))
  print(assert(r.stdout):match("^(%a+)"))
  return 0
end
]]))
  local started = Test.cosmic({ "parent.tl", reports,
    tmp .. "/child/child.tl", tmp .. "/child" },
    { env = Test.environment(), cwd = tmp .. "/parent", stdout = "capture",
      stderr = "capture", timeout_ns = Clock.seconds(60) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, tostring(r.stderr))
  assert(r.stdout == "unseen\n", "the child saw the directory: " .. tostring(r.stdout))
  local main_lines = 0
  for _, name in ipairs((assert(Fs.list(reports)))) do
    for _ in (assert(Fs.read(reports .. "/" .. name))):gmatch("core/main%.c\t%d+\n") do
      main_lines = main_lines + 1
    end
  end
  assert(main_lines > 0, "the child reported no line of core/main.c")
end

--- A process confined in a pid namespace of its own, and one it confines
--- in turn, each pid 2 of its namespace, report apart: neither takes the
--- other's report for its own and leaves it. Where the kernel gives the
--- first no /proc of its own (a container masking parts of its /proc),
--- it cannot confine the second, and there is nothing to check.
local function test_processes_confined_apart_report_apart(tmp: string)
  if next(Coverage.native_lines()) == nil then
    Test.skip("this core reports no native coverage")
    return
  end
  local _ = Test.relaunch()
  local reports = tmp .. "/reports"
  assert(Fs.mkdirs(reports))
  assert(Fs.mkdirs(tmp .. "/parent"))
  assert(Fs.write(tmp .. "/parent/parent.tl", [[
local Child = require("cosmic.child")
local Coverage = require("cosmic.coverage")
local Test = require("cosmic.test")
return function(argv: {string}): integer
  local reports = argv[1] or ""
  Coverage.children(reports)
  local started = Test.cosmic({ "-e", "return 0" }, { timeout_ns = Child.FOREVER, cwd = reports,
    policy = { isolate = { "file" }, grants = { { path = reports, letters = "rwc" } } } })
  local r, trouble = Child.run(started.argv, started.options)
  if r == nil then
    print("refused " .. tostring(trouble))
    return 0
  end
  print("exited " .. tostring(r.code))
  return 0
end
]]))
  local started = Test.cosmic({ "parent.tl", reports },
    { env = Test.environment(), cwd = tmp .. "/parent", stdout = "capture",
      stderr = "capture", timeout_ns = Clock.seconds(60) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, tostring(r.stderr))
  local said = assert(r.stdout)
  -- A container that masks /proc, a kernel that refuses the namespaces, or
  -- macOS, which has none: skipped, as the sandbox's other tests take it.
  local trouble = said:match("^refused (.-)\n$")
  if trouble ~= nil and child_policy.unsandboxable(trouble) then
    Test.skip("the parent could not confine its child: " .. trouble, "nest")
    return
  end
  assert(said == "exited 0\n", said)
  -- The parent's report and the process's it confined.
  local reported = 0
  for _, name in ipairs((assert(Fs.list(reports)))) do
    if (assert(Fs.read(reports .. "/" .. name))):find("core/main%.c\t%d+\n") then
      reported = reported + 1
    end
  end
  assert(reported == 2, tostring(reported) .. " reports of 2")
end

--- A process reports its C only to a directory named by a core of its own
--- build: the variable carries the naming core's signature. A directory
--- named by another build's core is passed on, and told only what the
--- process read of its program (a `loads` file), since that core's lines
--- are another build's C (bin/zig's pinned release, started by a test, is
--- such a core); one named by a core that carries no signature (an older
--- release) is told nothing.
local function test_a_process_of_another_build_does_not_report(tmp: string)
  if next(Coverage.native_lines()) == nil then
    Test.skip("this core reports no native coverage")
    return
  end
  -- The file it tells its reads in, as the core that starts a process makes one (core/coverage.c's `make_loads`).
  assert(Fs.mkdirs(tmp .. "/foreign"))
  local header = "loads\n"
  assert(Fs.write(tmp .. "/foreign/1.0.loads.made", header .. ("\0"):rep(128 * 1024 - #header)))
  for index, value in ipairs({ "0000000000000000:1.0.loads.made:" .. tmp .. "/foreign",
      tmp .. "/unsigned" }) do
    local dir = assert(value:match("[^:]*$"), "a value ends in a path")
    assert(Fs.mkdirs(dir))
    local env = Test.environment()
    env.COSMIC_COVERAGE_CHILDREN = value -- checked: map_field
    local started = Test.cosmic({ "-e", "return 0" },
      { env = env, cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    local r = assert(Child.run(started.argv, started.options))
    assert(r.ok, tostring(r.stderr))
    local names = assert(Fs.list(dir))
    local lines: mut {string} = {}
    for _, name in ipairs(names) do
      if index == 2 or not name:find("%.loads%.") then lines[#lines + 1] = name end
    end
    assert(#lines == 0, tostring(index) .. ": a report of another build's core: " ..
        table.concat(lines, ", "))
    if index == 1 then
      local told = assert(Fs.read(dir .. "/1.0.loads.made"))
      assert(told:find("\nlive\n", 1, true) ~= nil, "a process of another build told nothing of what it read")
    end
  end
end
