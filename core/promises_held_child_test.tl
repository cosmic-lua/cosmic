--- `spawn`'s `promises` beside the namespaces a child makes for itself
--- (core/promises.h's COSMIC_HELD_ bits), on a live child: the kernel's own
--- verdict on the calls the filter lets through only where a namespace or
--- a ruleset holds what they reach. The child is a fake built from
--- internal/build/promises_held_child_fake.tl, which runs the case its args name. Where the platform has no sandbox they are not
--- applicable, and where this host gives no user namespace, seccomp or
--- Landlock they are skipped (`requires`). The filter's own rules, on both
--- architectures, are core/promises_test.tl's.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")
local fixture = require("internal.build.promises_held_child_fixture")
local sys = require("cosmic.sys")
local Fake = require("cosmic.fake")
local type raw_process = require("internal.cosmic.process")
-- Required, so the module whose loader is handed the raw table is of this
-- test's import closure, and the store has it to hand it from.
local type _ = require("cosmic.child")
-- Required, so the fake's main is of this test's closure.
local _ = require("internal.build.promises_held_child_fake")

--- `nests`, since the children these tests start make namespaces of their
--- own, which a worker held by a Landlock ruleset cannot start; and a
--- `network`, which gives the worker a network namespace of its own, one
--- its filter lets it make a unix socket in (the children it starts inherit
--- that filter).
--- Every start here is held by Landlock beside its root, so the module
--- requires it beside `nest`; core/promises_nest_child_test.tl has the
--- starts the namespaces alone hold.
Test.policy{
  grants = { { calls = "nest" } },
  loopback = { "127.0.0.1" },
  requires = { "landlock", "nest" },
}

local process = require("internal.cosmic.process")

local function test_a_unix_socket_is_made_only_where_the_root_the_network_and_landlock_hold_it(tmp: string)
  local abi, trouble = process.landlock_abi()
  if abi == nil then
    Test.skip("no Landlock here: " .. tostring(trouble))
    return
  end
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  local args = { "connect", "/none.sock" }
  local held = fixture.in_sandbox(tmp, probe, fixture.rooted(probe, true), args)
  -- A root that shows no directory and no socket file holds it on every ABI,
  -- and Landlock does from ABI 9 whatever the root shows.
  -- A worker whose own filter refuses unix sockets passes that on to every
  -- process it starts, so nothing here can be made: the refusals below stand.
  local unmade = unix_socket.refusal(tmp)
  if unmade == nil then
    assert(held.said:find("not permitted", 1, true) == nil, "made where held: " .. held.said)
  end
  -- Never without the network namespace, where a name it binds is the host's to find.
  local shared = fixture.in_sandbox(tmp, probe, fixture.rooted(probe, false), args)
  assert(shared.said:find("not permitted", 1, true), "refused without its own network: " .. shared.said)
  -- Nor without a root of its own, whose files are the host's.
  local open: raw_process.Sandbox = { offline = true, promises = {},
    grants = { { path = probe, access = "rx" } } }
  local unrooted = fixture.in_sandbox(tmp, probe, open, args)
  assert(unrooted.said:find("not permitted", 1, true), "refused without a root of its own: " .. unrooted.said)
  if unmade ~= nil then Test.skip(unmade) end
end

local function test_a_root_of_its_own_tmpfs_alone_makes_a_unix_socket_there(tmp: string)
  local abi, trouble = process.landlock_abi()
  if abi == nil then
    Test.skip("no Landlock here: " .. tostring(trouble))
    return
  end
  unix_socket.skip_if_refused(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  -- What it makes in its own /tmp it also reaches there, whatever Landlock's ABI.
  local made = fixture.in_sandbox(tmp, probe, fixture.rooted_with(probe, {}), { "loopback-unix", "/tmp/pair.sock" })
  assert(made.code == 0 and made.said == "connected\n", "made in its own tmpfs: " .. made.said)
  -- A file that is no socket beside it changes nothing.
  local beside = fixture.in_sandbox(tmp, probe, fixture.rooted_with(probe, { "/dev/zero" }), { "loopback-unix", "/tmp/pair.sock" })
  assert(beside.code == 0 and beside.said == "connected\n", "beside a file: " .. beside.said)
  -- Never beyond its own network: an abstract name is the namespace's.
  local shared = { ...fixture.rooted_with(probe, {}), offline = false }
  local open = fixture.in_sandbox(tmp, probe, shared, { "loopback-unix", "/tmp/pair.sock" })
  assert(fixture.refused(open.said), "refused without its own network: " .. open.said)
end

local function test_a_root_that_shows_a_directory_of_the_host_is_held_by_landlock_alone(tmp: string)
  local abi, trouble = process.landlock_abi()
  if abi == nil then
    Test.skip("no Landlock here: " .. tostring(trouble))
    return
  end
  unix_socket.skip_if_refused(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  local held_socket = fixture.host_socket(tmp)
  local socket, listener = held_socket.path, held_socket.listener
  local control = fixture.in_sandbox(tmp, probe, fixture.rooted_with(probe, {}), { "connect", "/none.sock" })
  assert(not fixture.refused(control.said), "held, with nothing shown: " .. control.said)
  -- The directory holds a socket a host service made: below ABI 9 nothing
  -- else tells it from the program's own, so socket() is refused; from
  -- ABI 9 it is made and the connect is refused by Landlock.
  local shown = fixture.in_sandbox(tmp, probe, fixture.rooted_with(probe, { tmp .. "/socks" }), { "connect", socket })
  assert(shown.said ~= "connected\n", "not reached: " .. shown.said)
  if abi < 9 then assert(fixture.refused(shown.said), "socket() refused below ABI 9: " .. shown.said) end
  assert(listener:close())
end

local function test_a_socket_file_in_the_root_is_not_held_below_abi_9(tmp: string)
  local abi, trouble = process.landlock_abi()
  if abi == nil then
    Test.skip("no Landlock here: " .. tostring(trouble))
    return
  end
  unix_socket.skip_if_refused(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  local held_socket = fixture.host_socket(tmp)
  local socket, listener = held_socket.path, held_socket.listener
  local control = fixture.in_sandbox(tmp, probe, fixture.rooted_with(probe, {}), { "connect", "/none.sock" })
  assert(not fixture.refused(control.said), "held, with nothing shown: " .. control.said)
  local shown = fixture.in_sandbox(tmp, probe, fixture.rooted_with(probe, { socket }), { "connect", socket })
  assert(shown.said ~= "connected\n", "not reached: " .. shown.said)
  if abi < 9 then assert(fixture.refused(shown.said), "socket() refused below ABI 9: " .. shown.said) end
  assert(listener:close())
end

--- O_PATH, which sys.open takes as a number.
local O_PATH <const> = 2097152

local function test_a_descriptor_that_opens_a_directory_or_a_socket_is_not_held_below_abi_9(tmp: string)
  local abi, trouble = process.landlock_abi()
  if abi == nil then
    Test.skip("no Landlock here: " .. tostring(trouble))
    return
  end
  unix_socket.skip_if_refused(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  local held_socket = fixture.host_socket(tmp)
  local socket, listener = held_socket.path, held_socket.listener
  local sandbox = fixture.rooted_with(probe, {})
  -- A file descriptor leads nowhere beyond its file.
  local file = assert(sys.open(tmp .. "/file", sys.O_CREAT | sys.O_RDWR, 420))
  local plain = fixture.in_sandbox(tmp, probe, sandbox, { "connect", "/none.sock" }, { [3] = file })
  local _, _ = sys.close(file)
  assert(not fixture.refused(plain.said), "held with a file handed: " .. plain.said)
  -- A directory is a way to its sockets (/proc/self/fd/N/host.sock), and
  -- an O_PATH descriptor of a socket file is a way to connect to it.
  local directory = assert(sys.open(tmp .. "/socks", sys.O_RDONLY))
  local named = assert(sys.open(socket, O_PATH))
  local record Way
    fd: integer
    path: string
  end
  local ways: {Way} = { { fd = directory, path = "/proc/self/fd/3/host.sock" },
    { fd = named, path = "/proc/self/fd/3" } }
  for _, way in ipairs(ways) do
    local result = fixture.in_sandbox(tmp, probe, fixture.rooted_with(probe, {}), { "connect", way.path }, { [3] = way.fd })
    assert(result.said ~= "connected\n", "not reached: " .. result.said)
    if abi < 9 then
      assert(fixture.refused(result.said), "socket() refused below ABI 9: " .. result.said)
    end
  end
  local _, _ = sys.close(directory)
  local _, _ = sys.close(named)
  assert(listener:close())
end

--- Starts `sandbox` with the fake, with no case of weight: the pid,
--- or nil and why the start failed (empty text beside a pid).
local function start(probe: string, sandbox: raw_process.Sandbox): integer?, string
  local null = assert(sys.open("/dev/null", sys.O_RDWR))
  local pid, trouble = process.spawn({ path = probe, argv = { probe, "print", "started" }, cwd = "/",
    stdout = null, stderr = null, sandbox = sandbox })
  local _, _ = sys.close(null)
  if pid == nil then return nil, trouble end
  assert(process.waitpid(pid, false))
  return pid, ""
end

local function test_a_unix_socket_below_abi_9_fails_a_start_that_binds_a_directory(tmp: string)
  local abi, trouble = process.landlock_abi()
  if abi == nil then
    Test.skip("no Landlock here: " .. tostring(trouble))
    return
  end
  -- Read before the local function below, after which the checker no longer knows `abi` is set.
  local below_abi_9 = abi < 9
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  assert(Fs.mkdirs(tmp .. "/socks"))
  assert(Fs.write(tmp .. "/u.file", "x"))
  -- A `u` grant allows unix sockets (the start's `sockets`), so the root alone must
  -- show no directory below ABI 9: Lua's check of it is one stat of a path, which a
  -- swap may outrun, so the child refuses a path that is a directory when bound.
  local function with_u(shown: {string}): raw_process.Sandbox
    local sandbox = fixture.rooted_with(probe, shown)
    local reads = assert(sandbox.unveil).reads
    reads[#reads + 1] = tmp .. "/u.file" -- checked: view_written
    return { ...sandbox, sockets = { "unix" },
      grants = { { path = probe, access = "rx" }, { path = tmp .. "/u.file", access = "u" } } }
  end
  local pid, why = start(probe, with_u({}))
  if pid == nil then Test.skip("no such sandbox: " .. tostring(why)) end
  local shown, refusal = start(probe, with_u({ tmp .. "/socks" }))
  if below_abi_9 then
    assert(shown == nil and tostring(refusal):find("changed kind", 1, true) ~= nil, "refused: " .. tostring(refusal))
  else
    assert(shown ~= nil, "Landlock holds it from ABI 9: " .. tostring(refusal))
  end
end

local function test_a_path_swapped_for_a_directory_after_the_check_fails_the_start(tmp: string)
  local abi, trouble = process.landlock_abi()
  if abi == nil then
    Test.skip("no Landlock here: " .. tostring(trouble))
    return
  end
  if abi >= 9 then
    Test.skip("this test is about a kernel below Landlock ABI 9, and this one gives " .. tostring(abi))
  end
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  assert(Fs.write(tmp .. "/swap-a", "x"))
  assert(Fs.mkdirs(tmp .. "/swap-b"))
  local null = assert(sys.open("/dev/null", sys.O_RDWR))
  local racer, started = process.spawn({ path = probe,
    argv = { probe, "flip", tmp .. "/swap-a", tmp .. "/swap-b" }, cwd = "/", stdout = null, stderr = null })
  local _, _ = sys.close(null)
  assert(racer ~= nil, tostring(started))
  -- The racer puts a file and a directory at the path in turn, and leaves it
  -- absent for an instant between: a start whose check meets the file and whose
  -- bind meets the directory is the one this holds. Where the racer is slow to
  -- run (a host of one processor) most starts meet the gap or no change and
  -- fail or succeed with nothing to judge, so the test says it lost the race
  -- rather than fail: a start that binds a directory and was held to a root
  -- of files alone is refused ("changed kind"), and the other outcomes are the
  -- kernel's own (the path absent, or a directory made for a file) or a start
  -- whose check met the directory, which is held to nothing. The check itself
  -- is the deterministic test above's. A start in 17 is caught on an idle
  -- host and one in 60 on a loaded one, at up to 10 ms a start: 300 is
  -- enough tries, and no more than the test's time holds.
  local caught = false
  for _ = 1, 300 do
    local pid, why = start(probe, fixture.rooted_with(probe, { tmp .. "/swap-a" }))
    if pid == nil and tostring(why):find("changed kind", 1, true) ~= nil then
      caught = true
      break
    end
  end
  local _, _ = sys.kill(racer, 9)
  assert(process.waitpid(racer, false))
  if not caught then
    Test.skip("the racer won no start in 300: this host runs it too seldom to meet the " ..
        "window between the start's check and its bind")
  end
end
