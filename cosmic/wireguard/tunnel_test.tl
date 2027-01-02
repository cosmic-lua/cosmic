--- Two tunnels of [`cosmic.wireguard`], or more, that meet over UDP on the
--- loopback. [`cosmic.wireguard`]'s interop test meets another WireGuard.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Codec = require("cosmic.codec")
local Dns = require("cosmic.dns")
local Key = require("cosmic.key")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local Wireguard = require("cosmic.wireguard")

Test.policy{ loopback = { "127.0.0.1" } }

local WAIT <const> = Clock.seconds(10)

--- A key's bytes, for a [Peer].
local function public_of(key: Key.Secret): string
  return Codec.base64(key.public.bytes)
end

--- The config of `key` at `address`, with `more` lines.
local function config_of(key: Key.Secret, address: string, more: string): Wireguard.Config
  local text = "[Interface]\nPrivateKey = " .. Codec.base64(key.secret) .. "\nAddress = " .. address .. "\n" .. more
  return (assert(Wireguard.decode(text)))
end

--- Starts a tunnel on the loopback.
local function start(config: Wireguard.Config): Wireguard.Tunnel
  return (assert(Wireguard.start(config, { host = "127.0.0.1" })))
end

--- The [Peer] lines of `key`, which `allowed` go to, at `tunnel` where given.
local function peer(key: Key.Secret, allowed: string, tunnel?: Wireguard.Tunnel, more?: string): string
  local lines = "[Peer]\nPublicKey = " .. public_of(key) .. "\nAllowedIPs = " .. allowed .. "\n" .. (more or "")
  if tunnel ~= nil then
    lines = lines .. "Endpoint = 127.0.0.1:" .. tostring(tunnel:port()!) .. "\n"
  end
  return lines
end

--- Serves each connection of `tunnel` at port 80 with `said` and what it reads.
local function serve(tunnel: Wireguard.Tunnel, said: string): Poll.Task
  local listener = assert(tunnel:listen(80))
  return Poll.spawn(function()
    while true do
      local conn = listener:accept()
      if conn == nil then return end
      local got = conn:read()
      if got is string then local _, _ = conn:write(said .. got) end
      local _, _ = conn:close()
    end
  end)
end

--- What `host`'s port 80 answers to "hi", asked through `tunnel`.
local function ask(tunnel: Wireguard.Tunnel, host: string): string
  local conn <close> = assert(tunnel:dial(host, 80, { timeout_ns = WAIT }))
  assert(conn:write("hi"))
  local got = conn:read()
  assert(got is string)
  return got
end

local function test_a_connection_and_a_datagram_go_through()
  local a, b = Key.generate("x25519"), Key.generate("x25519")
  local psk = "PresharedKey = " .. Codec.base64(string.rep("k", 32)) .. "\n"
  Poll.run(function()
    -- The server knows no Endpoint of its client, and learns it.
    local server <close> = start(config_of(b, "10.0.0.1/24, fd00::1", peer(a, "10.0.0.2, fd00::2", nil, psk)))
    local client <close> = start(config_of(a, "10.0.0.2/24, fd00::2", peer(b, "0.0.0.0/0, ::/0", server, psk)))
    local _ = serve(server, "heard ")
    assert(ask(client, "10.0.0.1") == "heard hi")
    assert(ask(client, "fd00::1") == "heard hi")
    local _ = serve(client, "client heard ")
    assert(ask(server, "10.0.0.2") == "client heard hi")

    local to, from = assert(server:datagram(53)), assert(client:datagram(0))
    assert(from:send("a question", Net.udp("10.0.0.1", 53)))
    local got = assert(to:receive(WAIT))
    assert(got.data == "a question" and got.address.host == "10.0.0.2")

    local stands = client:status()[1]!
    assert(stands.public_key == public_of(b) and stands.last_handshake_ns ~= nil)
    assert(stands.received_bytes > 0 and stands.sent_bytes > 0)
    assert(server:status()[1]!.endpoint == "127.0.0.1:" .. tostring(client:port()!))
  end)
end

