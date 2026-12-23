--- Worked examples for [`cosmic.tailscale`], shown by `cosmic docs` under
--- the symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table. No daemon runs under
--- a test, so each asks a stand-in for one at a port of the loopback; a
--- program calls [`Tailscale.connect()`], which finds the machine's own.

local HttpServer = require("cosmic.http.server")
local Net = require("cosmic.net")
local Tailscale = require("cosmic.tailscale")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

--- Runs `body` with a client of a stand-in that has `replies`, each by the path asked for.
local function with_daemon(replies: {string: string}, body: function(ts: Tailscale.Client))
  local troubles = assert(HttpServer.serving({
    handle = function(req: HttpServer.Request): HttpServer.Reply
      local reply = replies[req.target]
      if reply == nil then return { status = 404, body = "no match for IP:port\n" } end
      return { status = 200, body = reply }
    end,
  }, function(address: Net.Address)
    body(assert(Tailscale.connect({ port = address.port })))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Who made a request, decided by the address it came from: `may` is what a
--- server asks before it does what only an admin may. An address that is no
--- node's, a daemon that fails to answer, and this machine's own address,
--- which any process on it may use, are each refused.
function Example.whois()
  local owner = '"UserProfile": {"ID": 42, "LoginName": "ada@example.com", "DisplayName": "Ada"}, ' ..
    '"CapMap": {"example.com/cap/admin": [{"level": "all"}]}'
  with_daemon({
    ["/localapi/v0/whois?addr=100.64.0.3%3A50123"] = "not JSON",
    ["/localapi/v0/whois?addr=100.64.0.2%3A50123"] = '{"Node": {"ID": 7, "StableID": "nA", ' ..
      '"Name": "laptop.example.ts.net.", "User": 42, "Addresses": ["100.64.0.2/32"]}, ' .. owner .. "}",
    ["/localapi/v0/whois?addr=100.64.0.1%3A50123"] = '{"Node": {"ID": 1, "StableID": "nSELF", ' ..
      '"Name": "box.example.ts.net.", "User": 42, "Addresses": ["100.64.0.1/32"]}, ' .. owner .. "}",
    ["/localapi/v0/status?peers=false"] = '{"Version": "1.100.0", ' ..
      '"Self": {"ID": "nSELF", "PublicKey": "nodekey:5e1f", "TailscaleIPs": ["100.64.0.1"]}}',
  }, function(ts: Tailscale.Client)
    local function may(address: string): boolean
      local who, why = ts:whois(address)
      if who == nil then
        print("whois: " .. tostring(why))
        return false
      end
      return who ~= false and not who.own and who.caps["example.com/cap/admin"] ~= nil
    end
    local who, _ = ts:whois("100.64.0.2:50123")
    assert(who ~= nil and who ~= false)
    print(who.user.login_name, who.node.name, who.tagged)
    assert(who.user.login_name == "ada@example.com" and not who.tagged)
    assert(may("100.64.0.2:50123"))
    assert(not may("192.0.2.7:50123") and not may("100.64.0.1:50123") and not may("100.64.0.3:50123"))
  end)
end

--- The node's own name, and the peers that are online.
function Example.status()
  with_daemon({ ["/localapi/v0/status"] = [[{
    "Version": "1.100.0", "BackendState": "Running", "TailscaleIPs": ["100.64.0.1"],
    "Self": {"ID": "nSELF", "PublicKey": "nodekey:5e1f", "HostName": "box", "DNSName": "box.example.ts.net.",
      "OS": "linux", "UserID": 42, "TailscaleIPs": ["100.64.0.1"], "Online": true, "Active": false,
      "ExitNode": false, "ExitNodeOption": false, "Relay": "", "CurAddr": ""},
    "MagicDNSSuffix": "example.ts.net", "CertDomains": ["box.example.ts.net"],
    "Peer": {
      "nodekey:aa": {"ID": "nA", "HostName": "laptop", "DNSName": "laptop.example.ts.net.", "OS": "macOS",
        "UserID": 42, "TailscaleIPs": ["100.64.0.2"], "Online": true, "Active": true,
        "ExitNode": false, "ExitNodeOption": false, "Relay": "fra", "CurAddr": "192.0.2.1:41641"},
      "nodekey:bb": {"ID": "nB", "HostName": "phone", "DNSName": "phone.example.ts.net.", "OS": "iOS",
        "UserID": 42, "TailscaleIPs": ["100.64.0.3"], "Online": false, "Active": false,
        "ExitNode": false, "ExitNodeOption": false, "Relay": "fra", "CurAddr": ""}},
    "User": {"42": {"ID": 42, "LoginName": "ada@example.com", "DisplayName": "Ada"}}
  }]] }, function(ts: Tailscale.Client)
    local status = assert(ts:status())
    local online: mut {string} = {}
    for _, peer in ipairs(status.peers) do
      if peer.online then online[#online + 1] = peer.host_name end
    end
    local own = assert(status.self)
    print(own.dns_name, table.concat(online, " "))
    assert(own.dns_name:find("^box%.example%.ts%.net") ~= nil and #status.peers == 2)
    assert(#online == 1 and online[1] == "laptop")
  end)
end

return Example
