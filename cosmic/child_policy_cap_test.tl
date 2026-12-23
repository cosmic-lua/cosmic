--- [`Child.start`]'s `policy` with a cap ([`Sandbox.Cap`]) beneath a grant
--- that gives more (cosmic/child/hold.tl's `held_caps` and `with_caps`):
--- under `isolate` file a read-only bind over the grant's holds the cap's
--- path, for the program and for a sandbox it starts of its own; without
--- it the start is refused, since Landlock cannot take letters back. The
--- kernel's own verdict on live children: a fake
--- ([`cosmic.fake`]) started under the policy. They need a host that lets
--- a sandbox nest (`requires`); where this host gives no user namespace,
--- Landlock or seccomp each skips itself (Test.skip).

local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")

--- The temporary directory, which a start's root is built in, and `nest`,
--- since the sandboxes this test makes are roots a worker held by a
--- Landlock ruleset cannot build.
Test.policy{
  env = { "TMPDIR" },
  grants = { { calls = "nest" } },
  requires = { "nest" },
}

--- A working directory, writable, holding a `.git` with `config` and
--- `hooks`, and the fake to run in it: the grants a writing agent's tools
--- have, with `.git` capped to `r`.
local record Place
  probe: string
  work: string
  grants: {Sandbox.Grant}
end

local function placed(tmp: string): Place
  local at = ChildPolicy.nest_placed(tmp)
  local work = at.work .. "/rw"
  assert(Fs.mkdirs(work .. "/.git/hooks"))
  assert(Fs.write(work .. "/.git/config", "[core]\n"))
  assert(Fs.write(work .. "/a", "alpha\n"))
  for _, path in ipairs({ work .. "/.git", work .. "/.git/hooks" }) do
    assert(sys.chmod(path, 0x1ff))
  end
  for _, path in ipairs({ work .. "/.git/config", work .. "/a" }) do
    assert(sys.chmod(path, 0x1b6))
  end
  return { probe = at.probe, work = work, grants = {
    { path = at.probe, letters = "rx" }, { path = work, letters = "rwxc" },
    { at_most = work .. "/.git", letters = "r" }, { calls = "nest" } } }
end

local function test_a_cap_holds_its_path_read_only(tmp: string)
  local at = placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = at.grants }
  local read = ChildPolicy.under(at.probe, policy, at.work, { "cat", ".git/config" })
  assert(read.code == 0 and read.said == "[core]\n", tostring(read.code) .. ": " .. read.said)
  local wrote = ChildPolicy.under(at.probe, policy, at.work, { "create-and-cat", "b", "x" })
  assert(wrote.code == 0 and wrote.said == "x\n", tostring(wrote.code) .. ": " .. wrote.said)
  for _, case in ipairs({ { "append", ".git/config", "x" }, { "create", ".git/hooks/pre-commit", "x" },
      { "rename", ".git/config", "c" }, { "rename", "a", ".git/a" } }) do
    local refused = ChildPolicy.under(at.probe, policy, at.work, case)
    assert(refused.code ~= 0, table.concat(case, " ") .. ": " .. refused.said)
  end
  -- The cap's directory is a mount point, which no rename or remove takes.
  local moved = ChildPolicy.under(at.probe, policy, at.work, { "rename", ".git", "g" })
  assert(moved.code ~= 0, moved.said)
  assert(Fs.read(at.work .. "/.git/config")! == "[core]\n")
  assert(not Fs.status(at.work .. "/.git/hooks/pre-commit")!.exists)
end