local function test_a_keepalive_begins_the_handshake_with_no_packet_sent()
  local a, b = Key.generate("x25519"), Key.generate("x25519")
  Poll.run(function()
    local server <close> = start(config_of(b, "10.0.0.1", peer(a, "10.0.0.2")))
    local client <close> = start(config_of(a, "10.0.0.2", peer(b, "10.0.0.1", server, "PersistentKeepalive = 25\n")))
    local _ = serve(client, "client heard ")
    local deadline = Clock.monotonic_ns() + WAIT
    while server:status()[1]!.endpoint == nil do
      assert(Clock.monotonic_ns() < deadline, "no handshake came")
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(ask(server, "10.0.0.2") == "client heard hi")
  end)
end

--- C may send from 10.0.0.0/24 by its own list, but 10.0.0.2 goes to A.
local function test_a_peer_cannot_speak_as_another_whose_prefix_is_longer()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local a, b, c = Key.generate("x25519"), Key.generate("x25519"), Key.generate("x25519")
  Poll.run(function()
    local server <close> = start(config_of(b, "10.0.0.1", peer(a, "10.0.0.2") .. peer(c, "10.0.0.0/24")))
    local _ = serve(server, "heard ")
    local honest <close> = start(config_of(c, "10.0.0.3", peer(b, "10.0.0.1", server)))
    assert(ask(honest, "10.0.0.1") == "heard hi")
    honest:close()
    -- A device drops a second handshake of one peer within 50 ms of the last.
    assert(Clock.sleep(Clock.ms(60)))
    local before = server:status()[2]!.received_bytes
    local liar <close> = start(config_of(c, "10.0.0.2", peer(b, "10.0.0.1", server)))
    local said = assert(server:datagram(9))
    local from = assert(liar:datagram(0))
    assert(from:send(("as A"):rep(250), Net.udp("10.0.0.1", 9)))
    local got, why = said:receive(Clock.ms(300))
    assert(got == nil and why.kind == "timeout")
    assert(server:status()[2]!.received_bytes > before + 1000, "the liar's packets came")
  end)
end

local function test_a_dial_that_cannot_work_says_why()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local a, b, wrong = Key.generate("x25519"), Key.generate("x25519"), Key.generate("x25519")
  Poll.run(function()
    local server <close> = start(config_of(b, "10.0.0.1", peer(wrong, "10.0.0.2")))
    local config = config_of(a, "10.0.0.2", peer(b, "10.0.0.1", server) .. peer(wrong, "10.0.0.9"))
    local early = assert(Wireguard.new(config))
    local none, down = early:dial("10.0.0.1", 80)
    assert(none == nil and down.message == "wireguard: the tunnel is not up")
    local client <close> = start(config)
    local function refused(host: string): string
      local conn, why = client:dial(host, 80, { timeout_ns = Clock.ms(200) })
      assert(conn == nil)
      return why.kind .. ": " .. why.message
    end
    assert(refused("10.0.0.1") == "timeout: wireguard: the peer at 127.0.0.1:" .. tostring(server:port()!) ..
        " answered no handshake: its address, a key or the PresharedKey may be wrong: timed out")
    assert(refused("10.0.0.9") ==
        "timeout: wireguard: the peer of 10.0.0.9 has no Endpoint, and has not connected: timed out")
    assert(refused("10.7.0.1") == "other: wireguard: no peer's AllowedIPs holds 10.7.0.1")
    client:close()
    assert(refused("10.0.0.1") == "closed: wireguard: the tunnel is closed")
  end)
end

--- A tunnel at every address would take another port in its place, where no peer looks for it.
local function test_a_listen_port_that_is_taken_is_refused_and_leaves_the_tunnel_closed()
  local a = Key.generate("x25519")
  Poll.run(function()
    local held <close> = assert(Net.datagram(Net.udp("0.0.0.0", 0)))
    local port = tostring(held.address.port!)
    local tunnel = assert(Wireguard.new(config_of(a, "10.0.0.1", "ListenPort = " .. port)))
    local up, why = tunnel:up()
    assert(up == nil and why.message == "wireguard: UDP port " .. port .. " (ListenPort) is taken", tostring(why))
    local conn, closed = tunnel:dial("10.0.0.2", 80, { timeout_ns = WAIT })
    assert(conn == nil and closed.kind == "closed", tostring(closed))
  end)
end

