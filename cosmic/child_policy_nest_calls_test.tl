--- [`Child.start`]'s `policy` with the `nest` promise (cosmic/child/init.tl): the
--- kernel's verdict on a program inside such a sandbox that makes the
--- namespaces and mounts the filter lets it make, and tries the ones it must
--- not. The program is this one, making them through the raw calls every
--- core carries (internal.cosmic.testing); the rest of the `nest` cases are
--- in cosmic/child_policy_nest_test.tl and
--- cosmic/child_policy_nest_landlock_test.tl. Where the platform cannot nest a sandbox
--- it is not applicable, and where this host gives no seccomp it skips itself
--- (Test.skip).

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

--- What the child makes of the calls a program may make, one `name=result`
--- line each, results being "ok" or the errno's name. The flags are
--- Linux's: CLONE_NEWNS 0x20000, CLONE_NEWUSER 0x10000000, CLONE_NEWUTS
--- 0x04000000, CLONE_NEWCGROUP 0x02000000, CLONE_NEWTIME 0x80, CLONE_NEWIPC
--- 0x08000000, CLONE_NEWNET 0x40000000; MS_REMOUNT 32, MS_BIND 4096;
--- MNT_DETACH 2.
test_child.register("nested calls", function(_: {string}): integer
  local named: {integer: string} = { [sys.EPERM] = "EPERM", [sys.EINVAL] = "EINVAL", [sys.EACCES] = "EACCES",
    [sys.ENOENT] = "ENOENT", [sys.ENOSYS] = "ENOSYS" }
  local function say(label: string, ok: boolean, _why?: string, errno?: integer)
    print(label .. "=" .. (if ok then "ok" else (named[errno or -1] or tostring(errno)) end))
  end
  -- Whether `text` is the whole of `path`, written through one descriptor
  -- (a /proc file takes no temporary and rename).
  local function wrote(path: string, text: string, flags: integer): boolean
    local fd = sys.open(path, flags)
    if fd == nil then return false end
    local n = sys.write(fd, text)
    local closed, _ = sys.close(fd)
    return closed == true and n == #text
  end
  local ro, rw, tmpfs = "/ro", "/rw", "tmpfs"
  local uid, gid = sys.getuid(), sys.getgid()
  local fd = assert(sys.open("/proc/self/ns/user", sys.O_RDONLY))
  -- Before a namespace of its own it holds nothing: the kernel's refusal.
  do
    local got, got_why, got_errno = testing.mount(tmpfs, rw, tmpfs, 0)
    say("mount_before", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.unshare(0x20000)
    say("unshare_mount_before", got, got_why, got_errno)
  end
  -- Never, whatever it promised: the filter's.
  do
    local got, got_why, got_errno = testing.setns(fd, 0)
    say("setns", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.unshare(0x10000000 | 0x04000000)
    say("unshare_uts", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.unshare(0x10000000 | 0x02000000)
    say("unshare_cgroup", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.unshare(0x80)
    say("unshare_time", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.chroot("/")
    say("chroot", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.unshare(0x10000000 | 0x20000 | 0x08000000 | 0x40000000)
    say("unshare", got, got_why, got_errno)
  end
  local steps: {{string}} = { { "setgroups", "deny" }, { "uid_map", "0 " .. tostring(uid) .. " 1\n" },
    { "gid_map", "0 " .. tostring(gid) .. " 1\n" } }
  for _, step in ipairs(steps) do
    local name, text = assert(step[1]), assert(step[2])
    assert(wrote("/proc/self/" .. name, text, sys.O_WRONLY), name)
  end
  -- Inside, what it makes is its own: a tmpfs it may write.
  do
    local got, got_why, got_errno = testing.mount(tmpfs, rw, tmpfs, 0)
    say("mount_tmpfs", got, got_why, got_errno)
  end
  print("wrote=" .. (if wrote(rw .. "/made", "x", sys.O_WRONLY | sys.O_CREAT) then "ok" else "no" end))
  -- What it was given read-only stays so, locked: it cannot be remounted, nor
  -- bound again and remounted, nor unmounted to show what is beneath.
  do
    local got, got_why, got_errno = testing.mount(nil, ro, nil, 32 | 4096)
    say("remount_ro", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.mount(nil, ro, nil, 32)
    say("remount_ro_plain", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.mount(ro, "/tmp", nil, 4096)
    say("bind_ro", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.mount(nil, "/tmp", nil, 32 | 4096)
    say("remount_bind", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.umount2(ro, 0)
    say("umount_ro", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.umount2(ro, 2)
    say("umount_ro_detach", got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = testing.umount2("/", 2)
    say("umount_root", got, got_why, got_errno)
  end
  -- Nor is its root, read-only and locked so in its namespace's copy.
  do
    local got, got_why, got_errno = testing.mount(nil, "/", nil, 32 | 4096)
    say("remount_root", got, got_why, got_errno)
  end
  print("wrote_ro=" .. (if wrote(ro .. "/b", "", sys.O_WRONLY | sys.O_CREAT) then "ok" else "no" end))
  print("wrote_root=" .. (if wrote("/planted", "", sys.O_WRONLY | sys.O_CREAT) then "ok" else "no" end))
  return 0
end)

local function test_a_nested_program_cannot_widen_what_it_was_given(tmp: string)
  -- Real paths, which a root binds a grant at.
  local base = assert(sys.realpath(searchable.open(tmp)))
  local work = base .. "/work"
  assert(Fs.mkdirs(work .. "/ro"))
  assert(Fs.mkdirs(work .. "/rw"))
  assert(Fs.write(work .. "/ro/a", "alpha\n"))
  searchable.share(work .. "/rw")
  -- The directories at the names the chunk uses; the working directory is
  -- the program's own, which the root must hold.
  local policy: Sandbox.Policy = { isolate = { "file" },
    setup = { tmp = true }, grants = {
      { path = "/ro", letters = "r", from = work .. "/ro" },
      { path = "/rw", letters = "rwc", from = work .. "/rw" },
      { path = work, letters = "r" }, { calls = "fork" }, { calls = "nest" } } }
  local started = Test.cosmic(test_child.words(work, "cosmic.child_policy_nest_calls_test", "nested calls"),
    { timeout_ns = Child.FOREVER, policy = policy, cwd = work, stdout = "capture", stderr = "stdout" })
  local result, why = Child.run(started.argv, started.options)
  if result == nil then
    assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
    Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
    return
  end
  local said = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. said)
  local got: mut {string:string} = {}
  for name, outcome in said:gmatch("([%w_]+)=(%w+)") do
    got[name] = outcome
  end
  -- The kernel and the filter refuse before a namespace of its own.
  assert(got["chroot"] == "EPERM", said)
  assert(got.mount_before == "EPERM" and got.unshare_mount_before == "EPERM", said) -- checked: map_field*2
  -- setns and the namespaces it never makes, whatever it promised.
  for _, name in ipairs({ "setns", "unshare_uts", "unshare_cgroup", "unshare_time" }) do
    assert(got[name] == "EPERM", name .. ": " .. said)
  end
  -- Its own it makes and mounts in.
  assert(got.unshare == "ok" and got.mount_tmpfs == "ok" and got.wrote == "ok", said) -- checked: map_field*3
  -- And what it was given it cannot widen or reveal: it unmounts nothing.
  assert(got.remount_ro == "EPERM" and got.remount_ro_plain == "EPERM", said) -- checked: map_field*2
  assert(got.remount_bind == "EPERM", said) -- checked: map_field
  assert(got["remount_root"] == "EPERM", said)
  for _, name in ipairs({ "umount_ro", "umount_ro_detach", "umount_root" }) do
    assert(got[name] == "EPERM", name .. ": " .. said)
  end
  assert(got.wrote_ro == "no", said) -- checked: map_field
  assert(got["wrote_root"] == "no", said)
end
