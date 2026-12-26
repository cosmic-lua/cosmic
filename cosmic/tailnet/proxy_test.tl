local Key = require("cosmic.key")
local Proxy = require("cosmic.tailnet.proxy")
local type Wireguard = require("cosmic.wireguard")

local function test_a_pac_with_an_exit_node_keeps_private_addresses_direct()
  local pac = Proxy.pac_all("127.0.0.1:1080")
  assert(pac:find('\n  return "PROXY 127.0.0.1:1080";\n', 1, true) ~= nil and pac:find("192\\.168", 1, true) ~= nil, pac)
end

--- What a tunnel's config takes goes to the proxy before a private address goes direct, and this machine's never does.
local function test_a_pac_with_a_tunnel_sends_its_hosts_too()
  local tunnel: Wireguard.Config = { secret = Key.generate("x25519"), addresses = { "10.77.0.2/32" }, dns = { "10.77.0.1" }, search = { "Home.Test.", "my_corp.lan" },
    peers = { { public = "", allowed_ips = { "10.77.0.0/20", "fd77::/64" }, keepalive_seconds = 0 } } }
  local taken = 'isInNet(host, "10.77.0.0", "255.255.240.0")) return "PROXY 127.0.0.1:1080";'
  for _, pac in ipairs({ Proxy.pac("127.0.0.1:1080", "example.ts.net", tunnel), Proxy.pac_all("127.0.0.1:1080", tunnel) }) do
    local at = pac:find(taken, 1, true)
    assert(at ~= nil and pac:find('dnsDomainIs(host, ".home.test")', 1, true) ~= nil and pac:find("my_corp", 1, true) ~= nil, pac)
    local private = pac:find("192\\.168", 1, true)
    local here = pac:find("^(127|", 1, true)
    assert((private == nil and here == nil) or (here! < at and at < private!), pac)
  end
end

local function test_pac_matches_tailnet_hosts()
  local pac = Proxy.pac("127.0.0.1:1080", "Example.ts.net")
  assert(pac:find("\"example.ts.net\"", 1, true) and pac:find("100\\.(6[4-9]", 1, true), pac)
  assert(not Proxy.pac("127.0.0.1:1080", ""):find("dnsDomainIs", 1, true) and not Proxy.pac("127.0.0.1:1080", "com"):find("dnsDomainIs", 1, true))
  assert(pac:find('isPlainHostName(host) && host !== "localhost" && host.indexOf(":") < 0', 1, true), pac)
end