local function test_a_packet_sent_before_the_tunnel_is_up_delays_nothing()
  local a, b = Key.generate("x25519"), Key.generate("x25519")
  Poll.run(function()
    local server <close> = start(config_of(b, "10.0.0.1", peer(a, "10.0.0.2")))
    local _ = serve(server, "heard ")
    local client <close> = assert(Wireguard.new(config_of(a, "10.0.0.2", peer(b, "10.0.0.1", server)), { host = "127.0.0.1" }))
    local _, _ = assert(client:datagram(0)):send("early", Net.udp("10.0.0.1", 9))
    assert(client:up())
    -- A handshake is sent again after 5 seconds.
    local _ <close> = assert(client:dial("10.0.0.1", 80, { timeout_ns = Clock.seconds(3) }))
  end)
end

local function test_a_close_while_the_tunnel_comes_up_or_a_dial_waits_ends_them()
  local a, b = Key.generate("x25519"), Key.generate("x25519")
  Poll.run(function()
    local tunnel = start(config_of(a, "10.0.0.2", peer(b, "10.0.0.1", nil, "Endpoint = 127.0.0.1:9\n")))
    local ended = ""
    local dialing = Poll.spawn(function()
      local _, why = tunnel:dial("10.0.0.1", 80, { timeout_ns = WAIT })
      ended = tostring(why)
    end)
    assert(Clock.sleep(Clock.ms(5)))
    tunnel:close()
    tunnel:close()
    assert(dialing:join(WAIT))
    assert(ended ~= "", "the dial ended")
    local early = assert(Wireguard.new(config_of(a, "10.0.0.2", "")))
    early:close()
    local up, why = early:up()
    assert(up == nil and why.kind == "closed")
  end)
end

local function test_an_endpoint_made_by_hand_that_is_none_is_refused()
  local config = config_of(Key.generate("x25519"), "10.0.0.2", peer(Key.generate("x25519"), "10.0.0.1"))
  local tunnel, why = Wireguard.new({ ...config, peers = { { ...config.peers[1]!, endpoint = "vpn.example.com" } } })
  assert(tunnel == nil and why.message:find("endpoint is not host:port", 1, true) ~= nil, tostring(why))
end

--- Answers each question at port 53 of `tunnel`: nas.home.test is at 10.0.0.1, and nothing else is anywhere.
local function serve_dns(tunnel: Wireguard.Tunnel)
  local port = assert(tunnel:datagram(53))
  local _ = Poll.spawn(function()
    while true do
      local asked = port:receive()
      if asked == nil then return end
      local query = assert(Dns.decode(asked.data))
      local question = query.questions[1]!
      local known = question.name == "nas.home.test" and question.type == Dns.A
      local answers: {Dns.Record} = if known then {
        { name = question.name, type = Dns.A, class = Dns.IN, cache_flush = false, ttl_seconds = 1, address = "10.0.0.1" },
      } else {} end
      assert(port:send(assert(Dns.encode({ ...Dns.reply(query), rcode = if known then 0 else 3 end, answers = answers })),
        asked.address))
    end
  end)
end

local function test_a_name_is_looked_up_at_the_configs_servers_alone()
  local a, b = Key.generate("x25519"), Key.generate("x25519")
  Poll.run(function()
    local server <close> = start(config_of(b, "10.0.0.1", peer(a, "10.0.0.2")))
    local _ = serve(server, "heard ")
    serve_dns(server)
    local reach = peer(b, "10.0.0.1", server)
    local client <close> = start(config_of(a, "10.0.0.2", "DNS = 10.0.0.1, home.test\n" .. reach))
    assert(ask(client, "nas") == "heard hi")
    assert(ask(client, "nas.home.test") == "heard hi")
    assert(table.concat(assert(client:resolve("fd00::9")), " ") == "fd00::9")
    -- The machine's own resolver knows this one.
    local function refused(tunnel: Wireguard.Tunnel): string
      local conn, why = tunnel:dial("localhost", 80, { timeout_ns = WAIT })
      assert(conn == nil)
      return why.message
    end
    assert(refused(client) == "name not found")
    client:close()
    local deaf <close> = start(config_of(a, "10.0.0.2", reach))
    assert(deaf:takes("10.0.0.1") and not deaf:takes("192.0.2.1") and not deaf:takes("localhost"))
    assert(refused(deaf) == "wireguard: localhost is a name, and the config has no DNS server to ask: add a DNS line")
    local astray <close> = start(config_of(a, "10.0.0.2", "DNS = 10.9.0.1\n" .. reach))
    assert(refused(astray) == "wireguard: the DNS server: wireguard: no peer's AllowedIPs holds 10.9.0.1", refused(astray))
  end)
end
