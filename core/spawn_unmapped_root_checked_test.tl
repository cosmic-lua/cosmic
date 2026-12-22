--- The directory an unmapped child's root is built on is removed once
--- the child ends, whatever the child left in it. A child is unmapped where root of a user namespace not
--- the host's, having given CAP_SETFCAP up, starts it unveiled: the
--- kernel refuses the write that would map root again (core/sandbox_root.c's
--- `map_ids`). The checked core's fault point "map_root" stands for that
--- refusal, so this module requires `checked`; the starter is this
--- program, made root in a user namespace of its own, so it requires
--- `userns`, and `nest`, as an unveiled child gets a root of its own.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Fake = require("cosmic.fake")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.syscalls_tool_fake")

Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { calls = "nest" } },
  requires = { "checked", "userns", "nest" },
}

local process = require("internal.cosmic.process")

--- The directories a start made to build a root on in TMPDIR, by name.
local function root_names(): {string:boolean}
  local entries = assert(sys.readdir(assert(Env.get("TMPDIR"))))
  local names: mut {string:boolean} = {}
  for name, _ in pairs(entries) do
    if name:find("^cosmic%-root%-") ~= nil then names[name] = true end
  end
  return names
end

--- How many directories a start made to build a root on are in TMPDIR.
local function roots(): integer
  local count = 0
  for _, _ in pairs(root_names()) do
    count = count + 1
  end
  return count
end