--- A cap's path is held by name: a program granted `c` above it cannot
--- move a directory on its way aside and make a new one in its place,
--- which would leave the name the cap holds writable.
local function test_a_cap_holds_against_moving_its_directory(tmp: string)
  local at = placed(tmp)
  assert(Fs.mkdirs(at.work .. "/ci/deeper"))
  assert(Fs.write(at.work .. "/ci/deeper/pin", "kept\n"))
  for _, path in ipairs({ at.work .. "/ci", at.work .. "/ci/deeper" }) do
    assert(sys.chmod(path, 0x1ff))
  end
  local grants: mut {Sandbox.Grant} = { { at_most = at.work .. "/ci/deeper/pin", letters = "r" } }
  for _, grant in ipairs(at.grants) do
    grants[#grants + 1] = grant
  end
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = grants }
  for _, case in ipairs({ { "move-aside", "ci", "x", "deeper", "evil" },
      { "move-aside", "ci/deeper", "ci/y", "pin", "evil" } }) do
    local moved = ChildPolicy.under(at.probe, policy, at.work, case)
    -- Each directory on the way is a mount point, which no rename takes.
    assert(moved.code ~= 0 and moved.said:find("busy", 1, true) ~= nil, table.concat(case, " ") .. ": " .. moved.said)
    assert(Fs.read(at.work .. "/ci/deeper/pin")! == "kept\n", table.concat(case, " "))
  end
  -- A directory above a grant within another grant of `c` is held too: the
  -- inner grant's mount moves with it, as the cap's does.
  local inner: mut {Sandbox.Grant} = { { path = at.work .. "/ci/deeper", letters = "rwc" } }
  for _, grant in ipairs(grants) do
    inner[#inner + 1] = grant
  end
  local above = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = inner }, at.work,
    { "move-aside", "ci", "x", "deeper", "evil" })
  assert(above.code ~= 0 and above.said:find("busy", 1, true) ~= nil, tostring(above.code) .. ": " .. above.said)
  assert(Fs.read(at.work .. "/ci/deeper/pin")! == "kept\n")
  -- A sandbox the program starts of its own, granted `.` to write, binds
  -- what is mounted beneath it, so it cannot move the directory either.
  local scratch = assert(sys.realpath(tmp)) .. "/scratch"
  local nesting: mut {Sandbox.Grant} = { { path = scratch, letters = "rwc" }, { calls = "fork" } }
  for _, grant in ipairs(grants) do
    nesting[#nesting + 1] = grant
  end
  local nested = ChildPolicy.under(at.probe,
    { isolate = { "file" }, setup = { set_env = { TMPDIR = scratch } }, grants = nesting }, at.work,
    { "run-writing", at.probe, "move-aside", "ci", "x", "deeper", "evil" })
  assert(nested.code == 0 and nested.said:find("^exit 1\n") ~= nil and nested.said:find("busy", 1, true) ~= nil,
    tostring(nested.code) .. ": " .. nested.said)
  assert(Fs.read(at.work .. "/ci/deeper/pin")! == "kept\n")
  -- A directory beside the cap's path moves as before.
  assert(Fs.mkdirs(at.work .. "/other"))
  local beside = ChildPolicy.under(at.probe, policy, at.work, { "move-aside", "other", "o2", "f", "x" })
  assert(beside.code == 0, tostring(beside.code) .. ": " .. beside.said)
end

--- A grant beneath one that gives more is held to its letters by a mount
--- too, so no directory between the two may be moved from under it: with
--- no cap, through a link to the way there, and under `nest` or not. One
--- that gives as much holds nothing, and its directory moves.
local function test_a_lesser_grant_holds_against_moving_its_directory(tmp: string)
  local at = placed(tmp)
  assert(Fs.mkdirs(at.work .. "/sub/deeper/kept"))
  assert(Fs.write(at.work .. "/sub/deeper/kept/pin", "kept\n"))
  for _, dir in ipairs({ "/sub", "/sub/deeper", "/sub/deeper/kept" }) do
    assert(sys.chmod(at.work .. dir, 0x1ff))
  end
  local real = assert(sys.realpath(at.work))
  local link = assert(sys.realpath(tmp)) .. "/way"
  assert(sys.symlink(real .. "/sub/deeper", link))
  local held: {string} = { at.work .. "/sub/deeper/kept", link .. "/kept" }
  for _, path in ipairs(held) do
    for _, nests in ipairs({ true, false }) do
      local grants: mut {Sandbox.Grant} = { { path = at.probe, letters = "rx" }, { path = at.work, letters = "rwxc" },
        { path = path, letters = "r" } }
      if nests then grants[#grants + 1] = { calls = "nest" } end
      local policy: Sandbox.Policy = { isolate = { "file" }, grants = grants }
      local wrote = ChildPolicy.under(at.probe, policy, at.work, { "append", "sub/deeper/kept/pin", "x" })
      assert(wrote.code ~= 0, path .. ": " .. wrote.said)
      for _, case in ipairs({ { "move-aside", "sub", "x", "f", "evil" },
          { "move-aside", "sub/deeper", "sub/y", "f", "evil" } }) do
        local moved = ChildPolicy.under(at.probe, policy, at.work, case)
        assert(moved.code ~= 0 and moved.said:find("busy", 1, true) ~= nil,
          path .. " " .. table.concat(case, " ") .. ": " .. moved.said)
        assert(Fs.read(at.work .. "/sub/deeper/kept/pin")! == "kept\n", path .. " " .. table.concat(case, " "))
      end
    end
  end
  -- Shown at other names, and through a link on the host.
  assert(sys.symlink(real, link .. "s"))
  local shown = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = {
    { path = at.probe, letters = "rx" }, { path = "/view", from = link .. "s", letters = "rwxc" },
    { path = "/view/sub/deeper/kept", from = real .. "/sub/deeper/kept", letters = "r" } } }, "/",
    { "move-aside", "/view/sub", "/view/x", "f", "evil" })
  assert(shown.code ~= 0 and shown.said:find("busy", 1, true) ~= nil, tostring(shown.code) .. ": " .. shown.said)
  -- Beneath a writable path shown from elsewhere, itself beneath a writable one.
  local other = assert(sys.realpath(tmp)) .. "/other"
  assert(Fs.mkdirs(other .. "/kept"))
  local lesser: {Sandbox.Grant} = { { path = at.work .. "/sub/deeper/kept", letters = "r" },
    { at_most = at.work .. "/sub/deeper/kept", letters = "r" } }
  for i, grant in ipairs(lesser) do
    for _, letters in ipairs(if i == 1 then { "rwxc", "r" } else { "rwxc" } end) do
      local above = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = {
        { path = at.probe, letters = "rx" }, { path = at.work, letters = "rwxc" },
        { path = at.work .. "/sub/deeper", from = other, letters = letters }, grant } }, at.work,
        { "move-aside", "sub", "x", "f", "evil" })
      assert(above.code ~= 0 and above.said:find("busy", 1, true) ~= nil, tostring(i) .. letters .. ": " .. above.said)
    end
  end
  local same = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = {
    { path = at.probe, letters = "rx" }, { path = at.work, letters = "rwxc" },
    { path = at.work .. "/sub/deeper/kept", letters = "rwxc" } } }, at.work, { "move-aside", "sub", "x", "f", "y" })
  assert(same.code == 0, tostring(same.code) .. ": " .. same.said)
