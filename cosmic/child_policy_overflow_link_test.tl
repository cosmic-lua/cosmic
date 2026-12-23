--- A link that a program held as nobody (host 65534) left beneath a later
--- read-only grant is not the system's (core/sandbox_rules.c's
--- `system_ancestry`): in a user namespace that maps neither root nor
--- 65534, both owners read as the overflow uid, so the link and its
--- directory alone cannot tell them apart. A directory above that its
--- namespace maps, or that any user may write, does: nobody can make a
--- directory only beneath one of those. Nor is a directory above a bind:
--- the walk up does not see the bound directory's own parents. Nor is a
--- file system mounted as nobody's, which its mount's options tell.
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

--- In a user namespace of its own that maps host uid and gid 4242, which
--- owns none of these files, to 1000, and so maps neither root nor 65534,
--- restricts itself to `args[1]` and `args[2]` with `r`, and says
--- `restrict=<done> <why>` and, once held, what `args[2]` reads; or
--- `skip=<why>` where the namespace cannot be made. The maps need not map
--- this process's own user, root: a copy of it left in the host's
--- namespace, where it holds CAP_SETUID, writes them.
--- With `args[3]` and `args[4]`, it first binds `args[3]` at `args[4]` in
--- a mount namespace of its own. Where `args[3]` is `uid=<id>`, it mounts
--- there, as root, a tmpfs of that user instead, with that user's link
--- `zone` to `args[5]`, from the source `args[6]`. CLONE_NEWUSER 0x10000000, CLONE_NEWNS 0x20000;
--- MS_REC|MS_PRIVATE 0x44000, MS_BIND 4096.
test_child.register("nobody's link", function(args: {string}): integer
  local grant, granted, source, at = args[1]!, args[2]!, args[3], args[4]
  local uid = if source ~= nil then source:match("^uid=(%d+)$") else nil end
  local owner = if uid ~= nil then tonumber(uid, 10) else nil end
  if owner ~= nil then
    source = nil
    local apart, apart_why = testing.unshare(0x20000)
    if not apart then
      print("skip=unshare: " .. tostring(apart_why))
      return 0
    end
    local private, private_why = testing.mount(nil, "/", nil, 0x44000)
    if not private then
      print("skip=mount /: " .. tostring(private_why))
      return 0
    end
    local mounted, mounted_why = testing.mount(args[6]!, at!, "tmpfs", 0, "mode=755,uid=" .. tostring(owner))
    if not mounted then
      print("skip=mount: " .. tostring(mounted_why))
      return 0
    end
    assert(sys.symlink(args[5]!, at! .. "/zone"))
    assert(sys.lchown(at! .. "/zone", owner, owner))
  end
  local shared_pipe, mapped_pipe = assert(sys.pipe()), assert(sys.pipe())
  local self = sys.getpid()
  local copy, copy_why = process.fork(false)
  if copy == nil then
    print("skip=fork: " .. tostring(copy_why))
    return 0
  end
  if copy == 0 then
    local _, _ = sys.read(shared_pipe.reader, 1)
    local mapped = true
    for _, name in ipairs({ "uid_map", "gid_map" }) do
      local fd = sys.open("/proc/" .. tostring(self) .. "/" .. name, sys.O_WRONLY)
      local n = if fd ~= nil then sys.write(fd, "1000 4242 1") else nil end
      if fd ~= nil then local _, _ = sys.close(fd) end
      mapped = mapped and n == #"1000 4242 1"
    end
    local _, _ = sys.write(mapped_pipe.writer, if mapped then "y" else "n" end)
    sys.exit(0)
  end
  local shared, shared_why = testing.unshare(if source ~= nil then 0x10000000 | 0x20000 else 0x10000000 end)
  local _, _ = sys.write(shared_pipe.writer, "x")
  local said, _ = sys.read(mapped_pipe.reader, 1)
  local _, _ = process.waitpid(assert(copy), false)
  for _, fd in ipairs({ shared_pipe.reader, shared_pipe.writer, mapped_pipe.reader, mapped_pipe.writer }) do
    local _, _ = sys.close(fd)
  end
  if not shared then
    print("skip=unshare: " .. tostring(shared_why))
    return 0
  end
  if said ~= "y" then
    print("skip=the namespace's id maps cannot be written")
    return 0
  end
  if source ~= nil then
    local private, private_why = testing.mount(nil, "/", nil, 0x44000)
    local bound, bound_why = testing.mount(source, at!, nil, 4096)
    if not (private and bound) then
      print("skip=mount: " .. tostring(private_why or bound_why))
      return 0
    end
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

--- What "nobody's link" says, run beneath `base` with `args`; skips
--- where the worker cannot make its namespaces or Landlock is missing.
local function held(base: string, args: {string}): string
  local started = Test.cosmic(test_child.words(base, "cosmic.child_policy_overflow_link_test", "nobody's link", args),
    { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" })
  local result = assert(Child.run(started.argv, started.options))
  local out = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. out)
  local skip = out:match("skip=([^\n]*)")
  if skip ~= nil then Test.skip(skip, "userns") end
  if out:find("Landlock is not available", 1, true) ~= nil then Test.skip(out, "landlock") end
  return out
end

local function test_a_link_nobody_planted_is_not_the_systems(tmp: string)
  if sys.getuid() ~= 0 then
    Test.skip("this worker is not root: a root run sandboxes its workers as users of their own", "root")
  end
  local base = assert(sys.realpath(tmp))
  -- Nobody could have made a directory here only where one above is its own or any user's to write: the walk
  -- up meets one of those.
  local shared = false
  local above = base
  while above ~= "/" do
    above = Fs.dirname(above)
    shared = shared or (assert(Fs.stat(above)).mode & 0x12) ~= 0
  end
  if not shared then
    Test.skip("no directory above " .. base .. " that others may write, as /tmp")
  end
  local planted, secret = base .. "/planted", base .. "/secret"
  assert(Fs.mkdirs(planted))
  assert(Fs.mkdirs(secret))
  assert(Fs.write(secret .. "/key", "TOPSECRET\n"))
  assert(sys.symlink(secret, planted .. "/tools"))
  -- As a start held as nobody to a writable grant would leave them.
  assert(sys.chmod(planted, 0x1ed))
  assert(sys.chown(planted, 65534, 65534))
  assert(sys.lchown(planted .. "/tools", 65534, 65534))
  local out = held(base, { planted, planted .. "/tools/key" })
  assert(out:find("TOPSECRET", 1, true) == nil, out)
  assert(out:find("^restrict=false") ~= nil and
      out:find("reached through link " .. planted .. "/tools, which leads out of grant " .. planted, 1, true) ~= nil,
    out)
end

local function test_a_link_root_made_beneath_roots_dirs_is_the_systems(tmp: string)
  if sys.getuid() ~= 0 then
    Test.skip("this worker is not root: a root run sandboxes its workers as users of their own", "root")
  end
  local target, _ = sys.readlink("/etc/localtime")
  local etc, _ = sys.stat("/etc")
  if target == nil or etc == nil or etc.uid ~= 0 then
    Test.skip("/etc/localtime is no link in a directory root owns")
  end
  local out = held(assert(sys.realpath(tmp)), { "/etc", "/etc/localtime" })
  assert(out:find("^restrict=true") ~= nil and out:find("read=TZif", 1, true) ~= nil, out)
end

local function test_a_link_beneath_a_bind_is_not_the_systems(tmp: string)
  if sys.getuid() ~= 0 then
    Test.skip("this worker is not root: a root run sandboxes its workers as users of their own", "root")
  end
  local mnt, _ = sys.stat("/mnt")
  if mnt == nil or mnt.uid ~= 0 then Test.skip("no /mnt that root owns to bind over") end
  local base = assert(sys.realpath(tmp))
  local bound, secret = base .. "/bound", base .. "/secret"
  assert(Fs.mkdirs(bound))
  assert(Fs.mkdirs(secret))
  assert(Fs.write(secret .. "/key", "TOPSECRET\n"))
  assert(sys.symlink(secret .. "/key", bound .. "/zone"))
  assert(sys.chmod(bound, 0x1ed))
  -- Root's link in root's directory, whose parents a bind at /mnt hides.
  local out = held(base, { "/mnt", "/mnt/zone", bound, "/mnt" })
  assert(out:find("TOPSECRET", 1, true) == nil, out)
  assert(out:find("^restrict=false") ~= nil and
      out:find("reached through link /mnt/zone, which leads out of grant /mnt", 1, true) ~= nil, out)
end

--- A tmpfs mounted for nobody, where only root writes the directory it is on, holds nobody's links; one mounted for
--- root holds root's.
local function test_a_link_in_a_file_system_mounted_for_nobody_is_not_the_systems(tmp: string)
  if sys.getuid() ~= 0 then
    Test.skip("this worker is not root: a root run sandboxes its workers as users of their own")
  end
  local mnt, _ = sys.stat("/mnt")
  if mnt == nil or mnt.uid ~= 0 or (mnt.mode & 0x12) ~= 0 then
    Test.skip("no /mnt that root alone writes")
  end
  local base = assert(sys.realpath(tmp))
  assert(Fs.write(base .. "/key", "TOPSECRET\n"))
  local roots = held(base, { "/mnt", "/mnt/zone", "uid=0", "/mnt", base .. "/key", "tmpfs" })
  assert(roots:find("^restrict=true") ~= nil, roots)
  -- A source may be empty, which leaves its field in mountinfo empty.
  for _, source in ipairs({ "tmpfs", "" }) do
    local nobodys = held(base, { "/mnt", "/mnt/zone", "uid=65534", "/mnt", base .. "/key", source })
    assert(nobodys:find("TOPSECRET", 1, true) == nil, nobodys)
    assert(nobodys:find("^restrict=false") ~= nil and
        nobodys:find("reached through link /mnt/zone, which leads out of grant /mnt", 1, true) ~= nil, nobodys)
  end
end
