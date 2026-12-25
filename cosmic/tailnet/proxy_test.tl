local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local type Net = require("cosmic.net")
local NetProxy = require("cosmic.net.proxy")
local type Netstack = require("cosmic.netstack")
local Proxy = require("cosmic.tailnet.proxy")

--- How long a dial here may take.
local WAIT <const> = Clock.seconds(20)

--- A node whose map names `wiki`, `outside` and `v6`, which records its
--- dials and fails each.
local class Stub is Proxy.Node
  dialed: mut {string}

  function lookup(self, name: string): string?
    local names: {string: string} = { wiki = "100.101.102.103", outside = "8.8.8.8", near = "192.168.1.1", v6 = "fd7a:115c:a1e0::1" }
    local numeric = name:find(":", 1, true) ~= nil or name:find("^[%d.]+%.%d+$") ~= nil
    return names[name] or (if numeric then name else nil end)
  end

  function dial(self, host: string, port: integer, _?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local named = host .. ":" .. tostring(port)
    self.dialed[#self.dialed + 1] = named
    return nil, Failure.new("stub")
  end

  function suffix(self): string
    local _ = self
    return "example.ts.net"
  end
end

local function test_tailnet_dial_reaches_the_tailnet_alone()
  local stub: Stub = { dialed = {} }
  local dial = Proxy.dial(stub)
  local _, why = dial("wiki", 80, WAIT)
  assert(why!.message == "stub" and stub.dialed[1] == "100.101.102.103:80", tostring(why))
  local _, why2 = dial("outside", 80, WAIT)
  assert(tostring(why2):find("no address of the tailnet", 1, true), tostring(why2))
  local _, why3 = dial("example.com", 443, WAIT)
  assert(tostring(why3):find("no name of the tailnet", 1, true), tostring(why3))
  local _, why4 = dial("Hubb.example.ts.net.", 443, WAIT)
  assert(not NetProxy.is_outside(why4!) and tostring(why4):find("is named Hubb", 1, true) ~= nil, tostring(why4))
  local _, why5 = dial("badexample.ts.net", 443, WAIT)
  assert(NetProxy.is_outside(why5!), tostring(why5))
  local _, _ = dial("v6", 22, WAIT)
  assert(#stub.dialed == 2 and stub.dialed[2] == "fd7a:115c:a1e0::1:22", stub.dialed[2])
end

--- With an exit node, public hosts are the node's to dial, and a private
--- address or a name of one label stays outside.
local function test_a_dial_with_an_exit_node_takes_public_hosts()
  local stub: Stub = { dialed = {} }
  local dial = Proxy.dial(stub, { exit = true })
  for _, host in ipairs({ "example.com", "outside" }) do
    local _, why = dial(host, 443, WAIT)
    assert(not NetProxy.is_outside(why!), host)
  end
  assert(table.concat(stub.dialed, " ") == "example.com:443 8.8.8.8:443", table.concat(stub.dialed, " "))
  for _, host in ipairs({ "localhost", "near", "app.localhost", "printer.local" }) do
    local _, why = dial(host, 443, WAIT)
    assert(NetProxy.is_outside(why!), host)
  end
  local _, unnamed = dial("gone.example.ts.net", 443, WAIT)
  assert(not NetProxy.is_outside(unnamed!) and #stub.dialed == 2, tostring(unnamed))
  -- A resolver reads 8.8.8.8 in it.
  local _, number = dial("134744072", 443, WAIT)
  assert(not NetProxy.is_outside(number!), tostring(number))
end

--- An address that carries a public one (`::ffff:8.8.8.8`) is reached no
--- other way either, and one of this machine's network is.
local function test_an_exit_node_leaves_only_local_addresses_outside()
  local numeric: Stub = { dialed = {} }
  local dial = Proxy.dial(numeric, { exit = true })
  for _, address in ipairs({ "::ffff:8.8.8.8", "64:ff9b::808:808", "2002:808:808::1", "192.0.2.1", "100.100.100.200" }) do
    local _, why = dial(address, 443, WAIT)
    assert(not NetProxy.is_outside(why!), address)
  end
  for _, address in ipairs({ "127.0.0.1", "10.1.2.3", "10.1.2.3.", "::ffff:10.1.2.3", "::1", "fe80::1", "fe80::1%eth0", "fd00::1", "169.254.169.254" }) do
    local _, why = dial(address, 443, WAIT)
    assert(NetProxy.is_outside(why!), address)
  end
  assert(NetProxy.carries_out(dial, WAIT) == true and NetProxy.carries_out(Proxy.dial(numeric), WAIT) == false)
end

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
