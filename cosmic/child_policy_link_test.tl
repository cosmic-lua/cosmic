--- A grant beneath one that gives `c` (or, bound, is writable), reached
--- through a link there, is refused (core/sandbox_rules.c's `cosmic_grant_open`): a program
--- held to the writable grant may have planted the link, which would
--- redirect the nested grant to a file no grant gives (D052). Beneath
--- any other grant, a grant is reached through no link that leads out
--- of it and that is not the system's: an earlier sandbox may have
--- planted it, which a later policy cannot know. The system's own links,
--- root's in a directory only root writes, are followed, and so are
--- links beneath no grant.

local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")

--- As cosmic/child_policy_cap_test.tl: the temporary directory, and a
--- sandbox that nests.
Test.policy{
  env = { "TMPDIR" },
  grants = { { calls = "nest" } },
  requires = { "nest" },
}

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
  -- The system's link: root's, in a directory only root writes.
  if sys.geteuid() ~= 0 then Test.skip("only root makes a link the system's") end
  local at = ChildPolicy.nest_placed(tmp)
  local work = at.work .. "/written"
  assert(Fs.mkdirs(work .. "/etc"))
  assert(Fs.mkdirs(work .. "/usr"))
  assert(Fs.write(work .. "/usr/f", "real\n"))
  assert(sys.symlink("../usr", work .. "/etc/lib"))
  -- Writable by the user a root caller's program runs as, which the
  -- grant's `w` asks; `etc`, which holds the link, by root alone.
  assert(sys.chmod(work, 0x1ff))
  assert(sys.chmod(work .. "/etc", 0x1ed))
  local function grants(letters: string): {Sandbox.Grant}
    return { { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
      { path = work, letters = letters }, { path = work .. "/etc/lib/f", letters = "r" } }
  end
  local read = ChildPolicy.under(at.probe, { grants = grants("rw") }, at.work, { "cat", work .. "/usr/f" })
  assert(read.code == 0 and read.said == "real\n", tostring(read.code) .. ": " .. read.said)
  local why = ChildPolicy.refused(at.probe, { grants = grants("rwc") }, at.work)
  assert(why:find("reached through link " .. work .. "/etc/lib, beneath grant " .. work .. ", which gives c", 1, true) ~=
      nil, why)
end
