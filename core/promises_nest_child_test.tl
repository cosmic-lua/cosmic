--- `spawn`'s `promises` beside the namespaces a child makes for itself
--- (core/promises.h's COSMIC_HELD_ bits), on a live child, where the
--- namespaces alone hold what the calls reach: no Landlock ruleset holds
--- these starts, which core/promises_held_child_test.tl's are. The child is
--- a fake built from internal/build/promises_held_child_fake.tl, which runs the case
--- its args name. Where the platform has no sandbox they are not applicable,
--- and where this host gives no user namespace they are
--- skipped (`requires`).

local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")
local Fake = require("cosmic.fake")
local fixture = require("internal.build.promises_held_child_fixture")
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
local root_fixture = require("internal.build.root_fixture")
Test.policy{
  grants = { { calls = "nest" } },
  loopback = { "127.0.0.1" },
  requires = { "nest" },
}

local function test_a_child_in_a_user_namespace_of_its_own_sets_its_own_limits(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  local lowers = fixture.in_sandbox(tmp, probe, { promises = {}, offline = true },
    { "set-and-show", "nofile", "64" })
  -- Whoever started it, whatever capability that has: the namespace's are the
  -- initial one's no more.
  assert(lowers.code == 0 and lowers.said == "set\nnofile 64 64\n", "it lowers them: " .. lowers.said)
  local raises = fixture.in_sandbox(tmp, probe, { promises = {}, offline = true },
    { "set-twice", "nofile", "64", "128" })
  assert(raises.code == 1 and raises.said:find("not permitted", 1, true) ~= nil, "it raises none: " .. raises.said)
end

local function test_a_child_asks_after_any_pid_only_in_a_pid_namespace_of_its_own(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  -- The first process of the namespace is pid 1, which this one is not.
  local own = fixture.in_sandbox(tmp, probe, { promises = {}, unveil = root_fixture.of { reads = { probe, "/proc", "/dev/null" } } },
    { "getpgid", "1" })
  assert(own.code == 0 and own.said:find("pgid ", 1, true) == 1, "pid 1 is its own: " .. own.said)
  local host = fixture.under(tmp, probe, { "getpgid", "1" })
  assert(host.code == 1 and host.said:find("not permitted", 1, true) ~= nil,
    "in the host's, no pid but its own: " .. host.said)
  local itself = fixture.under(tmp, probe, { "getpgid", "0" })
  assert(itself.code == 0, itself.said)
end

local function test_a_nest_start_with_a_root_of_files_alone_makes_a_unix_socket(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  local made = fixture.in_sandbox(tmp, probe, fixture.nesting(probe, {}), { "loopback-unix", "/tmp/pair.sock" })
  assert(made.code == 0 and made.said == "connected\n", "made in its own tmpfs: " .. made.said)
  -- A file that is no socket beside it changes nothing.
  local beside = fixture.in_sandbox(tmp, probe, fixture.nesting(probe, { "/dev/zero" }), { "loopback-unix", "/tmp/pair.sock" })
  assert(beside.code == 0 and beside.said == "connected\n", "beside a file: " .. beside.said)
  -- Never without a network namespace of its own, where an abstract name is the host's.
  local shared = { ...fixture.nesting(probe, {}), offline = false }
  local open = fixture.in_sandbox(tmp, probe, shared, { "loopback-unix", "/tmp/pair.sock" })
  assert(fixture.refused(open.said), "refused without its own network: " .. open.said)
end

local function test_a_nest_start_whose_root_shows_a_host_directory_or_socket_is_refused_a_unix_socket(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_held_child_fake"))
  local held_socket = fixture.host_socket(tmp)
  local socket, listener = held_socket.path, held_socket.listener
  local control = fixture.in_sandbox(tmp, probe, fixture.nesting(probe, {}), { "connect", "/none.sock" })
  assert(not fixture.refused(control.said), "held, with nothing shown: " .. control.said)
  -- No Landlock ABI tells the host's socket from the program's own, whatever
  -- the kernel gives: the root is all that holds a nest start.
  local directory = fixture.in_sandbox(tmp, probe, fixture.nesting(probe, { tmp .. "/socks" }), { "connect", socket })
  assert(fixture.refused(directory.said), "a directory of the host: " .. directory.said)
  local file = fixture.in_sandbox(tmp, probe, fixture.nesting(probe, { socket }), { "connect", socket })
  assert(fixture.refused(file.said), "a socket file of the host: " .. file.said)
  assert(listener:close())
end

