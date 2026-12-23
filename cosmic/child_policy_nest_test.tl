--- [`Child.start`]'s `policy` with the `nest` promise (cosmic/child/init.tl): a
--- program that builds a sandbox of its own, in a root of its own, held
--- by that root instead of Landlock, which the kernel would have refuse
--- every mount. The kernel's own verdict on live children: a fake
--- ([`cosmic.fake`]) started under the policy. They need
--- a host that lets a sandbox nest (`requires`): where the platform has none
--- they are not applicable, and where this host gives no seccomp each skips
--- itself (Test.skip). The refusals that come before a child, which hold on
--- every platform, are in cosmic/child_policy_anywhere_test.tl; what a
--- program inside makes of the namespace and mount calls themselves, in
--- cosmic/child_policy_nest_calls_test.tl; and what Landlock holds beside a
--- root (a sandbox the fake starts of its own, a directory handed
--- without `nest`), in cosmic/child_policy_nest_landlock_test.tl, which
--- requires it.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")
local Fake = require("cosmic.fake")
local ChildPolicy = require("internal.build.child_policy_fixture")
-- Required, so the fake's main is of this test's closure.
local _ = require("internal.build.grants_child_fake")

--- The temporary directory, which a start's root is built in, and `nests`,
--- since the sandboxes this test makes are roots a worker held by a
--- Landlock ruleset cannot build. The loopback gives a sandboxed worker the
--- network of its own in which it may make the sockets it hands.
Test.policy{
  env = { "TMPDIR" },
  loopback = { "127.0.0.1" },
  grants = { { calls = "nest" } },
  requires = { "nest" },
}

--- The mount at `point` in a /proc/self/mountinfo `text`: its per-mount options.
local function options_at(text: string, point: string): string?
  for line in text:gmatch("[^\n]+") do
    local left = line:match("^(.-) %- ")
    if left ~= nil then
      local fields: mut {string} = {}
      for word in left:gmatch("%S+") do
        fields[#fields + 1] = word
      end
      if fields[5] == point then return fields[6] end
    end
  end
  return nil
end

local function test_nest_holds_files_by_the_root_alone(tmp: string)
  local at = ChildPolicy.nest_placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = ChildPolicy.with(at.grants, { calls = "nest" }) }
  local read = ChildPolicy.under(at.probe, policy, at.work, { "cat", "ro/a" })
  assert(read.code == 0 and read.said == "alpha\n", tostring(read.code) .. ": " .. read.said)
  -- Not granted, so not there; read-only where not granted `w`.
  local other = ChildPolicy.under(at.probe, policy, at.work, { "cat", at.extra .. "/e" })
  assert(other.code == 1 and other.said:find("No such file or directory", 1, true) ~= nil, other.said)
  local ro = ChildPolicy.under(at.probe, policy, at.work, { "create", "ro/b", "x" })
  assert(ro.code == 1 and ro.said:find("Read-only file system", 1, true) ~= nil, ro.said)
  local rw = ChildPolicy.under(at.probe, policy, at.work, { "create-and-cat", "rw/b", "x" })
  assert(rw.code == 0 and rw.said == "x\n", tostring(rw.code) .. ": " .. rw.said)
  -- What Landlock refused to run is held by the mount: a grant without `x`
  -- is noexec, read-only or not, and the program's own is not.
  local mounts = ChildPolicy.under(at.probe, policy, at.work, { "cat", "/proc/self/mountinfo" })
  assert(mounts.code == 0, mounts.said)
  local read_only = options_at(mounts.said, at.work)
  assert(read_only ~= nil and read_only:find("ro", 1, true) ~= nil and read_only:find("noexec", 1, true) ~= nil,
    tostring(read_only))
  local writable = options_at(mounts.said, at.work .. "/rw")
  assert(writable ~= nil and writable:find("rw", 1, true) ~= nil and writable:find("noexec", 1, true) ~= nil,
    tostring(writable))
  local program = options_at(mounts.said, at.probe)
  assert(program ~= nil and not program:find("noexec", 1, true), tostring(program))
  local held = ChildPolicy.under(at.probe, policy, at.work, { "status-field", "Seccomp" })
  assert(held.said:find("Seccomp:\t2", 1, true), held.said)
end

--- The root a start builds is read-only once built (core/sandbox_root.c):
--- with no Landlock ruleset, as under `nest`, that alone keeps a file or
--- a directory from being made at / itself, where it would fill the
--- root's tmpfs or, for a root that is a directory of the host's, land on
--- the host's disk and outlive the child.
local function test_nest_makes_nothing_at_the_root_itself(tmp: string)
  local at = ChildPolicy.nest_placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = ChildPolicy.with(at.grants, { calls = "nest" }) }
  for _, args in ipairs({ { "create", "/planted", "x" }, { "mkdirs", "/planted-dir" } }) do
    local made = ChildPolicy.under(at.probe, policy, at.work, args)
    assert(made.code == 1 and made.said:find("Read-only file system", 1, true) ~= nil, args[1]! .. ": " .. made.said)
  end
  local mounts = ChildPolicy.under(at.probe, policy, at.work, { "cat", "/proc/self/mountinfo" })
  assert(mounts.code == 0, mounts.said)
  local root = options_at(mounts.said, "/")
  assert(root ~= nil and root:match("^ro,") ~= nil, tostring(root))
