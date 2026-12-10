--- A grant beneath one that gives `w` or `c`, reached through a link
--- there, is refused (core/sandbox_rules.c's `cosmic_grant_open`): a program
--- held to the writable grant may have planted the link, which would
--- redirect the nested grant to a file no grant gives (D052). A grant
--- whose own path is a link, with no writable grant above it, is followed
--- as before: a later policy that writes no tree above it is not held
--- (what an earlier sandbox wrote there is not known).

local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("build.child_policy_fixture")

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
    local said = if #isolate > 0 then "reached through a link beneath a grant" else
      "reached through a link beneath grant " .. work end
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
    assert(why:find("reached through a link beneath", 1, true) ~= nil, why)
  end
  -- The same link, granted where no writable grant lies above it, is followed.
  local read = ChildPolicy.under(at.probe, { grants = { { path = at.probe, letters = "rx" },
    { path = work .. "/tools", letters = "r" } } }, at.work, { "cat", work .. "/tools/key" })
  assert(read.code == 0 and read.said == "TOPSECRET\n", tostring(read.code) .. ": " .. read.said)
end