end

local function test_a_cap_holds_a_sandbox_the_program_starts(tmp: string)
  local at = placed(tmp)
  local scratch = assert(sys.realpath(tmp)) .. "/scratch"
  -- The sandbox the program starts builds its root in TMPDIR.
  local grants: mut {Sandbox.Grant} = { { path = scratch, letters = "rwc" }, { calls = "fork" } }
  for _, grant in ipairs(at.grants) do
    grants[#grants + 1] = grant
  end
  local policy: Sandbox.Policy = { isolate = { "file" }, setup = { set_env = { TMPDIR = scratch } }, grants = grants }
  -- The program grants its own sandbox `.` to write: the cap's bind is
  -- part of what it binds there, and stays read-only.
  local nested = ChildPolicy.under(at.probe, policy, at.work,
    { "run-writing", at.probe, "append", ".git/config", "x" })
  assert(nested.code == 0 and nested.said:find("^exit 1\n") ~= nil, tostring(nested.code) .. ": " .. nested.said)
  local beside = ChildPolicy.under(at.probe, policy, at.work, { "run-writing", at.probe, "create", "c", "y" })
  assert(beside.code == 0 and beside.said:find("^exit 0\n") ~= nil, tostring(beside.code) .. ": " .. beside.said)
  assert(Fs.read(at.work .. "/.git/config")! == "[core]\n")
end

--- A cap that leaves `rx` beneath one that leaves `r` runs nothing: the
--- outer cap's noexec holds the inner bind too.
local function test_a_cap_beneath_a_cap_runs_nothing_it_did_not(tmp: string)
  local at = placed(tmp)
  assert(Fs.write(at.work .. "/.git/hooks/p", assert(Fs.read(at.probe))))
  assert(sys.chmod(at.work .. "/.git/hooks/p", 0x1ed))
  local grants: mut {Sandbox.Grant} = { { at_most = at.work .. "/.git/hooks", letters = "rx" }, { calls = "fork" } }
  for _, grant in ipairs(at.grants) do
    grants[#grants + 1] = grant
  end
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = grants }
  local ran = ChildPolicy.under(at.probe, policy, at.work, { "run-program", at.work .. "/.git/hooks/p", "print", "hi" })
  assert(ran.code ~= 0, ran.said)
  -- Without the cap above, the inner one runs it.
  local alone: mut {Sandbox.Grant} = {}
  for _, grant in ipairs(grants) do
    if not (grant is Sandbox.Cap and grant.letters == "r") then alone[#alone + 1] = grant end
  end
  local runs = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = alone }, at.work,
    { "run-program", at.work .. "/.git/hooks/p", "print", "hi" })
  assert(runs.code == 0, tostring(runs.code) .. ": " .. runs.said)