end

local function test_nest_hands_no_directory_nor_half_open_file(tmp: string)
  local at = ChildPolicy.nest_placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = ChildPolicy.with(at.grants, { calls = "nest" }) }
  local dir = assert(sys.open(at.extra, sys.O_RDONLY))
  local reading = assert(sys.open(at.extra .. "/e", sys.O_RDONLY))
  local writing = assert(sys.open(at.extra .. "/e", sys.O_WRONLY))
  local both = assert(sys.open(at.extra .. "/e", sys.O_RDWR))
  local function start(held: Sandbox.Policy, fds: {integer:integer | string}): string
    local handle, why = Child.start({ at.probe, "print", "hi" }, { timeout_ns = Child.FOREVER, policy = held, cwd = at.work, fds = fds })
    if handle ~= nil then
      local _, _ = handle:close()
      return ""
    end
    return tostring(why)
  end
  local why = start(policy, { [3] = dir })
  assert(why:find("descriptor 3", 1, true) and why:find("directory", 1, true) and
      why:find("nest", 1, true), why)
  local shut = start(policy, { [4] = reading })
  assert(shut:find("descriptor 4", 1, true) and shut:find("reading and writing", 1, true), shut)
  assert(start(policy, { [5] = writing }):find("descriptor 5", 1, true))
  assert(start(policy, { [3] = both }) == "")
  -- A pipe has no path to reach.
  assert(start(policy, { [3] = "capture" }) == "")
  local _, _ = sys.close(dir)
  local _, _ = sys.close(reading)
  local _, _ = sys.close(writing)
  local _, _ = sys.close(both)
end

--- A socket belongs to the network it was made in, so a program handed one
--- that can still connect reaches this process's network with it, past a
--- network of its own and a filter that lets it make none. A unix stream
--- that is connected or listening reaches no new address.
local function test_nest_hands_no_socket_that_can_still_connect(tmp: string)
  local at = ChildPolicy.nest_placed(tmp)
  local fake = assert(Fake.build(tmp .. "/connecting", "internal.build.grants_child_fake"))
  local grants = ChildPolicy.with(at.grants, { path = fake, letters = "rx" }, { calls = "nest" })
  local name = "cosmic-child-policy-nest-test-" .. tostring(sys.getpid())
  local listener = assert(testing.abstract_listen(name))
  -- On the network of this process, and on one of its own.
  local policies: {Sandbox.Policy} = { { isolate = { "file" }, grants = grants },
    { isolate = { "file" }, grants = ChildPolicy.with(grants, { loopback = "127.0.0.1" }) } }
  for _, policy in ipairs(policies) do
    for kind, what in pairs({ unix = "unix", tcp = "TCP", udp = "UDP" }) do
      local handed = assert(testing.unbound_socket(kind))
      local result, why = Child.run({ fake, "connect-abstract-handed", name },
        { timeout_ns = Child.FOREVER, policy = policy, cwd = at.work, stdout = "capture", fds = { [3] = handed } })
      -- As its standard input too.
      local as_input, input_why = Child.start({ at.probe, "print", "hi" },
        { timeout_ns = Child.FOREVER, policy = policy, cwd = at.work, stdin = handed })
      if as_input ~= nil then local _, _ = as_input:close() end
      assert(as_input == nil, kind .. " was handed as its input")
      assert(tostring(input_why):find("descriptor 0 is a " .. what .. " socket", 1, true), tostring(input_why))
      local _, _ = sys.close(handed)
      assert(result == nil, kind .. " was handed: " .. tostring(result and result.stdout))
      local said = tostring(why)
      assert(said:find("descriptor 3 is a " .. what .. " socket", 1, true) and said:find("\"nest\" gives Landlock up", 1, true), said)
    end
    assert(ChildPolicy.under(at.probe, policy, at.work, { "print", "hi" }, { [3] = listener }).said == "hi\n")
  end
  local _, _ = sys.close(listener)
end

--- O_PATH, which sys.open takes as a number.
local O_PATH <const> = 2097152

