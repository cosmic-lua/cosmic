--- A grant is met by a walk that enters another mount of a directory
--- beneath it (core/sandbox_rules.c's `grant_mounts`): a bind of a
--- writable grant's subdirectory shows what a program held to that grant
--- may have written, so a link there is refused as it is beneath the
--- grant by its own name. As written, the walk met a grant only at its
--- root's file or path, so a link reached through the bind was judged
--- beneath no grant and followed.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local process = require("internal.cosmic.process")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")

--- The temporary directory, and namespaces of the child's own, which binds the subdirectory.
Test.policy{
  env = { "TMPDIR" },
  profiles = { "cosmic" },
  grants = { { calls = "nest" } },
  requires = { "nest", "sandbox" },
}

--- In a user and mount namespace of its own, binds `args[1]` (beneath the writable grant `args[2]`) at `args[3]`,
--- restricts itself to `args[2]` with `rwc` and `args[4]` with `r`, and says `restrict=<done> <why>`, or
--- `skip=<why>` where the namespace cannot be made. CLONE_NEWUSER 0x10000000, CLONE_NEWNS 0x20000; MS_BIND 4096,
--- MS_REC 16384, MS_PRIVATE 262144.
test_child.register("restrict through a bind", function(args: {string}): integer
  local sub, writer, alias, granted = args[1]!, args[2]!, args[3]!, args[4]!
  local uid, gid = sys.getuid(), sys.getgid()
  local shared, shared_why = testing.unshare(0x10000000 | 0x20000)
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
  if not (wrote("/proc/self/setgroups", "deny") and wrote("/proc/self/uid_map", string.format("%d %d 1", uid, uid)) and
      wrote("/proc/self/gid_map", string.format("%d %d 1", gid, gid))) then
    print("skip=the namespace's id maps cannot be written")
    return 0
  end
  local private, private_why = testing.mount(nil, "/", nil, 262144 | 16384)
  local bound, bound_why = testing.mount(sub, alias, nil, 4096)
  if not (private and bound) then
    print("skip=mount: " .. tostring(private_why) .. " " .. tostring(bound_why))
    return 0
  end
  local done, why = process.restrict_self({ grants = { { path = writer, access = "rwc" },
    { path = granted, access = "r" } }, promises = {}, rlimits = {} }, {})
  print("restrict=" .. tostring(done) .. " " .. tostring(why))
  return 0
end)

local function test_a_link_reached_through_a_bind_of_a_writable_grants_subdirectory_is_refused(tmp: string)
  local base = assert(sys.realpath(tmp))
  local writer = base .. "/data"
  assert(Fs.mkdirs(writer .. "/sub/real"))
  assert(Fs.mkdirs(base .. "/alias"))
  assert(Fs.mkdirs(base .. "/secret"))
  assert(sys.symlink(base .. "/secret", writer .. "/sub/tools"))
  assert(Fs.mkdirs(writer .. "/other"))
  assert(sys.symlink(writer .. "/other", writer .. "/sub/back"))
  local function said(name: string): string
    local started = Test.cosmic(test_child.words(base, "cosmic.sandbox_grant_mount_test", "restrict through a bind",
      { writer .. "/sub", writer, base .. "/alias", base .. "/alias/" .. name }),
      { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" })
    local result = assert(Child.run(started.argv, started.options))
    local out = result.stdout or ""
    assert(result.code == 0, tostring(result.code) .. ": " .. out)
    local skip = out:match("skip=([^\n]*)")
    if skip ~= nil then Test.skip(skip, "userns") end
    if out:find("Landlock is not available", 1, true) ~= nil then Test.skip(out, "landlock") end
    return out
  end
  local tools = said("tools")
  assert(tools:find("restrict=false", 1, true) ~= nil and
      tools:find("reached through link " .. base .. "/alias/tools, beneath grant " .. writer, 1, true) ~= nil, tools)
  -- A real directory through the bind is held, and so is a link there whose target lies in the grant it is
  -- beneath, by the grant's own name: the way is beneath the grant's directory, not the bind's root.
  for _, name in ipairs({ "real", "back" }) do
    local held = said(name)
    assert(held:find("restrict=true", 1, true) ~= nil, name .. ": " .. held)
  end
end
