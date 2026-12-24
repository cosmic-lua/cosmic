--- Two devices back to back on a wire the test holds, on a clock it
--- moves: the handshake, packets both ways, replays refused, rekeying
--- after REKEY_AFTER_TIME, handshakes sent again when lost and given up
--- on, keys zeroed, keepalives, the cookie reply under load, the hybrid
--- handshake, the AllowedIPs filter on what a peer sends, and the
--- limits: the initiation flood interval, REJECT_AFTER_TIME and
--- REJECT_AFTER_MESSAGES, the 128 packets held, the cookie's age.

local Key = require("cosmic.key")
local Noise = require("cosmic.tailnet.wireguard.noise")
local Packet = require("cosmic.netstack.packet")
local Rand = require("cosmic.rand")
local Wireguard = require("cosmic.tailnet.wireguard")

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
    clock = clock, flight = flight, at_a = at_a, at_b = at_b, drop = nil, sent = sent,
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
  local arrivals: mut {integer} = {}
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
      advance_slowly(w, 9 * SECOND, latency)
      assert(#w.at_a == 1 and #w.at_b == 1, ("at %d ms, seed %d"):format(latency_ms, seed))
    end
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
  advance(w, 8 * SECOND)
  assert(#w.at_b == 1)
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
  w.b:receive(transport!, "a:1")
  assert(#w.at_b == 1 and w.b.counts.why == "a replayed transport message")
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
  assert(w.b.counts.why == "an initiation from no peer")
  w.b:receive("junk", "a:1")
  assert(w.b.counts.why == "no WireGuard message")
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
  assert(bad_prefix ~= nil and bad_prefix.message == "wireguard: 10.0.0.0/40 is no IP prefix")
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
