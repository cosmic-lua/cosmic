--- [`Child.start`]'s `policy` and the user its child runs as for a root
--- caller (cosmic/child/init.tl): a user of a range of its own, never root, the
--- files it cannot use mounted idmapped or refused. The kernel's own verdict
--- on live children: the child is a fake built from
--- internal/build/child_policy_fake.tl, a static program that runs the case its
--- args name.
---
--- A root caller's paths need a root that holds CAP_SETUID, CAP_SETGID,
--- CAP_SETFCAP and CAP_SYS_ADMIN and a user namespace mapping the ids a
--- sandbox's user is chosen from (`requires` asks for `nest`), and a worker
--- that is root itself, which no sandboxed worker is, and none of CI's
--- runners: where the worker is not root each test skips (Test.skip). They
--- run in a run that is not sandboxed, as root
--- (`COSMIC_TEST_SANDBOX=0 cosmic test`).
-- .github/scripts/root-tests.sh runs this module as root on CI's linux-x86_64
-- leg, in a container that may make idmapped mounts (leg-shell --admin).
-- TODO: require `root`, and that the worker is, once a CI leg promises
-- `root` (ci/capabilities.json; internal/build/tree_checks/ refuses a
-- name no leg promises) and a requirement names the worker's user: `root`
-- is the runner's, and a root run that sandboxes its workers starts each as
-- a user of its own, so it would pass `root` and still skip every test here.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local searchable = require("internal.build.searchable")
local ChildPolicy = require("internal.build.child_policy_fixture")

--- The temporary directory. `nests`: a policy's isolation makes a root of
--- its own, which a worker held by a Landlock ruleset cannot.
Test.policy{
  grants = { { calls = "nest" } },
  env = { "TMPDIR" },
  requires = { "nest" },
}

--- A permission mode written in octal.
local function octal(text: string): integer
  return assert(math.tointeger(tonumber(text, 8)))
end

