--- Two devices back to back on a wire the test holds, on a clock it
--- moves: the handshake, packets both ways, replays refused, rekeying
--- after REKEY_AFTER_TIME, handshakes sent again when lost and given up
--- on, keys zeroed, keepalives, the cookie reply under load, the hybrid
--- handshake, the AllowedIPs filter on what a peer sends, and the
--- limits: the initiation flood interval, REJECT_AFTER_TIME and
--- REJECT_AFTER_MESSAGES, the 128 packets held, the cookie's age.

local Key = require("cosmic.key")
local Noise = require("cosmic.tailnet.wireguard.noise")
local Wireguard = require("cosmic.tailnet.wireguard")

local SECOND <const> = 1000000000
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

local function ipv4(source: string, destination: string, payload: string): string
  return string.pack(">BBI2I2I2BBI2", 0x45, 0, 20 + #payload, 0, 0, 64, 17, 0) .. source .. destination ..
    payload
end

local function ipv6(source: string, destination: string, payload: string): string
  return string.pack(">I4I2BB", 0x60000000, #payload, 17, 64) .. source .. destination .. payload
end

--- Two devices, A at 100.64.0.1 and B at 100.64.0.2, each the other's
--- peer; `a_config` and `b_config` add to each peer's configuration.
local function wire(a_config?: Wireguard.PeerConfig, b_config?: Wireguard.PeerConfig,
                    b_under_load?: integer): Wire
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
    a = make(a_key, true, 1), b = make(b_key, false, 2, b_under_load), a_key = a_key, b_key = b_key,
    clock = clock, flight = flight, at_a = at_a, at_b = at_b, drop = nil, sent = sent,
  }
  local ac = a_config or {}
  local bc = b_config or {}
  assert(w.a:set_peer(b_key.public.bytes, {
    allowed_ips = ac.allowed_ips or { "100.64.0.2/32", "fd7a:115c:a1e0::2/128" }, endpoint = "b:51820",
    psk = ac.psk, hybrid = ac.hybrid, keepalive = ac.keepalive,
  }))
  assert(w.b:set_peer(a_key.public.bytes, {
    allowed_ips = bc.allowed_ips or { "100.64.0.1/32", "fd7a:115c:a1e0::1/128" }, endpoint = bc.endpoint,
    psk = bc.psk, hybrid = bc.hybrid, keepalive = bc.keepalive,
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

local function test_two_devices_handshake_and_exchange_packets()
  local w = wire()
  local ping = ipv4(A4, B4, "ping")
  assert(w.a:send(ping))
  assert(#w.flight == 1 and Noise.kind(w.flight[1]!.data) == Noise.INITIATION)
  pump(w)
  assert(#w.at_b == 1 and w.at_b[1]!.packet == ping and w.at_b[1]!.public == w.a_key.public.bytes)
  local pong = ipv6(B6, A6, "pong")
  assert(w.b:send(pong))
  pump(w)
  assert(#w.at_a == 1 and w.at_a[1]!.packet == pong)
  assert(kind_count(w, Noise.INITIATION, true) == 1 and kind_count(w, Noise.RESPONSE, false) == 1)
  local status = assert(w.a:peer(w.b_key.public.bytes))
  assert(status.established and status.endpoint == "b:51820" and status.last_handshake_ns ~= nil)
  -- B learned where A is from A's initiation.
  assert(w.b:peer(w.a_key.public.bytes)!.endpoint == "a:1")
  -- A packet to no peer's prefix goes nowhere.
  assert(not w.a:send(ipv4(A4, "\100\64\0\9", "x")))
  assert(w.a.counts.unrouted == 1)
end

--- A packet sent in two parts, its head and the rest, arrives as the
--- two joined: staged before the handshake and sent under a session,
--- padded or not; one too long joined is refused though its head is short.
local function test_a_packet_sent_in_two_parts_arrives_whole()
  local w = wire()
  local first = ipv4(A4, B4, "staged before a session")
  assert(w.a:send(first:sub(1, 20), first:sub(21)))
  pump(w)
  assert(#w.at_b == 1 and w.at_b[1]!.packet == first)
  local long = ipv4(A4, B4, string.rep("d", 1203))
  assert(w.a:send(long:sub(1, 24), long:sub(25)))
  local whole = ipv6(A6, B6, "whole")
  assert(w.a:send(whole, ""))
  pump(w)
  assert(#w.at_b == 3 and w.at_b[2]!.packet == long and w.at_b[3]!.packet == whole)
  local unrouted = w.a.counts.unrouted
  assert(not w.a:send(first:sub(1, 20), string.rep("x", 65536)))
  assert(w.a.counts.unrouted == unrouted + 1)
end

local function test_a_replayed_transport_message_is_refused()
  local w = wire()
  assert(w.a:send(ipv4(A4, B4, "once")))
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
  assert(w.a:send(ipv4(A4, B4, "mine")))
  pump(w)
  assert(#w.at_b == 1)
  -- A speaks as 100.64.0.7, which B does not let it.
  assert(w.a:send(ipv4("\100\64\0\7", B4, "spoof")))
  pump(w)
  assert(#w.at_b == 1)
  assert(w.b.counts.why == "a packet from outside its peer's AllowedIPs, or malformed")
  -- An IPv4 packet whose length runs past what came is dropped too.
  assert(w.a:send(string.pack(">BBI2", 0x45, 0, 400) .. ipv4(A4, B4, "short"):sub(5)))
  pump(w)
  assert(#w.at_b == 1)
end

local function test_a_session_is_rekeyed_after_rekey_after_time()
  local w = wire()
  assert(w.a:send(ipv4(A4, B4, "1")))
  pump(w)
  advance(w, 121 * SECOND)
  assert(kind_count(w, Noise.INITIATION, true) == 1)
  -- The next packet goes under the old session and starts a handshake.
  assert(w.a:send(ipv4(A4, B4, "2")))
  pump(w)
  assert(#w.at_b == 2)
  assert(kind_count(w, Noise.INITIATION, true) == 2)
  assert(kind_count(w, Noise.RESPONSE, false) == 2)
  -- B answers under the new session once A's keepalive confirms it.
  assert(w.b:send(ipv4(B4, A4, "3")))
  pump(w)
  assert(#w.at_a == 1)
end

local function test_a_session_past_reject_after_time_is_not_sent_under()
  local w = wire()
  assert(w.b:send(ipv4(B4, A4, "first"))) -- B initiates this time
  pump(w)
  assert(#w.at_a == 1)
  w.clock[1] = w.clock[1]! + 181 * SECOND
  local before = kind_count(w, Noise.INITIATION, false)
  assert(w.b:send(ipv4(B4, A4, "late")))
  -- No transport message went: a handshake did, and the packet waits.
  assert(#w.flight == 1 and Noise.kind(w.flight[1]!.data) == Noise.INITIATION)
  assert(kind_count(w, Noise.INITIATION, false) == before + 1)
  pump(w)
  assert(#w.at_a == 2 and w.at_a[2]!.packet == ipv4(B4, A4, "late"))
end

local function test_a_lost_handshake_is_sent_again_then_given_up()
  local w = wire()
  w.drop = function(_f: Flight): boolean return true end
  assert(w.a:send(ipv4(A4, B4, "lost")))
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
  assert(w.a:send(ipv4(A4, B4, "found")))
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
  assert(w.a:send(ipv4(A4, B4, "late")))
  pump(w)
  assert(#w.at_b == 0)
  advance(w, 6 * SECOND)
  assert(#w.at_b == 1 and kind_count(w, Noise.INITIATION, true) == 2)
end

local function test_keys_are_zeroed_after_three_reject_after_times()
  local w = wire()
  assert(w.a:send(ipv4(A4, B4, "1")))
  pump(w)
  advance(w, 541 * SECOND)
  assert(not w.a:peer(w.b_key.public.bytes)!.established)
  assert(not w.b:peer(w.a_key.public.bytes)!.established)
  assert(w.a:deadline() == nil and w.b:deadline() == nil)
end

local function test_a_keepalive_answers_data_after_keepalive_timeout()
  local w = wire()
  assert(w.a:send(ipv4(A4, B4, "1")))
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
  local w = wire({ keepalive = 25 })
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

local function test_a_cookie_reply_under_load_lets_the_next_initiation_through()
  local w = wire(nil, nil, 1)
  assert(w.a:send(ipv4(A4, B4, "busy")))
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
  assert(w.a:send(ipv4(A4, B4, "pq")))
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
    assert(w.a:send(ipv4(A4, B4, "1")))
    pump(w)
    -- The timer tries again until it gives up, past 90 seconds.
    advance(w, 100 * SECOND)
    assert(w.a:send(ipv4(A4, B4, "2")))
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
  assert(w.a:send(ipv4(A4, B4, "pq")))
  pump(w)
  assert(#w.at_b == 0 and w.b.counts.why == "an initiation of the other kind of handshake")
end

local function test_a_preshared_key_must_match()
  local w = wire({ psk = string.rep("k", 32) }, { psk = string.rep("k", 32) })
  assert(w.a:send(ipv4(A4, B4, "1")))
  pump(w)
  assert(#w.at_b == 1)
  local bad = wire({ psk = string.rep("k", 32) }, { psk = string.rep("j", 32) })
  assert(bad.a:send(ipv4(A4, B4, "1")))
  pump(bad)
  assert(#bad.at_b == 0 and bad.a.counts.why == "the response does not authenticate")
end

local function test_an_initiation_from_no_peer_and_a_replayed_one_are_dropped()
  local w = wire()
  assert(w.a:send(ipv4(A4, B4, "1")))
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

local function test_set_peer_refuses_what_it_cannot_use()
  local w = wire()
  local _, why = w.a:set_peer("short", {})
  assert(why ~= nil)
  local _, bad_prefix = w.a:set_peer(w.b_key.public.bytes, { allowed_ips = { "10.0.0.0/40" } })
  assert(bad_prefix ~= nil and bad_prefix.message == "wireguard: 10.0.0.0/40 is no IP prefix")
  local _, bad_psk = w.a:set_peer(w.b_key.public.bytes, { psk = "x" })
  assert(bad_psk ~= nil)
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
  assert(a:send(ipv4(A4, B4, "direct")))
  assert(#got == 1 and got[1] == ipv4(A4, B4, "direct"))
end

local function test_a_peer_may_send_from_any_of_its_own_prefixes_as_the_fork_checks()
  -- Tailscale's fork tests a packet's source against the prefixes the
  -- peer was given (Peer.SetAllowedIPs), not against which peer the
  -- table routes the address to, so an overlap passes for both peers.
  local w = wire(nil, { allowed_ips = { "100.64.0.0/24", "100.64.0.1/32" } })
  local c = Key.generate("x25519")
  -- C takes 100.64.0.1/32 from A, and holds the longer 100.64.0.7/32.
  assert(w.b:set_peer(c.public.bytes, { allowed_ips = { "100.64.0.7/32", "100.64.0.1/32" } }))
  assert(w.a:send(ipv4("\100\64\0\7", B4, "overlap")))
  pump(w)
  assert(#w.at_b == 1 and w.at_b[1]!.public == w.a_key.public.bytes)
  -- 100.64.0.1 now routes to C, which has no endpoint...
  assert(w.b:send(ipv4(B4, A4, "to c")))
  assert(#w.flight == 1 and w.flight[1]!.endpoint == nil)
  table.remove(w.flight, 1)
  -- ...yet A, configured with it, may still send from it.
  assert(w.a:send(ipv4(A4, B4, "still")))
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
  assert(w.a:send(ipv4(A4, B4, "1")))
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
  assert(w.a:send(ipv4(A4, B4, "1")))
  pump(w)
  assert(w.a:send(ipv4(A4, B4, "2")))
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
    assert(w.a:send(ipv4(A4, B4, tostring(i))))
  end
  pump(w)
  w.drop = nil
  advance(w, 6 * SECOND)
  assert(#w.at_b == 128)
  assert(w.at_b[1]!.packet == ipv4(A4, B4, "3") and w.at_b[128]!.packet == ipv4(A4, B4, "130"))
end

local function test_a_session_is_not_sent_under_past_reject_after_messages()
  local w = wire()
  assert(w.a:send(ipv4(A4, B4, "1")))
  pump(w)
  -- Past REKEY_TIMEOUT, so a new initiation is not held back.
  advance(w, 6 * SECOND)
  local initiations = kind_count(w, Noise.INITIATION, true)
  -- 2^64 - 2^13 - 1, unsigned: the counter no message is sealed at.
  w.a.peers[w.b_key.public.bytes]!.current!.send_nonce = -(1 << 13) - 1
  assert(w.a:send(ipv4(A4, B4, "2")))
  assert(#w.flight == 1 and Noise.kind(w.flight[1]!.data) == Noise.INITIATION)
  pump(w)
  assert(kind_count(w, Noise.INITIATION, true) == initiations + 1)
  assert(#w.at_b == 2 and w.at_b[2]!.packet == ipv4(A4, B4, "2"))
end

local function test_the_initiator_rekeys_on_receiving_late_in_a_session()
  local w = wire()
  assert(w.a:send(ipv4(A4, B4, "1")))
  pump(w)
  advance(w, 166 * SECOND)
  assert(kind_count(w, Noise.INITIATION, true) == 1)
  -- B, which answered, still sends under the session; A, past
  -- REJECT_AFTER_TIME - KEEPALIVE_TIMEOUT - REKEY_TIMEOUT, rekeys.
  assert(w.b:send(ipv4(B4, A4, "late")))
  pump(w)
  assert(#w.at_a == 1)
  assert(kind_count(w, Noise.INITIATION, true) == 2)
end

local function test_a_cookie_is_not_used_past_cookie_refresh_time()
  local w = wire(nil, nil, 1)
  assert(w.a:send(ipv4(A4, B4, "busy")))
  pump(w)
  advance(w, 6 * SECOND)
  assert(#w.at_b == 1)
  local zero = string.rep("\0", 16)
  local retried = w.sent[3]!.data
  assert(Noise.kind(retried) == Noise.INITIATION and retried:sub(-16) ~= zero)
  advance(w, 121 * SECOND)
  local before = #w.sent
  assert(w.a:send(ipv4(A4, B4, "rekey")))
  local last: string? = nil
  for i = before + 1, #w.sent do
    if w.sent[i]!.from_a and Noise.kind(w.sent[i]!.data) == Noise.INITIATION then
      last = w.sent[i]!.data
    end
  end
  assert(last ~= nil and last:sub(-16) == zero)
end

local function test_a_raising_callback_leaves_none_owed()
  local a_key, b_key = Key.generate("x25519"), Key.generate("x25519")
  local from_a: mut {string} = {}
  local from_b: mut {string} = {}
  local a = Wireguard.new({
    secret = a_key, deliver = function(_p: string) end,
    send = function(d: string)
      from_a[#from_a + 1] = d
      if #from_a == 2 then error("boom", 0) end
    end,
  })
  local b = Wireguard.new({
    secret = b_key, deliver = function(_p: string) end,
    send = function(d: string) from_b[#from_b + 1] = d end,
  })
  assert(a:set_peer(b_key.public.bytes, { allowed_ips = { "100.64.0.2/32" } }))
  assert(b:set_peer(a_key.public.bytes, { allowed_ips = { "100.64.0.1/32" } }))
  for i = 1, 3 do
    assert(a:send(ipv4(A4, B4, tostring(i))))
  end
  assert(#from_a == 1)
  b:receive(from_a[1]!, "a")
  -- The response sends the three packets held, in one call: the first
  -- send raises, the other two are made all the same, then it raises.
  local ok, err = pcall(a.receive, a, from_b[1]!, "b")
  assert(not ok and err == "boom")
  assert(#from_a == 4)
end
