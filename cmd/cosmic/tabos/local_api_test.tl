--- `cosmic tailscale` asks the tab's node as it asks tailscaled: what it reads is what the node said.
local Clock = require("cosmic.clock")
local LocalApi = require("cmd.cosmic.tabos.local_api")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Tailnet = require("cosmic.tailnet")
local Tailscale = require("cosmic.tailscale")
local Test = require("cosmic.test")
local type TsNode = require("cosmic.tailscale.node")

Test.policy{ loopback = { "127.0.0.1" } }

local WILL <const>: TsNode.User = { id = 7, login_name = "will@example.com", display_name = "Will" }

local function a_peer(id: string, name: string, address: string): TsNode.Peer
  return { id = id, host_name = name, dns_name = name .. ".tail1.ts.net", os = "linux", user_id = 7, addresses = { address },
    tags = {}, online = true, active = true, exit_node = false, exit_node_option = true, relay = "nyc", direct = "",
    last_handshake = "2026-12-25T10:00:00Z", rx_bytes = 10, tx_bytes = 20 }
end

local STATUS <const>: TsNode.Status = { version = "cosmic.tailnet", backend_state = "Running", self = a_peer("n1", "tab", "100.64.0.9"),
  addresses = { "100.64.0.9" }, health = { "no home DERP region yet" }, tailnet = "example.com", magic_dns_suffix = "tail1.ts.net",
  magic_dns = true, cert_domains = {}, peers = { a_peer("n2", "nas", "100.64.0.2"), a_peer("n3", "pi", "100.64.0.3") }, users = { [7] = WILL } }

local NODE <const>: LocalApi.TabNode = {
  status = function(): (TsNode.Status) | (nil, Failure) return STATUS end,
  whois = function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
    if address ~= "100.64.0.2" then return false end
    return { node = { id = 2, stable_id = "n2", name = "nas.tail1.ts.net", host_name = "nas", os = "linux", user_id = 7,
      addresses = { "100.64.0.2" }, tags = {} },
      user = WILL, tagged = false, own = false, caps = { ["example.com/cap/a"] = {}, ["example.com/cap/b"] = { { role = "x" } } } }
  end,
  ping = function(target: string, kind: Tailnet.PingKind): (Tailnet.Ping) | (nil, Failure)
    if target ~= "100.64.0.2" then return nil, Failure.new("no pong came") end
    return { latency_ns = 1250000, derp_region = if kind == "disco" then "nyc" else nil end }
  end,
}

--- What `asks` finds with a client of `node`.
local function across(tmp: string, node: LocalApi.TabNode?, asks: function(client: Tailscale.Client))
  Poll.run(function()
    local listener = assert(Net.listen(Net.unix(tmp .. "/tailscaled.sock")))
    Poll.spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        local request = ""
        while request:find("\r\n\r\n", 1, true) == nil do
          local more = conn:read()
          if more == nil or more == false then break end
          request = request .. more
        end
        assert(conn:write(LocalApi.answer(request, node, "this tab is not on a tailnet yet", false)))
        assert(conn:close())
      end
    end)
    asks(assert(Tailscale.connect({ socket = tmp .. "/tailscaled.sock", timeout_ns = Clock.seconds(20) })))
    assert(listener:close())
  end)
end

local function test_the_client_reads_what_the_node_said(tmp: string)
  across(tmp, NODE, function(client: Tailscale.Client)
    local now = assert(client:status())
    assert(now.backend_state == "Running" and now.tailnet == "example.com" and now.magic_dns and now.health[1] == "no home DERP region yet")
    assert(now.auth_url == nil and now.addresses[1] == "100.64.0.9" and now.users[7]!.login_name == "will@example.com")
    assert(now.self!.id == "n1" and #now.peers == 2)
    local nas = now.peers[1]!
    assert(nas.dns_name == "nas.tail1.ts.net" and nas.online and nas.active and nas.exit_node_option and not nas.exit_node)
    assert(nas.relay == "nyc" and nas.last_handshake == "2026-12-25T10:00:00Z" and nas.last_seen == nil and nas.rx_bytes == 10)
    local who, lost = client:whois("100.64.0.2")
    assert(who ~= nil and who ~= false, tostring(lost))
    assert(who.node.name == "nas.tail1.ts.net" and who.user.login_name == "will@example.com" and not who.own)
    assert(#who.caps["example.com/cap/a"]! == 0 and Json.encode(who.caps["example.com/cap/b"]![1]!) == '{"role":"x"}')
    assert(client:whois("100.64.0.77") == false)
    local pong = assert(client:ping("100.64.0.2"))
    assert(pong.latency_ns == 1250000 and pong.derp_region == "nyc" and pong.endpoint == nil)
    assert(assert(client:ping("100.64.0.2", "TSMP")).derp_region == nil)
    local _, silent = client:ping("100.64.0.3")
    assert(tostring(silent):find("no pong came", 1, true) ~= nil, tostring(silent))
    local _, other = client:ping("100.64.0.2", "ICMP")
    assert(tostring(other):find("disco and TSMP", 1, true) ~= nil, tostring(other))
    local _, prefs = client:prefs()
    assert(tostring(prefs):find("status, whois and ping alone", 1, true) ~= nil, tostring(prefs))
  end)
end

local function test_a_tab_on_no_tailnet_says_so(tmp: string)
  across(tmp, nil, function(client: Tailscale.Client)
    local status = assert(client:status())
    assert(status.backend_state == "Stopped" and status.self == nil and status.health[1] == "this tab is not on a tailnet yet")
    local _, why = client:ping("100.64.0.2")
    assert(tostring(why):find("not on a tailnet yet", 1, true) ~= nil, tostring(why))
  end)
end

local function test_what_is_no_request_is_refused()
  assert(LocalApi.answer("hello\r\n\r\n", NODE, "", false):find("^HTTP/1.1 400 ") ~= nil)
  assert(LocalApi.answer("GET /", NODE, "", false):find("^HTTP/1.1 400 ") ~= nil)
end

local function test_an_agent_reads_and_reaches_no_machine()
  local function asked(line: string): string
    return LocalApi.answer(line .. " HTTP/1.1\r\nHost: local-tailscaled.sock\r\n\r\n", NODE, "", true)
  end
  assert(asked("GET /localapi/v0/status"):find("^HTTP/1.1 200 ") ~= nil)
  assert(asked("GET /localapi/v0/status?peers=false"):find("nas", 1, true) == nil)
  assert(asked("POST /localapi/v0/ping?ip=100.64.0.2&type=TSMP"):find("^HTTP/1.1 403 ") ~= nil)
end