--- The user ids a `Uid:` line of /proc/self/status lists, as a fake
--- prints them for `status-field Uid`: real, effective, saved and
--- filesystem.
local function uids(said: string): {integer}
  local found: mut {integer} = {}
  for number in said:gmatch("%d+") do
    found[#found + 1] = assert(math.tointeger(tonumber(number)))
  end
  return found
end

--- Skips the test where this worker is not root, as a root caller's tests need:
--- every sandboxed worker's case.
local function skip_unless_root()
  if sys.getuid() ~= 0 then
    Test.skip("this worker is not root: a root run sandboxes its workers as users of their own")
  end
end

--- The pool a root caller's users are chosen from: [`Sandbox.user_id`]'s
--- first id and last for this process's own maps.
local function pool(): integer, integer
  local uid_map = assert(Fs.read("/proc/self/uid_map"))
  local gid_map = assert(Fs.read("/proc/self/gid_map"))
  local first = assert(Sandbox.user_id(uid_map, gid_map, 0))
  return first, first + 4095
end

local function test_a_root_caller_runs_its_child_as_a_user_of_a_range_of_its_own(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local first, last = pool()
  for _, isolate in ipairs({ { "proc" }, { "file" } }) do
    local ran = ChildPolicy.under(at.probe, { isolate = isolate, grants = { { path = at.probe, letters = "rx" }, -- checked: not_assignable
      { path = at.work, letters = "r" } } }, at.work, { "status-field", "Uid", "Gid" })
    assert(ran.code == 0, ran.said)
    local ids = uids(ran.said)
    assert(#ids == 8, ran.said)
    for _, id in ipairs(ids) do
      assert(id ~= 0 and id >= first and id <= last, "isolate " .. tostring(#isolate) .. ": " .. ran.said)
    end
    assert(ids[1] == ids[5], ran.said)
  end
end

--- A root caller's policy that makes no namespace gives root up for its
--- user directly, in this process's own user namespace, so it starts
--- where a container masks /proc, whose procfs of a sandbox's own is
--- refused: that refusal fails this test rather than skipping it.
local function test_a_root_caller_s_policy_with_no_namespace_drops_to_a_pool_user(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  searchable.share(at.work)
  local first, last = pool()
  local result, why = Child.run({ at.probe, "ids-and-create" },
    { timeout_ns = Child.FOREVER, policy = { grants = { { path = at.probe, letters = "rx" }, { path = at.work, letters = "rwc" },
      { path = "/proc", letters = "r" } } },
      cwd = at.work, stdout = "capture", stderr = "stdout" })
  if result == nil then
    if why.message:find("own /proc", 1, true) == nil and ChildPolicy.unsandboxable(tostring(why)) then
      Test.skip(tostring(why))
      return
    end
    error("the start was refused: " .. tostring(why))
  end
  local said = result.stdout or ""
  assert(result.code == 0, said)
  local ids = uids(said:match("^(.-\n.-\n)") or "")
  assert(#ids == 8, said)
  for _, id in ipairs(ids) do
    assert(id ~= 0 and id >= first and id <= last, said)
  end
  assert(ids[1] == ids[5], said)
  -- No user namespace of its own: it has this process's maps.
  local own_map = assert(Fs.read("/proc/self/uid_map"))
  assert(said:find(own_map, 1, true) ~= nil, "a user namespace of its own: " .. said)
  local made = assert(sys.stat(at.work .. "/made"))
  assert(made.uid == ids[1] and made.gid == ids[5], "made is " .. tostring(made.uid) .. ":" .. tostring(made.gid))
end

--- A user a root caller names is the same every start and owns what it
--- owns on the host: a directory of its own, closed to everyone else, is
--- its to read and write without `isolate` "file", and what one start
--- makes the next one changes.
local function test_a_root_caller_s_named_user_owns_its_files_from_start_to_start(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local named = 4242
  local dir = tmp .. "/theirs"
  assert(Fs.mkdirs(dir))
  assert(Fs.write(dir .. "/inside", "secret\n"))
  assert(sys.chown(dir, named, named))
  assert(sys.chown(dir .. "/inside", named, named))
  assert(sys.chmod(dir, octal("700")))
  assert(sys.chmod(dir .. "/inside", octal("600")))
  local policy: Sandbox.Policy = { setup = { user = named }, grants = { { path = at.probe, letters = "rx" },
    { path = dir, letters = "rwc" }, { path = "/proc", letters = "r" } } }
  for round = 1, 2 do
    local result, why = Child.run({ at.probe, "uid-read-append", dir, tostring(round) }, { timeout_ns = Child.FOREVER, policy = policy, cwd = at.work, stdout = "capture",
      stderr = "stdout" })
    assert(result ~= nil, "the start was refused: " .. tostring(why))
    local said = result.stdout or ""
    assert(result.code == 0, said)
    local ids = uids(said:match("^(.-\n)") or "")
    assert(#ids == 4 and ids[1] == named and ids[4] == named, said)
    assert(said:find("secret", 1, true), said)
  end
  local text, _ = Fs.read(dir .. "/made")
  assert(text == "1\n2\n", tostring(text))
  local made = assert(sys.stat(dir .. "/made"))
  assert(made.uid == named and made.gid == named, tostring(made.uid) .. ":" .. tostring(made.gid))
end

local function test_a_root_caller_may_not_name_a_user_of_the_pool(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local first = pool()
  local why = ChildPolicy.refused(at.probe, { setup = { user = first + 7 }, grants = { { path = at.probe, letters = "rx" } } },
    at.work)
  assert(why:find("^child: start: sandbox: user ") and why:find("of the pool", 1, true), why)
end

local function test_a_root_caller_s_named_user_and_group_hold_under_isolation(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local ran = ChildPolicy.under(at.probe, { isolate = { "proc" }, setup = { user = 4242, group = 4343 }, grants = {
    { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" } } }, at.work,
    { "status-field", "Uid", "Gid" })
  assert(ran.code == 0, ran.said)
  local ids = uids(ran.said)
  assert(#ids == 8 and ids[1] == 4242 and ids[4] == 4242 and ids[5] == 4343 and ids[8] == 4343,
    ran.said)
end

local function test_a_root_caller_s_concurrent_sandboxes_run_as_different_users(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "proc" }, grants = { { path = at.probe, letters = "rx" },
    { path = at.work, letters = "r" } } }
  local running: mut {Child.Handle} = {}
  for i = 1, 3 do
    local handle, why = Child.start({ at.probe, "uid-then-sleep", "300" },
      { timeout_ns = Child.FOREVER, policy = policy, cwd = at.work, stdout = "capture", stderr = "stdout" })
    if handle == nil then
      Test.skip(tostring(why))
      return
    end
    running[i] = handle
  end
  local seen: mut {integer:boolean} = {}
  for _, handle in ipairs(running) do
    local result = assert(handle:wait())
    local id = uids(result.stdout or "")[1]
    assert(id ~= nil and id ~= 0 and seen[id] ~= true, tostring(id))
    seen[id] = true
  end
end

local function test_a_root_caller_s_tmp_is_its_child_s_to_write(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local ran = ChildPolicy.under(at.probe, { isolate = { "proc" }, setup = { tmp = true }, grants = {
    { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" } } }, at.work,
    { "tmp-create-and-cat" })
  assert(ran.code == 0 and ran.said == "x\n", tostring(ran.code) .. ": " .. ran.said)
end

local function test_a_root_caller_s_grant_open_to_everyone_is_used_as_it_is(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  assert(Fs.write(at.work .. "/data", "open\n"))
  assert(sys.chmod(at.work .. "/data", octal("644")))
  local ran = ChildPolicy.under(at.probe, { isolate = { "proc" }, grants = { { path = at.probe, letters = "rx" },
    { path = at.work, letters = "r" } } }, at.work, { "cat", "data" })
  assert(ran.code == 0 and ran.said == "open\n", ran.said)
end

--- A directory only its owner may use, holding a file, in `tmp`.
local function closed(tmp: string, name: string): string
  local dir = tmp .. "/" .. name
  assert(Fs.mkdirs(dir))
  assert(Fs.write(dir .. "/inside", "secret\n"))
  assert(sys.chmod(dir, octal("700")))
  return dir
end

--- Under `isolate` "file" a named user's grant of another owner's closed
--- tree is mounted so that owner's files are its own; its own files there
--- show as the owner's, written and read as their mode lets everyone --
--- their own group shows as the owner's, which the user is not in -- and
--- stay its own on the host; a third user's are read as their mode lets
--- everyone and never written.
local function test_a_root_caller_s_named_user_meets_its_own_files_as_the_owner_s_through_an_idmap(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local dir = closed(tmp, "theirs")
  assert(sys.chown(dir, 2000, 2000))
  assert(sys.chown(dir .. "/inside", 2000, 2000))
  local function owned(name: string, owner: integer, mode: string)
    assert(Fs.write(dir .. "/" .. name, name .. "\n"))
    assert(sys.chown(dir .. "/" .. name, owner, owner))
    assert(sys.chmod(dir .. "/" .. name, octal(mode)))
  end
  owned("open", 4242, "666")
  owned("shut", 4242, "600")
  owned("grouped", 4242, "660")
  owned("third", 3000, "666")
  local policy: Sandbox.Policy = { isolate = { "file" }, setup = { user = 4242 }, grants = {
    { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
    { path = dir, letters = "rw" } } }
  local ran = ChildPolicy.under(at.probe, policy, at.work, { "read-append-read", dir })
  assert(ran.code == 0 and ran.said == "secret\nopen\nmore\nthird\n", tostring(ran.code) .. ": " .. ran.said)
  local open = assert(sys.stat(dir .. "/open"))
  assert(open.uid == 4242 and open.gid == 4242, "open is " .. tostring(open.uid) .. ":" .. tostring(open.gid))
  local shut = ChildPolicy.under(at.probe, policy, at.work, { "cat", dir .. "/shut" })
  assert(shut ~= nil and shut.code ~= 0 and shut.said:find("Permission denied", 1, true) ~= nil, shut.said) -- checked: compare_disjoint
  local grouped = ChildPolicy.under(at.probe, policy, at.work, { "cat", dir .. "/grouped" })
  assert(grouped ~= nil and grouped.code ~= 0 and grouped.said:find("Permission denied", 1, true) ~= nil, -- checked: compare_disjoint
    grouped.said)
  local third = ChildPolicy.under(at.probe, policy, at.work, { "append", dir .. "/third", "more" })
  assert(third ~= nil and third.code ~= 0 and third.said:find("Permission denied", 1, true) ~= nil, third.said) -- checked: compare_disjoint
end

local function test_a_root_caller_s_closed_grant_is_idmapped_under_isolate_file(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local dir = closed(tmp, "closed")
  local before = assert(sys.stat(dir))
  local ran = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = {
    { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
    { path = dir, letters = "rwc" } } }, at.work,
    { "read-create", dir, "again" })
  assert(ran.code == 0 and ran.said == "secret\ny\n", tostring(ran.code) .. ": " .. ran.said)
  -- What it made is the owner's on the host, not the sandbox's user's.
  local made = assert(sys.stat(dir .. "/made"))
  assert(made.uid == before.uid and made.gid == before.gid,
    "owned by " .. tostring(made.uid) .. ":" .. tostring(made.gid) .. ", not " .. tostring(before.uid) .. ":" .. tostring(before.gid))
  assert(before.mode == assert(sys.stat(dir)).mode)
end

local function test_a_root_caller_s_closed_read_only_grant_is_idmapped_and_stays_read_only(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local dir = closed(tmp, "closed")
  local ran = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = {
    { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
    { path = dir, letters = "r" } } }, at.work,
    { "read-create", dir })
  assert(ran.code == 1 and ran.said:find("secret", 1, true) ~= nil, tostring(ran.code) .. ": " .. ran.said)
  assert(not assert(Fs.status(dir .. "/made")).exists)
end

--- A closed file of a file system that gives no idmapped mount -- procfs
--- here, as an overlay or a network file system may not -- fails the start,
--- which names it and what such a mount needs.
local function test_a_root_caller_s_closed_grant_where_nothing_is_idmapped_fails_naming_it(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local file: string? = nil
  for _, path in ipairs({ "/proc/vmallocinfo", "/proc/kpageflags", "/proc/slabinfo", "/proc/timer_list" }) do
    local st = sys.stat(path)
    if st ~= nil and st.kind == "file" and st.uid == 0 and st.mode & octal("77") == 0 then
      file = path
      break
    end
  end
  if file == nil then
    Test.skip("this host's /proc shows no file that only root may read")
    return
  end
  local result, failure = Child.run({ at.probe, "cat", file }, { timeout_ns = Child.FOREVER, cwd = at.work, policy = {
    isolate = { "file" }, grants = {
      { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" }, { path = file, letters = "r" } } } })
  assert(result == nil, "a file of procfs was mounted idmapped")
  -- A host that refuses the namespaces, or the mounts, says that first.
  local why = failure.message
  if why:find("an idmapped mount of", 1, true) == nil and ChildPolicy.unsandboxable(why) then
    Test.skip(why)
    return
  end
  assert(why:find("an idmapped mount of " .. file .. " was refused", 1, true) ~= nil and
      why:find("a file system that supports idmapped mounts", 1, true) ~= nil, why)
end

local function test_a_root_caller_s_closed_grant_fails_naming_it_without_isolate_file(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local dir = closed(tmp, "closed")
  for _, letters in ipairs({ "r", "rwc" }) do
    local why = ChildPolicy.refused(at.probe, { isolate = { "proc" }, grants = {
      { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
      { path = dir, letters = letters } } }, at.work)
    assert(why:find("^child: start: sandbox: grant ") and why:find(dir, 1, true), why)
    assert(why:find("isolate \"file\"", 1, true) and why:find("owned by user", 1, true), why)
    assert(why:find("a user other than root", 1, true), why)
  end
end

local function test_a_root_caller_s_grant_no_one_may_use_fails_naming_it(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local locked = tmp .. "/locked"
  assert(Fs.write(locked, "x"))
  assert(sys.chmod(locked, octal("200")))
  for _, isolate in ipairs({ { "proc" }, { "file" } }) do
    local why = ChildPolicy.refused(at.probe, { isolate = isolate, grants = { -- checked: not_assignable
      { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
      { path = locked, letters = "r" } } }, at.work)
    assert(why:find("^child: start: sandbox: grant ") and why:find(locked, 1, true), why)
    assert(why:find("does not give its owner the right to read", 1, true), why)
  end
end

local function test_a_root_caller_s_directory_above_a_grant_it_cannot_search_fails_naming_it(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  local shut = tmp .. "/shut"
  assert(Fs.mkdirs(shut .. "/in"))
  assert(sys.chmod(shut .. "/in", octal("755")))
  assert(sys.chmod(shut, octal("700")))
  local why = ChildPolicy.refused(at.probe, { isolate = { "proc" }, grants = {
    { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
    { path = shut .. "/in", letters = "r" } } }, at.work)
  assert(why:find(shut, 1, true) and why:find("search", 1, true), why)
  assert(why:find("a user other than root", 1, true), why)
  -- Under isolate file the root holds the grant without walking to it.
  local ran = ChildPolicy.under(at.probe, { isolate = { "file" }, grants = {
    { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" },
    { path = shut .. "/in", letters = "r" } } }, at.work, { "ls", shut .. "/in" })
  assert(ran.code == 0, ran.said)
end

local function test_a_root_caller_s_tmp_beneath_a_directory_it_cannot_search_fails_naming_tmpdir(tmp: string)
  skip_unless_root()
  local at = ChildPolicy.placed(tmp)
  -- TMPDIR is this test's own directory, which the start makes `tmp`'s in.
  local tmpdir = assert(sys.getenv("TMPDIR"))
  assert(sys.chmod(tmpdir, octal("700")))
  local grants: {Sandbox.Grant} = { { path = at.probe, letters = "rx" }, { path = at.work, letters = "r" } }
  local why = ChildPolicy.refused(at.probe, { isolate = { "proc" }, setup = { tmp = true }, grants = grants }, at.work)
  assert(why:find("^child: start: sandbox: tmp makes its directory in TMPDIR", 1) and
      why:find(tmpdir, 1, true) and why:find("isolate", 1, true), why)
  -- Under isolate file /tmp is the sandbox's own tmpfs, whatever TMPDIR is.
  local ran = ChildPolicy.under(at.probe, { isolate = { "file" }, setup = { tmp = true }, grants = grants }, at.work,
    { "create", "/tmp/made", "z" })
  assert(ran.code == 0, ran.said)
end
