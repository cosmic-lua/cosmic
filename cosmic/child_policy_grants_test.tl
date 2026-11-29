--- The most grants a start takes, held by a child that is made with them
--- ([`Child.start`]'s `policy` with `isolate` "file", cosmic/child/init.tl).
--- Its own module: the child's root binds every grant, and a bind costs
--- the host a little, so the start of the most takes seconds on a slow
--- runner. A module's `timeout` is for that, and holds no other test to it.
--- The refusal that comes before a child is checked in
--- cosmic/child_policy_anywhere_test.tl as well.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local searchable = require("build.searchable")
local confine = require("build.confine")
local Fake = require("cosmic.fake")
local ChildPolicy = require("build.child_policy_fixture")

--- As cosmic/child_policy_isolate_test.tl: the system's files, the temporary
--- directory, and a sandbox that nests (a root of its own cannot be made
--- under a worker held by a Landlock ruleset).
Test.policy{
  profiles = { "system" },
  grants = { { calls = "nest" } },
  env = { "TMPDIR" },
  requires = { "nest" },
  timeout = 120,
}

--- A start takes a grant for each path a sandbox unveils (`UNVEIL_MAX`), as
--- a supervised test process is given one for each file of its closure,
--- less the /proc its root adds: the most that leaves is all there in the
--- child, and one more is refused, naming the most.
local function test_a_start_takes_as_many_grants_as_a_sandbox_unveils_paths_less_its_proc(tmp: string)
  local probe = assert(Fake.build(searchable.open(tmp) .. "/fake", ChildPolicy.FAKE))
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  -- One file, granted under a name for each of the rest: the host has none
  -- to make, and the list is built once.
  local source = tmp .. "/source"
  assert(Fs.write(source, "x"))
  local most = confine.unveil_max - 1
  --- `count` grants: the program and the directory, and a name each of the rest.
  local function grants(count: integer): {Sandbox.Grant}
    local out: mut {Sandbox.Grant} = { { path = probe, letters = "rx" }, { path = work, letters = "r" } }
    for i = 1, count - 2 do
      out[#out + 1] = { path = "/many/f" .. tostring(i), letters = "r", from = source }
    end
    return out
  end
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = grants(most) }
  local read = ChildPolicy.under(probe, policy, work, { "cat", "/many/f1", "/many/f" .. tostring(most - 2) })
  assert(read.code == 0, tostring(most) .. " grants: " .. tostring(read.code) .. ": " .. read.said)
  assert(read.said == "xx", tostring(most) .. " grants: " .. read.said)
  local none, why = Child.start({ probe, "print", "hi" },
    { timeout_ns = Child.FOREVER, policy = { isolate = { "file" }, grants = grants(most + 1) }, cwd = work })
  assert(none == nil, "a start over the most was made")
  assert(why.message:find("^child: start: sandbox: grants: "), why)
  assert(why.message:find("/proc is one more", 1, true), why)
  assert(why.message:find("takes, " .. tostring(most) .. ";", 1, true), why)
end
