--- A link that a program held as nobody (host 65534) left beneath a later
--- read-only grant is not the system's (core/sandbox_rules.c's
--- `system_ancestry`): in a user namespace that maps neither root nor
--- 65534, both owners read as the overflow uid, so the link and its
--- directory alone cannot tell them apart. A directory above that its
--- namespace maps, or that any user may write, does: nobody can make a
--- directory only beneath one of those.
---
--- The planted tree needs a worker that is root, to give it to 65534, and
--- a user namespace: where either is missing the test skips. CI runs it as
--- root in .github/scripts/root-tests.sh.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local process = require("internal.cosmic.process")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")

--- The temporary directory, and a sandbox that nests, which also makes the
--- user namespace of "nobody's link".
Test.policy{
  env = { "TMPDIR" },
  profiles = { "cosmic" },
  grants = { { calls = "nest" } },
  requires = { "nest" },
}

--- In a user namespace of its own that maps this user, root, to 1000 and
--- maps neither 0 nor 65534, restricts itself to `args[1]` and `args[2]`
--- with `r`, and says `restrict=<done> <why>` and, once held, what
--- `args[2]` reads; or `skip=<why>` where the namespace cannot be made.
--- CLONE_NEWUSER 0x10000000.
test_child.register("nobody's link", function(args: {string}): integer
  local grant, granted = args[1]!, args[2]!
  local uid, gid = sys.getuid(), sys.getgid()
  local shared, shared_why = testing.unshare(0x10000000)
  if not shared then
    print("skip=unshare: " .. tostring(shared_why))
    return 0
  end
  local function wrote(path: string, text: string): boolean
    local fd = sys.open(path, sys.O_WRONLY)
    if fd == nil then return false end
    local n = sys.write(fd, text)
    local closed, _ = sys.close(fd)
    return closed == true and n == #text
  end
  if not (wrote("/proc/self/setgroups", "deny") and wrote("/proc/self/uid_map", string.format("1000 %d 1", uid)) and
      wrote("/proc/self/gid_map", string.format("1000 %d 1", gid))) then
    print("skip=the namespace's id maps cannot be written")
    return 0
  end
  local done, why = process.restrict_self({ grants = { { path = grant, access = "r" },
    { path = granted, access = "r" } }, promises = {}, rlimits = {} }, {})
  print("restrict=" .. tostring(done) .. " " .. tostring(why))
  if done then
    local text, trouble = Fs.read(granted)
    print("read=" .. (if text ~= nil then text else tostring(trouble) end))
  end
  return 0
end)

local function test_a_link_nobody_planted_is_not_the_systems(tmp: string)
  if sys.getuid() ~= 0 then
    Test.skip("this worker is not root: a root run sandboxes its workers as users of their own")
  end
  local base = assert(sys.realpath(tmp))
  local planted, secret = base .. "/planted", base .. "/secret"
  assert(Fs.mkdirs(planted))
  assert(Fs.mkdirs(secret))
  assert(Fs.write(secret .. "/key", "TOPSECRET\n"))
  assert(sys.symlink(secret, planted .. "/tools"))
  -- As a start held as nobody to a writable grant would leave them, in a
  -- directory root's namespace maps.
  assert(sys.chmod(planted, 0x1ed))
  assert(sys.chown(planted, 65534, 65534))
  assert(sys.lchown(planted .. "/tools", 65534, 65534))
  local started = Test.cosmic(test_child.words(base, "cosmic.child_policy_overflow_link_test", "nobody's link",
    { planted, planted .. "/tools/key" }), { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" })
  local result = assert(Child.run(started.argv, started.options))
  local out = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. out)
  local skip = out:match("skip=([^\n]*)")
  if skip ~= nil then Test.skip(skip, "userns") end
  if out:find("Landlock is not available", 1, true) ~= nil then Test.skip(out, "landlock") end
  assert(out:find("TOPSECRET", 1, true) == nil, out)
  assert(out:find("^restrict=false") ~= nil and
      out:find("reached through link " .. planted .. "/tools, which leads out of grant " .. planted, 1, true) ~= nil,
    out)
end
