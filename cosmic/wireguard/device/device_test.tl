--- Two devices back to back on a wire the test holds, on a clock it
--- moves: the handshake, packets both ways, replays refused, rekeying
--- after REKEY_AFTER_TIME, handshakes sent again when lost and given up
--- on, keys zeroed, keepalives, the cookie reply under load, the hybrid
--- handshake, the AllowedIPs filter on what a peer sends, and the
--- limits: the initiation flood interval, REJECT_AFTER_TIME and
--- REJECT_AFTER_MESSAGES, the 128 packets held, the cookie's age. After
--- each pump both devices are held to what must be so of any device at
--- rest ([`sound`]), whatever the test is about.

local Key = require("cosmic.key")
local Noise = require("cosmic.wireguard.device.noise")
local Packet = require("cosmic.netstack.packet")
local Rand = require("cosmic.rand")
local Wireguard = require("cosmic.wireguard.device")

local SECOND <const> = 1000000000
local UDP <const> = 17
local A4 <const> = "\100\64\0\1"
local B4 <const> = "\100\64\0\2"
local A6 <const> = "\xfd\x7a\x11\x5c\xa1\xe0" .. string.rep("\0", 9) .. "\1"
local B6 <const> = "\xfd\x7a\x11\x5c\xa1\xe0" .. string.rep("\0", 9) .. "\2"

--- A datagram on the wire.
local record Flight
  from_a: boolean
  data: string
  endpoint?: string
end

--- A packet a device delivered.
local record Delivered
  packet: string
  public: string
end

local record Wire
  a: Wireguard.Device
  b: Wireguard.Device
  a_key: Key.Secret
  b_key: Key.Secret
  clock: mut {integer}
  flight: mut {Flight}
  --- When each of the first of them arrives, for [`advance_slowly`].
  arrivals: mut {integer}
  --- What each side delivered.
  at_a: mut {Delivered}
  at_b: mut {Delivered}
  --- Drops a datagram where it returns true.
  mut drop?: function(f: Flight): boolean
  --- Every datagram sent, in order.
  sent: mut {Flight}
end

