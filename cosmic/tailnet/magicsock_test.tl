--- [`cosmic.tailnet.magicsock`]: two sockets in one process, on
--- loopback, with the DERP and STUN servers of
--- [`internal.build.derp_fixture`]. They pick the one region as home,
--- relay over DERP while neither knows the other's disco key, find the
--- direct path by disco pings once they do, and fall back to DERP when it
--- dies. The disco timers run on a clock the test moves.

local Cipher = require("cosmic.cipher")
local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Codec = require("cosmic.codec")
local Derp = require("cosmic.tailnet.derp")
local DerpMap = require("cosmic.tailnet.derp_map")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Disco = require("cosmic.tailnet.disco")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Magicsock = require("cosmic.tailnet.magicsock")
local Net = require("cosmic.net")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Stream = require("cosmic.stream")
local Stun = require("cosmic.tailnet.stun")
local Test = require("cosmic.test")
local derp_fixture = require("internal.build.derp_fixture")

Test.policy{ cpu_features = true, loopback = { "127.0.0.1" } }

--- What the test's clock reads, moved by the test.
local now = 1000000000000

local function clock(): integer
  return now
end

--- Waits, in real time, up to two seconds, for `cond`.
local function eventually(cond: function(): boolean, what: string)
  for _ = 1, 200 do
    if cond() then return end
    assert(Clock.sleep(Clock.ms(10)))
  end
  error("never: " .. what)
end

--- A datagram a socket received.
local record Got
  data: string
  endpoint: string
  public?: string
end

--- The tasks a test started, cancelled as it ends.
local background: mut {Poll.Task} = {}

