--- An unveiled start that finds no room left to record its init, as a
--- nested start that took the last would: the checked core's fault point
--- "spawn_pair_room" stands for that, so this module requires `checked`,
--- and `nest`, as an unveiled child gets a root of its own.

local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Fake = require("cosmic.fake")
local testing = require("internal.cosmic.testing")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.syscalls_tool_fake")

local root_fixture = require("internal.build.root_fixture")
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { calls = "nest" } },
  requires = { "checked", "nest" },
}

local process = require("internal.cosmic.process")

--- The names of this thread's children, by /proc/thread-self/children
--- and each one's comm; nil where /proc does not list them.
local function children(): {string}?
  local fd = sys.open("/proc/thread-self/children", sys.O_RDONLY)
  if fd == nil then return nil end
  local listed = sys.read(fd, 65536) or ""
  local _, _ = sys.close(fd)
  local names: mut {string} = {}
  for number in listed:gmatch("%d+") do
    local comm = sys.open("/proc/" .. number .. "/comm", sys.O_RDONLY)
    if comm ~= nil then
      names[#names + 1] = number .. " " .. (sys.read(comm, 64) or "")
      local _, _ = sys.close(comm)
    end
  end
  return names
end

--- With no room to record its init, the start fails as out of memory,
--- its init and program ended and reaped: no child of this process is
--- left, a zombie init or a program, and no init is recorded.
local function test_a_start_with_no_room_for_its_init_fails_and_leaves_no_child(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_tool_fake"))
  local reads: mut {string} = { probe }
  for _, path in ipairs({ "/proc", "/dev/null" }) do
    if sys.stat(path) ~= nil then reads[#reads + 1] = path end
  end
  local before = children()
  testing.fail_at("spawn_pair_room")
  local pid, trouble, errno = process.spawn({ path = probe, argv = { probe, "sleep", "30000" }, cwd = "/",
    sandbox = { unveil = root_fixture.of { reads = reads }, offline = true } })
  local unfired = testing.fail_at()
  if unfired and pid == nil then Test.skip("the kernel refused the unveiled start: " .. tostring(trouble)) end
  assert(not unfired, "an unveiled start never reached the room for its init")
  -- ENOMEM is 12 on every system cosmic runs on; sys names no constant for it.
  assert(pid == nil and errno == 12, "a start with no room for its init: " .. tostring(pid) ..
    " " .. tostring(trouble))
  assert(#process.sandbox_inits() == 0, "an init was recorded with no room for it")
  local after = children()
  if before ~= nil and after ~= nil then
    assert(#after == #before, "a child was left: " .. table.concat(after, ", "))
  end
end