--- Two devices, A at 100.64.0.1 and B at 100.64.0.2, each the other's
--- peer; `a_config` and `b_config` add to each peer's configuration.
local function wire(a_config?: Wireguard.PeerConfig, b_config?: Wireguard.PeerConfig,
                    b_under_load?: integer, first_seed?: integer): Wire
  local sent: mut {Flight} = {}
  local flight: mut {Flight} = {}
  local at_a: mut {Delivered} = {}
  local at_b: mut {Delivered} = {}
  local clock: mut {integer} = { 1000 * SECOND }
  local function now(): integer return clock[1]! end
  local function wall(): integer return 1700000000 * SECOND + clock[1]! end
  local a_key, b_key = Key.generate("x25519"), Key.generate("x25519")
  local function make(key: Key.Secret, from_a: boolean, seed: integer, under_load?: integer): Wireguard.Device
    return Wireguard.new({
      secret = key, clock = now, wall_clock = wall, seed = seed,
      under_load = under_load,
      send = function(data: string, _public: string?, endpoint: string?)
        local f: Flight = { from_a = from_a, data = data, endpoint = endpoint }
        sent[#sent + 1] = f
        flight[#flight + 1] = f
      end,
      deliver = function(packet: string, public: string)
        local list = if from_a then at_a else at_b end
        list[#list + 1] = { packet = packet, public = public }
      end,
    })
  end
  local w: Wire = {
    a = make(a_key, true, first_seed or 1), b = make(b_key, false, (first_seed or 1) + 1, b_under_load), a_key = a_key, b_key = b_key,
    clock = clock, flight = flight, arrivals = {}, at_a = at_a, at_b = at_b, drop = nil, sent = sent,
  }
  local ac = a_config or {}
  local bc = b_config or {}
  assert(w.a:set_peer(b_key.public.bytes, {
    allowed_ips = ac.allowed_ips or { "100.64.0.2/32", "fd7a:115c:a1e0::2/128" }, endpoint = "b:51820",
    psk = ac.psk, hybrid = ac.hybrid, keepalive_seconds = ac.keepalive_seconds,
  }))
  assert(w.b:set_peer(a_key.public.bytes, {
    allowed_ips = bc.allowed_ips or { "100.64.0.1/32", "fd7a:115c:a1e0::1/128" }, endpoint = bc.endpoint,
    psk = bc.psk, hybrid = bc.hybrid, keepalive_seconds = bc.keepalive_seconds,
  }))
  return w
end

--- The sessions `peer` holds.
local function sessions(peer: Wireguard.Peer): {Wireguard.Keypair}
  local out: mut {Wireguard.Keypair} = {}
  local previous, current, next_one = peer.previous, peer.current, peer.next
  if previous ~= nil then out[#out + 1] = previous end
  if current ~= nil then out[#out + 1] = current end
  if next_one ~= nil then out[#out + 1] = next_one end
  return out
end

--- Raises unless `d`, given back to its caller, is as any device at rest:
--- each index stands for one session or handshake that its peer holds,
--- each of those has its index, no handshake is half done, and no callback
--- is owed.
local function sound(d: Wireguard.Device)
  local held = 0
  for public, peer in pairs(d.peers) do
    for _, keypair in ipairs(sessions(peer)) do
      held = held + 1
      local entry = d.indices[keypair.local_index]
      assert(entry ~= nil and entry.keypair == keypair and entry.peer == peer, "a session has no index")
    end
    local index = peer.local_index
    if index ~= nil then
      held = held + 1
      local entry = d.indices[index]
      assert(entry ~= nil and entry.keypair == nil and entry.peer == peer, "a handshake has no index")
      assert(peer.handshake ~= nil and peer.state == "initiation_created", "a handshake under way is " .. peer.state)
    else
      assert(peer.handshake == nil and peer.state == "zeroed", "no handshake is under way, yet it is " .. peer.state)
    end
    assert(peer.public == public)
  end
  local indices = 0
  for _ in pairs(d.indices) do
    indices = indices + 1
  end
  assert(indices == held, ("%d indices for %d sessions and handshakes"):format(indices, held))
  assert(d.depth == 0 and next(d.out) == nil, "a callback is owed")
  assert(d.sending.head == "" and d.sending.rest == "", "the packet last sent is kept")
end

--- Carries what is on the wire until nothing is, each datagram to the
--- other side, from the endpoint "a:1" or "b:51820".
local function pump(w: Wire)
  while #w.flight > 0 do
    local f = table.remove(w.flight, 1)!
    local drop = w.drop
    if drop == nil or not drop(f) then
      if f.from_a then w.b:receive(f.data, "a:1") else w.a:receive(f.data, "b:51820") end
    end
  end
  sound(w.a)
  sound(w.b)
end

--- Moves the clock to `at` and runs both devices' timers, pumping after.
local function advance(w: Wire, by: integer)
  local target = w.clock[1]! + by
  while true do
    local next_at = target
    for _, d in ipairs({ w.a, w.b }) do
      local at = d:deadline()
      if at ~= nil and at < next_at then next_at = at end
    end
    if next_at > w.clock[1]! then w.clock[1] = next_at end
    w.a:tick()
    w.b:tick()
    pump(w)
    if next_at >= target then return end
  end
end

local function kind_count(w: Wire, kind: integer, from_a: boolean): integer
  local n = 0
  for _, f in ipairs(w.sent) do
    if f.from_a == from_a and Noise.kind(f.data) == kind then n = n + 1 end
  end
  return n
end

--- As [`advance`], with each datagram `latency` on its way.
local function advance_slowly(w: Wire, by: integer, latency: integer)
  local target = w.clock[1]! + by
  local arrivals = w.arrivals
  while true do
    while #arrivals < #w.flight do arrivals[#arrivals + 1] = w.clock[1]! + latency end
    local next_at = math.min(target, arrivals[1] or target, w.a:deadline() or target, w.b:deadline() or target)
    w.clock[1] = math.max(w.clock[1]!, next_at)
    w.a:tick()
    w.b:tick()
    if arrivals[1] ~= nil and arrivals[1] <= w.clock[1]! then
      while #arrivals < #w.flight do arrivals[#arrivals + 1] = w.clock[1]! + latency end
      table.remove(arrivals, 1)
      local f = table.remove(w.flight, 1)!
      if f.from_a then w.b:receive(f.data, "a:1") else w.a:receive(f.data, "b:51820") end
    elseif next_at >= target then
      return
    end
  end
end

--- Initiations that cross on a slow path: each side answers the other's and
--- drops the answer to its own. The next two do not cross, whenever within
--- the way's time the second side began, with no more packets given.
local function test_two_initiations_that_cross_are_tried_again()
  for _, latency_ms in ipairs({ 20, 50, 100, 150, 200, 300, 450 }) do
    local latency = latency_ms * 1000000
    for seed = 1, 20 do
      local w = wire(nil, nil, nil, 10 * seed)
      assert(w.a:send(Packet.ip(A4, B4, UDP, "ping")))
      w.clock[1] = w.clock[1]! + (latency * (seed % 5)) // 5
      assert(w.b:send(Packet.ip(B4, A4, UDP, "pong")))
      advance_slowly(w, 10 * SECOND, latency)
      assert(#w.at_a == 1 and #w.at_b == 1, ("at %d ms, seed %d"):format(latency_ms, seed))
    end
  end
end

--- Two sides that both send all the time, on a slow path: each packet given
--- past REKEY_TIMEOUT may begin a handshake, so those would cross each time.
local function test_initiations_that_cross_under_steady_traffic_end()
  for _, latency_ms in ipairs({ 1, 40, 300 }) do
    for seed = 1, 4 do
      local w = wire(nil, nil, nil, 10 * seed)
      for _ = 1, 1000 do
        assert(w.a:send(Packet.ip(A4, B4, UDP, "ping")) and w.b:send(Packet.ip(B4, A4, UDP, "pong")))
        advance_slowly(w, SECOND // 100, latency_ms * 1000000)
      end
      assert(#w.at_a > 0 and #w.at_b > 0, ("at %d ms, seed %d"):format(latency_ms, seed))
    end
  end
end

--- A side whose peer never waits more, as another implementation's, comes to
--- wait longer itself, whichever key is the smaller.
local function test_initiations_that_cross_end_though_the_peer_never_waits_more()
  for seed = 1, 6 do
    local w = wire(nil, nil, nil, 10 * seed)
    local peer = w.b.peers[w.a_key.public.bytes]!
    for _ = 1, 6000 do
      peer.held_ns = 0
      assert(w.a:send(Packet.ip(A4, B4, UDP, "ping")) and w.b:send(Packet.ip(B4, A4, UDP, "pong")))
      advance_slowly(w, SECOND // 100, 40 * 1000000)
      if #w.at_a > 0 and #w.at_b > 0 then break end
    end
    assert(#w.at_a > 0 and #w.at_b > 0, ("seed %d"):format(seed))
  end
end

--- A packet given to the side that answered a handshake, where the word that
--- would have confirmed its answer was lost, waits for a handshake of its own.
local function test_a_packet_waits_out_an_answer_never_confirmed()
  local w = wire()
  w.drop = function(f: Flight): boolean return Noise.kind(f.data) == Noise.TRANSPORT end
  assert(w.b:set_peer(w.a_key.public.bytes, { endpoint = "a:1", keepalive_seconds = 300 }))
  pump(w)
  assert(kind_count(w, Noise.RESPONSE, true) == 1)
  w.drop = nil
  assert(w.a:send(Packet.ip(A4, B4, UDP, "ping")) and #w.flight == 0)
  -- An initiation that comes meanwhile crosses none, and holds none back.
  w.drop = function(f: Flight): boolean return Noise.kind(f.data) == Noise.TRANSPORT end
  advance(w, SECOND)
  w.b:restarted(w.a_key.public.bytes)
  assert(w.b:send(Packet.ip(B4, A4, UDP, "pong")))
  pump(w)
  assert(kind_count(w, Noise.RESPONSE, true) == 2 and w.a.peers[w.b_key.public.bytes]!.held_ns == 0)
  w.drop = nil
  advance(w, 8 * SECOND)
  assert(#w.at_b >= 1)
end

local function test_two_devices_handshake_and_exchange_packets()
  local w = wire()
  local ping = Packet.ip(A4, B4, UDP, "ping")
  assert(w.a:send(ping))
  assert(#w.flight == 1 and Noise.kind(w.flight[1]!.data) == Noise.INITIATION)
  pump(w)
  assert(#w.at_b == 1 and w.at_b[1]!.packet == ping and w.at_b[1]!.public == w.a_key.public.bytes)
  local pong = Packet.ip(B6, A6, UDP, "pong")
  assert(w.b:send(pong))
  pump(w)
  assert(#w.at_a == 1 and w.at_a[1]!.packet == pong)
  assert(kind_count(w, Noise.INITIATION, true) == 1 and kind_count(w, Noise.RESPONSE, false) == 1)
  local status = assert(w.a:peer(w.b_key.public.bytes))
  assert(status.established and status.endpoint == "b:51820" and status.last_handshake_ns ~= nil)
  -- B learned where A is from A's initiation.
  assert(w.b:peer(w.a_key.public.bytes)!.endpoint == "a:1")
  -- A packet to no peer's prefix goes nowhere.
  assert(not w.a:send(Packet.ip(A4, "\100\64\0\9", UDP, "x")))
  assert(w.a.counts.unrouted == 1)
end

--- A packet sent in two parts, its head and the rest, arrives as the
--- two joined: staged before the handshake and sent under a session,
--- padded or not; one too long joined is refused though its head is short.
local function test_a_packet_sent_in_two_parts_arrives_whole()
  local w = wire()
  local first = Packet.ip(A4, B4, UDP, "staged before a session")
  assert(w.a:send(first:sub(1, 20), first:sub(21)))
  pump(w)
  assert(#w.at_b == 1 and w.at_b[1]!.packet == first)
  local long = Packet.ip(A4, B4, UDP, string.rep("d", 1203))
  assert(w.a:send(long:sub(1, 24), long:sub(25)))
  local whole = Packet.ip(A6, B6, UDP, "whole")
  assert(w.a:send(whole, ""))
  pump(w)
  assert(#w.at_b == 3 and w.at_b[2]!.packet == long and w.at_b[3]!.packet == whole)
  local unrouted = w.a.counts.unrouted
  assert(not w.a:send(first:sub(1, 20), string.rep("x", 65536)))
  assert(w.a.counts.unrouted == unrouted + 1)
end

--- A peer said to have restarted takes nothing under the session before:
--- the next packet to it handshakes at once.
local function test_a_restarted_peer_is_handshaken_with_at_once()
  local w = wire()
  local b = w.b_key.public.bytes
  assert(w.a:send(Packet.ip(A4, B4, UDP, "one")))
  pump(w)
  assert(assert(w.a:peer(b)).established)
  -- Past the time a responder holds back a second initiation in.
  advance(w, SECOND)
  w.a:restarted(b)
  assert(not assert(w.a:peer(b)).established and #w.flight == 0, "nothing waits, so nothing is sent")
  assert(w.a:send(Packet.ip(A4, B4, UDP, "two")))
  assert(#w.flight == 1 and Noise.kind(w.flight[1]!.data) == Noise.INITIATION)
  pump(w)
  assert(#w.at_b == 2 and assert(w.a:peer(b)).established)
  -- One it does not know, or a closed device, is nothing.
  w.a:restarted(w.a_key.public.bytes)
  w.a:close()
  w.a:restarted(b)
end

--- A session the restarted peer made before the device was told is sent
--- under again once the peer sends under it, with what waited meanwhile.
local function test_a_session_a_restarted_peer_sends_under_is_kept()
  local w = wire()
  local a = w.a_key.public.bytes
  assert(w.a:send(Packet.ip(A4, B4, UDP, "one")))
  pump(w)
  advance(w, SECOND)
  w.b:restarted(a)
  w.drop = function(f: Flight): boolean return not f.from_a end
  assert(w.b:send(Packet.ip(B4, A4, UDP, "waits")))
  assert(Noise.kind(w.flight[1]!.data) == Noise.INITIATION)
  pump(w)
  assert(#w.at_a == 0)
  w.drop = nil
  assert(w.a:send(Packet.ip(A4, B4, UDP, "two")))
  pump(w)
  assert(#w.at_b == 2 and assert(w.b:peer(a)).established)
  assert(#w.at_a == 1 and w.at_a[1]!.packet == Packet.ip(B4, A4, UDP, "waits"))
  assert(kind_count(w, Noise.RESPONSE, true) == 0 and kind_count(w, Noise.RESPONSE, false) == 1, "one session")
end

--- Packets that wait on a handshake the peer lost by restarting have it
--- begun anew at once, not after REKEY_TIMEOUT.
local function test_a_packet_that_waits_handshakes_anew_as_the_peer_restarts()
  local w = wire()
  w.drop = function(_f: Flight): boolean return true end
  assert(w.a:send(Packet.ip(A4, B4, UDP, "one")))
  pump(w)
  w.drop = nil
  w.a:restarted(w.b_key.public.bytes)
  assert(#w.flight == 1 and Noise.kind(w.flight[1]!.data) == Noise.INITIATION)
  pump(w)
  assert(#w.at_b == 1)
end

local function test_a_replayed_transport_message_is_refused()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "once")))
  pump(w)
  local transport: string? = nil
  for _, f in ipairs(w.sent) do
    if f.from_a and Noise.kind(f.data) == Noise.TRANSPORT then transport = f.data end
  end
  assert(#w.at_b == 1)
  w.b:receive(transport!, "a:9")
  assert(#w.at_b == 1 and w.b.counts.why == "a replayed transport message")
  assert(w.b:peer(w.a_key.public.bytes)!.endpoint == "a:1", "a replay moved the peer")
end

local function test_a_packet_from_outside_the_peers_allowed_ips_is_dropped()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "mine")))
  pump(w)
  assert(#w.at_b == 1)
  -- A speaks as 100.64.0.7, which B does not let it.
  assert(w.a:send(Packet.ip("\100\64\0\7", B4, UDP, "spoof")))
  pump(w)
  assert(#w.at_b == 1)
  assert(w.b.counts.why == "a packet from outside its peer's AllowedIPs, or malformed")
  -- An IPv4 packet whose length runs past what came is dropped too.
  assert(w.a:send(string.pack(">BBI2", 0x45, 0, 400) .. Packet.ip(A4, B4, UDP, "short"):sub(5)))
  pump(w)
  assert(#w.at_b == 1)
end

local function test_a_session_is_rekeyed_after_rekey_after_time()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  advance(w, 121 * SECOND)
  assert(kind_count(w, Noise.INITIATION, true) == 1)
  -- The next packet goes under the old session and starts a handshake.
  assert(w.a:send(Packet.ip(A4, B4, UDP, "2")))
  pump(w)
  assert(#w.at_b == 2)
  assert(kind_count(w, Noise.INITIATION, true) == 2)
  assert(kind_count(w, Noise.RESPONSE, false) == 2)
  -- B answers under the new session once A's keepalive confirms it.
  assert(w.b:send(Packet.ip(B4, A4, UDP, "3")))
  pump(w)
  assert(#w.at_a == 1)
end

local function test_a_session_past_reject_after_time_is_not_sent_under()
  local w = wire()
  assert(w.b:send(Packet.ip(B4, A4, UDP, "first"))) -- B initiates this time
  pump(w)
  assert(#w.at_a == 1)
  w.clock[1] = w.clock[1]! + 181 * SECOND
  local before = kind_count(w, Noise.INITIATION, false)
  assert(w.b:send(Packet.ip(B4, A4, UDP, "late")))
  -- No transport message went: a handshake did, and the packet waits.
  assert(#w.flight == 1 and Noise.kind(w.flight[1]!.data) == Noise.INITIATION)
  assert(kind_count(w, Noise.INITIATION, false) == before + 1)
  pump(w)
  assert(#w.at_a == 2 and w.at_a[2]!.packet == Packet.ip(B4, A4, UDP, "late"))
end

local function test_a_lost_handshake_is_sent_again_then_given_up()
  local w = wire()
  w.drop = function(_f: Flight): boolean return true end
  assert(w.a:send(Packet.ip(A4, B4, UDP, "lost")))
  pump(w)
  assert(kind_count(w, Noise.INITIATION, true) == 1)
  advance(w, 5 * SECOND + 334 * 1000000)
  assert(kind_count(w, Noise.INITIATION, true) == 2)
  -- 1 + MAX_TIMER_HANDSHAKES + 1 initiations in all, then no more.
  advance(w, 120 * SECOND)
  assert(kind_count(w, Noise.INITIATION, true) == 20)
  advance(w, 200 * SECOND)
  assert(kind_count(w, Noise.INITIATION, true) == 20)
  -- The packet held for the session was dropped with the attempt, and
  -- the zeroing 540 s after it is done.
  w.drop = nil
  advance(w, 400 * SECOND)
  assert(#w.at_b == 0)
  assert(w.a:deadline() == nil)
  -- A handshake that gets through later still works.
  assert(w.a:send(Packet.ip(A4, B4, UDP, "found")))
  pump(w)
  assert(#w.at_b == 1)
end

local function test_a_retransmitted_handshake_completes()
  local w = wire()
  local first = true
  w.drop = function(f: Flight): boolean
    if first and f.from_a then
      first = false
      return true
    end
    return false
  end
  assert(w.a:send(Packet.ip(A4, B4, UDP, "late")))
  pump(w)
  assert(#w.at_b == 0)
  advance(w, 6 * SECOND)
  assert(#w.at_b == 1 and kind_count(w, Noise.INITIATION, true) == 2)
end

local function test_keys_are_zeroed_after_three_reject_after_times()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  advance(w, 541 * SECOND)
  assert(not w.a:peer(w.b_key.public.bytes)!.established)
  assert(not w.b:peer(w.a_key.public.bytes)!.established)
  assert(w.a:deadline() == nil and w.b:deadline() == nil)
end

local function test_a_keepalive_answers_data_after_keepalive_timeout()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  local before = #w.sent
  advance(w, 11 * SECOND)
  -- B heard data and sent nothing, so it sends a keepalive.
  local keepalives = 0
  for i = before + 1, #w.sent do
    local f = w.sent[i]!
    if not f.from_a and #f.data == Noise.KEEPALIVE_SIZE then keepalives = keepalives + 1 end
  end
  assert(keepalives == 1)
end

local function test_a_persistent_keepalive_starts_and_holds_a_session()
  local w = wire({ keepalive_seconds = 25 })
  -- Turning it on sent a keepalive, so a handshake.
  pump(w)
  assert(w.a:peer(w.b_key.public.bytes)!.established)
  local before = #w.sent
  advance(w, 26 * SECOND)
  local from_a = 0
  for i = before + 1, #w.sent do
    if w.sent[i]!.from_a then from_a = from_a + 1 end
  end
  assert(from_a >= 1)
end

--- A raise in the keepalive sent, as it is turned on or later, leaves
--- the next one due.
local function test_a_raise_in_a_persistent_keepalive_leaves_the_next_due()
  local a_key, b_key = Key.generate("x25519"), Key.generate("x25519")
  local now = 1000 * SECOND
  local raise = true
  local sent: mut {string} = {}
  local a = Wireguard.new({
    secret = a_key, clock = function(): integer return now end,
    wall_clock = function(): integer
      if raise then error("clock", 0) end
      return 1700000000 * SECOND + now
    end,
    send = function(d: string) sent[#sent + 1] = d end, deliver = function(_p: string) end,
  })
  local public = b_key.public.bytes
  local ok, err = pcall(function()
    assert(a:set_peer(public, { allowed_ips = { "100.64.0.2/32" }, keepalive_seconds = 25 }))
  end)
  assert(not ok and tostring(err):find("^clock\n") ~= nil and #sent == 0)
  assert(a:deadline() == now + 25 * SECOND)
  now = now + 25 * SECOND
  local ticked, why = pcall(a.tick, a)
  assert(not ticked and tostring(why):find("^clock\n") ~= nil and #sent == 0)
  assert(a:deadline() == now + 25 * SECOND)
  raise = false
  now = now + 25 * SECOND
  a:tick()
  assert(#sent == 1 and Noise.kind(sent[1]!) == Noise.INITIATION)
end

local function test_a_configured_endpoint_takes_the_first_datagram()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  assert(w.flight[1]!.endpoint == "b:51820")
  local _, bad = w.a:set_peer(w.b_key.public.bytes, { keepalive_seconds = 65536 })
  assert(bad ~= nil and bad.message == "wireguard: keepalive_seconds is from 0 to 65535")
end

local function test_a_cookie_reply_under_load_lets_the_next_initiation_through()
  local w = wire(nil, nil, 1)
  assert(w.a:send(Packet.ip(A4, B4, UDP, "busy")))
  pump(w)
  assert(kind_count(w, Noise.COOKIE_REPLY, false) == 1)
  assert(#w.at_b == 0 and w.b.counts.why == "under load: sent a cookie")
  -- The initiation sent again carries mac2 under the cookie, and passes.
  advance(w, 6 * SECOND)
  assert(#w.at_b == 1)
  assert(kind_count(w, Noise.COOKIE_REPLY, false) == 1)
end

local function test_a_hybrid_handshake_runs_back_to_back()
  local w = wire({ hybrid = true }, { hybrid = true })
  assert(w.a:send(Packet.ip(A4, B4, UDP, "pq")))
  pump(w)
  assert(#w.at_b == 1)
  assert(#w.sent[1]!.data == Noise.HYBRID_INITIATION_SIZE)
  assert(#w.sent[2]!.data == Noise.HYBRID_RESPONSE_SIZE)
end

--- A hybrid initiation sets the retry bit when the timer sends it
--- again, and, as wireguard-go does, when a handshake went out in the
--- last two minutes, so the socket sends it over DERP too; the first
--- carries none, and a classical one never does.
local function test_a_hybrid_initiation_sent_again_sets_the_retry_bit()
  for _, hybrid in ipairs({ true, false }) do
    local w = wire({ hybrid = hybrid }, { hybrid = hybrid })
    w.drop = function(_f: Flight): boolean return true end
    assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
    pump(w)
    -- The timer tries again until it gives up, past 90 seconds.
    advance(w, 100 * SECOND)
    assert(w.a:send(Packet.ip(A4, B4, UDP, "2")))
    pump(w)
    local bits: mut {string} = {}
    for _, f in ipairs(w.sent) do
      local kind, retry = Noise.kind(f.data)
      if kind == Noise.INITIATION then bits[#bits + 1] = if retry == true then "1" else "0" end end
    end
    local text = table.concat(bits)
    -- The first, the timer's 18 tries, the user's send after it gave up.
    assert(#text == 20, text)
    if hybrid then
      assert(text == "0" .. string.rep("1", 19), text)
    else
      assert(text == string.rep("0", 20), text)
    end
  end
end

local function test_peers_that_disagree_on_hybrid_never_handshake()
  local w = wire({ hybrid = true }, { hybrid = false })
  assert(w.a:send(Packet.ip(A4, B4, UDP, "pq")))
  pump(w)
  assert(#w.at_b == 0 and w.b.counts.why == "an initiation of the other kind of handshake")
end

local function test_a_preshared_key_must_match()
  local w = wire({ psk = string.rep("k", 32) }, { psk = string.rep("k", 32) })
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  assert(#w.at_b == 1)
  local bad = wire({ psk = string.rep("k", 32) }, { psk = string.rep("j", 32) })
  assert(bad.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(bad)
  assert(#bad.at_b == 0 and bad.a.counts.why == "the response does not authenticate")
end

local function test_an_initiation_from_no_peer_and_a_replayed_one_are_dropped()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  local initiation = w.flight[1]!.data
  pump(w)
  w.b:receive(initiation, "a:1")
  assert(w.b.counts.why == "a replayed initiation")
  w.b:remove_peer(w.a_key.public.bytes)
  assert(w.b:peer(w.a_key.public.bytes) == nil)
  w.b:receive(initiation, "a:1")
  assert(w.b.counts.why == "an initiation from an unknown peer")
  w.b:receive("junk", "a:1")
  assert(w.b.counts.why == "not a WireGuard message")
end

local function test_an_initiation_replayed_after_the_peer_is_re_added_is_refused()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  local initiation = w.flight[1]!.data
  pump(w)
  w.b:remove_peer(w.a_key.public.bytes)
  w.clock[1] = w.clock[1]! + 60 * SECOND
  assert(w.b:set_peer(w.a_key.public.bytes, { allowed_ips = { "100.64.0.1/32" } }))
  local sent = #w.sent
  w.b:receive(initiation, "a:1")
  assert(w.b.counts.why == "a replayed initiation" and #w.sent == sent)
  -- What is kept is forgotten after REJECT_AFTER_TIME * 3.
  w.b:remove_peer(w.a_key.public.bytes)
  w.clock[1] = w.clock[1]! + 541 * SECOND
  assert(w.b:set_peer(w.a_key.public.bytes, { allowed_ips = { "100.64.0.1/32" } }))
  w.b:receive(initiation, "a:1")
  assert(#w.sent == sent + 1 and Noise.kind(w.sent[#w.sent]!.data) == Noise.RESPONSE)
end

local function test_set_peer_refuses_what_it_cannot_use()
  local w = wire()
  local _, why = w.a:set_peer("short", {})
  assert(why ~= nil)
  local _, bad_prefix = w.a:set_peer(w.b_key.public.bytes, { allowed_ips = { "10.0.0.0/40" } })
  assert(bad_prefix ~= nil and bad_prefix.message == "wireguard: 10.0.0.0/40 is not an IP prefix")
  local _, bad_psk = w.a:set_peer(w.b_key.public.bytes, { psk = "x" })
  assert(bad_psk ~= nil and bad_psk.message == "wireguard: a preshared key is 32 bytes")
end

local function test_a_callback_may_call_back_into_the_device()
  -- Each send hands the datagram straight to the other device.
  local a_key, b_key = Key.generate("x25519"), Key.generate("x25519")
  local devices: mut {string: Wireguard.Device} = {}
  local got: mut {string} = {}
  local a = Wireguard.new({
    secret = a_key, send = function(d: string) devices["b"]!:receive(d, "a") end, deliver = function(_p: string)
    end,
  })
  local b = Wireguard.new({
    secret = b_key, send = function(d: string) devices["a"]!:receive(d, "b") end,
    deliver = function(p: string) got[#got + 1] = p end,
  })
  devices["a"], devices["b"] = a, b
  assert(a:set_peer(b_key.public.bytes, { allowed_ips = { "100.64.0.2/32" } }))
  assert(b:set_peer(a_key.public.bytes, { allowed_ips = { "100.64.0.1/32" } }))
  assert(a:send(Packet.ip(A4, B4, UDP, "direct")))
  assert(#got == 1 and got[1] == Packet.ip(A4, B4, UDP, "direct"))
end

local function test_a_peer_may_send_from_any_of_its_own_prefixes_as_the_fork_checks()
  -- Tailscale's fork tests a packet's source against the prefixes the
  -- peer was given (Peer.SetAllowedIPs), not against which peer the
  -- table routes the address to, so an overlap passes for both peers.
  local w = wire(nil, { allowed_ips = { "100.64.0.0/24", "100.64.0.1/32" } })
  local c = Key.generate("x25519")
  -- C takes 100.64.0.1/32 from A, and holds the longer 100.64.0.7/32.
  assert(w.b:set_peer(c.public.bytes, { allowed_ips = { "100.64.0.7/32", "100.64.0.1/32" } }))
  assert(w.a:send(Packet.ip("\100\64\0\7", B4, UDP, "overlap")))
  pump(w)
  assert(#w.at_b == 1 and w.at_b[1]!.public == w.a_key.public.bytes)
  -- 100.64.0.1 now routes to C, which has no endpoint...
  assert(w.b:send(Packet.ip(B4, A4, UDP, "to c")))
  assert(#w.flight == 1 and w.flight[1]!.endpoint == nil)
  table.remove(w.flight, 1)
  -- ...yet A, configured with it, may still send from it.
  assert(w.a:send(Packet.ip(A4, B4, UDP, "still")))
  pump(w)
  assert(#w.at_b == 2)
end

local function test_an_initiation_within_the_flood_interval_is_refused()
  local w = wire()
  local held: mut {string} = {}
  w.drop = function(f: Flight): boolean
    if f.from_a then held[#held + 1] = f.data end
    return true
  end
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  advance(w, 6 * SECOND)
  assert(#held == 2)
  w.drop = function(_f: Flight): boolean return true end
  w.b:receive(held[1]!, "a:1")
  assert(w.b.counts.why == "")
  w.clock[1] = w.clock[1]! + 10 * 1000000
  w.b:receive(held[2]!, "a:1")
  assert(w.b.counts.why == "an initiation flood")
  -- Past HANDSHAKE_INITIATION_RATE (20 ms), the newer one is taken.
  w.clock[1] = w.clock[1]! + 30 * 1000000
  local dropped = w.b.counts.dropped
  w.b:receive(held[2]!, "a:1")
  assert(w.b.counts.dropped == dropped)
end

local function test_a_transport_message_past_reject_after_time_is_refused()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  assert(w.a:send(Packet.ip(A4, B4, UDP, "2")))
  local held = table.remove(w.flight, 1)!
  assert(Noise.kind(held.data) == Noise.TRANSPORT)
  w.clock[1] = w.clock[1]! + 181 * SECOND
  w.b:receive(held.data, "a:1")
  assert(#w.at_b == 1 and w.b.counts.why == "a transport message to an expired session")
end

local function test_a_peer_holds_at_most_128_packets_for_a_session()
  local w = wire()
  w.drop = function(_f: Flight): boolean return true end
  for i = 1, 130 do
    assert(w.a:send(Packet.ip(A4, B4, UDP, tostring(i))))
  end
  pump(w)
  w.drop = nil
  advance(w, 6 * SECOND)
  assert(#w.at_b == 128)
  assert(w.at_b[1]!.packet == Packet.ip(A4, B4, UDP, "3") and w.at_b[128]!.packet == Packet.ip(A4, B4, UDP, "130"))
end

local function test_a_session_is_not_sent_under_past_reject_after_messages()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  -- Past REKEY_TIMEOUT, so a new initiation is not held back.
  advance(w, 6 * SECOND)
  local initiations = kind_count(w, Noise.INITIATION, true)
  -- 2^64 - 2^13 - 1, unsigned: the counter no message is sealed at.
  w.a.peers[w.b_key.public.bytes]!.current!.send_nonce = -(1 << 13) - 1
  assert(w.a:send(Packet.ip(A4, B4, UDP, "2")))
  assert(#w.flight == 1 and Noise.kind(w.flight[1]!.data) == Noise.INITIATION)
  pump(w)
  assert(kind_count(w, Noise.INITIATION, true) == initiations + 1)
  assert(#w.at_b == 2 and w.at_b[2]!.packet == Packet.ip(A4, B4, UDP, "2"))
end

local function test_the_initiator_rekeys_on_receiving_late_in_a_session()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  advance(w, 166 * SECOND)
  assert(kind_count(w, Noise.INITIATION, true) == 1)
  -- B, which answered, still sends under the session; A, past
  -- REJECT_AFTER_TIME - KEEPALIVE_TIMEOUT - REKEY_TIMEOUT, rekeys.
  assert(w.b:send(Packet.ip(B4, A4, UDP, "late")))
  pump(w)
  assert(#w.at_a == 1)
  assert(kind_count(w, Noise.INITIATION, true) == 2)
end

local function test_a_cookie_is_not_used_past_cookie_refresh_time()
  local w = wire(nil, nil, 1)
  assert(w.a:send(Packet.ip(A4, B4, UDP, "busy")))
  pump(w)
  advance(w, 6 * SECOND)
  assert(#w.at_b == 1)
  local zero = string.rep("\0", 16)
  local retried = w.sent[3]!.data
  assert(Noise.kind(retried) == Noise.INITIATION and retried:sub(-16) ~= zero)
  advance(w, 121 * SECOND)
  local before = #w.sent
  assert(w.a:send(Packet.ip(A4, B4, UDP, "rekey")))
  local last: string? = nil
  for i = before + 1, #w.sent do
    if w.sent[i]!.from_a and Noise.kind(w.sent[i]!.data) == Noise.INITIATION then
      last = w.sent[i]!.data
    end
  end
  assert(last ~= nil and last:sub(-16) == zero)
end

--- A callback's raise reaches the caller with the stack it came from.
local function test_a_raising_callback_leaves_none_owed()
  local a_key, b_key = Key.generate("x25519"), Key.generate("x25519")
  local from_a: mut {string} = {}
  local from_b: mut {string} = {}
  local function goes_wrong() error("boom", 0) end
  local a = Wireguard.new({
    secret = a_key, deliver = function(_p: string) end,
    send = function(d: string)
      from_a[#from_a + 1] = d
      if #from_a == 2 then goes_wrong() end
    end,
  })
  local b = Wireguard.new({
    secret = b_key, deliver = function(_p: string) end,
    send = function(d: string) from_b[#from_b + 1] = d end,
  })
  assert(a:set_peer(b_key.public.bytes, { allowed_ips = { "100.64.0.2/32" } }))
  assert(b:set_peer(a_key.public.bytes, { allowed_ips = { "100.64.0.1/32" } }))
  for i = 1, 3 do
    assert(a:send(Packet.ip(A4, B4, UDP, tostring(i))))
  end
  assert(#from_a == 1)
  b:receive(from_a[1]!, "a")
  -- The response sends the three packets held, in one call: the first
  -- send raises, the other two are made all the same, then it raises.
  local ok, err = pcall(a.receive, a, from_b[1]!, "b")
  local raised = tostring(err)
  assert(not ok and raised:find("^boom\n") ~= nil and raised:find("goes_wrong", 1, true) ~= nil, raised)
  local _, stacks = raised:gsub("stack traceback:", "")
  assert(stacks == 1, raised)
  assert(#from_a == 4)
end

local function test_a_raise_inside_a_call_does_not_stop_later_callbacks()
  local a_key, b_key = Key.generate("x25519"), Key.generate("x25519")
  local now = 1000 * SECOND
  local raise = true
  local sent: mut {string} = {}
  local a = Wireguard.new({
    secret = a_key, clock = function(): integer return now end,
    wall_clock = function(): integer
      if raise then
        raise = false
        error("clock", 0)
      end
      return 1700000000 * SECOND + now
    end,
    send = function(d: string) sent[#sent + 1] = d end, deliver = function(_p: string) end,
  })
  assert(a:set_peer(b_key.public.bytes, { allowed_ips = { "100.64.0.2/32" } }))
  local ok, err = pcall(a.send, a, Packet.ip(A4, B4, UDP, "1"))
  assert(not ok and tostring(err):find("^clock\n") ~= nil and #sent == 0)
  now = now + 6 * SECOND
  assert(a:send(Packet.ip(A4, B4, UDP, "2")))
  assert(#sent == 1 and Noise.kind(sent[1]!) == Noise.INITIATION)
end

--- When the first timer of any peer of `d` is due, from a look at all.
local function first_timer(d: Wireguard.Device): integer?
  local best: integer? = nil
  for _, peer in pairs(d.peers) do
    for _, at in pairs(peer.timers) do
      if best == nil or at < best then best = at end
    end
  end
  return best
end

--- A device of 100 peers that never answer, on the clock `now` answers.
--- `sent` counts its datagrams by the peer they go to, and `raises`,
--- while true, makes the next initiation raise.
local function many_peers(now: function(): integer, sent: mut {string: integer},
                          raises: mut {boolean}): Wireguard.Device, {string}
  local d = Wireguard.new({
    secret = Key.generate("x25519"), clock = now, seed = 5, deliver = function(_p: string) end,
    wall_clock = function(): integer
      if raises[1] == true then
        raises[1] = false
        error("clock", 0)
      end
      return 1700000000 * SECOND + now()
    end,
    send = function(_d: string, public: string?) sent[public!] = (sent[public!] or 0) + 1 end,
  })
  local keys: mut {string} = {}
  for i = 1, 100 do
    local key = Key.generate("x25519").public.bytes
    keys[i] = key
    assert(d:set_peer(key, { allowed_ips = { "100.64.1." .. tostring(i) .. "/32" } }))
  end
  return d, keys
end

--- Whatever peers are sent to, removed and timed out, the deadline is
--- the first timer of any of them, and every one due runs.
local function test_the_deadline_is_the_first_timer_of_any_peer()
  local now = 1000 * SECOND
  local d, keys = many_peers(function(): integer return now end, {}, {})
  local draw = Rand.new(3)
  assert(d:deadline() == nil)
  for step = 1, 600 do
    local i = draw:int(1, #keys)
    if step % 7 == 0 then
      d:remove_peer(keys[i]!)
    else
      local _ = d:send(Packet.ip(A4, string.char(100, 64, 1, i), UDP, "x"))
    end
    assert(d:deadline() == first_timer(d), "step " .. tostring(step))
    now = now + draw:int(0, SECOND)
    d:tick()
    local at = d:deadline()
    assert(at == first_timer(d) and (at == nil or at > now), "after the tick of step " .. tostring(step))
  end
end

--- Two peers' timers come due at once and the first to run raises: the
--- other stays due, and runs at the next tick.
local function test_a_raise_in_one_peers_timer_leaves_the_others_due()
  local now = 1000 * SECOND
  local sent: mut {string: integer} = {}
  local raises: mut {boolean} = {}
  local d, keys = many_peers(function(): integer return now end, sent, raises)
  for i = 1, 3 do
    assert(d:send(Packet.ip(A4, string.char(100, 64, 1, i), UDP, "x")))
  end
  now = now + 10 * SECOND
  raises[1] = true
  local ok, err = pcall(d.tick, d)
  assert(not ok and tostring(err):find("^clock") ~= nil, tostring(err))
  local at = d:deadline()
  assert(at ~= nil and at <= now, "what did not run is due still")
  d:tick()
  local again = 0
  for i = 1, 3 do
    if sent[keys[i]!] == 2 then again = again + 1 end
  end
  assert(again == 2, tostring(again) .. " of the other two ran")
end

--- A timer cleared and set a little sooner each time leaves an entry in
--- the heap; they do not pile up.
local function test_stale_heap_entries_are_dropped()
  local now = 1000 * SECOND
  local d, keys = many_peers(function(): integer return now end, {}, {})
  local peer = d.peers[keys[1]!]!
  for i = 1, 5000 do
    d:arm(peer, "zero_key_material", now + 1000 * SECOND - i)
  end
  assert(d.wakes_size <= 64, tostring(d.wakes_size))
  assert(d:deadline() == now + 1000 * SECOND - 5000)
end

--- Callbacks owed while others are made, so that some always wait, leave
--- nothing behind once made.
local function test_callbacks_that_call_back_leave_no_entries()
  local a_key, b_key = Key.generate("x25519"), Key.generate("x25519")
  local devices: mut {string: Wireguard.Device} = {}
  local packet = Packet.ip(A4, B4, UDP, "again")
  local left, most = 0, 0
  local a = Wireguard.new({
    secret = a_key, deliver = function(_p: string) end,
    send = function(d: string)
      local device = devices["a"]!
      if left > 0 then
        left = left - 1
        assert(device:send(packet))
      end
      local held = 0
      for _ in pairs(device.out) do
        held = held + 1
      end
      if held > most then most = held end
      devices["b"]!:receive(d, "a")
    end,
  })
  local b = Wireguard.new({
    secret = b_key, send = function(d: string) devices["a"]!:receive(d, "b") end, deliver = function(_p: string)
    end,
  })
  devices["a"], devices["b"] = a, b
  assert(a:set_peer(b_key.public.bytes, { allowed_ips = { "100.64.0.2/32" } }))
  assert(b:set_peer(a_key.public.bytes, { allowed_ips = { "100.64.0.1/32" } }))
  assert(a:send(packet))
  left = 2000
  a:enter()
  assert(a:send(packet) and a:send(packet))
  a:leave()
  assert(left == 0 and most <= 4, tostring(most) .. " entries held at once")
  assert(next(a.out) == nil)
  a:enter()
  for _ = 1, 200 do
    assert(a:send(packet))
  end
  a:leave()
  assert(#a.spare == 64, tostring(#a.spare) .. " spare")
  for _, o in ipairs(a.spare) do
    assert(o.data == "", "a spare entry keeps no packet")
  end
end

--- What waits for a session does not keep a long write of which it is a
--- small part, and a session that ends with some of it unsent leaves the
--- rest for the next.
local function test_what_is_staged_is_cut_out_and_outlives_a_session()
  local w = wire()
  local whole = Packet.ip(A4, B4, UDP, string.rep("d", 1000))
  local write = string.rep("w", 100000) .. whole:sub(41) .. string.rep("w", 100000)
  assert(w.a:send(whole:sub(1, 40), write, 100001, 100000 + #whole - 40))
  local peer = w.a.peers[w.b_key.public.bytes]!
  assert(#peer.staged == 1 and peer.staged[1]!.rest == whole:sub(41))
  pump(w)
  assert(#w.at_b == 1 and w.at_b[1]!.packet == whole)
  advance(w, 6 * SECOND)
  -- The session has one message left.
  peer.current!.send_nonce = -(1 << 13) - 2
  for i = 1, 3 do
    local p = Packet.ip(A4, B4, UDP, tostring(i))
    w.a:stage(peer, p, "", 1, 0)
  end
  w.a:enter()
  w.a:send_staged(peer)
  w.a:leave()
  assert(#peer.staged == 2, "the two past the session's last message wait")
  pump(w)
  assert(#w.at_b == 4 and #peer.staged == 0)
  for i = 1, 3 do
    assert(w.at_b[i + 1]!.packet == Packet.ip(A4, B4, UDP, tostring(i)))
  end
end

--- How many datagrams of `kind` went from A, or from B, after the first `before`.
local function since(w: Wire, before: integer, kind: integer, from_a: boolean): integer
  local n = 0
  for i = before + 1, #w.sent do
    local f = w.sent[i]!
    if f.from_a == from_a and Noise.kind(f.data) == kind then n = n + 1 end
  end
  return n
end

--- A session between A and B, begun by A `quiet` seconds ago, with nothing owed since.
local function session(a_config?: Wireguard.PeerConfig, quiet?: integer): Wire
  local w = wire(a_config)
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  if quiet ~= nil then advance(w, quiet * SECOND) end
  return w
end

--- Data that draws no answer for KEEPALIVE_TIMEOUT + REKEY_TIMEOUT begins
--- a handshake, the first packet's too, which waited for the session; an
--- answer in that time, a keepalive as well, calls it off.
local function test_data_that_draws_no_answer_begins_a_handshake()
  for _, waited in ipairs({ true, false }) do
    local w = session(nil, if waited then nil else 20 end)
    w.drop = function(f: Flight): boolean return not f.from_a end
    if not waited then assert(w.a:send(Packet.ip(A4, B4, UDP, "2"))) end
    pump(w)
    local before = #w.sent
    advance(w, 14 * SECOND)
    assert(since(w, before, Noise.INITIATION, true) == 0, "before its time")
    advance(w, 2 * SECOND)
    assert(since(w, before, Noise.INITIATION, true) == 1, "the peer is silent")
  end
  local answered = session(nil, 20)
  assert(answered.a:send(Packet.ip(A4, B4, UDP, "2")))
  pump(answered)
  advance(answered, 100 * SECOND)
  assert(kind_count(answered, Noise.INITIATION, true) == 1, "the peer's keepalive answered")
end

--- A keepalive that answers data is due once for what came before it, and
--- once more where data came while it was; one packet sent meanwhile
--- answers instead.
local function test_keepalives_answer_what_came_and_no_more()
  local w = session(nil, 20)
  local before = #w.sent
  assert(w.a:send(Packet.ip(A4, B4, UDP, "2")))
  pump(w)
  advance(w, 5 * SECOND)
  assert(w.a:send(Packet.ip(A4, B4, UDP, "3")))
  pump(w)
  advance(w, 6 * SECOND)
  assert(since(w, before, Noise.TRANSPORT, false) == 1, "one at 10 s")
  advance(w, 10 * SECOND)
  assert(since(w, before, Noise.TRANSPORT, false) == 2, "one more at 20 s, for what came at 5 s")
  advance(w, 60 * SECOND)
  assert(since(w, before, Noise.TRANSPORT, false) == 2, "nothing came since")
  before = #w.sent
  assert(w.a:send(Packet.ip(A4, B4, UDP, "4")))
  pump(w)
  advance(w, 5 * SECOND)
  assert(w.b:send(Packet.ip(B4, A4, UDP, "answer")))
  pump(w)
  advance(w, 7 * SECOND)
  assert(since(w, before, Noise.TRANSPORT, false) == 1, "the answer went, so no keepalive")
end

--- A persistent keepalive is due its interval after the last message sent
--- or received, not each interval, and draws no answer of its own.
local function test_a_persistent_keepalive_waits_for_quiet()
  for _, from_a in ipairs({ true, false }) do
    local w = session({ keepalive_seconds = 25 }, 20)
    -- A message now, so that the next is 25 s off, then one 20 s on.
    assert(w.a:send(Packet.ip(A4, B4, UDP, "now")))
    pump(w)
    advance(w, 20 * SECOND)
    local sent = if from_a then w.a:send(Packet.ip(A4, B4, UDP, "x")) else w.b:send(Packet.ip(B4, A4, UDP, "x")) end
    assert(sent)
    pump(w)
    -- Past the keepalive that answers data, which A sends too.
    if not from_a then advance(w, 10 * SECOND) end
    local before = #w.sent
    advance(w, (if from_a then 24 else 14 end) * SECOND)
    assert(since(w, before, Noise.TRANSPORT, true) == 0, "it was not quiet for 25 s")
    advance(w, 12 * SECOND)
    assert(since(w, before, Noise.TRANSPORT, true) == 1, "it was quiet for 25 s")
  end
  local quiet = wire({ keepalive_seconds = 25 })
  pump(quiet)
  advance(quiet, 100 * SECOND)
  assert(kind_count(quiet, Noise.INITIATION, true) == 1, "a keepalive wants no answer, so its silence begins nothing")
  assert(kind_count(quiet, Noise.TRANSPORT, false) == 0)
end

--- Each session, not only the first, is renewed as data comes near its end.
local function test_every_session_is_renewed_on_receiving_late_in_it()
  local w = session()
  for i = 2, 4 do
    advance(w, 166 * SECOND)
    assert(w.b:send(Packet.ip(B4, A4, UDP, "late")))
    pump(w)
    assert(kind_count(w, Noise.INITIATION, true) == i, "session " .. tostring(i))
  end
end

--- What a handshake tried again and again counts is its own tries: the
--- next that is lost has them all.
local function test_a_handshake_tried_after_one_that_took_many_has_all_its_tries()
  local w = wire()
  local function lost(_f: Flight): boolean return true end
  w.drop = lost
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  advance(w, 60 * SECOND)
  w.drop = nil
  advance(w, 10 * SECOND)
  assert(#w.at_b == 1 and assert(w.a:peer(w.b_key.public.bytes)).established)
  -- Past the session's time, then lost for good.
  advance(w, 200 * SECOND)
  w.drop = lost
  local before = #w.sent
  assert(w.a:send(Packet.ip(A4, B4, UDP, "2")))
  pump(w)
  advance(w, 130 * SECOND)
  assert(since(w, before, Noise.INITIATION, true) == 20, tostring(since(w, before, Noise.INITIATION, true)))
  -- Given up on: what waited is dropped, and not sent under a session made later. One zeroing is due.
  assert(#w.a.peers[w.b_key.public.bytes]!.staged == 0 and w.a:deadline() ~= nil)
  w.drop = nil
  assert(w.a:send(Packet.ip(A4, B4, UDP, "3")))
  pump(w)
  advance(w, 10 * SECOND)
  assert(#w.at_b == 2 and w.at_b[2]!.packet == Packet.ip(A4, B4, UDP, "3"))
end

--- A device that gave up on its first handshake forgets it in the end.
local function test_a_first_handshake_given_up_on_is_forgotten()
  local w = wire()
  w.drop = function(_f: Flight): boolean return true end
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  advance(w, 130 * SECOND)
  assert(next(w.a.indices) ~= nil and w.a:deadline() ~= nil)
  advance(w, 540 * SECOND)
  assert(next(w.a.indices) == nil and w.a:deadline() == nil)
end

--- What a peer's status counts is what went and came on the wire.
local function test_status_counts_the_bytes_that_went_and_came()
  local w = wire({ keepalive_seconds = 25 })
  for i = 1, 5 do
    assert(w.a:send(Packet.ip(A4, B4, UDP, ("x"):rep(100 * i))))
    pump(w)
    assert(w.b:send(Packet.ip(B4, A4, UDP, ("y"):rep(70 * i))))
    pump(w)
    advance(w, 60 * SECOND)
  end
  local from_a, from_b, a_messages, b_messages = 0, 0, 0, 0
  for _, f in ipairs(w.sent) do
    if f.from_a then
      from_a, a_messages = from_a + #f.data, a_messages + 1
    else
      from_b, b_messages = from_b + #f.data, b_messages + 1
    end
  end
  local a, b = assert(w.a:peer(w.b_key.public.bytes)), assert(w.b:peer(w.a_key.public.bytes))
  assert(a.sent_bytes == from_a and b.received_bytes == from_a, ("%d of %d"):format(b.received_bytes, from_a))
  assert(b.sent_bytes == from_b and a.received_bytes == from_b, ("%d of %d"):format(a.received_bytes, from_b))
  assert(w.a.counts.received == b_messages and w.b.counts.received == a_messages)
  assert(w.a.counts.sent == 5 and w.b.counts.sent == 5 and w.b.counts.dropped == 0)
end

--- A peer is answered where its last message that authenticates came from.
local function test_a_peer_that_moves_is_followed()
  local w = wire()
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  w.b:receive(table.remove(w.flight, 1)!.data, "a:7")
  assert(#w.flight == 1 and w.flight[1]!.endpoint == "a:7")
  w.a:receive(table.remove(w.flight, 1)!.data, "b:7")
  assert(w.flight[1]!.endpoint == "b:7", "the response moved B")
  w.b:receive(table.remove(w.flight, 1)!.data, "a:8")
  assert(w.b:send(Packet.ip(B4, A4, UDP, "2")))
  local answer = w.flight[#w.flight]!
  assert(not answer.from_a and answer.endpoint == "a:8", "the first data moved A")
  -- One that does not open moves nothing.
  local forged = answer.data:sub(1, -2) .. string.char(answer.data:byte(-1)! ~ 1)
  w.a:receive(forged, "elsewhere")
  assert(w.a.counts.why == "a transport message that does not open")
  assert(assert(w.a:peer(w.b_key.public.bytes)).endpoint == "b:7")
end

--- Each kind of message is refused for its size, for what does not
--- authenticate, and where it answers nothing, and changes nothing.
local function test_messages_that_fit_nothing_are_refused_by_name()
  local w = wire()
  local kept: mut {integer: string} = {}
  w.drop = function(f: Flight): boolean
    kept[assert(Noise.kind(f.data))] = kept[assert(Noise.kind(f.data))] or f.data
    return false
  end
  assert(w.a:send(Packet.ip(A4, B4, UDP, "1")))
  pump(w)
  local initiation, response, transport = kept[Noise.INITIATION]!, kept[Noise.RESPONSE]!, kept[Noise.TRANSPORT]!
  local function told(d: Wireguard.Device, message: string, why: string)
    local dropped, sent = d.counts.dropped, #w.sent
    d:receive(message, "x")
    assert(d.counts.dropped == dropped + 1 and d.counts.why == why, why .. ", told as " .. d.counts.why)
    assert(#w.sent == sent, why .. " drew a message")
    sound(d)
  end
  local function flipped(message: string, at: integer): string
    return message:sub(1, at - 1) .. string.char(message:byte(at)! ~ 1) .. message:sub(at + 1)
  end
  told(w.b, initiation .. "x", "an initiation of the wrong size")
  told(w.b, initiation:sub(1, -2), "an initiation of the wrong size")
  told(w.b, flipped(initiation, 20), "a bad mac1")
  told(w.a, response .. "x", "a response of the wrong size")
  told(w.a, flipped(response, 20), "a bad mac1")
  told(w.a, response, "a response to no handshake")
  told(w.b, transport:sub(1, Noise.KEEPALIVE_SIZE - 1), "a transport message too short")
  told(w.b, flipped(transport, 5), "a transport message to no session")
  told(w.b, flipped(transport, #transport), "a transport message that does not open")
  told(w.a, "\3\0\0\0" .. ("c"):rep(Noise.COOKIE_REPLY_SIZE - 5), "a cookie reply of the wrong size")
  told(w.a, "\3\0\0\0" .. ("c"):rep(Noise.COOKIE_REPLY_SIZE - 4), "a cookie reply to nothing")
  local index = w.a.peers[w.b_key.public.bytes]!.current!.local_index
  told(w.a, "\3\0\0\0" .. string.pack("<I4", index) .. ("c"):rep(Noise.COOKIE_REPLY_SIZE - 8), "a cookie reply that does not open")
  -- A transport message at the index of a handshake under way.
  w.a:restarted(w.b_key.public.bytes)
  assert(w.a:send(Packet.ip(A4, B4, UDP, "2")))
  local under_way = w.a.peers[w.b_key.public.bytes]!.local_index!
  told(w.a, "\4\0\0\0" .. string.pack("<I4", under_way) .. ("t"):rep(40), "a transport message to no session")
  -- What a peer seals that is no IP packet.
  w.a.peers[w.b_key.public.bytes]!.doubted = nil
  table.remove(w.flight, 1)
  local peer = w.a.peers[w.b_key.public.bytes]!
  peer.staged = { { head = "no packet", rest = "", first = 1, last = 0 } }
  w.a:enter()
  w.a:send_staged(peer)
  w.a:leave()
  w.b:receive(table.remove(w.flight, 1)!.data, "a:1")
  assert(w.b.counts.why == "a packet from outside its peer's AllowedIPs, or malformed" and #w.at_b == 1)
end

--- Handshakes slower than the limit are no load, however many come; past
--- it, a response wants a cookie too, and the secret behind cookies is
--- drawn anew after COOKIE_REFRESH_TIME.
local function test_load_is_counted_by_the_second()
  local w = wire(nil, nil, 2)
  for _ = 1, 5 do
    w.a:restarted(w.b_key.public.bytes)
    assert(w.a:send(Packet.ip(A4, B4, UDP, "x")))
    pump(w)
    advance(w, 2 * SECOND)
  end
  assert(#w.at_b == 5 and kind_count(w, Noise.COOKIE_REPLY, false) == 0)
  local busy = wire(nil, nil, 1)
  assert(busy.b:send(Packet.ip(B4, A4, UDP, "x")))
  pump(busy)
  assert(#busy.at_a == 0 and kind_count(busy, Noise.COOKIE_REPLY, false) == 1, "the response drew a cookie")
  local secret = busy.b.cookie_secret
  advance(busy, 100 * SECOND)
  assert(#busy.at_a == 1 and secret ~= nil and busy.b.cookie_secret == secret)
  busy.clock[1] = busy.clock[1]! + 100 * SECOND
  assert(busy.b:send(Packet.ip(B4, A4, UDP, "y")))
  pump(busy)
  local later = busy.b.cookie_secret
  assert(later ~= secret, "a secret past its time")
  -- A cookie given late in the secret's time opens nothing after it.
  local held = wire(nil, nil, 1)
  assert(held.a:send(Packet.ip(A4, B4, UDP, "x")))
  pump(held)
  held.clock[1] = held.clock[1]! + 150 * SECOND
  held.a.peers[held.b_key.public.bytes]!.cookie_set = held.clock[1]!
  held.a:restarted(held.b_key.public.bytes)
  assert(held.a:send(Packet.ip(A4, B4, UDP, "y")))
  pump(held)
  assert(#held.at_b == 0 and kind_count(held, Noise.COOKIE_REPLY, false) == 2, "a cookie of a secret past its time")
end

--- Two callbacks of one call that raise: the first error is the one told.
local function test_the_first_of_two_callbacks_errors_is_raised()
  local a_key, b_key = Key.generate("x25519"), Key.generate("x25519")
  local sent, now = 0, 1000 * SECOND
  local a = Wireguard.new({
    secret = a_key, clock = function(): integer return now end, deliver = function(_p: string) end,
    send = function(_d: string)
      sent = sent + 1
      error("send " .. tostring(sent), 0)
    end,
  })
  local public = b_key.public.bytes
  assert(a:set_peer(public, { allowed_ips = { "100.64.0.2/32" } }))
  a:enter()
  a:emit(a.peers[public]!, "one")
  a:emit(a.peers[public]!, "two")
  local ok, err = pcall(a.leave, a)
  assert(not ok and sent == 2 and tostring(err):find("^send 1\n") ~= nil, tostring(err))
end

--- A closed device sends, takes and times nothing, and holds no key.
local function test_a_closed_device_does_nothing()
  local w = session({ keepalive_seconds = 25 })
  assert(w.a:send(Packet.ip(A4, B4, UDP, "held")))
  local held = table.remove(w.flight, 1)!.data
  assert(w.b:deadline() ~= nil)
  w.b:close()
  w.b:close()
  local received, sent, count = w.b.counts.received, w.b.counts.sent, #w.sent
  w.b:receive(held, "a:1")
  assert(not w.b:send(Packet.ip(B4, A4, UDP, "x")))
  w.clock[1] = w.clock[1]! + 1000 * SECOND
  w.b:tick()
  assert(w.b.counts.received == received and w.b.counts.sent == sent and #w.sent == count and #w.at_b == 1)
  assert(w.b:deadline() == nil and next(w.b.indices) == nil)
  assert(not assert(w.b:peer(w.a_key.public.bytes)).established)
end

--- A peer removed takes its sessions and its routes with it, also where it
--- is added again with none, and what is kept of those removed is pruned.
local function test_a_peer_removed_leaves_nothing_behind()
  local w = session()
  local a, c = w.a_key.public.bytes, Key.generate("x25519").public.bytes
  assert(w.b:route(A4) == a and w.b:route("\100\64\0\9") == nil)
  w.b:remove_peer(a)
  w.b:remove_peer(a)
  sound(w.b)
  assert(next(w.b.indices) == nil and w.b:route(A4) == nil and next(w.b.forgotten) ~= nil)
  assert(w.b:set_peer(a, {}))
  assert(w.b:route(A4) == nil and not w.b:send(Packet.ip(B4, A4, UDP, "x")) and next(w.b.forgotten) == nil)
  w.b:remove_peer(a)
  w.clock[1] = w.clock[1]! + 541 * SECOND
  assert(w.b:set_peer(c, {}))
  w.b:remove_peer(c)
  assert(next(w.b.forgotten) == nil, "past keeping")
end

--- A peer whose key is of low order, with which no secret can be agreed on,
--- is sent nothing, and the device goes on.
local function test_a_peer_of_low_order_is_sent_nothing()
  local w = wire()
  local zero = string.rep("\0", 32)
  assert(w.a:set_peer(zero, { allowed_ips = { "100.64.0.5/32" } }))
  assert(w.a:send(Packet.ip(A4, "\100\64\0\5", UDP, "x")))
  assert(#w.flight == 0)
  assert(w.a:send(Packet.ip(A4, B4, UDP, "y")))
  pump(w)
  assert(#w.at_b == 1)
end

local function test_a_device_refuses_options_out_of_range()
  local function raised(opts: Wireguard.Options): string
    local ok, why = pcall(Wireguard.new, opts)
    assert(not ok)
    return tostring(why)
  end
  local function send(_d: string) end
  local secret = Key.generate("x25519")
  assert(raised({ secret = Key.generate("ed25519"), send = send, deliver = send }):find("the device's key is X25519", 1, true) ~= nil)
  for _, mtu in ipairs({ 575, 65536 }) do
    assert(raised({ secret = secret, mtu = mtu, send = send, deliver = send }):find("mtu is from 576 to 65535", 1, true) ~= nil)
  end
  for _, mtu in ipairs({ 576, 65535 }) do
    assert(Wireguard.new({ secret = secret, mtu = mtu, send = send, deliver = send }).mtu == mtu)
  end
end

--- Entries of the heap are dropped together, once they are most of it, so
--- that arming a peer's timer costs the same however many peers there are;
--- and what is left is a heap still.
local function test_the_heap_is_rebuilt_seldom_and_stays_in_order()
  local now = 1000 * SECOND
  local d, keys = many_peers(function(): integer return now end, {}, {})
  local draw = Rand.new(11)
  local rebuilt, last = 0, d.wakes
  for step = 1, 4000 do
    local peer = d.peers[keys[draw:int(1, #keys)]!]!
    if draw:int(1, 3) == 1 then peer.timers["zero_key_material"] = nil end
    d:arm(peer, "zero_key_material", now + draw:int(1, 1000) * SECOND)
    if d.wakes ~= last then rebuilt, last = rebuilt + 1, d.wakes end
    if step % 10 == 0 then
      assert(d:deadline() == first_timer(d), "step " .. tostring(step))
    end
  end
  assert(rebuilt > 1 and rebuilt < 4000 // 50, tostring(rebuilt) .. " rebuilds")
end

--- Whatever is lost, however long either side is quiet, and whichever is
--- told that the other restarted or forgets it, both devices stay sound,
--- and packets pass both ways once the wire carries them again.
local function test_packets_pass_again_after_any_trouble()
  for seed = 1, 60 do
    local draw = Rand.new(seed)
    local w = wire(if seed % 3 == 0 then { keepalive_seconds = 25 } else nil end, { endpoint = "a:1" }, nil, 10 * seed)
    local loss = draw:int(0, 3) * 25
    w.drop = function(_f: Flight): boolean return draw:int(0, 99) < loss end
    for _ = 1, 40 do
      local what = draw:int(1, 12)
      if what <= 5 then
        assert(w.a:send(Packet.ip(A4, B4, UDP, "a")))
      elseif what <= 9 then
        assert(w.b:send(Packet.ip(B4, A4, UDP, "b")))
      elseif what == 10 then
        w.a:restarted(w.b_key.public.bytes)
      elseif what == 11 then
        w.b:restarted(w.a_key.public.bytes)
      else
        w.b:remove_peer(w.a_key.public.bytes)
        assert(w.b:set_peer(w.a_key.public.bytes, { allowed_ips = { "100.64.0.1/32" }, endpoint = "a:1" }))
      end
      if draw:int(1, 3) > 1 then pump(w) end
      advance(w, draw:int(0, if draw:int(1, 4) == 1 then 300 else 12 end) * SECOND)
    end
    w.drop = nil
    local there, back = #w.at_b, #w.at_a
    -- WireGuard finds a session the peer lost only after 15 s without an answer.
    for _ = 1, 25 do
      assert(w.a:send(Packet.ip(A4, B4, UDP, "after")) and w.b:send(Packet.ip(B4, A4, UDP, "after")))
      pump(w)
      advance(w, SECOND)
    end
    assert(#w.at_b > there + 3 and #w.at_a > back + 3, ("seed %d: %d there, %d back"):format(seed, #w.at_b - there, #w.at_a - back))
    advance(w, 1000 * SECOND)
    if seed % 3 ~= 0 then
      assert(next(w.a.indices) == nil and next(w.b.indices) == nil, "no key outlives its time")
      assert(w.a:deadline() == nil and w.b:deadline() == nil)
    end
  end
end
