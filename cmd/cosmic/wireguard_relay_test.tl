--- `cosmic wireguard relay` (cmd/cosmic/wireguard_relay.tl): what its command line asks for and refuses, and a datagram
--- through the relay it serves.

local Acme = require("cosmic.acme")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Relay = require("cosmic.wireguard.relay")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")
local WebSocket = require("cosmic.http.websocket")
local WireguardRelay = require("cmd.cosmic.wireguard_relay")
local bare = require("internal.build.bare")
local verb = require("cmd.cosmic.wireguard")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

local TOKEN <const> = ("t"):rep(Relay.TOKEN_LEAST)

--- A run of `relay` and `argv` with `files` to read: its exit code, the plan it served (nil where it served none) and
--- its complaints.
local function run(argv: {string}, files: {string: string}): integer, WireguardRelay.Plan?, string
  local said: mut {string} = {}
  local served: WireguardRelay.Plan? = nil
  local code = verb.run({ "wireguard", "relay", table.unpack(argv) }, {
    out = function(_: string): boolean, string return true, "" end,
    err = function(line: string) said[#said + 1] = line end,
    read = function(path: string): string?, string
      local text = files[path]
      if text == nil then return nil, path .. ": No such file or directory" end
      return text, ""
    end,
    serve = function(_: verb.Plan, _: function(line: string)): integer return bare.failed end,
    relay = function(plan: WireguardRelay.Plan, _: function(line: string)): integer
      served = plan
      return bare.ok
    end,
  })
  return code, served, table.concat(said, "\n")
end

local function test_a_line_says_what_to_relay()
  local files: {string: string} = { ["t"] = TOKEN .. "\n", ["short"] = "sesame\n", ["odd"] = ("t"):rep(40) .. " x\n" }
  local code, plan, said = run({ "--token-file", "t", "192.0.2.1:51820", "Nas.example.com:51820" }, files)
  assert(code == bare.ok and plan ~= nil, said)
  assert(table.concat(plan.endpoints, " ") == "192.0.2.1:51820 nas.example.com:51820")
  assert(plan.token == TOKEN and #plan.origins == 0 and plan.at.shown == "127.0.0.1:1081")
  code, plan, said = run({ "--token-file=t", "--origin=https://a.example", "--origin", "http://localhost:8080",
    "--listen=0.0.0.0:9000", "[2001:db8::1]:51820" }, files)
  assert(code == bare.ok and plan ~= nil, said)
  assert(table.concat(plan.origins, " ") == "https://a.example http://localhost:8080" and plan.at.shown == "0.0.0.0:9000")

  local record Case
    argv: {string}
    code: integer
    says: string
  end
  local cases: {Case} = {
    { argv = { "--token-file=t" }, code = bare.refused, says = "takes the endpoints" },
    { argv = { "192.0.2.1:51820" }, code = bare.refused, says = "needs --token-file" },
    { argv = { "--token-file=t", "192.0.2.1" }, code = bare.refused, says = "is not a WireGuard endpoint host:port" },
    { argv = { "--token-file=t", "192.0.2.1:0" }, code = bare.refused, says = "is not a WireGuard endpoint host:port" },
    { argv = { "--token-file=t", "--origin=*", "192.0.2.1:1" }, code = bare.refused, says = "--origin takes a site" },
    { argv = { "--token-file=t", "--origin=https://a.example/", "192.0.2.1:1" }, code = bare.refused, says = "with no path" },
    { argv = { "--token-file=t", "--listen=here", "192.0.2.1:1" }, code = bare.refused, says = "--listen takes" },
    { argv = { "--token-file=t", "--agree-tos", "192.0.2.1:1" }, code = bare.refused, says = "of a --domain" },
    { argv = { "--token-file=t", "--state=/s", "192.0.2.1:1" }, code = bare.refused, says = "of a --domain" },
    { argv = { "--token-file=t", "--domain=a.example", "192.0.2.1:1" }, code = bare.refused, says = "accept its terms" },
    { argv = { "--token-file=t", "--agree-tos", "--domain=192.0.2.7", "192.0.2.1:1" }, code = bare.refused, says = "public name" },
    { argv = { "--token-file=t", "--agree-tos", "--domain=*.a.example", "192.0.2.1:1" }, code = bare.refused, says = "public name" },
    { argv = { "--token-file=t", "--agree-tos", "--domain=localhost", "192.0.2.1:1" }, code = bare.refused, says = "public name" },
    { argv = { "--token-file=t", "--agree-tos", "--domain=a.example", "--state=", "192.0.2.1:1" }, code = bare.refused, says = "--state takes" },
    { argv = { "--token-file=t", "--agree-tos", "--domain=a.example", "--directory=http://a.example", "192.0.2.1:1" },
      code = bare.refused, says = "https URL" },
    { argv = { "--token-file=t", "--agree-tos", "--domain=a.example", "--directory=https://", "192.0.2.1:1" },
      code = bare.refused, says = "https URL" },
    { argv = { "--token-file=t", "--agree-tos", "--domain=a.example", "--directory=https://ca.example/dir", "192.0.2.1:1" },
      code = bare.refused, says = "--directory needs --state" },
    { argv = { "--token-file=t", "--agree-tos", "--domain=a.example", "--listen=0.0.0.0:80", "192.0.2.1:1" },
      code = bare.refused, says = "port 80" },
    { argv = { "--token-file=gone", "192.0.2.1:1" }, code = bare.undone, says = "gone: No such file" },
    { argv = { "--token-file=short", "192.0.2.1:1" }, code = bare.undone, says = "at least 32" },
    { argv = { "--token-file=odd", "192.0.2.1:1" }, code = bare.undone, says = "at least 32" },
  }
  for _, case in ipairs(cases) do
    code, plan, said = run(case.argv, files)
    assert(code == case.code and plan == nil and said:find(case.says, 1, true) ~= nil, said)
    assert(said:find("sesame", 1, true) == nil and said:find(TOKEN, 1, true) == nil, said)
  end
end

local function test_the_relay_carries_a_datagram_and_shows_no_token()
  local said: mut {string} = {}
  local got: string? = nil
  local peer <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0), { timeout_ns = Clock.seconds(10) }))
  local endpoint = "127.0.0.1:" .. tostring(peer.address.port!)
  local hello = string.pack("<I4", 3) .. ("c"):rep(60)
  local code = WireguardRelay.serve(
    { endpoints = { endpoint }, token = TOKEN, origins = {}, at = { address = Net.tcp("127.0.0.1", 0), shown = "here" } },
    function(line: string) said[#said + 1] = line end,
    function(at: Net.Address, server: Net.Server)
      local _ = Poll.spawn(function()
        local _ <close> = Defer.new(function() server:stop() end)
        local ws = assert(WebSocket.connect("ws://127.0.0.1:" .. tostring(at.port!) .. "/?endpoint=" .. endpoint,
          { protocols = { Relay.PROTOCOL, "token." .. TOKEN }, timeout_ns = Clock.seconds(10) }))
        assert(ws:send(Relay.framed(hello), "binary"))
        got = assert(peer:receive()).data
        assert(ws:close())
      end)
    end)
  local lines = table.concat(said, "\n")
  assert(code == bare.ok and got == hello, lines)
  assert(said[1] == "cosmic: wireguard: relays to " .. endpoint .. "; clients connect to ws://here/", said[1])
  assert(lines:find("a client of " .. endpoint .. " came", 1, true) ~= nil and lines:find(TOKEN, 1, true) == nil, lines)
end

local function test_a_domain_is_served_at_443_and_checked_at_80()
  local files: {string: string} = { ["t"] = TOKEN }
  local code, plan, said = run({ "--token-file=t", "--domain=Relay.example.com", "--agree-tos", "--state=/s", "192.0.2.1:51820" }, files)
  assert(code == bare.ok and plan ~= nil, said)
  local public = plan.public
  assert(public ~= nil and public.domain == "relay.example.com")
  assert(plan.at.shown == "0.0.0.0:443" and public.check.host == "0.0.0.0" and public.check.port == 80)
  code, plan, said = run({ "--token-file=t", "--domain=a.example", "--agree-tos", "--state=/s", "--listen=[::]:8443", "192.0.2.1:1" }, files)
  assert(code == bare.ok and plan ~= nil and plan.public ~= nil, said)
  assert(plan.at.shown == "[::]:8443" and plan.public.check.host == "::" and plan.public.check.port == 80)
end

--- With a certificate the relay is reached over TLS alone: in the clear, the token is not even looked at.
local function test_a_relay_with_a_certificate_takes_clients_over_tls_alone(tmp: string)
  local chain = TlsFixture.read("d.pem")
  assert(Fs.write(tmp .. "/certificate.pem", chain .. TlsFixture.read("a.key")))
  local auto = Acme.auto({ names = { "localhost" }, dir = tmp, terms_agreed = true, directory = "https://ca.example/",
    request = function(_: string, url: string, _: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      error("the kept certificate is good, and the CA was asked for " .. url)
    end })
  local said: mut {string} = {}
  local got: string? = nil
  local clear: integer? = nil
  local peer <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0), { timeout_ns = Clock.seconds(10) }))
  local endpoint = "127.0.0.1:" .. tostring(peer.address.port!)
  local hello = string.pack("<I4", 3) .. ("c"):rep(60)
  local path = "/?endpoint=" .. endpoint
  local protocols: {string} = { Relay.PROTOCOL, "token." .. TOKEN }
  local code = WireguardRelay.serve(
    { endpoints = { endpoint }, token = TOKEN, origins = {}, at = { address = Net.tcp("127.0.0.1", 0), shown = "here" },
      public = { domain = "localhost", auto = auto, check = Net.tcp("127.0.0.1", 0) } },
    function(line: string) said[#said + 1] = line end,
    function(at: Net.Address, server: Net.Server, check?: Net.Address)
      clear = assert(check).port
      local _ = Poll.spawn(function()
        local _ <close> = Defer.new(function() server:stop() end)
        local plain, why = WebSocket.connect("ws://127.0.0.1:" .. tostring(clear) .. path,
          { protocols = protocols, timeout_ns = Clock.seconds(10) })
        assert(plain == nil and why.code == 308, tostring(why))
        local conn = assert(Net.connect(Net.tcp("127.0.0.1", at.port!), { tls = assert(Tls.client({ roots = "none", ca = chain })),
          server_name = "localhost", timeout_ns = Clock.seconds(10) }))
        local ws = assert(WebSocket.client(conn, "localhost", path, { protocols = protocols, timeout_ns = Clock.seconds(10) }))
        assert(ws:send(Relay.framed(hello), "binary"))
        got = assert(peer:receive()).data
        assert(ws:close())
      end)
    end)
  local lines = table.concat(said, "\n")
  assert(code == bare.ok and got == hello, lines)
  assert(lines:find("clients connect to wss://localhost:", 1, true) ~= nil and lines:find("ws://", 1, true) == nil, lines)
  assert(lines:find(TOKEN, 1, true) == nil, lines)
end
