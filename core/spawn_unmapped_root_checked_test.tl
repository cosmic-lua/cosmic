--- The directory an unmapped child's root is built on is removed once
--- the child ends. A child is unmapped where root of a user namespace not
--- the host's, having given CAP_SETFCAP up, starts it unveiled: the
--- kernel refuses the write that would map root again (core/sandbox_root.c's
--- `map_ids`). The checked core's fault point "map_root" stands for that
--- refusal, so this module requires `checked`; the starter is this
--- program, made root in a user namespace of its own, so it requires
--- `userns`, and `nest`, as an unveiled child gets a root of its own.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fake = require("cosmic.fake")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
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

--- How many directories a start made to build a root on are in TMPDIR.
local function roots(): integer
  local entries = assert(sys.readdir(assert(Env.get("TMPDIR"))))
  local count = 0
  for name, _ in pairs(entries) do
    if name:find("^cosmic%-root%-") ~= nil then count = count + 1 end
  end
  return count
end

--- The child that becomes root of a user namespace of its own (CLONE_NEWUSER
--- 0x10000000, mapping root to its user) and starts the fake, its first
--- word, unveiled, writing to its /tmp: it says how many root directories
--- its TMPDIR holds before it waits for the fake and after. A refusal of
--- the namespace or of the write of its ids is said as `setup_<step>=<errno>`.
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
  local reads: mut {string} = { probe }
  for _, path in ipairs({ "/proc", "/dev/null" }) do
    if sys.stat(path) ~= nil then reads[#reads + 1] = path end
  end
  local before = roots()
  testing.fail_at("map_root")
  local pid, _, start_errno = process.spawn({ path = probe, argv = { probe, "mirrored", "/tmp" }, cwd = "/",
    sandbox = { unveil = { reads = reads }, offline = true } })
  if pid == nil then
    print("setup_start=" .. tostring(start_errno))
    return 0
  end
  print("unfired=" .. tostring(testing.fail_at()))
  print("running=" .. tostring(roots() - before))
  assert(process.waitpid(pid, false))
  print("ended=" .. tostring(roots() - before))
  return 0
end)

--- An unmapped child's root directory, kept while it runs, as its /tmp
--- is that directory, is gone once its program is waited for.
local function test_an_unmapped_child_s_root_directory_goes_with_it(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_tool_fake"))
  local started = Test.cosmic(test_child.words(tmp, "core.spawn_unmapped_root_checked_test", "unmapped root", { probe }),
    { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(20) })
  local result, trouble = Child.run(started.argv, started.options)
  assert(result ~= nil, trouble)
  local said = tostring(result.stdout) .. tostring(result.stderr)
  assert(result.ok, said)
  local got: mut {string:string} = {}
  for name, outcome in said:gmatch("([%w_]+)=(%w+)") do got[name] = outcome end
  for name, outcome in pairs(got) do
    if name:sub(1, 6) == "setup_" then
      Test.skip(name:sub(7) .. " was refused here (errno " .. outcome .. "): " .. said)
    end
  end
  assert(got["unfired"] == "false", "the start never reached the map of its root: " .. said)
  assert(got["running"] == "1", "the root directory while the child ran: " .. said)
  assert(got["ended"] == "0", "the root directory once the child was waited for: " .. said)
end