--- Starts the fake `probe`, as the case `case` says, unveiled and unmapped,
--- and says what the child "unmapped root" says of it.
local function starts(probe: string, case: string): integer
  local reads: mut {string} = { probe }
  for _, path in ipairs({ "/proc", "/dev/null" }) do
    if sys.stat(path) ~= nil then reads[#reads + 1] = path end
  end
  local swap = case == "swap"
  local words: {string} = if case == "litter" then { "litter", "10", "1500" } elseif case == "many" then { "litter", "3000", "1" }
    elseif case == "execs" or case == "raced" then { "litter", "3000", "1" }
    elseif case == "unwaited" or case == "exits" or case == "forks" then { "sleep", "30000" } else { "mirrored", "/tmp" } end
  local argv: mut {string} = { probe }
  for _, word in ipairs(words) do argv[#argv + 1] = word end
  local tmpdir = assert(Env.get("TMPDIR"))
  local earlier = root_names()
  local before = roots()
  -- A place whose name the removal gives a directory it moves, and which
  -- is not empty: a deep tree's removal passes over it.
  local binds: {process.Bind}? = nil
  if case == "litter" then binds = { { path = "/dev/null", at = "/hoisted-0/a/kept", idmap = false } } end
  testing.fail_at("map_root")
  local pid, _, start_errno = process.spawn({ path = probe, argv = argv, cwd = if case == "fails" then "/none" else "/" end,
    sandbox = { unveil = { reads = reads, binds = binds }, offline = true } })
  if case == "fails" then
    -- The root is built before the program's directory is entered.
    print("unfired=" .. tostring(testing.fail_at()))
    print("refused=" .. tostring(pid == nil and start_errno == sys.ENOENT))
    print("ended=" .. tostring(roots() - before))
    return 0
  end
  if pid == nil then
    print("setup_start=" .. tostring(start_errno))
    return 0
  end
  print("unfired=" .. tostring(testing.fail_at()))
  print("running=" .. tostring(roots() - before))
  if case == "unwaited" then return 0 end
  if case == "exits" then sys.exit(0) end
  if case == "forks" then
    -- A copy removes the root of a child of its own, and not its parent's.
    local copy = assert(process.fork(false))
    if copy == 0 then
      testing.fail_at("map_root")
      local own = process.spawn({ path = probe, argv = argv, cwd = "/",
        sandbox = { unveil = { reads = reads }, offline = true } })
      assert(own ~= nil)
      print("copy=" .. tostring(roots() - before))
      sys.exit(0)
    end
    assert(process.waitpid(copy, false))
    print("ended=" .. tostring(roots() - before))
    return 0
  end
  if swap then
    -- Another directory in the root's place, as a child given a grant
    -- above it could put there, is not the root's and stays.
    for name, _ in pairs(root_names()) do
      if not (earlier[name] == true) then
        local at = tmpdir .. "/" .. name
        assert(sys.rename(at, at .. ".moved"))
        assert(sys.mkdir(at))
        assert(Fs.write(at .. "/kept", "k"))
      end
    end
  end
  if case == "litter" then
    -- A child given TMPDIR could close its root to its starter; its end
    -- is watched for first, as it stands on that directory.
    local watch = assert(process.exit_watch(pid))
    assert(Poll.readable(watch, Clock.seconds(20)))
    assert(sys.close(watch))
    for name, _ in pairs(root_names()) do
      if not (earlier[name] == true) then assert(sys.chmod(tmpdir .. "/" .. name, 0)) end
    end
  elseif case == "starved" then
    testing.fail_at("remove_root")
  end
  if case == "raced" then
    -- Two roots the waits leave part of: the first, and one that a
    -- process of the same user, as another sandbox could be, keeps
    -- filling with the names the removal gives.
    local others = root_names()
    testing.fail_at("map_root")
    local filled = assert(process.spawn({ path = probe, argv = argv, cwd = "/",
      sandbox = { unveil = { reads = reads }, offline = true } }))
    local at = ""
    for name, _ in pairs(root_names()) do
      if not (others[name] == true) then at = tmpdir .. "/" .. name end
    end
    local writer = assert(process.fork(false))
    if writer == 0 then
      local number = 0
      while sys.stat(at) ~= nil do
        local moved = at .. "/hoisted-" .. tostring(number)
        local _, _ = sys.mkdir(moved)
        local _, _ = sys.mkdir(moved .. "/a")
        local _, _ = sys.mkdir(moved .. "/a/b")
        number = number + 1
      end
      sys.exit(0)
    end
    assert(Clock.sleep(Clock.ms(300)))
    assert(process.waitpid(pid, false))
    assert(process.waitpid(filled, false))
    -- How many of the first are there: of those of `others` made here.
    local function first(): integer
      local count = 0
      for name, _ in pairs(others) do
        if not (earlier[name] == true) and sys.stat(tmpdir .. "/" .. name) ~= nil then count = count + 1 end
      end
      return count
    end
    print("waited=" .. tostring(first()))
    local began = Clock.monotonic_ns()
    local next_pid = assert(process.spawn({ path = probe, argv = { probe, "exit", "0" }, cwd = "/",
      sandbox = { unveil = { reads = reads }, offline = true } }))
    print("held_ms=" .. tostring((Clock.monotonic_ns() - began) // 1000000))
    print("filled=" .. tostring(sys.stat(at) ~= nil))
    print("other=" .. tostring(first()))
    assert(process.waitpid(next_pid, false))
    assert(sys.kill(writer, sys.SIGKILL))
    assert(process.waitpid(writer, false))
    return 0
  end
  local ended = assert(process.waitpid(pid, false))
  print("code=" .. tostring(ended.code))
  print("ended=" .. tostring(roots() - before))
  if case == "execs" then
    local _, _ = sys.execve(probe, { probe, "exit", "0" }, {})
    return 1
  end
  if case == "many" then
    -- A copy's exit leaves its parent what the wait left.
    local copy = assert(process.fork(false))
    if copy == 0 then sys.exit(0) end
    assert(process.waitpid(copy, false))
    print("copied=" .. tostring(roots() - before))
  end
  if case == "many" or case == "litter" or case == "starved" then
    -- The next start removes what the wait left.
    local next_pid = assert(process.spawn({ path = probe, argv = { probe, "exit", "0" }, cwd = "/",
      sandbox = { unveil = { reads = reads }, offline = true } }))
    -- Waited for, as it may have a root there of its own; the two waits
    -- together remove less than either case left.
    assert(process.waitpid(next_pid, false))
    print("next=" .. tostring(roots() - before))
  end
  for name, _ in pairs(root_names()) do
    if swap and not (earlier[name] == true) and name:find("%.moved$") == nil then
      print("kept_" .. (if Fs.read(tmpdir .. "/" .. name .. "/kept") == "k" then "yes" else "no" end) .. "=1")
    end
  end
  return 0
end

--- The child that becomes root of a user namespace of its own (CLONE_NEWUSER
--- 0x10000000, mapping root to its user) and starts the fake, its first
--- word, unveiled, as its second word, a case, says, writing to its /tmp:
--- it says how many root directories its TMPDIR holds before it waits for
--- the fake and after. A refusal of
--- the namespace or of the write of its ids is said as `setup_<step>=<errno>`.
test_child.register("unmapped root", function(args: {string}): integer
  local probe = assert(args[1])
  -- Started again below with no capability, in the namespace already made.
  if args[2] == "litter-held" then return starts(probe, "litter") end
  local uid, gid = sys.getuid(), sys.getgid()
  local made, _, errno = testing.unshare(0x10000000)
  if not made then
    print("setup_unshare=" .. tostring(errno))
    return 0
  end
  local steps: {{string}} = { { "setgroups", "deny" }, { "uid_map", "0 " .. tostring(uid) .. " 1\n" },
    { "gid_map", "0 " .. tostring(gid) .. " 1\n" } }
  for _, step in ipairs(steps) do
    local name, text = assert(step[1]), assert(step[2])
    local fd, _, open_errno = sys.open("/proc/self/" .. name, sys.O_WRONLY)
    if fd == nil then
      print("setup_" .. name .. "=" .. tostring(open_errno))
      return 0
    end
    local n, _, write_errno = sys.write(fd, text)
    assert(sys.close(fd))
    if n ~= #text then
      print("setup_" .. name .. "=" .. tostring(write_errno))
      return 0
    end
  end
  local case = args[2] or ""
  if case ~= "litter" then return starts(probe, case) end
  -- Root of a sandbox that gave its capabilities up is held to files'
  -- modes, as a program executed with none to have is.
  local dropped, _, drop_errno = testing.drop_capabilities()
  if not dropped then
    print("setup_capabilities=" .. tostring(drop_errno))
    return 0
  end
  local line = assert(Fs.read("/proc/self/cmdline"))
  local words: mut {string} = {}
  for word in line:sub(assert(line:find("\0-e\0", 1, true)) + 1):gmatch("([^%z]*)%z") do
    words[#words + 1] = word
  end
  table.remove(words)
  words[#words + 1] = "litter-held"
  local argv, env, fds, cwd = Proc.relaunch_command(words)
  assert(argv ~= nil, tostring(env))
  local result, trouble = Child.run(argv, { env = env, fds = fds, cwd = cwd, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(20) })
  assert(result ~= nil, trouble)
  print(tostring(result.stdout) .. tostring(result.stderr))
  return result.code!
end)

--- What the child "unmapped root" said, by name, for the fake at `tmp`
--- and the case `case`, skipping the test where the host refused a step.
local function unmapped(tmp: string, case: string): {string:string}, string
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_tool_fake"))
  local started = Test.cosmic(test_child.words(tmp, "core.spawn_unmapped_root_checked_test", "unmapped root",
    { probe, case }),
    -- The exit after a filled root is removed takes up to ten seconds more.
    { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result, trouble = Child.run(started.argv, started.options)
  assert(result ~= nil, trouble)
  local said = tostring(result.stdout) .. tostring(result.stderr)
  assert(result.ok, said)
  local got: mut {string:string} = {}
  for name, outcome in said:gmatch("([%w_]+)=(%w+)") do
    got[name] = outcome
  end
  for name, outcome in pairs(got) do
    if name:sub(1, 6) == "setup_" then
      Test.skip(name:sub(7) .. " was refused here (errno " .. outcome .. "): " .. said)
    end
  end
  assert(got["unfired"] == "false", "the start never reached the map of its root: " .. said)
  assert(got["running"] == (if case == "fails" then nil else "1" end), "the root directory while the child ran: " .. said)
  return got, said
end

--- An unmapped child's root directory, kept while it runs, as its /tmp
--- is that directory, is gone once its program is waited for.
local function test_an_unmapped_child_s_root_directory_goes_with_it(tmp: string)
  local got, said = unmapped(tmp, "plain")
  assert(got["ended"] == "0", "the root directory once the child was waited for: " .. said)
end

--- A directory put in the root directory's place while the child ran is
--- not the one made for it, and is left whole.
local function test_another_directory_in_the_root_s_place_is_left(tmp: string)
  local got, said = unmapped(tmp, "swap")
  assert(got["kept_yes"] == "1" and got["kept_no"] == nil, "the directory in the root's place: " .. said)
end

--- A directory of no mode, for a starter held to modes, a tree deeper
--- than one walk may go and a name the removal gives of its own stop
--- nothing: the whole root is gone.
local function test_a_root_holding_what_a_plain_walk_cannot_remove_goes(tmp: string)
  local got, said = unmapped(tmp, "litter")
  assert(got["code"] == "0", "the child left its litter: " .. said)
  assert(got["next"] == "0", "the root directory once waited for and another start made: " .. said)
end

--- A wait removes a bounded part of a root with thousands of files, and
--- the next unveiled start the rest.
local function test_a_wait_leaves_a_large_root_to_the_next_start(tmp: string)
  local got, said = unmapped(tmp, "many")
  assert(got["code"] == "0", "the child left its litter: " .. said)
  assert(got["ended"] == "1", "the wait stops before a large root is gone: " .. said)
  assert(got["copied"] == "1", "a copy leaves its parent's: " .. said)
  assert(got["next"] == "0", "the next start removes the rest: " .. said)
end

--- A root that another process keeps filling as it is removed holds the
--- next start for a bounded time, and does not keep another root.
local function test_a_root_filled_as_it_is_removed_holds_nothing(tmp: string)
  local got, said = unmapped(tmp, "raced")
  assert(got["filled"] == "true", "the writer kept ahead of the removal: " .. said)
  assert(got["waited"] == "1", "the waits stop before the other root is gone: " .. said)
  assert(got["other"] == "0", "the start removes the other root: " .. said)
  assert(assert(math.tointeger(tonumber(got["held_ms"]))) < 10000, "a start held about a second: " .. said)
end

--- A wait that has no descriptor to remove a root with leaves it to the
--- next start.
local function test_a_wait_with_no_descriptor_leaves_the_root_to_the_next_start(tmp: string)
  local got, said = unmapped(tmp, "starved")
  assert(got["ended"] == "1", "the root directory once the child was waited for: " .. said)
  assert(got["next"] == "0", "the next start removes it: " .. said)
end

--- A child never waited for is ended with its starter, at whose exit its
--- root goes.
local function test_the_root_of_a_child_never_waited_for_goes_at_exit(tmp: string)
  local before = roots()
  for _, case in ipairs({ "unwaited", "exits" }) do
    local _, said = unmapped(tmp, case)
    assert(roots() == before, case .. ": the root directory once its starter exited: " .. said)
  end
end

--- What a wait left of a large root goes before its starter becomes
--- another program.
local function test_what_a_wait_left_goes_before_an_exec(tmp: string)
  local before = roots()
  local got, said = unmapped(tmp, "execs")
  assert(got["ended"] == "1", "the wait stops before a large root is gone: " .. said)
  assert(roots() == before, "the root directory once its starter exec'd: " .. said)
end

--- A forked copy removes its own child's root at its exit, and its
--- parent's child keeps its.
local function test_a_copy_removes_its_own_child_s_root(tmp: string)
  local before = roots()
  local got, said = unmapped(tmp, "forks")
  assert(got["copy"] == "2" and got["ended"] == "1", "the root directories: " .. said)
  assert(roots() == before, "the root directories once the starter exited: " .. said)
end

--- A start that fails once its root is built leaves no directory.
local function test_a_start_that_fails_leaves_no_root(tmp: string)
  local got, said = unmapped(tmp, "fails")
  assert(got["refused"] == "true", "a start in a directory not there: " .. said)
  assert(got["ended"] == "0", "the root directory of a start that failed: " .. said)
end