local function spawn(f: function())
  local task = Poll.spawn(f)
  background[#background + 1] = task
end

--- Ends what the test started.
local function stop_background()
  for _, task in ipairs(background) do
    task:cancel()
  end
  background = {}
end

local function test_derp_then_direct_then_derp_again()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  Poll.run(function()
    local server = derp_fixture.start_derp(spawn)
    local stun_port = derp_fixture.start_stun(spawn)
    local map = assert(DerpMap.decode(Json.encode({ Regions = { ["900"] = derp_fixture.region(900, server.port, stun_port) } })!))

    local keys = {
      alice = { node = Key.generate("x25519"), disco = Key.generate("x25519") },
      bob = { node = Key.generate("x25519"), disco = Key.generate("x25519") },
    }
    local got: mut {string: mut {Got}} = { alice = {}, bob = {} }
    local homes: mut {string: integer} = {}
    local socks: mut {string: Magicsock.Socket} = {}
    local runs: mut {Poll.Task} = {}
    for _, name in ipairs({ "alice", "bob" }) do
      local k = keys[name]!
      local sock = assert(Magicsock.new{
        node = k.node, disco = k.disco, host = "127.0.0.1", derp_http = true, clock = clock, seed = 1,
        receive = function(data: string, endpoint: string, public?: string)
          local list = got[name]!
          list[#list + 1] = { data = data, endpoint = endpoint, public = public }
        end,
        on_home_derp = function(id: integer) homes[name] = id end,
      })
      socks[name] = sock
      sock:set_derp_map(map)
      local task = Poll.spawn(function() sock:run() end)
      runs[#runs + 1] = task
    end
    local alice, bob = socks["alice"]!, socks["bob"]!
    local a_pub, b_pub = keys.alice.node.public.bytes, keys.bob.node.public.bytes

    -- The STUN round picks region 900, and its answer, the socket's own
    -- address on loopback, is the one endpoint.
    eventually(function(): boolean return homes["alice"] == 900 and homes["bob"] == 900 end, "a home")
    assert(alice:home_derp() == 900)
    local a_eps = alice:endpoints()
    assert(#a_eps == 1 and a_eps[1]!.type == "stun" and a_eps[1]!.addr:find("^127%.0%.0%.1:%d+$") ~= nil,
      tostring(a_eps[1] and a_eps[1]!.addr))
    eventually(function(): boolean
      return server.clients[a_pub] ~= nil and server.clients[b_pub] ~= nil
    end,
      "both on DERP")

    -- Without disco keys, datagrams go over DERP alone.
    alice:set_peers({ { public = b_pub, disco = "", endpoints = {}, home_derp = 900 } })
    bob:set_peers({ { public = a_pub, disco = "", endpoints = {}, home_derp = 900 } })
    assert(alice:send("over derp", b_pub))
    eventually(function(): boolean return #got["bob"]! == 1 end, "bob gets it over DERP")
    local first = got["bob"]![1]!
    assert(first.data == "over derp" and first.public == a_pub and first.endpoint == "peer:" .. Codec.hex(a_pub))
    assert(server.relayed == 1 and alice:path(b_pub) == nil)
    assert(not alice:send("nobody", string.rep("\1", 32)))

    -- With them, disco pings find the direct path and traffic takes it.
    local b_eps = bob:endpoints()
    alice:set_peers({ { public = b_pub, disco = keys.bob.disco.public.bytes, endpoints = { b_eps[1]!.addr },
      home_derp = 900 } })
    bob:set_peers({ { public = a_pub, disco = keys.alice.disco.public.bytes, endpoints = { a_eps[1]!.addr },
      home_derp = 900 } })
    assert(alice:send("finding", b_pub))
    eventually(function(): boolean return alice:path(b_pub) == b_eps[1]!.addr end, "a direct path")
    local relayed = server.relayed
    local before = #got["bob"]!
    assert(alice:send("direct", b_pub))
    eventually(function(): boolean return #got["bob"]! == before + 1 end, "bob gets it directly")
    local direct = got["bob"]![before + 1]!
    assert(direct.data == "direct" and direct.public == a_pub and direct.endpoint == "peer:" .. Codec.hex(a_pub))
    assert(server.relayed == relayed, "the direct datagram went over DERP")
    -- Bob answers over the path Alice's ping told him of.
    assert(bob:send("back", a_pub))
    eventually(function(): boolean
      return #got["alice"]! >= 1 and got["alice"]![#got["alice"]!]!.data == "back"
    end,
      "alice gets the answer")

    -- The path dies: once it goes untrusted, datagrams go over DERP too,
    -- and once its pings time out, over DERP alone.
    local bob_udp = bob.udp[1]!.socket
    assert(bob_udp:close())
    now = now + Clock.seconds(7)
    alice:tick()
    relayed = server.relayed
    before = #got["bob"]!
    assert(alice:send("fallback", b_pub))
    eventually(function(): boolean return #got["bob"]! == before + 1 end, "bob gets it over DERP again")
    assert(got["bob"]![before + 1]!.data == "fallback" and server.relayed > relayed)
    now = now + Clock.seconds(6)
    alice:tick()
    assert(alice:path(b_pub) == nil)

    alice:close()
    bob:close()
    for _, task in ipairs(runs) do
      assert(task:join(Clock.seconds(5)))
    end
    stop_background()
  end)
end

--- With a WebSocket two sockets reach each other through DERP alone, with
--- no UDP bound, also after a change of the network.
local function test_a_web_socket_needs_no_udp()
  local _ <close> = Defer.new(function() Pages.web_socket = nil end)
  Poll.run(function()
    local server = derp_fixture.start_derp(spawn)
    local map = assert(DerpMap.decode(Json.encode({ Regions = { ["900"] = derp_fixture.region(900, server.port, 1) } })!))
    local opened = 0
    -- What a browser does: its handshake is over before the first byte of DERP.
    Pages.web_socket = function(url: string, protocols: {string}, _: integer): (Stream.Duplex) | (nil, Failure)
      assert(url:find("^ws://") ~= nil and protocols[1] == "derp", url)
      opened = opened + 1
      local conn = assert(Net.connect(Net.tcp("127.0.0.1", server.port), { timeout_ns = Clock.seconds(5) }))
      assert(conn:write("GET /derp HTTP/1.1\r\nHost: derp\r\nConnection: Upgrade\r\nUpgrade: DERP\r\n\r\n"))
      local head = ""
      while head:sub(-4) ~= "\r\n\r\n" do
        local byte, why = conn:read(1)
        if not (byte is string) then error(tostring(why)) end
        head = head .. byte
      end
      return conn
    end
    local got: mut {string} = {}
    local socks: mut {Magicsock.Socket} = {}
    local nodes = { Key.generate("x25519"), Key.generate("x25519") }
    for i = 1, 2 do
      local sock = assert(Magicsock.new{ node = nodes[i]!, disco = Key.generate("x25519"), derp_http = true, clock = clock, seed = 1,
        receive = function(data: string) got[#got + 1] = data end })
      sock:set_derp_map(map)
      sock:set_peers({ { public = nodes[3 - i]!.public.bytes, disco = "", endpoints = {}, home_derp = 900 } })
      spawn(function() sock:run() end)
      socks[i] = sock
    end
    local first, second = socks[1]!, socks[2]!
    eventually(function(): boolean return first:home_derp() == 900 and second:home_derp() == 900 end, "a home with no STUN")
    eventually(function(): boolean
      return server.clients[nodes[1]!.public.bytes] ~= nil and server.clients[nodes[2]!.public.bytes] ~= nil
    end, "both on DERP")
    assert(first:send("one", nodes[2]!.public.bytes))
    eventually(function(): boolean return got[1] == "one" end, "the first datagram")
    assert(#first.udp == 0 and #first:endpoints() == 0)
    now = now + Clock.minutes(5)
    first:tick()
    first:rebind()
    eventually(function(): boolean
      local _ = first:send("two", nodes[2]!.public.bytes)
      return got[#got] == "two"
    end, "a datagram after a rebind")
    assert(#first.udp == 0 and opened >= 2)
    first:close()
    second:close()
    stop_background()
  end)
end

--- A socket connects on demand to a peer's home region, which is not
--- its own, and closes that connection after a minute unused; it
--- connects again to its home when the server drops it; it reaches a
--- peer over the region the peer last sent from where it knows no home
--- for it.
local function test_other_regions_reconnect_and_idle()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  Poll.run(function()
    local home_server = derp_fixture.start_derp(spawn)
    local other_server = derp_fixture.start_derp(spawn)
    local stun_port = derp_fixture.start_stun(spawn)
    local map = assert(DerpMap.decode(Json.encode({ Regions = {
      ["900"] = derp_fixture.region(900, home_server.port, stun_port), ["901"] = derp_fixture.region(901, other_server.port, -1),
    } })!))
    local node = Key.generate("x25519")
    local got: mut {Got} = {}
    local sock = assert(Magicsock.new{
      node = node, disco = Key.generate("x25519"), host = "127.0.0.1", derp_http = true, clock = clock,
      receive = function(data: string, endpoint: string, public?: string)
        got[#got + 1] = { data = data, endpoint = endpoint, public = public }
      end,
    })
    sock:set_derp_map(map)
    spawn(function() sock:run() end)
    eventually(function(): boolean return home_server.clients[node.public.bytes] ~= nil end, "home connected")
    assert(sock:home_derp() == 900)

    -- Carol is a bare DERP client on region 901.
    local carol_key = Key.generate("x25519")
    local carol <close> = assert(Derp.connect("http://127.0.0.1:" .. tostring(other_server.port), carol_key))
    local carol_pub = carol_key.public.bytes
    sock:set_peers({ { public = carol_pub, disco = "", endpoints = {}, home_derp = 901 } })
    assert(sock:send("to carol", carol_pub))
    local m = assert(carol:receive())
    while m.kind ~= "packet" do m = assert(carol:receive()) end
    assert(m.data == "to carol" and m.source == node.public.bytes)
    assert(carol:send(node.public.bytes, "from carol"))
    eventually(function(): boolean return #got == 1 end, "carol's datagram")
    assert(got[1]!.data == "from carol" and got[1]!.public == carol_pub)

    -- A peer with no home is reached over the connection it last sent
    -- from, while that is up.
    sock:set_peers({ { public = carol_pub, disco = "", endpoints = {}, home_derp = 0 } })
    assert(carol:send(node.public.bytes, "again"))
    eventually(function(): boolean return #got == 2 end, "carol's second datagram")
    assert(sock:send("routed", carol_pub))
    m = assert(carol:receive())
    while m.kind ~= "packet" do m = assert(carol:receive()) end
    assert(m.data == "routed")

    -- Unused for a minute, the connection to 901 closes, and the route
    -- over it with it; home stays.
    now = now + Clock.seconds(61)
    sock:tick()
    eventually(function(): boolean return other_server.clients[node.public.bytes] == nil end, "901 closed")
    assert(home_server.clients[node.public.bytes] ~= nil)
    assert(not sock:send("no route", carol_pub))
    sock:set_peers({ { public = carol_pub, disco = "", endpoints = {}, home_derp = 901 } })
    assert(sock:send("home again", carol_pub))
    m = assert(carol:receive())
    while m.kind ~= "packet" do m = assert(carol:receive()) end
    assert(m.data == "home again")

    -- The home server drops the connection: the socket connects again.
    local conn = home_server.clients[node.public.bytes]!
    assert(conn:close())
    eventually(function(): boolean
      local c = home_server.clients[node.public.bytes]
      return c ~= nil and c ~= conn
    end, "home reconnected")
    sock:close()
    stop_background()
  end)
end

--- A datagram from an address no disco exchange tied to a peer is
--- named by that address, and a send to the name reaches it; STUN,
--- disco from a key no peer has, and Geneve-wrapped datagrams are not
--- given to `receive`.
local function test_unknown_sources_and_what_is_not_wireguard()
  Poll.run(function()
    local got: mut {Got} = {}
    local sock = assert(Magicsock.new{
      node = Key.generate("x25519"), disco = Key.generate("x25519"), host = "127.0.0.1", clock = clock,
      receive = function(data: string, endpoint: string, public?: string)
        got[#got + 1] = { data = data, endpoint = endpoint, public = public }
      end,
    })
    spawn(function() sock:run() end)
    local raw <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local to = Net.udp("127.0.0.1", sock.udp[1]!.port)
    local stranger = Key.generate("x25519")
    local disco = "TS\xf0\x9f\x92\xac" .. stranger.public.bytes .. string.rep("\0", 40)
    local geneve = "\0\0\x7a\x12\0\0\1\0" .. "\4\0\0\0wireguard"
    for _, data in ipairs({ Stun.request(string.rep("\1", 12)), disco, geneve, "\4\0\0\0data" }) do
      assert(raw:send(data, to))
    end
    eventually(function(): boolean return #got >= 1 end, "the datagram")
    assert(Clock.sleep(Clock.ms(50)))
    assert(#got == 1 and got[1]!.data == "\4\0\0\0data" and got[1]!.public == nil)
    local endpoint = got[1]!.endpoint
    assert(endpoint == "udp:127.0.0.1:" .. tostring(raw.address.port), endpoint)
    assert(sock:send("reply", nil, endpoint))
    local back = assert(raw:receive(Clock.seconds(2)))
    assert(back.data == "reply")
    assert(not sock:send("x", nil, "nowhere"))
    sock:close()
    stop_background()
  end)
end

--- A socket that does not run, with the peers `peers` (name to node and
--- disco keys) and the regions `ids` in its DERP map, each a node on
--- loopback nobody serves.
local function idle_socket(ids: {integer}, score?: {string: number}): Magicsock.Socket
  local regions: mut {string: Json.Value} = {}
  for _, id in ipairs(ids) do
    regions[tostring(id)] = derp_fixture.region(id, 9, 9)
  end
  local wire: mut {string: Json.Value} = { Regions = regions }
  if score ~= nil then wire["HomeParams"] = { RegionScore = score } end
  local sock = assert(Magicsock.new{
    node = Key.generate("x25519"), disco = Key.generate("x25519"), host = "127.0.0.1", clock = clock,
    receive = function(_: string, _: string, _?: string) end,
  })
  sock:set_derp_map(assert(DerpMap.decode(Json.encode(wire)!)))
  return sock
end

--- A node's keys.
local record Keys
  node: Key.Secret
  disco: Key.Secret
end

local function keys(): Keys
  return { node = Key.generate("x25519"), disco = Key.generate("x25519") }
end

--- `message` as `from` seals it for `sock`.
local function sealed(from: Keys, sock: Magicsock.Socket, message: Disco.Message): string
  local box = assert(Cipher.box_key(from.disco, assert(Key.public("x25519", sock.disco_public))))
  return Disco.seal(box, from.disco.public.bytes, message)
end

--- What `packet`, a disco message `sock` sent, says to `to`.
local function opened(to: Keys, sock: Magicsock.Socket, packet: string): Disco.Message
  local box = assert(Cipher.box_key(to.disco, assert(Key.public("x25519", sock.disco_public))))
  return assert(Disco.open(box, packet))
end

--- A ping over DERP from a region whose id does not fit 16 bits gets a
--- pong whose source port is the id cut to 16 bits, as Go's is, and does
--- not raise in the reader.
local function test_derp_pong_from_a_region_past_16_bits()
  Poll.run(function()
    local sock = idle_socket({ 70000 })
    local bob = keys()
    sock:set_peers({ { public = bob.node.public.bytes, disco = bob.disco.public.bytes, endpoints = {}, home_derp = 0 } })
    local tx = string.rep("\9", 12)
    sock:on_disco(sealed(bob, sock, { kind = "ping", tx_id = tx }), nil, 70000, bob.node.public.bytes)
    local queued = sock.derps[70000]!.queue
    assert(#queued == 1 and queued[1]![1] == bob.node.public.bytes)
    local pong = opened(bob, sock, queued[1]![2]!)
    assert(pong.kind == "pong" and pong.tx_id == tx and pong.source == "127.3.3.40:4464", pong.source)
    sock:close()
  end)
end

--- No disco message, however its plaintext reads, raises where a reader
--- task handles it: over UDP, or over DERP from a region of any id.
local function test_hostile_disco_does_not_raise()
  Poll.run(function()
    local sock = idle_socket({ 1, 70000 })
    local bob = keys()
    sock:set_peers({ { public = bob.node.public.bytes, disco = bob.disco.public.bytes, endpoints = { "127.0.0.1:9" },
      home_derp = 1 } })
    local box = assert(Cipher.box_key(bob.disco, assert(Key.public("x25519", sock.disco_public))))
    local draw = Rand.new(7)
    for i = 1, 400 do
      local length = draw:int(0, 80)
      local bytes: mut {string} = { string.char(draw:int(1, 3)), string.char(draw:int(0, 1)) }
      for _ = 3, length do
        bytes[#bytes + 1] = string.char(draw:int(0, 255))
      end
      local plain = table.concat(bytes)
      local nonce = string.pack(">I8", i) .. string.rep("\0", 16)
      local packet = Disco.MAGIC .. bob.disco.public.bytes .. nonce ..
        Cipher.seal("xsalsa20-poly1305", box, nonce, plain)
      sock:on_disco(packet, "127.0.0.1:9")
      sock:on_disco(packet, nil, if i % 2 == 0 then 1 else 70000 end, bob.node.public.bytes)
      sock:on_udp(plain, "127.0.0.1:9")
      sock:on_udp(packet:sub(1, length), "127.0.0.1:9")
    end
    sock:close()
  end)
end

--- A call-me-maybe is heeded only over DERP, from the node whose disco
--- key sealed it.
local function test_call_me_maybe_only_from_its_sender()
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local bob, carol = keys(), keys()
    local b_pub, c_pub = bob.node.public.bytes, carol.node.public.bytes
    sock:set_peers({
      { public = b_pub, disco = bob.disco.public.bytes, endpoints = {}, home_derp = 0 },
      { public = c_pub, disco = carol.disco.public.bytes, endpoints = {}, home_derp = 0 },
    })
    local call = sealed(bob, sock, { kind = "call_me_maybe", endpoints = { "127.0.0.1:9" } })
    sock:on_disco(call, "127.0.0.1:9")
    sock:on_disco(call, nil, 900, c_pub)
    assert(next(sock.peers[b_pub]!.paths) == nil and next(sock.peers[c_pub]!.paths) == nil)
    sock:on_disco(call, nil, 900, b_pub)
    assert(sock.peers[b_pub]!.paths["127.0.0.1:9"] ~= nil)
    assert(next(sock.peers[c_pub]!.paths) == nil)
    sock:close()
  end)
end

--- A ping repeated from the same address, with the same transaction id,
--- gets one pong, and one ping of the address; a new one gets another
--- pong.
local function test_repeated_ping_gets_one_pong()
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local bob = keys()
    sock:set_peers({ { public = bob.node.public.bytes, disco = bob.disco.public.bytes, endpoints = {}, home_derp = 0 } })
    local raw <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local from = "127.0.0.1:" .. tostring(raw.address.port)
    local tx = string.rep("\3", 12)
    local ping = sealed(bob, sock, { kind = "ping", tx_id = tx, node_key = bob.node.public.bytes })
    sock:on_disco(ping, from)
    sock:on_disco(ping, from)
    local first = assert(raw:receive(Clock.seconds(2)))
    local pong = opened(bob, sock, first.data)
    assert(pong.kind == "pong" and pong.tx_id == tx and pong.source == from)
    assert(opened(bob, sock, assert(raw:receive(Clock.seconds(2))).data).kind == "ping", "the new address is pinged")
    assert(raw:receive(Clock.ms(200)) == nil, "the repeated ping got a pong")
    local tx2 = string.rep("\4", 12)
    sock:on_disco(sealed(bob, sock, { kind = "ping", tx_id = tx2 }), from)
    local second = assert(raw:receive(Clock.seconds(2)))
    assert(opened(bob, sock, second.data).tx_id == tx2)
    sock:close()
  end)
end

--- A DERP packet routes its sender's datagrams back over its connection
--- only where the sender is a peer, and only while the connection is up
--- and the peer is one; a peer gone from the server loses its route.
local function test_derp_routes_only_for_peers_while_up()
  Poll.run(function()
    local sock = idle_socket({ 900, 901 })
    local bob = keys()
    local b_pub = bob.node.public.bytes
    local peers: {Magicsock.Peer} = { { public = b_pub, disco = "", endpoints = {}, home_derp = 0 } }
    sock:set_peers(peers)
    local c = sock:conn(901)
    for i = 1, 50 do
      sock:on_derp(c, { kind = "packet", source = string.rep(string.char(i), 32), data = "\4\0\0\0x" })
    end
    assert(next(sock.derp_route) == nil, "a stranger got a route")
    sock:on_derp(c, { kind = "packet", source = b_pub, data = "\4\0\0\0x" })
    assert(sock.derp_route[b_pub] == c)
    assert(sock:send("routed", b_pub) and #c.queue == 1)
    sock:on_derp(c, { kind = "peer_gone", peer = b_pub })
    assert(sock.derp_route[b_pub] == nil)

    sock:on_derp(c, { kind = "packet", source = b_pub, data = "\4\0\0\0x" })
    sock:close_conn(c)
    assert(sock.derp_route[b_pub] == nil and not sock:send("closed", b_pub))

    local c2 = sock:conn(901)
    sock:on_derp(c2, { kind = "packet", source = b_pub, data = "\4\0\0\0x" })
    assert(sock.derp_route[b_pub] == c2)
    sock:set_peers({})
    assert(next(sock.derp_route) == nil and next(sock.shared) == nil)
    sock:close()
  end)
end

--- While a UDP path is trusted, a datagram goes over it alone, but a
--- WireGuard handshake message with the retry bit goes over DERP too, as
--- Go mirrors it: a hybrid one may be past what the path carries. With
--- no home region it goes over UDP alone.
local function test_a_handshake_retry_goes_over_derp_too()
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local bob, carol = keys(), keys()
    local b_pub, c_pub = bob.node.public.bytes, carol.node.public.bytes
    sock:set_peers({
      { public = b_pub, disco = "", endpoints = {}, home_derp = 900 },
      { public = c_pub, disco = "", endpoints = {}, home_derp = 0 },
    })
    for _, pub in ipairs({ b_pub, c_pub }) do
      local peer = sock.peers[pub]!
      peer.best, peer.trust_until = "127.0.0.1:9", math.maxinteger
    end
    local c = sock:conn(900)
    assert(sock:send("\x04\x00\x00\x00data", b_pub))
    assert(sock:send("\x01\x00\x00\x00first", b_pub))
    assert(#c.queue == 0, tostring(#c.queue))
    assert(sock:send("\x01\x00\x00\x80again", b_pub))
    assert(sock:send("\x02\x00\x00\x80answer", b_pub))
    assert(#c.queue == 2 and c.queue[1]![2] == "\x01\x00\x00\x80again" and c.queue[2]![2] == "\x02\x00\x00\x80answer")
    assert(sock:send("\x01\x00\x00\x80again", c_pub))
    assert(#c.queue == 2)
    sock:close()
  end)
end

--- A burst of datagrams sent before the DERP writer runs is held whole,
--- up to a netstack connection's window of them, not cut to the oldest.
local function test_a_window_burst_over_derp_is_held_whole()
  Poll.run(function()
    local sock = idle_socket({ 900, 901 })
    local bob = keys()
    local b_pub = bob.node.public.bytes
    local peers: {Magicsock.Peer} = { { public = b_pub, disco = "", endpoints = {}, home_derp = 0 } }
    sock:set_peers(peers)
    local c = sock:conn(901)
    sock:on_derp(c, { kind = "packet", source = b_pub, data = "\4\0\0\0x" })
    for i = 1, 212 do
      assert(sock:send("datagram " .. tostring(i), b_pub))
    end
    assert(#c.queue == 212, tostring(#c.queue))
    assert(c.queue[1]![2] == "datagram 1")
    sock:close()
  end)
end

--- The DERP writer takes 12 datagrams of data at a time, or 4 ACKs, in
--- order, so that the relay's queue of 32 holds what they bring.
local function test_derp_writer_takes_small_bursts()
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local key = keys().node.public.bytes
    local data, ack = ("d"):rep(1240), ("a"):rep(92)
    local c = sock:conn(900)
    local queue: mut {{string}} = {}
    for _ = 1, 5 do
      queue[#queue + 1] = { key, ack }
    end
    for _ = 1, 14 do
      queue[#queue + 1] = { key, data }
    end
    c.queue = queue
    local first, first_cost = sock:take_burst(c, 12)
    assert(#first == 4 and first_cost == 12)
    local mixed, mixed_cost = sock:take_burst(c, 12)
    assert(#mixed == 10 and mixed[1]![2] == ack and mixed[2]![2] == data and mixed_cost == 12, tostring(#mixed))
    assert(#sock:take_burst(c, 3) == 3)
    assert(#sock:take_burst(c, 12) == 2 and #c.queue == 0)
    assert(#sock:take_burst(c, 12) == 0)
    sock:close()
  end)
end

--- The DERP writer sends a whole burst, and a write that failed leaves
--- its datagrams queued before newer ones, the oldest dropped past the
--- queue's size.
local function test_derp_writer_sends_a_burst_and_keeps_a_failed_one()
  Poll.run(function()
    local server = derp_fixture.start_derp(spawn)
    local map = assert(DerpMap.decode(Json.encode({ Regions = { ["900"] = derp_fixture.region(900, server.port, 9) } })!))
    local k = keys()
    local sock = assert(Magicsock.new{
      node = k.node, disco = k.disco, host = "127.0.0.1", derp_http = true, clock = clock, seed = 1,
      receive = function(_: string, _: string, _?: string) end,
    })
    sock:set_derp_map(map)
    local b_pub = keys().node.public.bytes
    sock:set_peers({ { public = b_pub, disco = "", endpoints = {}, home_derp = 900 } })
    local c = sock:conn(900)
    spawn(function() sock:run() end)
    eventually(function(): boolean return c.client ~= nil end, "a DERP client")
    for i = 1, 212 do
      assert(sock:send("datagram " .. tostring(i), b_pub))
    end
    eventually(function(): boolean return server.sent == 212 end, "the whole burst at the server")

    -- Datagrams that come a few at a time are held to one burst a millisecond too.
    local began = Clock.monotonic_ns()
    for i = 1, 240 do
      assert(sock:send("datagram " .. ("d"):rep(1200), b_pub))
      if i % 6 == 0 then assert(Clock.sleep(0)) end
    end
    eventually(function(): boolean return server.sent == 452 end, "the short bursts at the server")
    assert(Clock.monotonic_ns() - began >= Clock.ms(18), "20 bursts take 18 ms at the least")

    local failed: mut {{string}} = {}
    for i = 1, 200 do
      failed[i] = { b_pub, "failed " .. tostring(i) }
    end
    local newer: mut {{string}} = {}
    for i = 1, 100 do
      newer[i] = { b_pub, "newer " .. tostring(i) }
    end
    c.queue = newer
    sock:requeue(c, failed)
    assert(#c.queue == 256, tostring(#c.queue))
    assert(c.queue[1]![2] == "failed 45", c.queue[1]![2])
    assert(c.queue[156]![2] == "failed 200" and c.queue[157]![2] == "newer 1")
    assert(c.queue[256]![2] == "newer 100")
    sock:close()
    stop_background()
  end)
end

--- The home is picked from the best latency of recent rounds, weighted by
--- scores above 0; a region that missed a round stays home while DERP
--- frames come from it.
local function test_home_from_recent_rounds()
  Poll.run(function()
    local ms = Clock.ms(1)
    local sock = idle_socket({ 900, 901 })
    sock:pick_home({ [900] = 20 * ms, [901] = 50 * ms }, now, now)
    assert(sock:home_derp() == 900)
    -- 900's answer is lost, but its connection was heard from.
    sock.derp_heard[900] = now
    sock:pick_home({ [901] = 5 * ms }, now, now)
    assert(sock:home_derp() == 900)
    -- Not heard from: one round without it moves home.
    sock.derp_heard[900] = nil
    sock:pick_home({ [901] = 5 * ms }, now, now)
    assert(sock:home_derp() == 901)

    -- 901 answered in 5 ms a round ago: against home 900's 30 ms now it
    -- wins, though its 25 ms this round alone would not move home.
    local other = idle_socket({ 900, 901 })
    other:pick_home({ [900] = 40 * ms, [901] = 5 * ms }, now, now)
    assert(other:home_derp() == 901)
    other:set_home(900)
    other:pick_home({ [900] = 30 * ms, [901] = 25 * ms }, now, now)
    assert(other:home_derp() == 901)

    -- A score of 0 is ignored; 2 doubles a latency.
    local scored = idle_socket({ 900, 901 }, { ["900"] = 0, ["901"] = 2 })
    scored:pick_home({ [900] = 30 * ms, [901] = 20 * ms }, now, now)
    assert(scored:home_derp() == 900)
    -- One too large for any latency is only the worst.
    local huge = idle_socket({ 900, 901 }, { ["900"] = 1e300 })
    huge:pick_home({ [900] = 1 * ms, [901] = 20 * ms }, now, now)
    assert(huge:home_derp() == 901)
    local zero = idle_socket({ 900, 901 }, { ["900"] = 0 })
    zero:pick_home({ [900] = 30 * ms, [901] = 20 * ms }, now, now)
    assert(zero:home_derp() == 901)
    for _, s in ipairs({ sock, other, scored, zero, huge }) do
      s:close()
    end
  end)
end

--- A region the map gives other servers, or that was gone from it for a
--- while, is picked by what its new servers answer: neither the old ones'
--- latency nor their frames count for them.
local function test_redefined_region_starts_afresh()
  Poll.run(function()
    local ms = Clock.ms(1)
    local function mapped(regions: {string: Json.Value}): DerpMap.Map
      return assert(DerpMap.decode(Json.encode({ Regions = regions })!))
    end
    local first = { ["900"] = derp_fixture.region(900, 9, 9), ["901"] = derp_fixture.region(901, 9, 9) }
    local other = { ["900"] = derp_fixture.region(900, 9, 9), ["901"] = derp_fixture.region(901, 10, 9) }
    local without = { ["900"] = derp_fixture.region(900, 9, 9) }
    for _, maps in ipairs({ { first }, { other }, { without, other }, { without, first } }) do
      local sock = idle_socket({ 900, 901 })
      sock:pick_home({ [900] = 40 * ms, [901] = 5 * ms }, now, now)
      assert(sock:home_derp() == 901)
      sock.derp_heard[901] = now
      sock:set_home(900)
      for _, regions in ipairs(maps) do
        sock:set_derp_map(mapped(regions))
      end
      -- The old 5 ms alone would move home: 25 ms is not a third faster.
      sock:pick_home({ [900] = 30 * ms, [901] = 25 * ms }, now, now)
      local kept = maps[1] == first
      assert(sock:home_derp() == (if kept then 901 else 900 end))
      assert((sock.derp_heard[901] ~= nil) == kept)
      sock:close()
    end
  end)
end

--- A peer sending to the home region reaches the socket only once it
--- is connected there; with no region that can be home, there is no
--- DERP to wait for.
local function test_home_up()
  Poll.run(function()
    local function new_socket(): Magicsock.Socket
      return assert(Magicsock.new{
        node = Key.generate("x25519"), disco = Key.generate("x25519"), host = "127.0.0.1", clock = clock,
        receive = function(_: string, _: string, _?: string) end,
      })
    end
    local function socket(regions: {string: Json.Value}): Magicsock.Socket
      local sock = new_socket()
      sock:set_derp_map(assert(DerpMap.decode(Json.encode({ Regions = regions })!)))
      return sock
    end
    -- Region `id`, with `mark` set on the region, or STUNOnly on its node
    -- when `mark` is "STUNOnly".
    local function marked(id: integer, mark: string): Json.Value
      local node: {string: Json.Value} = {
        Name = tostring(id) .. "a", RegionID = id, HostName = "127.0.0.1", IPv4 = "127.0.0.1", IPv6 = "none",
        DERPPort = 9, STUNPort = 9, STUNOnly = mark == "STUNOnly",
      }
      local r: {string: Json.Value} = {
        RegionID = id, RegionCode = "r" .. tostring(id), RegionName = "R", Nodes = { node },
        Avoid = mark == "Avoid", NoMeasureNoHome = mark == "NoMeasureNoHome",
      }
      return r
    end
    local unmapped = new_socket()
    assert(unmapped:home_up())
    local none = socket({
      ["900"] = marked(900, "Avoid"), ["901"] = marked(901, "NoMeasureNoHome"), ["902"] = marked(902, "STUNOnly"),
    })
    assert(none:home_up())
    local one = socket({ ["900"] = marked(900, "Avoid"), ["901"] = derp_fixture.region(901, 9, 9) })
    assert(not one:home_up())
    one:set_home(901)
    assert(not one:home_up())
    for _, s in ipairs({ unmapped, none, one }) do
      s:close()
    end
  end)
end

--- The number of entries of `map`.
local function size<V>(map: {string: V}): integer
  local n = 0
  for _ in pairs(map) do
    n = n + 1
  end
  return n
end

--- One ping replayed from many source ports keeps at most 100 paths of
--- its peer, the newest, and ties none of those sources to it; a path a
--- pong answered is not evicted. A repeat from a port keeps its path no
--- longer: once stale, a tick prunes it. A ping from a listed path ties
--- it.
local function test_replayed_ping_from_many_ports_is_capped()
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local bob = keys()
    local b_pub = bob.node.public.bytes
    local raw <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local listed = "127.0.0.1:" .. tostring(raw.address.port)
    sock:set_peers({ { public = b_pub, disco = bob.disco.public.bytes, endpoints = { listed }, home_derp = 0 } })
    local ping = sealed(bob, sock, { kind = "ping", tx_id = string.rep("\5", 12), node_key = b_pub })
    local peer = sock.peers[b_pub]!
    sock:on_disco(ping, "127.0.0.1:10000")
    peer.paths["127.0.0.1:10000"]!.latency = 1
    for i = 1, 5000 do
      sock:on_disco(ping, "127.0.0.1:" .. tostring(10000 + i))
    end
    assert(size(peer.paths) == 100 and peer.count == 100, tostring(size(peer.paths)))
    assert(next(sock.by_addr) == nil, "a replayed ping tied its source")
    assert(peer.paths["127.0.0.1:10000"] ~= nil, "an answered path was evicted")
    assert(peer.paths["127.0.0.1:10001"] == nil and peer.paths["127.0.0.1:15000"] ~= nil)

    sock:on_disco(ping, listed)
    assert(sock.by_addr[listed] == peer)
    local pong = opened(bob, sock, assert(raw:receive(Clock.seconds(2))).data)
    assert(pong.kind == "pong" and pong.source == listed)

    -- Two captured pings, replayed in turn, keep no path alive.
    local other = sealed(bob, sock, { kind = "ping", tx_id = string.rep("\6", 12), node_key = b_pub })
    now = now + Clock.seconds(20)
    sock:on_disco(other, "127.0.0.1:15000")
    now = now + Clock.seconds(20)
    sock:on_disco(ping, "127.0.0.1:15000")
    now = now + Clock.seconds(6)
    sock:tick()
    assert(peer.paths["127.0.0.1:15000"] == nil, "a repeated ping kept its path")
    assert(peer.paths[listed] ~= nil and size(peer.paths) == peer.count)
    sock:on_disco(ping, "127.0.0.1:20001")
    assert(peer.paths["127.0.0.1:20001"] ~= nil)
    sock:close()
  end)
end

--- A ping from an address the netmap does not list draws a ping back at
--- once, and the pong to it ties the address, with no tick and nothing
--- sent to the peer. A flood of them from new ports draws five a second.
local function test_a_ping_from_a_new_address_is_pinged_back()
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local bob = keys()
    local b_pub = bob.node.public.bytes
    sock:set_peers({ { public = b_pub, disco = bob.disco.public.bytes, endpoints = {}, home_derp = 0 } })
    local peer = sock.peers[b_pub]!
    local raw <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local from = "127.0.0.1:" .. tostring(raw.address.port)
    local function ping_from(source: string, n: integer)
      sock:on_disco(sealed(bob, sock, { kind = "ping", tx_id = string.pack(">I4", n) .. string.rep("\7", 8),
        node_key = b_pub }), source)
    end
    ping_from(from, 1)
    assert(opened(bob, sock, assert(raw:receive(Clock.seconds(2))).data).kind == "pong")
    local asked = opened(bob, sock, assert(raw:receive(Clock.seconds(2))).data)
    assert(asked.kind == "ping" and asked.node_key == sock.node_public)
    assert(sock.by_addr[from] == nil, "the ping alone tied its source")
    sock:on_disco(sealed(bob, sock, { kind = "pong", tx_id = asked.tx_id, source = "127.0.0.1:1" }), from)
    assert(sock.by_addr[from] == peer and peer.best == from, "the pong tied it")
    -- An answered path is left to the heartbeat.
    ping_from(from, 2)
    assert(next(peer.sent) == nil)

    now = now + Clock.seconds(1)
    for i = 1, 50 do
      ping_from("127.0.0.1:" .. tostring(10000 + i), 100 + i)
    end
    assert(size(peer.sent) == 5, tostring(size(peer.sent)))
    -- One past the five is pinged once the peer pings from there again; one
    -- pinged lately is not.
    now = now + Clock.seconds(1)
    ping_from("127.0.0.1:10050", 200)
    ping_from("127.0.0.1:10001", 201)
    assert(size(peer.sent) == 6 and peer.paths["127.0.0.1:10050"]!.last_ping == now)
    sock:close()
  end)
end

--- A peer that answers each ping from another address ties none of them
--- to it: only an answer from a path of its own does.
local function test_a_pong_ties_a_path_alone()
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local bob = keys()
    local b_pub = bob.node.public.bytes
    sock:set_peers({ { public = b_pub, disco = bob.disco.public.bytes, endpoints = { "127.0.0.1:9" }, home_derp = 0 } })
    local peer = sock.peers[b_pub]!
    local function answer(source: string)
      now = now + Clock.seconds(6)
      sock:on_disco(sealed(bob, sock, { kind = "call_me_maybe", endpoints = { "127.0.0.1:9" } }), nil, 1, b_pub)
      local tx = assert((next(peer.sent)))
      sock:on_disco(sealed(bob, sock, { kind = "pong", tx_id = tx, source = "127.0.0.1:1" }), source)
      assert(peer.sent[tx] == nil, "the pong was not taken")
    end
    for i = 1, 20 do
      answer("127.0.0.1:" .. tostring(20000 + i))
    end
    assert(next(sock.by_addr) == nil, "a pong tied an address that is no path")
    assert(peer.best == "127.0.0.1:9", "the pong still counts for the path it answers")
    answer("127.0.0.1:9")
    assert(sock.by_addr["127.0.0.1:9"] == peer and size(sock.by_addr) == 1)
    sock:close()
  end)
end

--- The key of one server of a region is not asked of its others, and
--- one whose key changed is dialed again with none.
local function test_a_region_fails_over_past_a_changed_key()
  Poll.run(function()
    local server_a = derp_fixture.start_derp(spawn)
    local server_b = derp_fixture.start_derp(spawn)
    local function node(name: string, port: integer): Json.Value
      return {
        Name = name, RegionID = 900, HostName = "127.0.0.1", IPv4 = "127.0.0.1", IPv6 = "none", DERPPort = port,
        STUNPort = -1,
      }
    end
    local sock = assert(Magicsock.new{
      node = Key.generate("x25519"), disco = Key.generate("x25519"), host = "127.0.0.1", clock = clock,
      derp_http = true, receive = function(_: string, _: string, _?: string) end,
    })
    sock:set_derp_map(assert(DerpMap.decode(Json.encode({ Regions = { ["900"] = {
      RegionID = 900, RegionCode = "r", RegionName = "R", Nodes = { node("a", server_a.port), node("b", server_b.port) },
    } } })!)))
    local conn: Magicsock.Conn = { region = 900, queue = {}, last_write = now, closed = false, server_keys = {} }
    local function dialed(): string
      local client <close> = assert(sock:dial(conn))
      return client.server_key
    end
    local key_a, key_b = server_a.secret.public.bytes, server_b.secret.public.bytes
    assert(dialed() == key_a and conn.server_keys["a"] == key_a)
    -- As if a had restarted with another key.
    conn.server_keys["a"] = key_b
    assert(dialed() == key_b, "b takes over")
    assert(dialed() == key_a, "a is dialed again with no key")
    sock:close()
    stop_background()
  end)
end

--- A region the map gives another server is connected to anew, there; one
--- whose servers are the same keeps its connection, whatever else of it
--- changed.
local function test_a_region_given_another_server_is_connected_to_there()
  Poll.run(function()
    local old, new = derp_fixture.start_derp(spawn), derp_fixture.start_derp(spawn)
    local stun_port = derp_fixture.start_stun(spawn)
    local k = keys()
    local public = k.node.public.bytes
    local roomy = 0
    local sock = assert(Magicsock.new{
      node = k.node, disco = k.disco, host = "127.0.0.1", derp_http = true, clock = clock,
      on_room = function() roomy = roomy + 1 end,
      receive = function(_: string, _: string, _?: string) end,
    })
    local function set(port: integer, code?: string)
      sock:set_derp_map(assert(DerpMap.decode(Json.encode({
        Regions = { ["900"] = derp_fixture.region(900, port, stun_port, code) },
      })!)))
    end
    set(old.port)
    spawn(function() sock:run() end)
    eventually(function(): boolean return sock:home_up() and old.clients[public] ~= nil end, "home up")
    local before = sock.derps[900]!
    set(old.port, "renamed")
    assert(sock.derps[900] == before and not before.closed, "the same servers keep the connection")
    -- A sender that waits for room in the old queue is told of the new one.
    assert(sock:send_derp(900, public, "waits"))
    local told = roomy
    set(new.port, "renamed")
    assert(roomy == told + 1, "on_room as the queue is dropped")
    assert(before.closed and sock:home_derp() == 900, "the old server is left")
    eventually(function(): boolean
      return new.clients[public] ~= nil and new.heard[public] ~= nil and new.heard[public]![1] == "preferred 1"
    end, "home at the new server")
    eventually(function(): boolean return old.clients[public] == nil end, "gone from the old server")
    sock:close()
    stop_background()
  end)
end

--- A call-me-maybe gives at most 64 paths, none of them unspecified,
--- multicast or broadcast, and the same message again within the ping
--- interval pings none of them again; past it, it pings them all.
local function test_call_me_maybe_caps_endpoints()
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local bob = keys()
    local b_pub = bob.node.public.bytes
    sock:set_peers({ { public = b_pub, disco = bob.disco.public.bytes, endpoints = {}, home_derp = 0 } })
    local endpoints: mut {string} = {
      "0.0.0.0:1", "224.0.0.1:1", "255.255.255.255:1", "[::ffff:255.255.255.255]:1", "[ff02::1]:1", "[::]:1",
    }
    for i = 1, 3600 do
      endpoints[#endpoints + 1] = "127.0.0.1:" .. tostring(10000 + i)
    end
    local call = sealed(bob, sock, { kind = "call_me_maybe", endpoints = endpoints })
    sock:on_disco(call, nil, 900, b_pub)
    now = now + Clock.seconds(1)
    sock:on_disco(call, nil, 900, b_pub)
    local peer = sock.peers[b_pub]!
    assert(size(peer.paths) == 64 and peer.count == 64, tostring(size(peer.paths)))
    assert(peer.paths["127.0.0.1:10001"] ~= nil and peer.paths["127.0.0.1:10065"] == nil)
    assert(size(peer.sent) == 64, tostring(size(peer.sent)))
    -- A call naming new paths within the interval pings them once it
    -- ends, from the tick.
    table.insert(endpoints, 1, "127.0.0.1:30000")
    sock:on_disco(sealed(bob, sock, { kind = "call_me_maybe", endpoints = endpoints }), nil, 900, b_pub)
    local new = peer.paths["127.0.0.1:30000"]!
    assert(size(peer.sent) == 64 and new.last_ping == nil)
    now = now + Clock.seconds(4)
    sock:tick()
    -- The tick timed out the first 64 pings, then sent 64 more.
    assert(new.last_ping == now and size(peer.sent) == 64, tostring(size(peer.sent)))
    sock:close()
  end)
end

--- A netmap entry gives at most its first 64 endpoints as paths, so a
--- send to the peer sends at most 64 pings however many it lists, and
--- leaves room for a path of the peer's own ping.
local function test_netmap_endpoints_are_capped()
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local bob = keys()
    local b_pub = bob.node.public.bytes
    local raw <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local from = "127.0.0.1:" .. tostring(raw.address.port)
    local endpoints: mut {string} = {}
    for i = 1, 5000 do
      endpoints[i] = "127.0.0.1:" .. tostring(10000 + i)
    end
    local function set(list: {string})
      sock:set_peers({ { public = b_pub, disco = bob.disco.public.bytes, endpoints = list, home_derp = 0 } })
    end
    set(endpoints)
    local peer = sock.peers[b_pub]!
    assert(size(peer.paths) == 64 and peer.count == 64, tostring(size(peer.paths)))
    assert(peer.paths[endpoints[64]!] ~= nil and peer.paths[endpoints[65]!] == nil)
    local _ = sock:send("\4\0\0\0", b_pub)
    assert(size(peer.sent) == 64, tostring(size(peer.sent)))
    -- Another list takes the place of the first.
    local others: mut {string} = {}
    for i = 1, 1000 do
      others[i] = "127.0.0.1:" .. tostring(20000 + i)
    end
    set(others)
    assert(size(peer.paths) == 64 and peer.count == 64 and peer.paths[others[1]!] ~= nil)

    -- None that can be no path, as in a call-me-maybe.
    set({ "0.0.0.0:1", "224.0.0.1:1", "255.255.255.255:1", "[fe80::1]:1", "[ff02::1]:1", "[::]:1", others[1]! })
    assert(peer.count == 1 and peer.paths[others[1]!] ~= nil)
    set(others)

    sock:on_disco(sealed(bob, sock, { kind = "ping", tx_id = string.rep("\5", 12), node_key = b_pub }), from)
    assert(peer.paths[from] ~= nil and peer.count == 65)
    assert(opened(bob, sock, assert(raw:receive(Clock.seconds(2))).data).kind == "pong")
    sock:close()
  end)
end

--- A socket not bound on loopback takes no loopback endpoint from the
--- netmap: a peer that lists one names this machine, not its own.
local function test_a_netmap_loopback_endpoint_is_passed_over()
  Poll.run(function()
    local sock = assert(Magicsock.new{
      node = Key.generate("x25519"), disco = Key.generate("x25519"), clock = clock,
      interfaces = function(): {Net.Interface} return {} end,
      receive = function(_: string, _: string, _?: string) end,
    })
    local bob = keys()
    local b_pub = bob.node.public.bytes
    sock:set_peers({ { public = b_pub, disco = bob.disco.public.bytes, home_derp = 0,
      endpoints = { "127.0.0.1:1", "[::1]:1", "192.0.2.1:1" } } })
    local peer = sock.peers[b_pub]!
    assert(peer.count == 1 and peer.paths["192.0.2.1:1"] ~= nil, tostring(peer.count))
    sock:close()
  end)
end

--- Where two peers have one disco key, a ping sealed with it is answered
--- though the first of them has no room for its source: the other does.
--- Where none has, it is not.
local function test_a_ping_is_answered_past_a_full_peer_of_the_same_disco_key()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local bob = keys()
    local b_pub, full_pub = bob.node.public.bytes, string.rep("\0", 32)
    local raw <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local from = "127.0.0.1:" .. tostring(raw.address.port)
    local listed: mut {string} = {}
    local called: mut {string} = {}
    for i = 1, 64 do
      listed[i] = "127.0.0.1:" .. tostring(10000 + i)
      called[i] = "127.0.0.1:" .. tostring(20000 + i)
    end
    local disco = bob.disco.public.bytes
    local crowded: Magicsock.Peer = { public = full_pub, disco = disco, endpoints = listed, home_derp = 0 }
    sock:set_peers({ crowded })
    sock:on_disco(sealed(bob, sock, { kind = "call_me_maybe", endpoints = called }), nil, 900, full_pub)
    assert(sock.peers[full_pub]!.count == 128)
    local function ping(n: integer): string
      return sealed(bob, sock, { kind = "ping", tx_id = string.rep(string.char(n), 12), node_key = b_pub })
    end
    sock:on_disco(ping(1), from)
    assert(raw:receive(Clock.ms(200)) == nil, "no peer took the path")

    sock:set_peers({ crowded, { public = b_pub, disco = disco, endpoints = {}, home_derp = 0 } })
    assert(sock.by_disco[disco]![1] == sock.peers[full_pub], "the full one is asked first")
    local second = ping(2)
    sock:on_disco(second, from)
    local pong = opened(bob, sock, assert(raw:receive(Clock.seconds(2))).data)
    assert(pong.kind == "pong" and pong.tx_id == string.rep("\2", 12) and pong.source == from)
    assert(opened(bob, sock, assert(raw:receive(Clock.seconds(2))).data).kind == "ping", "the new address is pinged")
    assert(sock.peers[b_pub]!.paths[from] ~= nil and sock.peers[full_pub]!.paths[from] == nil)
    -- A repeat still gets nothing.
    sock:on_disco(second, from)
    assert(raw:receive(Clock.ms(200)) == nil, "the repeated ping got a pong")
    sock:close()
  end)
end

--- A STUN answer counts only from where its request went, and the
--- address it reports only where it can be a path: loopback only from a
--- server on loopback.
local function test_stun_answer_from_its_server_only()
  Poll.run(function()
    local sock = idle_socket({ 900 })
    local tx1, tx2, tx3 = string.rep("\1", 12), string.rep("\2", 12), string.rep("\3", 12)
    local round: Magicsock.Round = {
      started = now, latency = {}, found = {}, pending = {
        [tx1] = { region = 900, at = now, to = "127.0.0.1:3478" },
        [tx2] = { region = 900, at = now, to = "127.0.0.1:3479" },
        [tx3] = { region = 900, at = now, to = "198.51.100.7:3478" },
      },
    }
    sock.round = round
    sock:on_stun(Stun.response(tx1, "203.0.113.5", 1234), "127.0.0.1:3477")
    assert(#round.found == 0 and round.pending[tx1] ~= nil, "an answer from elsewhere counted")
    sock:on_stun(Stun.response(tx1, "0.0.0.0", 1234), "127.0.0.1:3478")
    assert(#round.found == 0 and round.pending[tx1] == nil)
    sock:on_stun(Stun.response(tx3, "127.0.0.1", 1234), "198.51.100.7:3478")
    assert(#round.found == 0, "loopback from a server not on loopback")
    sock:on_stun(Stun.response(tx2, "127.0.0.1", 1234), "127.0.0.1:3479")
    assert(#round.found == 1 and round.found[1] == "127.0.0.1:1234")
    sock.round = nil
    sock:close()
  end)
end

--- A DERP server whose rate drops what the socket sends shows in
--- `derp_drops`, by region.
local function test_derp_rate_drops_are_counted()
  Poll.run(function()
    local server = derp_fixture.start_derp(spawn, { info = '{"version":2,"TokenBucketBytesPerSecond":1,"TokenBucketBytesBurst":1}' })
    local map = assert(DerpMap.decode(Json.encode({ Regions = { ["900"] = derp_fixture.region(900, server.port, -1) } })!))
    local node = Key.generate("x25519")
    local sock = assert(Magicsock.new{
      node = node, disco = Key.generate("x25519"), host = "127.0.0.1", derp_http = true, clock = clock,
      receive = function(_: string, _: string, _?: string) end,
    })
    sock:set_derp_map(map)
    spawn(function() sock:run() end)
    local carol = Key.generate("x25519").public.bytes
    sock:set_peers({ { public = carol, disco = "", endpoints = {}, home_derp = 900 } })
    assert(next(sock:derp_drops()) == nil)
    -- Sends before the ServerInfo is read go through unthrottled.
    eventually(function(): boolean
      local _ = sock:send("dropped", carol)
      return (sock:derp_drops()[900] or 0) > 0
    end, "a counted drop")
    local drops, sent = sock:derp_drops()[900]!, server.sent
    for _ = 1, 5 do
      assert(sock:send("dropped", carol))
    end
    eventually(function(): boolean return sock:derp_drops()[900]! >= drops + 5 end, "five more drops")
    assert(Clock.sleep(Clock.ms(50)))
    assert(server.sent == sent, "a dropped datagram reached the server")
    sock:close()
    stop_background()
  end)
end

--- `room` counts down what is left of the DERP queue's room for a
--- peer's datagrams; the writer calls `on_room` as it takes the queue,
--- and the queue still takes datagrams past the room, the oldest
--- dropped only past the whole queue.
local function test_room_counts_down_and_on_room_follows_the_write()
  Poll.run(function()
    local server = derp_fixture.start_derp(spawn)
    local map = assert(DerpMap.decode(Json.encode({ Regions = { ["900"] = derp_fixture.region(900, server.port, -1) } })!))
    local roomy = 0
    local sock = assert(Magicsock.new{
      node = Key.generate("x25519"), disco = Key.generate("x25519"), host = "127.0.0.1", derp_http = true,
      clock = clock, receive = function(_: string, _: string, _?: string) end,
      on_room = function() roomy = roomy + 1 end,
    })
    sock:set_derp_map(map)
    spawn(function() sock:run() end)
    local carol = Key.generate("x25519").public.bytes
    assert(sock:room(carol) == math.maxinteger, "a peer not known takes what send does: nothing")
    sock:set_peers({ { public = carol, disco = "", endpoints = {}, home_derp = 900 } })
    eventually(function(): boolean
      assert(sock:send("hello", carol))
      return server.sent > 0
    end, "the DERP connection up")
    eventually(function(): boolean return sock:room(carol) == 192 end, "an empty queue")
    local before = roomy
    assert(before > 0, "each write calls on_room")
    -- No task runs between these sends: the writer takes none of them.
    for i = 1, 192 do
      assert(sock:send("d", carol))
      assert(sock:room(carol) == 192 - i)
    end
    for _ = 1, 64 do
      assert(sock:send("d", carol))
    end
    assert(sock:room(carol) == 0)
    assert(sock:queue_drops() == 0, "the queue holds what is past the room")
    assert(sock:send("d", carol))
    assert(sock:queue_drops() == 1, "past the whole queue the oldest drops")
    assert(roomy == before)
    eventually(function(): boolean return roomy > before end, "on_room as the writer takes the queue")
    eventually(function(): boolean return sock:room(carol) == 192 end, "the queue written")
    sock:close()
    stop_background()
  end)
end

--- One interface up with `address`, as [`Net.interfaces`] lists it.
local function interface(address: string): {Net.Interface}
  return { {
    name = "eth0", index = 2, up = true, loopback = false, multicast = true,
    addresses = { { family = "ipv4", address = address } },
  } }
end

--- When the machine's addresses change, the socket rebinds: its UDP
--- socket anew at the same port, its home DERP connection, from an address
--- the machine has no more, anew, and the peer's direct path pinged again before it is trusted; a read that
--- shows no change, or fails, changes nothing.
local function test_a_network_change_rebinds()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  Poll.run(function()
    local server = derp_fixture.start_derp(spawn)
    local stun_port = derp_fixture.start_stun(spawn)
    local map = assert(DerpMap.decode(Json.encode({ Regions = { ["900"] = derp_fixture.region(900, server.port, stun_port) } })!))
    local alice_k, bob_k = keys(), keys()
    local a_pub, b_pub = alice_k.node.public.bytes, bob_k.node.public.bytes
    local listed: {Net.Interface}? = interface("192.0.2.10")
    local why_rebound: mut {string} = {}
    local got: mut {string} = {}
    local alice = assert(Magicsock.new{
      node = alice_k.node, disco = alice_k.disco, host = "127.0.0.1", derp_http = true, clock = clock, seed = 1,
      receive = function(_: string, _: string, _?: string) end,
      interfaces = function(): ({Net.Interface}) | (nil, Failure)
        if listed == nil then return nil, Failure.new("not said") end
        return listed!
      end,
      on_rebind = function(why: string) why_rebound[#why_rebound + 1] = why end,
    })
    local bob = assert(Magicsock.new{
      node = bob_k.node, disco = bob_k.disco, host = "127.0.0.1", derp_http = true, clock = clock, seed = 2,
      receive = function(data: string, _: string, _?: string) got[#got + 1] = data end,
      interfaces = function(): ({Net.Interface}) | (nil, Failure) return interface("192.0.2.20") end,
    })
    for _, sock in ipairs({ alice, bob }) do
      sock:set_derp_map(map)
      spawn(function() sock:run() end)
    end
    eventually(function(): boolean
      return server.clients[a_pub] ~= nil and server.clients[b_pub] ~= nil and #alice:endpoints() > 0 and
        #bob:endpoints() > 0
    end, "both on DERP with endpoints")
    local a_ep, b_ep = alice:endpoints()[1]!.addr, bob:endpoints()[1]!.addr
    alice:set_peers({ { public = b_pub, disco = bob_k.disco.public.bytes, endpoints = { b_ep }, home_derp = 900 } })
    bob:set_peers({ { public = a_pub, disco = alice_k.disco.public.bytes, endpoints = { a_ep }, home_derp = 900 } })
    eventually(function(): boolean
      assert(alice:send("finding", b_pub))
      return alice:path(b_pub) == b_ep
    end, "a direct path")

    -- No change, then a read that fails: no rebind.
    now = now + Clock.seconds(6)
    alice:tick()
    listed = nil
    now = now + Clock.seconds(6)
    alice:tick()
    assert(alice:rebinds() == 0 and #why_rebound == 0)

    -- The address changes, while a pong is fresh: the socket rebinds,
    -- and trusts the path no more.
    eventually(function(): boolean
      assert(alice:send("trusted", b_pub))
      return alice.peers[b_pub]!.trust_until > now
    end, "a fresh pong")
    local old_udp = alice.udp[1]!
    local old_derp = server.clients[a_pub]!
    listed = interface("198.51.100.7")
    now = alice.next_link
    assert(alice:path(b_pub) == b_ep, "trusted still before the change")
    alice:tick()
    assert(alice.peers[b_pub]!.trust_until == 0)
    assert(alice:rebinds() == 1 and why_rebound[1] == "the network changed", why_rebound[1])
    local new_udp = alice.udp[1]!
    assert(new_udp ~= old_udp and new_udp.port == old_udp.port, "the same port, bound anew")
    assert(alice:path(b_pub) == nil, "the direct path is not trusted until a pong")
    -- A container's bridge coming up is no change of network.
    local with_bridge = interface("198.51.100.7")
    local bridge: Net.Interface = { name = "docker0", index = 3, up = true, loopback = false, multicast = true,
      addresses = { { family = "ipv4", address = "172.17.0.1" } } }
    listed = { with_bridge[1]!, bridge }
    eventually(function(): boolean
      local c = server.clients[a_pub]
      return c ~= nil and c ~= old_derp
    end, "home DERP connected anew")
    -- Traffic pings the path again and takes it once a pong comes.
    eventually(function(): boolean
      assert(alice:send("again", b_pub))
      return alice:path(b_pub) == b_ep
    end, "the direct path again")
    eventually(function(): boolean return got[#got] == "again" end, "bob hears alice")
    -- The same addresses again: no second rebind.
    now = now + Clock.seconds(6)
    alice:tick()
    assert(alice:rebinds() == 1)
    -- A caller's own reason.
    alice:rebind("woke from sleep")
    assert(alice:rebinds() == 2 and why_rebound[2] == "woke from sleep")
    alice:close()
    bob:close()
    stop_background()
  end)
end

--- A socket without UDP reads no interfaces. It rebinds after a gap in
--- its ticks, as of an app that a phone suspended, and not when they come in time.
--- The socket's own clock stands still here, as that of a page does while the device sleeps.
local function test_a_suspended_program_rebinds()
  local _time <close> = HeldClock.hold()
  local _ <close> = Defer.new(function() Pages.web_socket = nil end)
  Pages.web_socket = function(_: string, _: {string}, _: integer): (Stream.Duplex) | (nil, Failure)
    return nil, Failure.new("no network")
  end
  local k = keys()
  local why_rebound: mut {string} = {}
  local sock = assert(Magicsock.new{
    node = k.node, disco = k.disco, clock = clock, seed = 1,
    receive = function(_: string, _: string, _?: string) end,
    on_rebind = function(why: string) why_rebound[#why_rebound + 1] = why end,
  })
  for _ = 1, 3 do
    assert(Clock.sleep(Clock.seconds(6)))
    sock:tick()
  end
  assert(sock:rebinds() == 0)
  assert(Clock.sleep(Clock.seconds(30)))
  sock:tick()
  sock:tick()
  assert(sock:rebinds() == 1 and why_rebound[1] == "the program was suspended", why_rebound[1])
  sock:close()
end

--- A rebind keeps a DERP connection whose local address the machine
--- still has, pinging its server; one whose server answers no ping within
--- 3 s is closed, and the home region's made anew.
local function test_a_rebind_keeps_a_live_derp_connection()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  Poll.run(function()
    local server = derp_fixture.start_derp(spawn)
    local map = assert(DerpMap.decode(Json.encode({
      Regions = { ["900"] = derp_fixture.region(900, server.port, derp_fixture.start_stun(spawn)) },
    })!))
    local k = keys()
    local public = k.node.public.bytes
    local loopback: Net.Interface = { name = "lo", index = 1, up = true, loopback = true, multicast = false,
      addresses = { { family = "ipv4", address = "127.0.0.1" } } }
    local sock = assert(Magicsock.new{
      node = k.node, disco = k.disco, host = "127.0.0.1", derp_http = true, clock = clock, seed = 1,
      receive = function(_: string, _: string, _?: string) end,
      interfaces = function(): ({Net.Interface}) | (nil, Failure)
        return { loopback, interface("192.0.2.10")[1]! }
      end,
    })
    sock:set_derp_map(map)
    spawn(function() sock:run() end)
    eventually(function(): boolean return sock:home_up() and server.clients[public] ~= nil end, "home up")
    local before = server.clients[public]!
    local function pings(): integer
      local n = 0
      for _, heard in ipairs(server.heard[public] or {}) do
        if heard == "ping" then n = n + 1 end
      end
      return n
    end
    sock:rebind("asked")
    eventually(function(): boolean return pings() == 1 and sock.derps[900]!.check == nil end, "a pong")
    now = now + Clock.seconds(4)
    sock:tick()
    assert(server.clients[public] == before and sock:home_up(), "the connection is kept")

    server.deaf = true
    sock:rebind("asked")
    eventually(function(): boolean return pings() == 2 end, "the second ping")
    sock:tick()
    assert(sock:home_up(), "the pong is not late yet")
    now = now + Clock.seconds(4)
    sock:tick()
    eventually(function(): boolean
      local c = server.clients[public]
      return c ~= nil and c ~= before and sock:home_up()
    end, "home connected anew")
    eventually(function(): boolean return server.heard[public]![1] == "preferred 1" end, "told it is home")

    -- A connection that breaks while its ping is out is dialed again: the
    -- ping's deadline ends neither that nor what waits to go.
    sock:rebind("asked")
    local c = sock.derps[900]!
    eventually(function(): boolean return pings() == 1 end, "the third ping")
    server.refusing = true
    assert(server.clients[public]!:close())
    eventually(function(): boolean return c.client == nil end, "the break seen")
    assert(sock:send_derp(900, public, "waits"))
    now = now + Clock.seconds(4)
    sock:tick()
    assert(sock.derps[900] == c and not c.closed, "the same connection dials again")
    local sent = server.sent
    server.refusing = false
    eventually(function(): boolean return server.sent == sent + 1 end, "what waited sent")
    sock:close()
    stop_background()
  end)
end

--- A ping of a peer answers over DERP while no path is known, and from
--- the direct path once one is; a peer not known, or with no disco key,
--- cannot be pinged.
local function test_ping_says_how_the_peer_answered()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  Poll.run(function()
    local server = derp_fixture.start_derp(spawn)
    local stun_port = derp_fixture.start_stun(spawn)
    local map = assert(DerpMap.decode(Json.encode({ Regions = { ["900"] = derp_fixture.region(900, server.port, stun_port) } })!))
    local alice_k, bob_k = keys(), keys()
    local a_pub, b_pub = alice_k.node.public.bytes, bob_k.node.public.bytes
    local socks: mut {Magicsock.Socket} = {}
    for _, k in ipairs({ alice_k, bob_k }) do
      local sock = assert(Magicsock.new{
        node = k.node, disco = k.disco, host = "127.0.0.1", derp_http = true, clock = clock,
        receive = function(_: string, _: string, _?: string) end,
      })
      sock:set_derp_map(map)
      spawn(function() sock:run() end)
      socks[#socks + 1] = sock
    end
    local alice, bob = socks[1]!, socks[2]!
    eventually(function(): boolean
      return server.clients[a_pub] ~= nil and server.clients[b_pub] ~= nil and #bob:endpoints() > 0
    end, "both on DERP")
    local none, why = alice:ping(b_pub)
    assert(none == nil and why.message:find("no such peer", 1, true) ~= nil)
    alice:set_peers({ { public = b_pub, disco = "", endpoints = {}, home_derp = 900 } })
    local none2, why2 = alice:ping(b_pub)
    assert(none2 == nil and why2.message:find("no disco key", 1, true) ~= nil)
    bob:set_peers({ { public = a_pub, disco = alice_k.disco.public.bytes, endpoints = {}, home_derp = 900 } })
    alice:set_peers({ { public = b_pub, disco = bob_k.disco.public.bytes, endpoints = {}, home_derp = 900 } })
    local pong = assert(alice:ping(b_pub))
    assert(pong.derp_region == 900 and pong.endpoint == nil)
    local b_ep = bob:endpoints()[1]!.addr
    alice:set_peers({ { public = b_pub, disco = bob_k.disco.public.bytes, endpoints = { b_ep }, home_derp = 900 } })
    eventually(function(): boolean
      local p = assert(alice:ping(b_pub, Clock.ms(500)))
      return p.endpoint == b_ep
    end, "a direct pong")
    assert(alice:path(b_pub) == b_ep, "the direct pong made the path the one")
    -- Bob gone, a pong of his for the direct ping that comes over DERP
    -- does not answer it; a cancelled ping leaves nothing behind.
    bob:close()
    local result: string? = nil
    local pinging = Poll.spawn(function()
      local p, why3 = alice:ping(b_pub, Clock.seconds(5))
      result = if p ~= nil then "pong" else why3.message end
    end)
    local direct_tx: string? = nil
    eventually(function(): boolean
      for tx, asked in pairs(alice.asked) do
        if asked.to ~= nil then direct_tx = tx end
      end
      return direct_tx ~= nil
    end, "the direct ping out")
    alice:on_disco(sealed(bob_k, alice, { kind = "pong", tx_id = direct_tx!, source = b_ep }), nil, 900, b_pub)
    assert(Clock.sleep(Clock.ms(50)))
    assert(result == nil, "a pong from elsewhere answered the ping")
    pinging:cancel()
    assert(Clock.sleep(Clock.ms(10)))
    assert(next(alice.asked) == nil, "the cancelled ping left its entries")
    alice:close()
    bob:close()
    stop_background()
  end)
end
