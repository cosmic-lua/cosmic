--- A grant beneath one that gives `c` (or, bound, is writable), reached
--- through a link there, is refused (core/sandbox_rules.c's `cosmic_grant_open`): a program
--- held to the writable grant may have planted the link, which would
--- redirect the nested grant to a file no grant gives (D052). Beneath
--- any other grant, a grant is reached through no link that leads out
--- of it and that is not the system's: an earlier sandbox may have
--- planted it, which a later policy cannot know. The system's own links,
--- root's in a directory only root writes, are followed, and so are
--- links beneath no grant.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")
local process = require("internal.cosmic.process")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")

--- As cosmic/child_policy_cap_test.tl: the temporary directory, and a
--- sandbox that nests, which also makes the user namespace of
--- "root of a user namespace".
Test.policy{
  env = { "TMPDIR" },
  profiles = { "cosmic" },
  grants = { { calls = "nest" } },
  requires = { "nest" },
}

--- In a user namespace of its own that maps its user to root, where the
--- files the test made read as root's, restricts itself to `args[1]` with
--- the letters `args[2]` and to `args[3]` with `r`, and says
--- `restrict=<done> <why>` and, once held, what `args[3]` reads, or
--- `skip=<why>` where the namespace cannot be made. A worker held to a sandbox is not root and so cannot make
--- the system's link; here it can. CLONE_NEWUSER 0x10000000.
test_child.register("root of a user namespace", function(args: {string}): integer
  local grant, letters, granted = args[1]!, args[2]!, args[3]!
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
  if not (wrote("/proc/self/setgroups", "deny") and wrote("/proc/self/uid_map", string.format("0 %d 1", uid)) and
      wrote("/proc/self/gid_map", string.format("0 %d 1", gid))) then
    print("skip=the namespace's id maps cannot be written")
    return 0
  end
  local done, why = process.restrict_self({ grants = { { path = grant, access = letters },
    { path = granted, access = "r" } }, promises = {}, rlimits = {} }, {})
  print("restrict=" .. tostring(done) .. " " .. tostring(why))
  if done then
    local text, trouble = Fs.read(granted)
    print("read=" .. (if text ~= nil then text else tostring(trouble) end))
  end
  return 0
end)

--- What "root of a user namespace" says for `grant` with `letters` and `granted`;
--- the test skips where the namespace or Landlock is missing, and fails
--- the run of a leg that promises them.
local function as_root(base: string, grant: string, letters: string, granted: string): string
  local started = Test.cosmic(test_child.words(base, "cosmic.child_policy_link_test", "root of a user namespace",
    { grant, letters, granted }), { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" })
  local result = assert(Child.run(started.argv, started.options))
  local out = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. out)
  local skip = out:match("skip=([^\n]*)")
  if skip ~= nil then Test.skip(skip, "userns") end
  if out:find("Landlock is not available", 1, true) ~= nil then Test.skip(out, "landlock") end
  return out
end

local function test_a_link_beneath_a_writable_grant_is_not_followed(tmp: string)
  local at = ChildPolicy.nest_placed(tmp)
  local work = at.work .. "/rw"
  local secret = Fs.dirname(at.work) .. "/secret"
  assert(Fs.mkdirs(secret))
  assert(Fs.write(secret .. "/key", "TOPSECRET\n"))
  assert(sys.symlink(secret, work .. "/tools"))
  local isolates: {{Sandbox.Isolate}} = { {}, { "file" } }
  for _, isolate in ipairs(isolates) do
    local grants: mut {Sandbox.Grant} = { { path = at.probe, letters = "rx" }, { path = work, letters = "rwc" },
      { path = work .. "/tools", letters = "r" } }
    -- A root of its own is built by a sandbox that nests.
    if #isolate > 0 then grants[#grants + 1] = { calls = "nest" } end
    local policy: Sandbox.Policy = { isolate = isolate, grants = grants }
    local why = ChildPolicy.refused(at.probe, policy, work)
    -- The ruleset names the grants; a root's binds, which a start that nests has alone, say why by errno.
    local said = if #isolate > 0 then "out of a grant that gives w or c" else
      "reached through link " .. work .. "/tools, beneath grant " .. work end
    assert(why:find(said, 1, true) ~= nil, why)
  end
  -- A real directory beneath the writable grant starts, under both, and so
  -- does a link there to a place beneath it, by a relative name or the
  -- writable grant's own path.
  assert(Fs.mkdirs(work .. "/real"))
  assert(Fs.write(work .. "/real/f", "real\n"))
  assert(sys.symlink("real", work .. "/inner"))
  assert(sys.symlink(work .. "/real", work .. "/whole"))
  assert(sys.symlink("../secret", work .. "/up"))
  for _, isolate in ipairs(isolates) do
    for _, name in ipairs({ "real", "inner", "whole" }) do
      local grants: mut {Sandbox.Grant} = { { path = at.probe, letters = "rx" }, { path = work, letters = "rwc" },
        { path = work .. "/" .. name, letters = "r" } }
      if #isolate > 0 then grants[#grants + 1] = { calls = "nest" } end
      local read = ChildPolicy.under(at.probe, { isolate = isolate, grants = grants }, work, { "cat", work .. "/real/f" })
      assert(read.code == 0 and read.said == "real\n", name .. ": " .. tostring(read.code) .. ": " .. read.said)
    end
    -- One that climbs out is refused.
    local grants: mut {Sandbox.Grant} = { { path = at.probe, letters = "rx" }, { path = work, letters = "rwc" },
      { path = work .. "/up", letters = "r" } }
    if #isolate > 0 then grants[#grants + 1] = { calls = "nest" } end
    local why = ChildPolicy.refused(at.probe, { isolate = isolate, grants = grants }, work)
    assert(why:find("out of a grant that gives w or c", 1, true) ~= nil or
        why:find(", beneath grant " .. work, 1, true) ~= nil, why)
  end
end

--- A program replaces a directory in its grant of `c`, one granted itself
--- or one on the way to it, by a link out of the grant: the next start of
--- the same policy is refused, whatever the first one isolated. Under
--- `isolate` file the granted directory is a mount point, which it cannot
--- replace, but what lies between the two grants it can.
local function test_a_swapped_directory_fails_the_next_start_of_the_same_policy(tmp: string)
  local at = ChildPolicy.nest_placed(tmp)
  local secret = Fs.dirname(at.work) .. "/secret"
  assert(Fs.mkdirs(secret .. "/build"))
  assert(Fs.write(secret .. "/build/key", "TOPSECRET\n"))
  for _, dir in ipairs({ secret, secret .. "/build" }) do
    assert(sys.chmod(dir, 0x1ff))
  end
  local isolates: {{Sandbox.Isolate}} = { {}, { "file" } }
  for i, isolate in ipairs(isolates) do
    for _, swapped in ipairs({ "x", "x/build" }) do
      local open = at.work .. "/rw/" .. tostring(i) .. Fs.basename(swapped)
      assert(Fs.mkdirs(open .. "/x/build"))
      for _, dir in ipairs({ open, open .. "/x", open .. "/x/build" }) do
        assert(sys.chmod(dir, 0x1ff))
      end
      local grants: mut {Sandbox.Grant} = { { path = at.probe, letters = "rx" }, { path = open, letters = "rwc" },
        { path = open .. "/x/build", letters = "rwc" } }
      if #isolate > 0 then grants[#grants + 1] = { calls = "nest" } end
      local policy: Sandbox.Policy = { isolate = isolate, grants = grants }
      local target = if swapped == "x" then secret else secret .. "/build" end
      local swap = ChildPolicy.under(at.probe, policy, open, { "swap-link", swapped, "aside", target })
      if #isolate > 0 and swapped == "x/build" then
        assert(swap.code ~= 0 and swap.said:find("busy", 1, true) ~= nil, tostring(swap.code) .. ": " .. swap.said)
        continue
      end
      assert(swap.code == 0 and Fs.absolute(open .. "/x/build") == secret .. "/build",
        tostring(swap.code) .. ": " .. swap.said)
      local why = ChildPolicy.refused(at.probe, policy, open)
      local said = if #isolate > 0 then "out of a grant that gives w or c" else
        "reached through link " .. open .. "/" .. swapped .. ", beneath grant " .. open end
      assert(why:find(said, 1, true) ~= nil, why)
    end
  end
end

--- Links at the names of two grants, both to a directory above the grant
--- they are in: each names a file the other's walk meets first, so neither
--- may vouch for the other, whatever letters the three give. A link of the
--- inner grant that stays in it is followed.
local function test_swapped_grants_do_not_vouch_for_each_other(tmp: string)
  local at = ChildPolicy.nest_placed(tmp)
  local above = at.work .. "/rw"
  local open = above .. "/open"
  assert(Fs.mkdirs(open .. "/x/real/in"))
  assert(Fs.write(open .. "/x/real/in/f", "real\n"))
  for _, name in ipairs({ "a", "b" }) do
    assert(sys.symlink(above, open .. "/x/" .. name))
  end
  assert(sys.symlink(open .. "/x/real/in", open .. "/x/real/stays"))
  for _, dir in ipairs({ open, open .. "/x", open .. "/x/real", open .. "/x/real/in" }) do
    assert(sys.chmod(dir, 0x1ff))
  end
  -- As an earlier sandbox's program leaves them: not root's.
  if sys.geteuid() == 0 then
    for _, name in ipairs({ "a", "b" }) do
      local done, why = sys.lchown(open .. "/x/" .. name, 1000, 1000)
      if not done then Test.skip("this worker cannot give a link to another user: " .. why) end
    end
  end
  local isolates: {{Sandbox.Isolate}} = { {}, { "file" } }
  for _, isolate in ipairs(isolates) do
    local function policy(outer: string, inner: string, first: string, second: string): Sandbox.Policy
      local grants: mut {Sandbox.Grant} = { { path = at.probe, letters = "rx" }, { path = open, letters = outer },
        { path = open .. "/x/" .. first, letters = inner }, { path = open .. "/x/" .. second, letters = inner } }
      if #isolate > 0 then grants[#grants + 1] = { calls = "nest" } end
      return { isolate = isolate, grants = grants }
    end
    for _, letters in ipairs({ { "rwc", "rwc" }, { "rwc", "r" }, { "r", "rwc" }, { "r", "r" } }) do
      local outer, inner = letters[1]!, letters[2]!
      local why = ChildPolicy.refused(at.probe, policy(outer, inner, "a", "b"), open)
      local said = if #isolate > 0 then "grant the real path" else "reached through link " .. open .. "/x/a" end
      assert(why:find(said, 1, true) ~= nil, outer .. " " .. inner .. ": " .. why)
    end
    local read = ChildPolicy.under(at.probe, policy("rwc", "rwc", "real", "real/stays"), open, { "cat", "x/real/in/f" })
    assert(read.code == 0 and read.said == "real\n", tostring(read.code) .. ": " .. read.said)
  end
end

--- A later policy, with no writable grant above a grant, does not know
--- what an earlier sandbox wrote beneath another of its grants: a link
--- there that root does not own and that leads out of that grant is
--- refused (D052's leftover), and one that stays in it is followed, as
--- is one beneath no grant. One root owns in a directory only root
--- writes -- the system's own, which no program a sandbox holds as
--- another user put there -- is followed.
local function test_a_link_out_of_a_grant_is_not_followed_unless_the_systems(tmp: string)
  local at = ChildPolicy.nest_placed(tmp)
  local work = at.work .. "/planted"
  local secret = Fs.dirname(at.work) .. "/secret"
  assert(Fs.mkdirs(work .. "/real"))
  assert(Fs.mkdirs(secret))
  assert(Fs.write(secret .. "/key", "TOPSECRET\n"))
  assert(Fs.write(work .. "/real/f", "real\n"))
  assert(sys.symlink(secret, work .. "/tools"))
  assert(sys.symlink("real", work .. "/inner"))
  assert(sys.symlink(work .. "/real", work .. "/whole"))
  assert(sys.symlink("../secret", work .. "/up"))
  local alias = Fs.dirname(at.work) .. "/alias"
  -- With a `..` in it, which a link beneath no grant may hold.
  assert(sys.symlink(secret .. "/../" .. Fs.basename(secret), alias))
  -- As a program an earlier sandbox held would leave them: owned by a
  -- user not root. A root caller hands them to another.
  local root = sys.geteuid() == 0
  if root then
    for _, name in ipairs({ "tools", "inner", "whole", "up" }) do
      local done, why = sys.lchown(work .. "/" .. name, 1000, 1000)
      if not done then Test.skip("this worker cannot give a link to another user: " .. why) end
    end
  end
  -- The program starts in the test's directory, which it reads: the root
  -- of a start that isolates files holds that place.
  local function grants(name: string): {Sandbox.Grant}
    return { { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
      { path = work .. "/" .. name, letters = "r" } }
  end
  local isolates: {{Sandbox.Isolate}} = { {}, { "file" } }
  local function nesting(isolate: {Sandbox.Isolate}, given: {Sandbox.Grant}): {Sandbox.Grant}
    if #isolate == 0 then return given end
    return { given[1]!, given[2]!, given[3]!, { calls = "nest" } }
  end
  for _, isolate in ipairs(isolates) do
    -- Out by an absolute name, or by a relative one that climbs.
    for _, name in ipairs({ "tools", "up" }) do
      local why = ChildPolicy.refused(at.probe, { isolate = isolate, grants = nesting(isolate, grants(name)) }, at.work)
      -- The ruleset names the link and the grant; a root's binds say why by errno.
      local said = if #isolate > 0 then "leads out of another grant it is beneath" else
        "reached through link " .. work .. "/" .. name .. ", which leads out of grant " .. at.work end
      assert(why:find(said, 1, true) ~= nil, name .. ": " .. why)
    end
    -- In, by a relative name or by an absolute one that another link on
    -- the way (the test's own directory may be reached through one)
    -- spells otherwise.
    for _, name in ipairs({ "inner", "whole" }) do
      local read = ChildPolicy.under(at.probe, { isolate = isolate, grants = nesting(isolate, grants(name)) },
        at.work, { "cat", work .. "/real/f" })
      assert(read.code == 0 and read.said == "real\n", name .. ": " .. tostring(read.code) .. ": " .. read.said)
    end
    -- Beneath no grant, a link is the policy's own name.
    local by_alias: {Sandbox.Grant} = { { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
      { path = alias .. "/key", letters = "r" } }
    local read = ChildPolicy.under(at.probe, { isolate = isolate, grants = nesting(isolate, by_alias) }, at.work,
      { "cat", secret .. "/key" })
    assert(read.code == 0 and read.said == "TOPSECRET\n", "alias: " .. tostring(read.code) .. ": " .. read.said)
  end
  if root then
    -- The same link, root's, is followed.
    assert(sys.lchown(work .. "/tools", 0, 0))
    local read = ChildPolicy.under(at.probe, { grants = grants("tools") }, at.work, { "cat", work .. "/tools/key" })
    assert(read.code == 0 and read.said == "TOPSECRET\n", tostring(read.code) .. ": " .. read.said)
    -- But not where another may write its directory, as in /tmp: a
    -- root-owned link may be moved there.
    assert(sys.chmod(work, 0x1ff))
    local why = ChildPolicy.refused(at.probe, { grants = grants("tools") }, at.work)
    assert(why:find("which leads out of grant " .. at.work, 1, true) ~= nil, why)
  end
end

--- A grant that gives `w` and not `c` makes, renames and removes no file
--- under Landlock, so it plants no link (core/sandbox_rules.c's
--- `cosmic_grant_writers`): the system's links beneath it, which may
--- climb (/etc/os-release's `../usr/lib/os-release`), are followed, as
--- beneath a grant that writes nothing. Beneath one that gives `c` they
--- are refused, since a program held to it may have put them there.
local function test_a_grant_that_writes_but_creates_nothing_plants_no_link(tmp: string)
  -- The system's link, root's in a directory only root writes, made as
  -- root of a user namespace of the test's own: it leads out of the
  -- grant, so only the system's is followed.
  local base = assert(sys.realpath(tmp))
  local work = base .. "/own"
  assert(Fs.mkdirs(work .. "/etc"))
  assert(Fs.mkdirs(base .. "/outside/usr"))
  assert(Fs.write(base .. "/outside/usr/f", "real\n"))
  assert(sys.symlink("../../outside/usr", work .. "/etc/lib"))
  assert(sys.chmod(work .. "/etc", 0x1ed))
  local f = work .. "/etc/lib/f"
  for _, letters in ipairs({ "r", "rw" }) do
    local held = as_root(base, work, letters, f)
    assert(held:find("restrict=true", 1, true) ~= nil and held:find("read=real\n", 1, true) ~= nil,
      letters .. ": " .. held)
  end
  local refused = as_root(base, work, "rwc", f)
  assert(refused:find("reached through link " .. work .. "/etc/lib, beneath grant " .. work .. ", which gives c", 1,
    true) ~= nil, refused)
  -- Not where another may write the link's directory, as in /tmp: a
  -- root-owned link may be moved there.
  assert(sys.chmod(work .. "/etc", 0x1ff))
  for _, letters in ipairs({ "r", "rw" }) do
    local moved = as_root(base, work, letters, f)
    assert(moved:find("reached through link " .. work .. "/etc/lib, which leads out of grant " .. work, 1, true) ~=
        nil, letters .. ": " .. moved)
  end
  -- A host root's start, whose program runs as a user of the pool, also
  -- follows the system's link.
  if sys.geteuid() == 0 then
    local at = ChildPolicy.nest_placed(tmp)
    local written = at.work .. "/written"
    assert(Fs.mkdirs(written .. "/etc"))
    assert(Fs.mkdirs(written .. "/usr"))
    assert(Fs.write(written .. "/usr/f", "real\n"))
    assert(sys.symlink("../usr", written .. "/etc/lib"))
    -- Writable by the user a root caller's program runs as, which the
    -- grant's `w` asks; `etc`, which holds the link, by root alone.
    assert(sys.chmod(written, 0x1ff))
    assert(sys.chmod(written .. "/etc", 0x1ed))
    local function grants(letters: string): {Sandbox.Grant}
      return { { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
        { path = written, letters = letters }, { path = written .. "/etc/lib/f", letters = "r" } }
    end
    local read = ChildPolicy.under(at.probe, { grants = grants("rw") }, at.work, { "cat", written .. "/usr/f" })
    assert(read.code == 0 and read.said == "real\n", tostring(read.code) .. ": " .. read.said)
    local why = ChildPolicy.refused(at.probe, { grants = grants("rwc") }, at.work)
    assert(why:find("reached through link " .. written .. "/etc/lib, beneath grant " .. written .. ", which gives c", 1, true) ~=
        nil, why)
  end
end
