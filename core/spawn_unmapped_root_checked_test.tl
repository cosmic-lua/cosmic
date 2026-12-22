--- An unveiled start whose child cannot be mapped root in its user namespace starts nothing, and says why. Root of a
--- user namespace not the host's, having given CAP_SETFCAP up, is refused the write that maps root again
--- (core/sandbox_root.c's `map_ids`); the checked core's fault point "map_root" stands for that refusal, so this module
--- requires `checked`; the starter is this program, made root in a user namespace of its own, so it requires `userns`,
--- and `nest`, as an unveiled child gets a root of its own.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fake = require("cosmic.fake")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local root_fixture = require("internal.build.root_fixture")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.syscalls_tool_fake")

Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { calls = "nest" } },
  requires = { "checked", "userns", "nest" },
}

local process = require("internal.cosmic.process")

--- How many directories of a start's root are in TMPDIR.
local function roots(): integer
  local count = 0
  for name, _ in pairs((assert(sys.readdir(assert(Env.get("TMPDIR")))))) do
    if name:find("^cosmic%-root%-") ~= nil then count = count + 1 end
  end
  return count
end

--- The child that becomes root of a user namespace of its own (CLONE_NEWUSER 0x10000000, mapping root to its user) and
--- starts the fake, its first word, unveiled and unmapped. It says how the start ended, and a refusal of the namespace or
--- of the write of its ids as `setup_<step>=<errno>`.
test_child.register("unmapped root", function(args: {string}): integer
  local probe = assert(args[1])
  local uid, gid = sys.getuid(), sys.getgid()
  local made, _, errno = testing.unshare(0x10000000)
  if not made then
    print("setup_unshare=" .. tostring(errno))
    return 0
  end
  local steps: {{string}} = { { "setgroups", "deny" }, { "uid_map", "0 " .. tostring(uid) .. " 1\n" },
    { "gid_map", "0 " .. tostring(gid) .. " 1\n" } }
  for _, step in ipairs(steps) do
    local name, text = assert(step[1]), assert(step[2])
    local fd, _, open_errno = sys.open("/proc/self/" .. name, sys.O_WRONLY)
    if fd == nil then
      print("setup_" .. name .. "=" .. tostring(open_errno))
      return 0
    end
    local n, _, write_errno = sys.write(fd, text)
    assert(sys.close(fd))
    if n ~= #text then
      print("setup_" .. name .. "=" .. tostring(write_errno))
      return 0
    end
  end
  local before = roots()
  testing.fail_at("map_root")
  local pid, trouble, start_errno, stage = process.spawn({ path = probe, argv = { probe, "exit", "0" }, cwd = "/",
    sandbox = { unveil = root_fixture.of { reads = { probe, "/proc", "/dev/null" } }, offline = true } })
  print("unfired=" .. tostring(testing.fail_at()))
  if pid ~= nil then
    assert(process.waitpid(pid, false))
    print("ran=true")
    return 0
  end
  print("errno=" .. tostring(start_errno))
  print("stage=" .. tostring(stage))
  print("left=" .. tostring(roots() - before))
  print("why=" .. trouble)
  return 0
end)

local function test_an_unmapped_child_is_refused_a_root(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_tool_fake"))
  local started = Test.cosmic(test_child.words(tmp, "core.spawn_unmapped_root_checked_test", "unmapped root", { probe }),
    { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local result, trouble = Child.run(started.argv, started.options)
  assert(result ~= nil, trouble)
  local said = tostring(result.stdout) .. tostring(result.stderr)
  assert(result.ok, said)
  local step, refused = said:match("setup_([%w_]+)=(%w+)")
  if step ~= nil then Test.skip(step .. " was refused here (errno " .. tostring(refused) .. "): " .. said) end
  assert(said:find("unfired=false\n", 1, true) ~= nil, "the start never reached the map of its root: " .. said)
  assert(said:find("errno=" .. tostring(sys.EPERM) .. "\nstage=root\nleft=0\n", 1, true) ~= nil, said)
end
