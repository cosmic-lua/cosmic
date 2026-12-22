--- [`Sandbox.restrict`] (cosmic/sandbox/init.tl) in a network namespace of the process's own: a child a policy's start
--- held there, with a loopback grant, restricts itself to a loopback grant and keeps its sockets. Apart from
--- cosmic/sandbox_restrict_test.tl since its start makes a root of its own, which needs `nest` in the worker.

-- The child loads these from the store, which holds this test's closure alone.
local _net = require("cosmic.net")
local _proc = require("cosmic.proc")
local _sandbox = require("cosmic.sandbox")
local _store = require("cosmic.store")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Net = require("cosmic.net")
local Sandbox = require("cosmic.sandbox")
local Restrict = require("internal.build.sandbox_restrict_fixture")
local unix_socket = require("internal.build.unix_socket")

--- The program is this one; its temporary directory is the test's own; `nest`, since the child's start is a root
--- of its own, which a worker held by a Landlock ruleset cannot make; and the loopback, since the child's start is
--- held within this test's policy.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "TMPDIR" },
  loopback = { "127.0.0.1" },
  requires = { "sandbox" },
}

--- The child's hold: a network namespace of its own with a loopback, and a /proc of its own, which a restriction
--- reads.
local HELD <const>: Sandbox.Policy = { isolate = { "proc" }, grants = { { loopback = "127.0.0.1" },
  { path = "/proc", letters = "r" } } }

--- Lua source that restricts to `policy` (Lua source of a table), says
--- `restrict=<ok> <why>`, and goes on only where it held.
local function restricted(policy: string, rest: string): string
  return string.format([[
local restricted, restricted_why = Sandbox.restrict(%s)
if not restricted and tostring(restricted_why):find("Landlock is not available here", 1, true) ~= nil then
  say("skip", restricted_why)
  return 0
end
say("restrict", restricted, if restricted_why == nil then "" else tostring(restricted_why) end)
if not restricted then return 0 end
%s
]], policy, rest)
end

--- A process a policy's start held in a network namespace of its own (a loopback grant gives one) restricts itself
--- to a loopback grant and keeps its sockets: it listens and connects on its own loopback, as the start's hold lets
--- it, and reaches no listener of this test's, which is in another namespace. It closes its own listener first: the
--- two namespaces each pick a port, and its own on the same number by chance would answer the connect in its place.
local function test_a_loopback_grant_keeps_sockets_in_a_network_namespace_of_its_own()
  local outside = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local said = Restrict.in_child(restricted([[{ grants = { { loopback = "127.0.0.1" } } }]], string.format([[
local listener, listen_why = Net.listen(Net.tcp("127.0.0.1", 0))
say("listen", listener ~= nil, listen_why)
if listener ~= nil then
  local port = listener.address.port!
  local conn, why = Net.connect(Net.tcp("127.0.0.1", port))
  say("connect", conn ~= nil, why)
  if conn ~= nil then local _, _ = conn:close() end
  local _, _ = listener:close()
end
local out, out_why = Net.connect(Net.tcp("127.0.0.1", %d))
say("outside", out ~= nil, out_why)
]], outside.address.port!)), { policy = HELD })
  local _, _ = outside:close()
  assert(said.lines["restrict"] == "true ", said.raw)
  assert(assert(said.lines["listen"]):find("^true") and assert(said.lines["connect"]):find("^true"), said.raw)
  assert(assert(said.lines["outside"]):find("^false"), said.raw)
end

--- A loopback address its start did not give is refused.
local function test_a_loopback_its_start_did_not_give_is_refused()
  local said = Restrict.in_child(restricted([[{ grants = { { loopback = "127.0.0.2" } } }]], ""), { policy = HELD })
  assert(assert(said.lines["restrict"]):find("^nil") and said.raw:find("its start gave it no loopback 127.0.0.2", 1,
    true) ~= nil, said.raw)
end

--- Restricted with no loopback grant, it keeps no socket, though its start gave it one.
local function test_with_no_loopback_grant_it_keeps_no_socket()
  local said = Restrict.in_child(restricted([[{ grants = {} }]], [[
local listener, listen_why = Net.listen(Net.tcp("127.0.0.1", 0))
say("listen", listener ~= nil, listen_why)
]]), { policy = HELD })
  assert(assert(said.lines["listen"]):find("^false") and said.raw:find("Operation not permitted", 1, true) ~= nil,
    said.raw)
end

--- A process a policy's start held in a network namespace of its own (a `u` grant gives one) restricts itself to a
--- `u` grant on one socket file and keeps its sockets: it connects to that socket, and not to another its start's
--- hold let it reach, which its own grant does not name. Landlock holds the socket files a connect reaches from ABI
--- 9, and a kernel below it refuses the start, naming that. Where this worker can make no socket (its root
--- binds a host directory, below ABI 9), the files are plain ones, and only the restriction's answer is checked.
local function test_a_u_grant_keeps_unix_sockets_in_a_network_namespace_of_its_own(tmp: string)
  local granted, other = tmp .. "/granted.sock", tmp .. "/other.sock"
  local refused = unix_socket.refusal(tmp)
  local listeners: mut {Net.Listener} = {}
  if refused == nil then
    listeners[#listeners + 1] = assert(Net.listen(Net.unix(granted)))
    listeners[#listeners + 1] = assert(Net.listen(Net.unix(other)))
  else
    assert(Fs.write(granted, ""))
    assert(Fs.write(other, ""))
  end
  local held: Sandbox.Policy = { isolate = { "proc" }, grants = { { path = granted, letters = "u" },
    { path = other, letters = "u" }, { path = "/proc", letters = "r" } } }
  local said = Restrict.in_child(restricted(string.format([[{ grants = { { path = %q, letters = "u" } } }]], granted),
    string.format([[
local conn, why = Net.connect(Net.unix(%q))
say("granted", conn ~= nil, why)
if conn ~= nil then local _, _ = conn:close() end
local out, out_why = Net.connect(Net.unix(%q))
say("other", out ~= nil, out_why)
]], granted, other)), { policy = held })
  for _, listener in ipairs(listeners) do
    local _, _ = listener:close()
  end
  -- Below ABI 9 the start refuses its own `u` grants, before the child could restrict itself.
  if said.raw:find("Landlock ABI 9 is needed for a `u` grant", 1, true) ~= nil then
    Test.skip("this kernel's Landlock holds no socket file a connect reaches: " .. said.raw)
  end
  assert(said.lines["restrict"] == "true ", said.raw)
  if refused ~= nil then Test.skip(refused) end
  assert(assert(said.lines["granted"]):find("^true"), said.raw)
  assert(assert(said.lines["other"]):find("^false"), said.raw)
end

--- A `u` grant is refused where no start named a network namespace the process is not in: the sockets it would
--- leave the process could reach the host's network.
local function test_a_u_grant_is_refused_where_no_start_named_a_namespace(tmp: string)
  local said = Restrict.in_child(restricted(string.format([[{ grants = { { path = %q, letters = "u" } } }]],
    tmp .. "/s.sock"), ""), { env = { COSMIC_SANDBOX_OUTSIDE_NET = "" } })
  assert(assert(said.lines["restrict"]):find("^nil") and said.raw:find("has u, which needs a network namespace of " ..
      "its own", 1, true) ~= nil, said.raw)
end
