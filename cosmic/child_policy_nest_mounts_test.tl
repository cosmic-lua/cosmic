--- What holds a part of a grant back under `isolate` file is a mount over
--- it, whose name the kernel lets no program rename or remove, but only
--- where the program's own mount namespace has the mount. So a program
--- with the `nest` promise may make no namespace that lacks one: it can
--- mount, and neither unmount nor pivot (core/promises.c's `nest_calls`).
--- This program, held by such a policy, tries to be rid of the mounts it
--- was given and then to swap what they hold, through the raw calls every
--- core carries (internal.cosmic.testing).

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local searchable = require("internal.build.searchable")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")
local ChildPolicy = require("internal.build.child_policy_fixture")

--- The temporary directory, which a start's root is built in; this
--- program, which the child runs; and `nests`, since the sandbox the test
--- makes is a root a worker held by a Landlock ruleset cannot build.
Test.policy{
  env = { "TMPDIR" },
  profiles = { "cosmic" },
  grants = { { calls = "nest" } },
  requires = { "nest" },
}

--- The names a program would swap, each a part held back or the way to one.
local HELD <const>: {string} = { ".git", ".githooks", "ci", "kept" }

--- Linux's EBUSY, which refuses to rename a mount point.
local EBUSY <const> = 16

--- Makes user and mount namespaces (CLONE_NEWUSER 0x10000000,
--- CLONE_NEWNS 0x20000) and tries each way to be rid of the root it was
--- given: a pivot to a tmpfs and an unmount (umount2's MNT_FORCE 1,
--- MNT_DETACH 2, MNT_EXPIRE 4 and UMOUNT_NOFOLLOW 8), then a tmpfs moved
--- over it (mount's MS_MOVE 8192) and a chroot there, as a start of its
--- own makes its root, and another mount namespace. After each it tries to
--- rename each of `HELD` through a descriptor of the working directory, and
--- once to remove each. A line `name=result` each.
test_child.register("swap held names", function(_: {string}): integer
  local function say(label: string, ok: boolean, _why?: string, errno?: integer)
    print(label .. "=" .. (if ok then "ok" else tostring(errno) end))
  end
  local uid, gid = sys.getuid(), sys.getgid()
  assert(testing.unshare(0x10000000 | 0x20000))
  local steps: {{string}} = { { "setgroups", "deny" }, { "uid_map", "0 " .. tostring(uid) .. " 1\n" },
    { "gid_map", "0 " .. tostring(gid) .. " 1\n" } }
  for _, step in ipairs(steps) do
    local name, text = assert(step[1]), assert(step[2])
    local fd = assert(sys.open("/proc/self/" .. name, sys.O_WRONLY))
    assert(sys.write(fd, text) == #text, name)
    assert(sys.close(fd))
  end
  local work = assert(sys.open(".", sys.O_RDONLY))
  local function swap(when: string)
    for _, name in ipairs(HELD) do
      local got, why, errno = sys.renameat(work, name, name .. ".aside")
      say(when .. " " .. name, got == true, why, errno)
    end
  end
  assert(testing.mount("tmpfs", "/tmp", "tmpfs", 0))
  assert(Fs.mkdirs("/tmp/old"))
  do
    local got, why, errno = testing.pivot_root("/tmp", "/tmp/old")
    say("pivot", got, why, errno)
  end
  -- Where a pivot is let through the old root is at /old; / is its name else.
  local old = if Fs.status("/old")!.exists then "/old" else "/" end
  for _, flags in ipairs({ 0, 1, 4, 8, 2 | 8, 2 }) do
    local got, why, errno = testing.umount2(old, flags)
    say("umount_" .. tostring(flags), got, why, errno)
  end
  swap("pivoted")
  -- By name too, as a removal takes a mount away in every namespace.
  for _, name in ipairs(HELD) do
    local got, why, errno = sys.rmdir(name)
    say("removed " .. name, got == true, why, errno)
  end
  assert(sys.chdir("/tmp"))
  do
    local got, why, errno = testing.mount("/tmp", "/", nil, 8192)
    say("over", got, why, errno)
  end
  do
    local got, why, errno = testing.chroot(".")
    say("chroot", got, why, errno)
  end
  -- The new root is the tmpfs, which shows nothing of the old one.
  assert(Fs.status("/old")!.exists and not Fs.status("/proc")!.exists)
  do
    local got, why, errno = testing.unshare(0x20000)
    say("again", got, why, errno)
  end
  swap("covered")
  -- What nothing holds it may still move.
  do
    local got, why, errno = sys.renameat(work, "free", "moved")
    say("free", got == true, why, errno)
  end
  return 0
end)

local function test_a_nested_program_keeps_every_mount_it_was_given(tmp: string)
  local base = assert(sys.realpath(searchable.open(tmp)))
  local work = base .. "/work"
  for _, dir in ipairs({ ".git", ".githooks", "ci/deep", "kept", "free" }) do
    assert(Fs.mkdirs(work .. "/" .. dir))
  end
  assert(Fs.write(work .. "/ci/deep/pin", "kept\n"))
  searchable.share(work)
  for _, dir in ipairs(HELD) do
    searchable.share(work .. "/" .. dir)
  end
  local policy: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true }, grants = {
    { path = work, letters = "rwc" }, { path = work .. "/kept", letters = "r" },
    { at_most = work .. "/.git", letters = "r" }, { at_most = work .. "/.githooks", letters = "r" },
    { at_most = work .. "/ci/deep/pin", letters = "r" }, { calls = "fork" }, { calls = "nest" } } }
  local started = Test.cosmic(test_child.words(work, "cosmic.child_policy_nest_mounts_test", "swap held names"),
    { timeout_ns = Child.FOREVER, policy = policy, cwd = work, stdout = "capture", stderr = "stdout" })
  local result, why = Child.run(started.argv, started.options)
  if result == nil then
    assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
    Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
    return
  end
  local said = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. said)
  local lines = "\n" .. said
  local function expect(label: string, outcome: string)
    assert(lines:find("\n" .. label .. "=" .. outcome .. "\n", 1, true) ~= nil, label .. ": " .. said)
  end
  expect("pivot", tostring(sys.EPERM))
  for _, flags in ipairs({ 0, 1, 2, 4, 8, 10 }) do
    expect("umount_" .. tostring(flags), tostring(sys.EPERM))
  end
  expect("over", "ok")
  expect("chroot", "ok")
  expect("again", "ok")
  for _, name in ipairs(HELD) do
    expect("pivoted " .. name, tostring(EBUSY))
    expect("removed " .. name, tostring(EBUSY))
    expect("covered " .. name, tostring(EBUSY))
    assert(not Fs.status(work .. "/" .. name .. ".aside")!.exists, name)
  end
  expect("free", "ok")
  assert(Fs.status(work .. "/moved")!.exists, said)
end
