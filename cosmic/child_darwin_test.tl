--- `ends_with_parent` on macOS, where a watcher process carries it out (core/sandbox_rules.c): it ends the child's whole
--- process group. Linux ends only the child, unless it is isolated. This module requires macOS, so its test is n/a on Linux. What both do
--- is in cosmic/child_tool_test.tl.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local child_lua_fixture = require("internal.build.child_lua_fixture")
local sys = require("cosmic.sys")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, requires = { "os:darwin" } }

--- The driver is the killed parent. Its child leads a group and starts one more process there, as a launcher does that builds
--- its program first.
local function test_what_a_child_started_ends_with_a_killed_parent(tmp: string)
  local path = tmp .. "/pid"
  local child = child_lua_fixture.AGAIN .. child_lua_fixture.FS ..
    ("local h = again(%q, { process_group = false, timeout_ns = Child.FOREVER }) "):format(child_lua_fixture.sleeping(60000)) ..
    ("assert(Fs.write(%q, tostring(h.pid) .. ' ')) local _, _ = h:wait()"):format(path)
  local driver = child_lua_fixture.AGAIN ..
    ("local h = again(%q, { ends_with_parent = true, timeout_ns = Child.FOREVER }) local _, _ = h:wait()"):format(child)
  local started = child_lua_fixture.lua(driver, nil, { timeout_ns = Child.FOREVER })
  local process <close> = assert(Child.start(started.argv, started.options))
  local by = Clock.monotonic_ns() + Clock.seconds(20)
  local pid: integer? = nil
  while pid == nil do
    assert(Clock.monotonic_ns() < by, "the child did not start its process")
    assert(Clock.sleep(Clock.ms(10)))
    local text, _ = Fs.read(path)
    pid = math.tointeger(tonumber((text or ""):match("^(%d+) ")))
  end
  assert(process:stop(sys.SIGKILL))
  assert(process:wait())
  by = Clock.monotonic_ns() + Clock.seconds(5)
  local runs, _ = sys.kill(pid!, 0)
  while runs and Clock.monotonic_ns() < by do
    assert(Clock.sleep(Clock.ms(10)))
    runs, _ = sys.kill(pid!, 0)
  end
  if runs then local _, _ = sys.kill(pid!, sys.SIGKILL) end
  assert(not runs, "the process that the child started outlived the killed parent")
end