--- An O_PATH descriptor of a socket file is no socket, but a connect to
--- /proc/self/fd/N reaches the file's, which a program granted another may
--- make a socket for.
local function test_nest_hands_no_way_to_a_socket_file(tmp: string)
  local at = ChildPolicy.nest_placed(tmp)
  local granted = assert(Net.listen(Net.unix(tmp .. "/granted.sock"), { timeout_ns = 1000000000 }))
  local other = assert(Net.listen(Net.unix(tmp .. "/other.sock"), { timeout_ns = 1000000000 }))
  local named = assert(sys.open(tmp .. "/other.sock", O_PATH))
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = { { path = at.probe, letters = "rx" },
    { path = tmp .. "/granted.sock", letters = "u" }, { calls = "nest" } } }
  local home = Fs.dirname(at.probe)
  assert(ChildPolicy.under(at.probe, policy, home, { "connect", tmp .. "/granted.sock" }).said == "connected\n")
  local result, why = Child.run({ at.probe, "connect", "/proc/self/fd/3" },
    { timeout_ns = Child.FOREVER, policy = policy, cwd = home, stdout = "capture", stderr = "stdout", fds = { [3] = named } })
  assert(result == nil, "was handed: " .. tostring(result and result.stdout))
  assert(tostring(why):find("descriptor 3 is a socket file opened with O_PATH", 1, true), tostring(why))
  local _, _ = sys.close(named)
  local _, _ = granted:close()
  local _, _ = other:close()
end

--- Why a `nest` start handed `fd`, which this closes, as its standard input
--- and as descriptor 3 fails, or "".
local function start_handed(tmp: string, fd: integer): string
  local at = ChildPolicy.nest_placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = ChildPolicy.with(at.grants, { calls = "nest" }) }
  local handle, why = Child.start({ at.probe, "print", "hi" },
    { timeout_ns = Child.FOREVER, policy = policy, cwd = at.work, stdin = fd, fds = { [3] = fd } })
  local _, _ = sys.close(fd)
  if handle == nil then return tostring(why) end
  local _, _ = handle:close()
  return ""
end

--- /proc/self/fd/N opens again what a descriptor opened with O_PATH names.
local function test_nest_hands_no_descriptor_opened_for_its_path_alone(tmp: string)
  local named = start_handed(tmp, assert(sys.open("/dev/null", O_PATH)))
  assert(named:find("descriptor 0 is opened with O_PATH", 1, true), named)
end

--- The null device and its like hold nothing of anyone's.
local function test_nest_hands_the_null_device_and_its_like_open_one_way(tmp: string)
  assert(start_handed(tmp, assert(sys.open("/dev/null", sys.O_WRONLY))) == "")
  for _, name in ipairs({ "null", "zero", "full", "urandom", "random" }) do
    local device, trouble = sys.open("/dev/" .. name, sys.O_RDONLY)
    -- A sandboxed worker's root shows no /dev/random.
    assert(device ~= nil or name == "random", name .. ": " .. tostring(trouble))
    if device ~= nil then
      local why = start_handed(tmp, device)
      assert(why == "", name .. ": " .. why)
    end
  end
end

--- isatty is false for a terminal's descriptor opened with O_PATH.
local function test_nest_hands_no_terminal_opened_for_its_path_alone(tmp: string)
  -- TODO: run this in a sandboxed worker too, once a test policy can grant a pty
  -- (as cosmic/sandbox/term_relay_backpressure_test.tl's TODO says).
  local opened, trouble = sys.openpty()
  if opened == nil then Test.skip("no pty: " .. trouble) end
  local pty = assert(opened)
  local why = start_handed(tmp, assert(sys.open("/proc/self/fd/" .. tostring(pty.slave), O_PATH)))
  local _, _ = sys.close(pty.master)
  local _, _ = sys.close(pty.slave)
  assert(why:find("descriptor 0 is opened with O_PATH", 1, true), why)
end

--- A terminal whose other end is closed is a device that isatty says is none.
local function test_nest_hands_no_device_open_one_way(tmp: string)
  local opened, trouble = sys.openpty()
  if opened == nil then Test.skip("no pty: " .. trouble) end
  local pty = assert(opened)
  local device = assert(sys.open("/proc/self/fd/" .. tostring(pty.slave), sys.O_RDONLY))
  local _, _ = sys.close(pty.slave)
  local _, _ = sys.close(pty.master)
  assert(not sys.isatty(device))
  local why = start_handed(tmp, device)
  assert(why:find("descriptor 0 is a device not open for reading and writing", 1, true), why)
end

--- A descriptor this runtime retains of its own -- the artifact and the core
--- a relaunch hands on -- is refused to a `nest` child as a half-open file
--- is, naming it, where stat-ing it raised.
local function test_nest_refuses_the_runtimes_own_descriptors_rather_than_raising(tmp: string)
  local launched = Test.relaunch()
  -- A core on a database hands on its database's descriptor alone, which
  -- a nest start binds instead of handing (cosmic/child_policy_database_test.tl).
  if next(launched.fds) == nil or launched.database ~= nil then
    Test.skip("this start retains no artifact or core descriptor of the runtime's own to refuse")
    return
  end
  local at = ChildPolicy.nest_placed(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = ChildPolicy.with(at.grants, { calls = "nest" }) }
  local handle, why = Child.start({ at.probe, "print", "hi" },
    { timeout_ns = Child.FOREVER, policy = policy, cwd = at.work, fds = launched.fds })
  if handle ~= nil then
    local _, _ = handle:close()
  end
  assert(handle == nil and why.message:find("retains of its own", 1, true) ~= nil and -- checked: or_mix
      why.message:find("nest", 1, true), tostring(why))
end
