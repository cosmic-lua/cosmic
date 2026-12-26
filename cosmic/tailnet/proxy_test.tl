local Proxy = require("cosmic.tailnet.proxy")

local function test_a_pac_with_an_exit_node_keeps_private_addresses_direct()
  local pac = Proxy.pac_all("127.0.0.1:1080")
  assert(pac:find('\n  return "PROXY 127.0.0.1:1080";\n', 1, true) ~= nil and pac:find("192\\.168", 1, true) ~= nil, pac)
end

local function test_pac_matches_tailnet_hosts()
  local pac = Proxy.pac("127.0.0.1:1080", "Example.ts.net")
  assert(pac:find("\"example.ts.net\"", 1, true) and pac:find("100\\.(6[4-9]", 1, true), pac)
  assert(not Proxy.pac("127.0.0.1:1080", ""):find("dnsDomainIs", 1, true))
  assert(pac:find('isPlainHostName(host) && host !== "localhost" && host.indexOf(":") < 0', 1, true), pac)
end
