--- What [`Child.start`] and the relay's process agree on
--- (internal/cosmic/relay_config.tl): the proxy environment a program is given, the
--- variables a policy with `connect` may not set, the host's own addresses
--- read from Linux's tables, and the config the relay is handed. These are
--- pure: the live relay is in cosmic/child_relay_test.tl.

local RelayConfig = require("internal.cosmic.relay_config")
local Url = require("cosmic.url")

local function test_the_environment_points_every_proxy_client_at_the_relay()
  local env = RelayConfig.proxy_env({})
  for _, name in ipairs({ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy" }) do
    assert(env[name] == "http://127.0.0.1:3128", name .. " is " .. tostring(env[name]))
  end
  for _, name in ipairs({ "ALL_PROXY", "all_proxy" }) do
    assert(env[name] == "socks5h://127.0.0.1:1080", name .. " is " .. tostring(env[name]))
  end
  assert(env["NODE_USE_ENV_PROXY"] == "1")
  assert(env["NO_PROXY"] == "localhost,127.0.0.1,::1" and env.no_proxy == env["NO_PROXY"], -- checked: map_field
    "the sandbox's own network is direct: " .. tostring(env["NO_PROXY"]))
  assert(RelayConfig.http_port == 3128 and RelayConfig.socks_port == 1080)
end

--- A relay on the host's loopback serves both protocols at one port, and
--- each variable carries its token as the password of the user "cosmic".
local function test_a_relay_on_the_hosts_loopback_is_named_with_its_port_and_token()
  local token = string.rep("ab", 32)
  local env = RelayConfig.proxy_env({}, 49152, token)
  for _, name in ipairs({ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy" }) do
    assert(env[name] == "http://cosmic:" .. token .. "@127.0.0.1:49152", name .. " is " .. tostring(env[name]))
  end
  for _, name in ipairs({ "ALL_PROXY", "all_proxy" }) do
    assert(env[name] == "socks5h://cosmic:" .. token .. "@127.0.0.1:49152", name .. " is " .. tostring(env[name]))
  end
  assert(env["NO_PROXY"] == "localhost,127.0.0.1,::1" and env["NODE_USE_ENV_PROXY"] == "1")
end

local function test_a_policys_loopback_addresses_are_direct_too_each_once()
  local env = RelayConfig.proxy_env({ "127.0.0.1", "127.0.0.2", "127.0.0.9", "127.0.0.2" })
  assert(env["NO_PROXY"] == "localhost,127.0.0.1,::1,127.0.0.2,127.0.0.9", env["NO_PROXY"])
  assert(env.no_proxy == env["NO_PROXY"]) -- checked: map_field
end

--- A loopback address a `connect` target names is the host's service, which
--- a client must send to the relay: it leaves `NO_PROXY`, by its bytes
--- whatever its spelling or port. `localhost` leaves with 127.0.0.1 only: a
--- granted ::1 is not the sandbox's own 127.0.0.1 that `localhost` names.
local function test_a_granted_loopback_address_is_not_direct()
  local function skipped(connect: {string}, loopback?: {string}): string
    return RelayConfig.proxy_env(loopback or {}, nil, nil, connect)["NO_PROXY"]!
  end
  assert(skipped({ "127.0.0.1:8080" }) == "::1", skipped({ "127.0.0.1:8080" }))
  assert(skipped({ "127.0.0.1:*" }) == "::1")
  assert(skipped({ "[::1]:8080" }) == "localhost,127.0.0.1", skipped({ "[::1]:8080" }))
  assert(skipped({ "[0:0:0:0:0:0:0:1]:80" }) == "localhost,127.0.0.1", "a spelling of ::1 is ::1")
  assert(skipped({ "[::ffff:127.0.0.1]:80" }) == "::1", "an IPv4-mapped address is the IPv4 address")
  assert(skipped({ "127.0.0.1:1", "[::1]:2" }) == "", skipped({ "127.0.0.1:1", "[::1]:2" }))
  -- Another 127.x host is not in the default list, and stays direct where the policy declares it.
  assert(skipped({ "127.0.0.2:80" }) == "localhost,127.0.0.1,::1")
  assert(skipped({ "127.0.0.2:80" }, { "127.0.0.9" }) == "localhost,127.0.0.1,::1,127.0.0.9")
  assert(skipped({ "api.example.com:443", "10.0.0.1:80", "*:443" }) == "localhost,127.0.0.1,::1",
    "a name, another address and \"*\" leave it as it was")
  assert(RelayConfig.naming({ "127.0.0.1:80", "[::1]:*" }, "::1") == "[::1]:*")
  assert(RelayConfig.naming({ "127.0.0.1:80" }, "127.0.0.2") == "")
end

--- Without a connect target at a loopback address the environment is what
--- it was.
local function test_a_policy_without_a_loopback_grant_has_the_same_environment()
  local plain = RelayConfig.proxy_env({ "127.0.0.2" })
  local given = RelayConfig.proxy_env({ "127.0.0.2" }, nil, nil, { "api.example.com:443", "192.0.2.1:80" })
  for name, value in pairs(plain) do
    assert(given[name] == value, name)
  end
  assert(plain.NO_PROXY == "localhost,127.0.0.1,::1,127.0.0.2") -- checked: map_field
end

local function test_a_variable_the_relay_sets_is_reserved_by_name()
  for _, name in ipairs({ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY",
      "all_proxy", "NO_PROXY", "no_proxy", "NODE_USE_ENV_PROXY" }) do
    assert(RelayConfig.reserved({ "HOME", name }) == name, name .. " is not reserved")
  end
  assert(RelayConfig.reserved({}) == "" and RelayConfig.reserved({ "HOME", "PATH", "Https_Proxy" }) == "",
    "any other name is free")
end

--- What Linux's /proc/net/fib_trie holds of a host with a loopback and an
--- address on one interface, as the kernel writes it.
local FIB_TRIE <const> = [[
Main:
  +-- 0.0.0.0/0 3 0 5
     |-- 0.0.0.0
        /0 universe UNICAST
     +-- 10.1.0.0/16 2 0 2
        +-- 10.1.0.0/30 2 0 1
           |-- 10.1.0.0
              /32 link BROADCAST
              /16 link UNICAST
           |-- 10.1.0.2
              /32 host LOCAL
        |-- 10.1.255.255
           /32 link BROADCAST
     +-- 127.0.0.0/8 2 0 2
        +-- 127.0.0.0/31 1 0 0
           |-- 127.0.0.0
              /32 link BROADCAST
              /8 host LOCAL
           |-- 127.0.0.1
              /32 host LOCAL
        |-- 127.255.255.255
           /32 link BROADCAST
Local:
  +-- 0.0.0.0/0 3 0 5
     +-- 10.1.0.0/16 2 0 2
        +-- 10.1.0.0/30 2 0 1
           |-- 10.1.0.2
              /32 host LOCAL
     +-- 127.0.0.0/8 2 0 2
        +-- 127.0.0.0/31 1 0 0
           |-- 127.0.0.1
              /32 host LOCAL
]]

--- And of /proc/net/if_inet6: the address, the interface's index, its
--- prefix length, scope and flags, and its name.
local IF_INET6 <const> = [[
00000000000000000000000000000001 01 80 10 80       lo
fe80000000000000a00027fffe4e66a1 02 40 20 80     eth0
20010db8000000000000000000000abc 02 40 00 80     eth0
]]

local function test_the_hosts_addresses_are_the_local_host_entries_of_the_tables()
  local found = RelayConfig.parse_addresses(FIB_TRIE, IF_INET6)
  local seen: mut {string:boolean} = {}
  for _, address in ipairs(found) do
    assert(seen[address] ~= true, address .. " is listed twice")
    seen[address] = true
  end
  assert(#found == 5, table.concat(found, " "))
  for _, wanted in ipairs({ "10.1.0.2", "127.0.0.1", "0000:0000:0000:0000:0000:0000:0000:0001",
      "fe80:0000:0000:0000:a000:27ff:fe4e:66a1", "2001:0db8:0000:0000:0000:0000:0000:0abc" }) do
    assert(seen[wanted] == true, wanted .. " is missing from " .. table.concat(found, " "))
  end
  assert(seen["10.1.0.0"] ~= true and seen["127.0.0.0"] ~= true and seen["127.255.255.255"] ~= true,
    "broadcast and network entries are no address of the host")
end

local function test_text_that_is_neither_table_names_no_address()
  assert(#RelayConfig.parse_addresses("", "") == 0)
  assert(#RelayConfig.parse_addresses("garbage\n  /32 host LOCAL\n", "short 01\nzz\n") == 0,
    "a LOCAL line with no address before it, and a short row, are passed over")
end

local function test_an_upstream_is_read_from_the_environment()
  local up = assert(RelayConfig.upstream({
    https_proxy = "http://user:p%40ss@Proxy.Example:3128/", no_proxy = "localhost, .internal.test,10.0.0.1,*.corp.test:8443",
  }))
  assert(up.host == "proxy.example" and up.port == 3128)
  assert(up.authorization == "Basic dXNlcjpwQHNz", up.authorization)
  assert(table.concat(up.no_proxy, "|") == "localhost|.internal.test|10.0.0.1|*.corp.test:8443")
  local bare = assert(RelayConfig.upstream({ HTTPS_PROXY = "proxy.example", NO_PROXY = "*" }))
  assert(bare.host == "proxy.example" and bare.port == 80 and bare.authorization == nil and bare.no_proxy[1] == "*")
  local v6 = assert(RelayConfig.upstream({ https_proxy = "http://[::1]:8080" }))
  assert(v6.host == "::1" and v6.port == 8080)
  assert(RelayConfig.upstream({}) == nil and RelayConfig.upstream({ https_proxy = "" }) == nil)
  for _, bad in ipairs({ "https://proxy.example:443", "socks5://proxy.example:1080", "http://:80", "http://host:0",
      "http://host:99999", "http://host:x", "http://user:p%zz@host:80", "http://u%4:p@host:80" }) do
    local none, why = RelayConfig.upstream({ https_proxy = bad })
    assert(none == nil and why:find("https_proxy", 1, true) ~= nil, bad .. ": " .. tostring(why))
  end
  -- The credentials are never in the reason, whichever way the value is wrong.
  for _, value in ipairs({ "http://user:secret@host:0", "https://user:secret@host:443", "socks5://user:secret@host:1080",
      "user:secret@host:0", "http://user:secret@:80", "http://u:p@secret@host:x", "http://u:pa/secret@host:x",
      "socks5://u:p@secret@host", "socks5://u:pa/secret@host", "http://u:pa/secret@host:x/path", "u:p@secret@host:x",
      "http://user:secret%zz@host:80", "http://secret%4:p@host:80" }) do
    local _, why = RelayConfig.upstream({ https_proxy = value })
    assert(why ~= "" and not why:find("secret", 1, true), value .. ": " .. why)
  end
end

local function test_the_config_travels_as_one_line_and_reads_back()
  local text = RelayConfig.encode({ grants = { "api.example.com:443", "127.0.0.2:8080" },
    upstream = { host = "proxy", port = 3128, authorization = "Basic dXNlcjpwYXNz", no_proxy = { ".corp" },
      addresses = { "10.0.0.9", "::1" } },
    own_addresses = { "10.1.0.2" }, name_servers = { "10.0.0.53:53", "[fe80::1]:53%eth0" }, log = "stderr" })
  assert(not text:find("\n", 1, true), "one line")
  local read = assert(RelayConfig.decode(text))
  assert(table.concat(read.grants, ",") == "api.example.com:443,127.0.0.2:8080")
  local up = assert(read.upstream)
  assert(up.host == "proxy" and up.port == 3128 and up.authorization == "Basic dXNlcjpwYXNz" and
      table.concat(up.no_proxy, ",") == ".corp" and table.concat(assert(up.addresses), ",") == "10.0.0.9,::1")
  assert(table.concat(read.own_addresses, ",") == "10.1.0.2" and read.log == "stderr")
  assert(table.concat(read.name_servers, ",") == "10.0.0.53:53,[fe80::1]:53%eth0")
  local bare = assert(RelayConfig.decode(RelayConfig.encode({ grants = { "a.test:1" },
    own_addresses = {}, name_servers = { "[::1]:53" }, log = "null" })))
  assert(bare.upstream == nil and #bare.own_addresses == 0 and bare.log == "null")
  assert(bare.listeners == nil and bare.token == nil, "Linux's relay is handed its listeners over a channel")
  local loopback = assert(RelayConfig.decode(RelayConfig.encode({ grants = { "a.test:1" }, own_addresses = {},
    name_servers = { "[::1]:53" }, log = "null", listeners = 2, token = "0123456789abcdef0123" })))
  assert(loopback.listeners == 2 and loopback.token == "0123456789abcdef0123")
  local routed = assert(RelayConfig.decode(RelayConfig.encode({ grants = { "100.64.0.3:5432" }, own_addresses = {},
    name_servers = { "[::1]:53" }, log = "null", routed = { "100.64.0.3:5432" }, route_fd = 5 })))
  assert(table.concat(assert(routed.routed), ",") == "100.64.0.3:5432" and routed.route_fd == 5)
  assert(bare.routed == nil and bare.route_fd == nil and bare.asks == nil and routed.asks == nil)
  local asks = assert(RelayConfig.decode(RelayConfig.encode({ grants = { "a.test:1" }, own_addresses = {},
    name_servers = { "[::1]:53" }, log = "null", asks = true, route_fd = 5 })))
  assert(asks.asks == true and asks.route_fd == 5 and asks.routed == nil)
  for _, malformed in ipairs({ "grants=a&own_addresses=&name_servers=%5B%3A%3A1%5D%3A53&log=null&routed=a%3A1",
      "grants=a&own_addresses=&name_servers=%5B%3A%3A1%5D%3A53&log=null&route_fd=5",
      "grants=a&own_addresses=&name_servers=%5B%3A%3A1%5D%3A53&log=null&asks=1",
      "grants=a&own_addresses=&name_servers=%5B%3A%3A1%5D%3A53&log=null&routed=a%3A1&route_fd=2" }) do
    local none, why = RelayConfig.decode(malformed)
    assert(none == nil and why:find("route", 1, true) ~= nil, malformed .. ": " .. why)
  end
end

local function test_a_config_that_is_none_is_refused_naming_why()
  local function says(text: string, expected: string)
    local config, why = RelayConfig.decode(text)
    assert(config == nil and why:find(expected, 1, true) ~= nil, text .. ": " .. tostring(why))
  end
  says("a=%zz", "")
  local ns = "name_servers=127.0.0.1%3A53&"
  says(ns .. "own_addresses=&log=null", "grants is not given")
  says(ns .. "grants=a&log=null", "own_addresses is not given")
  says(ns .. "grants=a&grants=&own_addresses=&log=null", "grants[2] is empty")
  says(ns .. "grants=a&own_addresses=&log=loud", "log is not")
  says(ns .. "grants=a&own_addresses=&log=null&log=stderr", "log is given more than once")
  says(ns .. "grants=a&own_addresses=&log=null&extra=1", '"extra" is not a field of the config')
  -- The relay reads no resolver configuration: its starter names the servers.
  says("grants=a&own_addresses=&log=null", "name_servers is not given")
  says("grants=a&own_addresses=&log=null&name_servers=", "name_servers holds no server")
  for _, entry in ipairs({ "dns.test:53", "10.0.0.53", "10.0.0.53:53%eth0", "[fe80::1]:53",
      "[fe80::1]:53%{eth0}", "dns://10.0.0.53:53?tcpport=5353" }) do
    says("grants=a&own_addresses=&log=null&name_servers=" .. Url.escape(entry), "name_servers[1] is not a server entry")
  end
  local head = ns .. "grants=a&own_addresses=&log=null&"
  local ok = "upstream.port=80&upstream.no_proxy=&upstream.addresses=10.0.0.9"
  assert(RelayConfig.decode(head .. "upstream.host=p.test&" .. ok) ~= nil, "the fixture's record is whole")
  says(head .. ok, "upstream.host is not given")
  says(head .. "upstream.host=p.test&upstream.port=0&upstream.no_proxy=&upstream.addresses=10.0.0.9", "upstream.port")
  says(head .. "upstream.host=p.test&upstream.port=080&upstream.no_proxy=&upstream.addresses=10.0.0.9", "upstream.port")
  says(head .. "upstream.host=p.test&upstream.no_proxy=&upstream.addresses=10.0.0.9", "upstream.port")
  says(head .. "upstream.host=p.test&upstream.authorization=a%0Ab&" .. ok, "upstream.authorization")
  says(head .. "upstream.host=p.test&upstream.authorization=" .. ("a"):rep(16385) .. "&" .. ok,
    "upstream.authorization is longer than 16384 bytes")
  assert(RelayConfig.decode(head .. "upstream.host=p.test&upstream.authorization=" .. ("a"):rep(16384) .. "&" .. ok) ~= nil)
  says(head .. "upstream.host=p.test&upstream.port=80&upstream.addresses=10.0.0.9", "upstream.no_proxy is not given")
  says(head .. "upstream.host=p.test&upstream.port=80&upstream.no_proxy=", "upstream.addresses is not given")
  says(head .. "upstream.host=p.test&upstream.port=80&upstream.no_proxy=&upstream.addresses=", "holds no address")
  says(head .. "upstream.host=p.test&upstream.port=80&upstream.no_proxy=&upstream.addresses=10.0.0.9&upstream.addresses=",
    "upstream.addresses[2] is empty")
  says(head .. "upstream.host=p.test&upstream.port=80&upstream.no_proxy=&upstream.addresses=p.test",
    "upstream.addresses[1]")
  says(head .. "listeners=3", "listeners is not 1 or 2")
  says(head .. "token=a&token=b", "token is given more than once")
  local raised, why = pcall(RelayConfig.encode, { grants = { "" }, own_addresses = {}, name_servers = {}, log = "null" })
  assert(not raised and tostring(why):find("grants[1] is empty", 1, true) ~= nil, tostring(why))
end

--- The config carries each secret whole, and a damaged one is refused
--- without a byte of it in the message.
local function test_credentials_are_carried_and_a_refusal_shows_none()
  local secret = "s3cret+/=&%value"
  local text = RelayConfig.encode({ grants = {}, own_addresses = {}, name_servers = { "[::1]:53" }, log = "null", trust = "PEM\n", cert = "CERT\n", cert_key = "KEY\n", credentials = {
    { name = "A B", host = "h.test", placeholder = "0123456789abcdef", value = secret } } })
  local back = assert(RelayConfig.decode(text))
  local one = assert(back.credentials)[1]!
  assert(one.name == "A B" and one.host == "h.test" and one.placeholder == "0123456789abcdef" and one.value == secret)
  assert(back.trust == "PEM\n" and back.cert == "CERT\n" and back.cert_key == "KEY\n")
  for _, bad in ipairs({ "T h.test 0123 " .. secret, "T h.test:80 0123456789abcdef " .. secret, "T " .. secret }) do
    local none, why = RelayConfig.decode("grants=&own_addresses=&log=null&name_servers=[::1]:53&trust=x&cert=x&cert_key=x&credentials=" .. Url.escape(bad))
    assert(none == nil and why:find("credentials[1]", 1, true) ~= nil and why:find("s3cret", 1, true) == nil, why)
  end
  local none, why = RelayConfig.decode("grants=&own_addresses=&log=null&name_servers=[::1]:53&credentials=" .. Url.escape("T h.test 0123456789abcdef " .. secret))
  assert(none == nil and why:find("trust", 1, true) ~= nil, why)
end