end

local function test_a_cap_named_relatively_holds_too(tmp: string)
  local at = placed(tmp)
  local grants: mut {Sandbox.Grant} = {}
  for _, grant in ipairs(at.grants) do
    if grant is Sandbox.Cap then
      grants[#grants + 1] = { at_most = ".git", letters = "r" }
    else
      grants[#grants + 1] = grant
    end
  end
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = grants }
  local refused = ChildPolicy.under(at.probe, policy, at.work, { "append", ".git/config", "x" })
  assert(refused.code ~= 0, refused.said)
  assert(Fs.read(at.work .. "/.git/config")! == "[core]\n")
end

local function test_a_live_cap_needs_isolate_file(tmp: string)
  local at = placed(tmp)
  local grants: mut {Sandbox.Grant} = {}
  for _, grant in ipairs(at.grants) do
    if not grant is Sandbox.Calls then grants[#grants + 1] = grant end
  end
  local why = ChildPolicy.refused(at.probe, { grants = grants }, at.work)
  assert(why:find("add isolate \"file\"", 1, true) ~= nil, why)
end

local function test_a_cap_through_a_link_is_refused(tmp: string)
  local at = placed(tmp)
  assert(sys.symlink(at.work .. "/.git", at.work .. "/link"))
  local grants: mut {Sandbox.Grant} = {}
  for _, grant in ipairs(at.grants) do
    if grant is Sandbox.Cap then
      grants[#grants + 1] = { at_most = at.work .. "/link", letters = "r" }
    else
      grants[#grants + 1] = grant
    end
  end
  local why = ChildPolicy.refused(at.probe, { isolate = { "file" }, grants = grants }, at.work)
  assert(why:find("is reached through a link", 1, true) ~= nil, why)
  local missing: mut {Sandbox.Grant} = {}
  for _, grant in ipairs(at.grants) do
    if grant is Sandbox.Cap then
      missing[#missing + 1] = { at_most = at.work .. "/none", letters = "r" }
    else
      missing[#missing + 1] = grant
    end
  end
  local absent = ChildPolicy.refused(at.probe, { isolate = { "file" }, grants = missing }, at.work)
  assert(absent:find("a cap names what is there", 1, true) ~= nil, absent)
end

-- D081: a grant named through a link meets no cap by name, so it is
-- refused where its real path is above a cap or beneath one.
local function test_a_grant_through_a_link_past_a_cap_is_refused(tmp: string)
  local at = placed(tmp)
  local link = at.work .. "-link"
  assert(sys.symlink(at.work, link))
  local hooks = at.work .. "-hooks"
  assert(sys.symlink(at.work .. "/.git/hooks", hooks))
  for _, swap in ipairs({ { from = at.work, to = link }, { from = "", to = hooks } }) do
    local grants: mut {Sandbox.Grant} = {}
    for _, grant in ipairs(at.grants) do
      if grant is Sandbox.Path and grant.path == swap.from then
        grants[#grants + 1] = { path = swap.to, letters = "rwxc" }
      else
        grants[#grants + 1] = grant
      end
    end
    if swap.from == "" then grants[#grants + 1] = { path = swap.to, letters = "rwc" } end
    local why = ChildPolicy.refused(at.probe, { isolate = { "file" }, grants = grants }, at.work)
    assert(why:find("is reached through a link", 1, true) ~= nil and why:find(swap.to, 1, true) ~= nil, why)
  end
  -- From a host path past the cap: the same.
  local from: mut {Sandbox.Grant} = {}
  for _, grant in ipairs(at.grants) do
    from[#from + 1] = grant
  end
  from[#from + 1] = { path = "/w", from = at.work, letters = "rwc" }
  local why = ChildPolicy.refused(at.probe, { isolate = { "file" }, grants = from }, at.work)
  assert(why:find("or from " .. at.work, 1, true) ~= nil, why)
  -- One that gives no letter the cap leaves out holds nothing back: it starts.
  local reads: mut {Sandbox.Grant} = {}
  for _, grant in ipairs(at.grants) do
    reads[#reads + 1] = grant
  end
  reads[#reads + 1] = { path = hooks, letters = "r" }
  local read = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = reads }, at.work, { "cat", ".git/config" })
  assert(read.code == 0, tostring(read.code) .. ": " .. read.said)
end
