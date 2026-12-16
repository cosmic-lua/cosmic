local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Address = require("cosmic.relay.address")
local Resolv = require("internal.cosmic.relay_resolv")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

--- The addresses `found` holds, one "family address" each, sorted.
local function listed(found: {Net.Resolved}): {string}
  local lines: mut {string} = {}
  for _, resolved in ipairs(found) do
    lines[#lines + 1] = resolved.family .. " " .. resolved.address
  end
  table.sort(lines)
  return lines
end

local function test_a_hosts_file_answers_every_address_of_both_families(tmp: string)
  local hosts = tmp .. "/hosts"
  assert(Fs.write(hosts, table.concat({
    "192.0.2.1 multi.example.test",
    "2001:db8::1 multi.example.test",
    "192.0.2.2 multi.example.test",
    "2001:db8::2 multi.example.test",
    "198.51.100.7 single.example.test",
    "2001:db8::6 six.example.test",
    "",
  }, "\n")))
  local found, why = Net.resolve("multi.example.test", { hosts_file = hosts })
  assert(found ~= nil and why == nil, why)
  assert(table.concat(listed(found), ",") ==
      "ipv4 192.0.2.1,ipv4 192.0.2.2,ipv6 2001:db8::1,ipv6 2001:db8::2")
  -- The file answers for both families: a name it gives one family's
  -- address asks no server for the other's, so even a complete lookup
  -- holds the one.
  local only = assert(Net.resolve("single.example.test", { hosts_file = hosts, complete = true }))
  assert(#only == 1 and only[1].address == "198.51.100.7" and only[1].family == "ipv4")
  local six = assert(Net.resolve("six.example.test", { hosts_file = hosts, complete = true }))
  assert(#six == 1 and six[1].address == "2001:db8::6" and six[1].family == "ipv6")
end

local function test_nameservers_lists_numeric_servers_at_port_53()
  local servers = assert(Net.nameservers())
  assert(#servers >= 1, "at least the resolver's default")
  for _, server in ipairs(servers) do
    assert(Address.parse(server.host) ~= nil, server.host)
    assert(server.port == 53, server.host .. ":" .. tostring(server.port))
  end
end

--- A lookup that names no servers and no hosts file reads the system's
--- own resolver configuration as its channel starts (resolv.conf on Linux;
--- on macOS configd's, through dnsinfo, in vendor/cares's
--- ares_sysconfig_mac.c), and it neither breaks nor stalls the lookup.
--- localhost is answered by the system's hosts file, or by c-ares itself
--- where the file has none, with a loopback address, and asks no server.
--- ci/darwin-tests.txt runs it on the macOS legs.
local function test_a_lookup_through_the_systems_configuration_finds_localhost()
  local found, why = Net.resolve("localhost", { timeout_ns = Clock.seconds(5) })
  assert(found ~= nil and why == nil, tostring(why))
  assert(#found >= 1, "localhost has an address")
  for _, resolved in ipairs(found) do
    local loopback = resolved.address:match("^127%.") ~= nil or resolved.address == "::1" or
      resolved.address:match("^fe80::1%%") ~= nil
    assert(loopback, resolved.family .. " " .. resolved.address)
  end
end

--- On macOS the servers the system's configuration lists are the ones
--- configd gives through dnsinfo, as `scutil --dns` prints them: a dnsinfo
--- that failed would leave c-ares's default, 127.0.0.1, in their place.
local function test_the_listed_servers_are_configds_on_macos()
  if assert(sys.uname()).sysname ~= "Darwin" then Test.skip("dnsinfo is macOS's") end
  local result = assert(Child.run({ "/usr/sbin/scutil", "--dns" }, { stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(30) }))
  assert(result.ok, tostring(result.stderr))
  local configd: mut {string:boolean} = {}
  for address in (result.stdout or ""):gmatch("nameserver%[%d+%]%s*:%s*([^%s%%]+)") do
    configd[address] = true
  end
  if next(configd) == nil then Test.skip("configd lists no name server on this host") end
  for _, server in ipairs(assert(Net.nameservers())) do
    assert(configd[server.host] == true, server.host .. " is not one scutil --dns lists: " .. tostring(result.stdout))
  end
end

local function test_a_numeric_literal_answers_itself_without_a_query()
  -- The only server is a port nothing listens at, so a query would fail.
  local opts: Net.ResolveOptions = { servers = { { host = "127.0.0.1", port = 9 } }, timeout_ns = 1 }
  local record Literal
    address: string
    family: string
  end
  local literals: {Literal} = {
    { address = "127.0.0.1", family = "ipv4" }, { address = "255.255.255.255", family = "ipv4" },
    { address = "::1", family = "ipv6" }, { address = "2001:db8::1", family = "ipv6" },
    { address = "::ffff:192.0.2.1", family = "ipv6" },
  }
  for _, case in ipairs(literals) do
    local found, why = Net.resolve(case.address, opts)
    assert(found ~= nil and why == nil, case.address .. ": " .. tostring(why))
    assert(#found == 1 and found[1].address == case.address and found[1].family == case.family, case.address)
  end
  -- Written back as inet_ntop writes it.
  local written = assert(Net.resolve("2001:0db8:0:0:0:0:0:1", opts))
  local only = written[1]
  assert(only ~= nil and only.address == "2001:db8::1")
end

local function test_a_name_the_resolver_cannot_take_fails_and_a_degenerate_argument_raises(tmp: string)
  for _, name in ipairs({ "", "a\0b.example", "fe80::1%lo", string.rep("a", 255) }) do
    local found, why = Net.resolve(name, { timeout_ns = 1 })
    assert(found == nil and tostring(why) == "Invalid argument", string.format("%q: %s", name, tostring(why)))
  end
  local found, why = Net.resolve("example.test", { servers = { { host = "127.0.0.1,8.8.8.8", port = 53 } } })
  assert(found == nil and tostring(why) == "Invalid argument", why)
  found, why = Net.resolve("example.test", { servers = { { host = "localhost", port = 53 } } })
  assert(found == nil and tostring(why) == "Invalid argument", why)
  found, why = Net.resolve("example.test", { hosts_file = tmp .. "/x\0y" })
  assert(found == nil and tostring(why) == "Invalid argument", why)
  Test.raises(function() local _, _ = Net.resolve("example.test", { timeout_ns = -1 }) end)
  Test.raises(function() local _, _ = Net.resolve("example.test", { servers = {} }) end)
  Test.raises(function()
    local _, _ = Net.resolve("example.test", { servers = { { host = "127.0.0.1", port = 70000 } } })
  end)
  Test.raises(function()
    local _, _ = Net.resolve("example.test", { servers = { { host = "127.0.0.1", port = 0 } } })
  end)
end

--- A name of 254 bytes (253 and a trailing dot) is the longest asked of
--- the resolver: it reaches the lookup, here out of time at once, where
--- one byte more fails before it.
local function test_the_longest_name_is_looked_up_and_one_byte_more_is_refused()
  local labels = { string.rep("a", 63), string.rep("b", 63), string.rep("c", 63), string.rep("d", 61) }
  local longest = table.concat(labels, ".") .. "."
  assert(#longest == 254)
  local found, why = Net.resolve(longest, { timeout_ns = 0 })
  assert(found == nil and tostring(why) ~= "Invalid argument", tostring(why))
  found, why = Net.resolve(longest .. "x", { timeout_ns = 0 })
  assert(found == nil and tostring(why) == "Invalid argument", tostring(why))
end

--- A link-local server c-ares lists with its interface (after the
--- port, as it writes one) is read with it; an interface on an IPv4
--- server, or one that is no interface name, is no server.
local function test_a_link_local_name_server_is_read_with_its_interface()
  local server = assert(Resolv.nameserver_of("[fe80::1]:53%eth0"))
  assert(server.host == "fe80::1" and server.port == 53 and server.interface == "eth0")
  assert(Resolv.server_entry(server) == "[fe80::1]:53%eth0")
  local plain = assert(Resolv.nameserver_of("192.0.2.53:53"))
  assert(plain.interface == nil and Resolv.server_entry(plain) == "192.0.2.53:53")
  local uri = assert(Resolv.nameserver_of("dns://[fe80::1%eth0]:53?tcpport=5353"))
  assert(uri.host == "fe80::1" and uri.port == 5353 and uri.interface == "eth0")
  -- Read as c-ares reads one, though Net.resolve takes no such name.
  local long = assert(Resolv.nameserver_of("[fe80::1]:53%" .. string.rep("e", 16)))
  assert(long.interface == string.rep("e", 16) and not Resolv.interface_name(assert(long.interface)))
  for _, entry in ipairs({ "192.0.2.53:53%eth0", "[fe80::1]:53%", "[fe80::1]:53%a b", "[fe80::1]:53 %eth0",
      "dns://[fe80::1%]:53" }) do
    assert(Resolv.nameserver_of(entry) == nil, entry)
  end
  assert(Resolv.link_local("fe80::1") and Resolv.link_local("febf::1"))
  assert(not Resolv.link_local("fec0::1") and not Resolv.link_local("2001:db8::1") and
      not Resolv.link_local("192.0.2.1"))
end

--- A link-local server is handed to the resolver with its interface:
--- the lookup asks it and fails as asking does (here, out of time or
--- with the server unreachable), not as a bad argument; an interface on
--- an IPv4 server, or one that is no interface name, raises.
local function test_a_link_local_server_is_asked_on_its_interface()
  local found, why = Net.resolve("example.test", { servers = { { host = "fe80::1", port = 9, interface = "lo" } },
    timeout_ns = 0 })
  assert(found == nil and tostring(why) ~= "Invalid argument", tostring(why))
  Test.raises(function()
    local _, _ = Net.resolve("example.test", { servers = { { host = "127.0.0.1", port = 53, interface = "lo" } } })
  end)
  Test.raises(function()
    local _, _ = Net.resolve("example.test", { servers = { { host = "fe80::1", port = 53, interface = "lo,x" } } })
  end)
  Test.raises(function()
    local _, _ = Net.resolve("example.test", { servers = { { host = "2001:db8::1", port = 53, interface = "lo" } } })
  end)
  Test.raises(function()
    local _, _ = Net.resolve("example.test", { servers = { { host = "fe80::1", port = 53 } } })
  end)
  Test.raises(function()
    local _, _ = Net.resolve("example.test", { servers = { { host = "fe80::1", port = 53,
      interface = string.rep("e", 16) } } })
  end)
end
