--- A userspace WireGuard device, matching Tailscale's fork of wireguard-go. It holds an X25519 key and a table of
--- peers, each named by its public key. Between plaintext IP packets and encrypted datagrams, it runs the handshake
--- (Noise_IKpsk2 or Tailscale's hybrid), key rotation and timers.
---
--- It holds no socket. The caller moves datagrams:
---
--- - [`Device.receive`] takes a datagram from `endpoint`, the caller's name for its source (a UDP address, a relay).
--- - `send` in [`Wireguard.Options`] is called with each outgoing datagram, the target peer's public key, and the
---   peer's endpoint. The endpoint is where the last authenticated datagram from that peer came from, or the
---   configured endpoint if none has arrived (as WireGuard roams), or nil if neither exists. A caller that routes by
---   public key alone (as Tailscale's magicsock does) may ignore the endpoint. A cookie reply goes to the endpoint
---   the handshake came from, with no peer.
--- - [`Device.send`] takes a plaintext IP packet and routes it, by its destination, to the peer whose AllowedIPs hold
---   it.
--- - `deliver` in [`Wireguard.Options`] is called with each decrypted IP packet and its peer's public key. A packet
---   whose source address is outside that peer's configured prefixes is dropped first. As in Tailscale's fork
---   (`Peer.SetAllowedIPs`), this checks the peer's own list, not the peer the routing table selects for the address.
---   If two peers' prefixes overlap, either may send from the overlap, so do not give two peers the same addresses.
---
---     local device = Wireguard.new({
---       secret = key,
---       send = function(datagram, public, endpoint) udp_send(endpoint, datagram) end,
---       deliver = function(packet, public) stack:input(packet) end,
---     })
---     assert(device:set_peer(peer_public, { allowed_ips = { "100.64.0.2/32" }, endpoint = "192.0.2.7:41641" }))
---     Poll.run(function()
---       Poll.spawn(function() device:run() end) -- its timers
---       -- ... what reads datagrams, and calls device:receive ...
---     end)
---
--- Callbacks run after the device finishes its own work on a call, so `send` may pass a datagram straight to another
--- device's `receive`, and `deliver` may call back into this device. Time comes from the device's `clock`. A test can
--- advance its clock and call [`Device.tick`] to drive rekeys, keepalives and retransmissions.
---
--- If a callback raises, the device runs the remaining queued callbacks first, then raises from the call that
--- triggered it ([`Device.receive`], [`Device.send`], [`Device.set_peer`], [`Device.tick`], or [`Device.run`], which
--- then ends). If several callbacks raise, the first error is raised. If the device's own work raises, it still runs
--- any queued callbacks before raising that error, and it accepts later calls as before.
---
--- Peers must be configured. An unknown key's handshake never creates a peer. The device's own key cannot change;
--- make a new device instead.
--- @public

-- TODO: count the time the system slept in a session's age, as
-- wireguard-go takes the larger of its monotonic and wall-clock ages, so
-- a device that wakes does not send under keys its peer dropped; waits on
-- a clock in cosmic.clock that counts sleep (CLOCK_BOOTTIME).
-- TODO: rate-limit handshakes by source while under load, as
-- wireguard-go's ratelimiter does; waits on magicsock (phase 3), which
-- knows the source address an endpoint stands for.
-- TODO: the fork's hooks wgengine and magicsock use: peers made on
-- demand from an unknown key's initiation (PeerLookupFunc), a route
-- chosen by a function of the packet (PeerByIPPacketFunc), a callback on
-- each change of a peer's session state (SetSessionStateFunc), and the
-- endpoint told which key an initiation names and which peer a datagram
-- authenticated as (InitiationAwareEndpoint, PeerAwareEndpoint); waits
-- on magicsock and the facade (phase 3), which configure every peer
-- eagerly until they need them.

local Cipher = require("cosmic.cipher")
local Clock = require("cosmic.clock")
local Errors = require("cosmic.errors")
local Failure = require("cosmic.failure")
local Key = require("cosmic.key")
local Packet = require("cosmic.netstack.packet")
local Rand = require("cosmic.rand")
local AllowedIps = require("cosmic.wireguard.device.allowedips")
local Noise = require("cosmic.wireguard.device.noise")
local Replay = require("cosmic.wireguard.device.replay")
local Heap = require("internal.cosmic.heap")
local Ip = require("cosmic.net.ip")
local Tickers = require("internal.cosmic.ticker")

local SECOND <const> = 1000000000
--- The constants of the WireGuard paper, section 6.1, and wireguard-go.
local REKEY_AFTER_MESSAGES <const> = 1 << 60
--- 2^64 - 2^13 - 1, as an unsigned 64-bit integer.
local REJECT_AFTER_MESSAGES <const> = -(1 << 13) - 1
local REKEY_AFTER_TIME <const> = 120 * SECOND
local REKEY_TIMEOUT <const> = 5 * SECOND
local MAX_TIMER_HANDSHAKES <const> = 18
local JITTER_MAX_MS <const> = 334
local REJECT_AFTER_TIME <const> = 180 * SECOND
local KEEPALIVE_TIMEOUT <const> = 10 * SECOND
local COOKIE_REFRESH_TIME <const> = 120 * SECOND
local HANDSHAKE_INITIATION_RATE <const> = SECOND // 50
local UNDER_LOAD_AFTER_TIME <const> = SECOND
--- Packets a peer holds while it has no session, the oldest dropped
--- first (wireguard-go's QueueStagedSize).
local STAGED <const> = 128
--- Callback records a device keeps to fill again.
local MAX_SPARE <const> = 64
--- The largest plaintext a transport message carries.
local MAX_CONTENT <const> = 65535 - Noise.KEEPALIVE_SIZE - 8
local ZERO_TIMESTAMP <const> = string.rep("\0", 12)
local ZERO_KEY <const> = string.rep("\0", 32)

--- What [`Wireguard.new`] takes.
local record Options
  --- The device's own X25519 key.
  secret: Key.Secret
  --- Called with each datagram to send, the public key (32 bytes) of the
  --- peer it is for (nil for a cookie reply), and the endpoint to send it
  --- to (nil where the device knows none for the peer).
  send: function(datagram: string, public: string?, endpoint: string?)
  --- Called with each IP packet a peer sent, and the peer's public key.
  deliver: function(packet: string, public: string)
  --- Prefixes that no peer may send from or receive traffic for, unless that peer holds a longer prefix of its own.
  --- None by default. They keep parts of a wide prefix, such as an exit node's `0.0.0.0/0`, from its peer.
  closed?: {AllowedIps.Prefix}
  --- The tunnel's MTU, which padding stops at: 1280 by default, as a
  --- Tailscale interface's is.
  mtu?: integer
  --- The time, in nanoseconds of a monotonic clock:
  --- [`Clock.monotonic_ns`] by default. A test gives its own.
  clock?: function(): integer
  --- The time in nanoseconds since 1970, which handshakes carry:
  --- [`Clock.now_ns`] by default. It must not go back across the
  --- device's restarts, or peers refuse its handshakes as replays.
  wall_clock?: function(): integer
  --- Seed for indices and timer jitter, for reproducible tests. When nil (the default), indices (which travel in
  --- cleartext) come from entropy, as in wireguard-go, and jitter comes from a seed drawn from entropy. Ephemeral
  --- keys and cookies always come from entropy.
  seed?: integer
  --- Handshake messages per second above which the device is under load (128 by default). Under load, the device
  --- accepts a handshake only with a valid mac2, and sends a cookie reply for one without.
  under_load?: integer
end

--- What [`Device.set_peer`] takes. A field left out keeps the peer's
--- value, or for a new peer its default.
local record PeerConfig
  --- The prefixes (`100.64.0.2/32`, `fd7a:115c:a1e0::/48`, or a bare
  --- address) whose packets go to this peer, and from which it may send:
  --- none by default.
  allowed_ips?: {string}
  --- Where its datagrams go until an authenticated one comes from
  --- elsewhere: none by default.
  endpoint?: string
  --- Seconds between keepalives sent while nothing else is, to hold a
  --- NAT's mapping open; 0 (the default) for none. Turning it on sends a
  --- keepalive at once, which starts a handshake.
  keepalive_seconds?: integer
  --- A 32-byte preshared key mixed into the handshake; zeros (none) by
  --- default. Both sides must hold the same one.
  psk?: string
  --- Whether to use the hybrid post-quantum handshake (ML-KEM-768), as Tailscale does with a peer at capability
  --- version 152 or higher. Both sides must agree. False by default.
  hybrid?: boolean
end

--- What [`Device.peer`] returns for a peer.
local record Status
  --- The endpoint its datagrams go to, if any.
  endpoint?: string
  --- When its last handshake completed, in nanoseconds of the wall
  --- clock; nil before one has.
  last_handshake_ns?: integer
  --- Bytes of datagrams received from it.
  received_bytes: integer
  --- Bytes of datagrams sent to it.
  sent_bytes: integer
  --- Whether it has a session to send under now.
  established: boolean
  --- Whether the last session's handshake was hybrid, whether or not that session is still active. False if the peer
  --- has had no session.
  hybrid: boolean
end

--- What a device has done.
local record Counts
  --- Datagrams [`Device.receive`] took.
  mut received: integer
  --- Datagrams dropped: malformed, unauthenticated, replayed, or of a
  --- peer it does not know.
  mut dropped: integer
  --- Reason the last datagram was dropped.
  mut why: string
  --- IP packets [`Device.send`] took.
  mut sent: integer
  --- IP packets routed to no peer.
  mut unrouted: integer
end

--- One session's keys.
local record Keypair
  --- The key it seals under.
  send_key: string
  --- The key it opens under.
  receive_key: string
  --- The counter of the next message it seals.
  mut send_nonce: integer
  --- The counters it has opened.
  filter: Replay.Filter
  --- Whether this side began its handshake.
  initiator: boolean
  --- Whether its handshake was hybrid.
  hybrid: boolean
  --- When it was made, on the device's clock.
  created: integer
  --- The index this side chose, which the peer's messages name.
  local_index: integer
  --- The index the peer chose, which this side's messages name.
  remote_index: integer
end

local enum State
  "zeroed"
  "initiation_created"
  "initiation_consumed"
  "response_created"
  "response_consumed"
end

--- The timers of a peer, as wireguard-go's timers.go names them.
local enum Timer
  "retransmit_handshake"
  "send_keepalive"
  "new_handshake"
  "zero_key_material"
  "persistent_keepalive"
end

--- An entry of the device's heap of peers with timers.
local record Wake
  --- The peer's public key.
  public: string
  --- No later than the first of its timers is due.
  at: integer
end

--- The heap entries a device holds before it drops the stale ones.
local MIN_WAKES <const> = 64

--- Whether `a` comes before `b` in the heap.
local function sooner(a: Wake, b: Wake): boolean
  return a.at < b.at
end

--- A packet that waits for a session: `head`, then bytes `first` to
--- `last` of `rest`.
local record Staged
  --- Its first bytes, its IP header at least; "" in a keepalive.
  mut head: string
  --- What holds the rest.
  mut rest: string
  --- The first byte of `rest` in the packet.
  mut first: integer
  --- The last, less than `first` when there is none.
  mut last: integer
end

--- A peer, by its public key.
local record Peer
  --- Its public key, 32 bytes.
  public: string
  --- The shared secret between this side's static key and the peer's static key, or nil if the peer's key has low
  --- order.
  static_static?: string
  --- The preshared key, zeros for none.
  mut psk: string
  --- Whether its handshakes are hybrid.
  mut hybrid: boolean
  --- The mac1 key for handshake messages to the peer.
  mac1_key: string
  --- The key its cookie replies are sealed under.
  cookie_key: string
  --- The last cookie it sent, which mac2 is computed under.
  mut cookie?: string
  --- When the cookie came, on the device's clock.
  mut cookie_set?: integer
  --- The mac1 of the last handshake message sent to it, which its cookie reply is bound to.
  mut last_mac1?: string
  --- Its AllowedIPs.
  mut prefixes: {AllowedIps.Prefix}
  --- Where its datagrams go.
  mut endpoint?: string
  --- Seconds between persistent keepalives, 0 for none.
  mut keepalive_seconds: integer
  --- The handshake under way.
  mut state: State
  --- The state of the handshake under way, if any.
  mut handshake?: Noise.Handshake
  --- The index this side chose for the handshake under way.
  mut local_index?: integer
  --- The newest TAI64N time of an initiation accepted from the peer.
  mut last_timestamp: string
  --- When the device last accepted an initiation from the peer, on the device's clock.
  mut last_initiation?: integer
  --- When the device last sent a handshake message to the peer.
  mut last_sent_handshake?: integer
  --- Its sessions.
  mut current?: Keypair
  --- The current session when [`Device.restarted`] ran. The peer may not still hold this session, so the device sends
  --- nothing under it until the peer sends under it.
  mut doubted?: Keypair
  --- The session before the current one, still used to open incoming messages.
  mut previous?: Keypair
  --- The session this side answered and has not yet heard under.
  mut next?: Keypair
  --- Packets waiting for a session.
  mut staged: mut {Staged}
  --- When each timer is due, on the device's clock.
  mut timers: mut {Timer: integer}
  --- The peer's active entry in the device's heap, if any. Any other entry for this peer in the heap is stale.
  mut wake?: Wake
  --- Initiation retries sent since the last non-retry initiation.
  mut attempts: integer
  --- Whether data came while a keepalive was due.
  mut need_another_keepalive: boolean
  --- Whether the device began a handshake as the session neared REJECT_AFTER_TIME.
  mut sent_last_minute_handshake: boolean
  --- Extra wait beyond REKEY_TIMEOUT before the next initiation to this peer, set when the last initiation crossed
  --- one from the peer.
  mut held_ns: integer
  --- When its last handshake completed, on the wall clock.
  mut last_handshake_ns?: integer
  --- Bytes of datagrams received from it.
  mut received: integer
  --- Bytes of datagrams sent to it.
  mut sent: integer
end

--- What an index this device chose stands for: a peer's handshake, or
--- one of its sessions.
local record Entry
  --- The peer.
  peer: Peer
  --- The session, or nil for the handshake under way.
  keypair?: Keypair
end

--- A callback the device owes, made once its own work is done.
local record Out
  --- Whether it delivers a packet rather than sends a datagram.
  mut deliver: boolean
  --- The packet or datagram.
  mut data: string
  --- The peer's public key, nil for a cookie reply.
  mut public?: string
  --- Where a datagram goes.
  mut endpoint?: string
end

--- The newest initiation time of a removed peer, kept for
--- REJECT_AFTER_TIME * 3 after it was removed.
local record Forgotten
  --- The TAI64N time.
  timestamp: string
  --- When the peer was removed, on the device's clock.
  removed: integer
end

--- A peer's due timer.
local record Due
  peer: Peer
  timer: Timer
end

--- Returns when the earliest timer of `peer` is due, or nil if none is set.
local function first_due(peer: Peer): integer?
  local best: integer? = nil
  for _, at in pairs(peer.timers) do
    if best == nil or at < best then best = at end
  end
  return best
end

--- Returns `err` as text with its stack trace, which is lost once `xpcall` returns. Text that already contains a
--- stack trace is returned unchanged.
local function traced(err: any): string
  local text = tostring(err)
  return if text:find("\nstack traceback:", 1, true) ~= nil then text else Errors.trace(text, 2) end
end

--- A WireGuard device, from [`Wireguard.new`].
local class Device
  --- What it has done: see [`Wireguard.Counts`].
  counts: Counts
  --- Internal: its key.
  secret: Key.Secret
  --- Internal: its public key's bytes.
  public: string
  --- Internal: the mac1 key for messages to this device.
  mac1_key: string
  --- Internal: the key its cookie replies are sealed under.
  cookie_key: string
  --- Internal: the secret its cookies are made under.
  mut cookie_secret?: string
  --- Internal: when `cookie_secret` was drawn.
  mut cookie_secret_set?: integer
  --- Internal: the configuration.
  mtu: integer
  --- Internal: the monotonic clock.
  clock: function(): integer
  --- Internal: the wall clock.
  wall_clock: function(): integer
  --- Internal: the `send` callback.
  send_out: function(datagram: string, public: string?, endpoint: string?)
  --- Internal: the `deliver` callback.
  deliver_out: function(packet: string, public: string)
  --- Internal: draws jitter, and indices when `index_draw` is nil.
  draw: Rand.Source
  --- Internal: draws an index from entropy, or nil when a seed was given.
  index_draw?: function(): integer
  --- Internal: handshakes per second that put the device under load.
  load_limit: integer
  --- Internal: its peers, by public key.
  peers: mut {string: Peer}
  --- Internal: the routes to its peers.
  allowed: AllowedIps.Table
  --- Internal: heap of wake entries ordered by due time, holding one entry per peer with a timer set plus stale
  --- entries from earlier timers.
  mut wakes: mut {integer: Wake}
  --- Internal: how many entries `wakes` holds.
  mut wakes_size: integer
  --- Internal: how many entries `wakes` may hold before stale ones are dropped.
  mut wakes_limit: integer
  --- Internal: the packet passed to [`send`], reused on each call.
  sending: Staged
  --- Internal: what each index it chose stands for.
  indices: mut {integer: Entry}
  --- Internal: when the current second of counting handshakes began.
  mut load_start: integer
  --- Internal: handshakes received since `load_start`.
  mut load_count: integer
  --- Internal: time until which the device is under load.
  mut load_until: integer
  --- Internal: callbacks owed, in order, from `out_first` to
  --- `out_last`.
  out: mut {integer: Out}
  --- Internal: up to [`MAX_SPARE`] entries taken off `out`, for [`owe`]
  --- to fill again.
  spare: mut {Out}
  --- Internal: index of the first pending callback in `out`.
  mut out_first: integer
  --- Internal: index of the last callback in `out`.
  mut out_last: integer
  --- Internal: nesting depth of device calls.
  mut depth: integer
  --- Internal: whether it is making the callbacks owed.
  mut flushing: boolean
  --- Internal: the timer loop [`run`] runs, which a newly armed timer wakes.
  ticker: Tickers.Ticker
  --- Internal: whether [`close`] has run.
  mut closed: boolean
  --- Internal: the newest initiation time accepted from each removed peer, by public key, so re-adding the peer with
  --- [`set_peer`] does not accept an earlier initiation.
  forgotten: mut {string: Forgotten}
  --- Internal: when expired entries were last pruned from `forgotten`.
  mut forgotten_pruned: integer

  --- Internal: marks the start of a device call.
  function enter(self)
    self.depth = self.depth + 1
  end

  --- Internal: owes a callback, as [`Out`] says.
  function owe(self, deliver: boolean, data: string, public?: string, endpoint?: string)
    local last = self.out_last + 1
    self.out_last = last
    local o = table.remove(self.spare)
    if o == nil then
      o = { deliver = deliver, data = data, public = public, endpoint = endpoint }
    else
      o.deliver, o.data, o.public, o.endpoint = deliver, data, public, endpoint
    end
    self.out[last] = o
  end

  --- Internal: marks the end of a device call and, at the outermost call, runs the owed callbacks. A callback that
  --- raises does not stop the rest. The first error is raised after all callbacks run, so no callback waits for an
  --- unrelated later call.
  function leave(self)
    self.depth = self.depth - 1
    if self.depth > 0 or self.flushing then return end
    self.flushing = true
    local raise: (function())? = nil
    while self.out_first <= self.out_last do
      local at = self.out_first
      local o = self.out[at]!
      local deliver, data, public, endpoint = o.deliver, o.data, o.public, o.endpoint
      self.out[at] = nil
      self.out_first = at + 1
      if #self.spare < MAX_SPARE then
        -- Release the packet reference instead of holding it until the entry is reused.
        o.data = ""
        self.spare[#self.spare + 1] = o
      end
      local ok, err: boolean, string?
      if deliver then
        ok, err = xpcall(self.deliver_out, traced, data, public!)
      else
        ok, err = xpcall(self.send_out, traced, data, public, endpoint)
      end
      if not ok and raise == nil then raise = function() error(err, 0) end end
    end
    self.flushing = false
    if raise ~= nil then raise() end
  end

  --- Internal: finishes a call started with [`enter`] whose body ran under `xpcall` with [`traced`]. Given what
  --- `xpcall` returned, it runs the owed callbacks and then raises the body's error, if any. Even if the body raised,
  --- the call still leaves so later calls run their callbacks.
  function settle(self, ok: boolean, err: any)
    if ok then
      self:leave()
      return
    end
    -- The body's error is the one raised; a callback's is dropped.
    local _, _ = pcall(self.leave, self)
    error(err, 0)
  end

  --- Internal: owes a datagram to `peer`.
  function emit(self, peer: Peer, datagram: string)
    peer.sent = peer.sent + #datagram
    self:owe(false, datagram, peer.public, peer.endpoint)
  end

  --- Internal: sets `timer` of `peer` due at `at`, waking [`run`] if it plans to wait longer. Clearing or postponing
  --- a timer leaves the peer's entry in `wakes` for [`earliest`] to fix, so per-packet timer updates do not touch the
  --- heap.
  function arm(self, peer: Peer, timer: Timer, at: integer)
    peer.timers[timer] = at
    local wake = peer.wake
    if wake == nil or at < wake.at then
      self:wake_at(peer, at)
      self.ticker:armed(at)
    end
  end

  --- Internal: pushes `peer` into `wakes` at `at`, making its earlier entry stale. Stale entries are pruned once they
  --- make up most of a large heap. Otherwise one stays for each time a peer's first timer is cleared and set.
  function wake_at(self, peer: Peer, at: integer)
    if self.wakes_size >= self.wakes_limit then
      local all, size = self.wakes, 0
      local kept: mut {integer: Wake} = {}
      for i = 1, self.wakes_size do
        local wake = all[i]!
        local owner = self.peers[wake.public]
        if owner ~= nil and owner ~= peer and owner.wake == wake then
          size = size + 1
          kept[size] = wake
        end
      end
      Heap.make(kept, size, sooner)
      self.wakes, self.wakes_size, self.wakes_limit = kept, size, math.max(MIN_WAKES, 2 * size)
    end
    local wake: Wake = { public = peer.public, at = at }
    peer.wake = wake
    self.wakes_size = self.wakes_size + 1
    Heap.push(self.wakes, self.wakes_size, wake, sooner)
  end

  --- Internal: returns the peer with the earliest timer and its due time if not past `limit`, or nil if none is due.
  --- Drops stale entries above it and corrects entries that are too early.
  function earliest(self, limit: integer): (Peer, integer) | (nil)
    while self.wakes_size > 0 do
      local top = self.wakes[1]!
      if top.at > limit then return nil end
      local peer = self.peers[top.public]
      local live = peer ~= nil and peer.wake == top
      local at = if live then first_due(peer!) else nil end
      if live and at == top.at then return peer!, top.at end
      local _ = Heap.pop(self.wakes, self.wakes_size, sooner)
      self.wakes_size = self.wakes_size - 1
      if live then
        peer!.wake = nil
        if at ~= nil then self:wake_at(peer!, at) end
      end
    end
    return nil
  end

  --- Internal: reserves an unused index for `entry` and returns it.
  function new_index(self, entry: Entry): integer
    local index_draw = self.index_draw
    while true do
      local index = if index_draw ~= nil then index_draw() else self.draw:int(0, 0xffffffff) end
      if self.indices[index] == nil then
        self.indices[index] = entry
        return index
      end
    end
  end

  --- Internal: up to 333 ms of jitter.
  function jitter(self): integer
    return self.draw:int(0, JITTER_MAX_MS - 1) * 1000000
  end

  --- Internal: forgets `keypair`'s index.
  function drop_keypair(self, keypair?: Keypair)
    if keypair == nil then return end
    local entry = self.indices[keypair.local_index]
    if entry ~= nil and entry.keypair == keypair then self.indices[keypair.local_index] = nil end
  end

  --- Internal: forgets the index of `peer`'s handshake under way.
  function drop_handshake_index(self, peer: Peer)
    local index = peer.local_index
    if index == nil then return end
    local entry = self.indices[index]
    if entry ~= nil and entry.keypair == nil then self.indices[index] = nil end
    peer.local_index = nil
  end

  -- The timer events of wireguard-go's timers.go.

  --- Internal: after an authenticated data packet is sent.
  function data_sent(self, peer: Peer)
    if peer.timers["new_handshake"] == nil then
      self:arm(peer, "new_handshake", self.clock() + KEEPALIVE_TIMEOUT + REKEY_TIMEOUT + self:jitter())
    end
  end

  --- Internal: after an authenticated data packet is received.
  function data_received(self, peer: Peer)
    if peer.timers["send_keepalive"] == nil then
      self:arm(peer, "send_keepalive", self.clock() + KEEPALIVE_TIMEOUT)
    else
      peer.need_another_keepalive = true
    end
  end

  --- Internal: after any authenticated packet is sent.
  function any_sent(self, peer: Peer)
    peer.timers["send_keepalive"] = nil
  end

  --- Internal: after any authenticated packet is received.
  function any_received(self, peer: Peer)
    peer.timers["new_handshake"] = nil
  end

  --- Internal: after a handshake initiation is sent.
  function handshake_initiated(self, peer: Peer)
    self:arm(peer, "retransmit_handshake", self.clock() + REKEY_TIMEOUT + self:jitter())
  end

  --- Internal: after a handshake completes, by a response or by the
  --- first data under a session this side answered.
  function handshake_complete(self, peer: Peer)
    peer.timers["retransmit_handshake"] = nil
    peer.attempts = 0
    peer.sent_last_minute_handshake = false
    peer.held_ns = 0
    peer.last_handshake_ns = self.wall_clock()
  end

  --- Internal: after a session's keys are derived.
  function session_derived(self, peer: Peer)
    self:arm(peer, "zero_key_material", self.clock() + REJECT_AFTER_TIME * 3)
  end

  --- Internal: before an authenticated packet is sent, or after one is
  --- received.
  function traversal(self, peer: Peer)
    if peer.keepalive_seconds > 0 then
      self:arm(peer, "persistent_keepalive", self.clock() + peer.keepalive_seconds * SECOND)
    end
  end

  --- Internal: the cookie mac2 is computed with, while fresh.
  function fresh_cookie(self, peer: Peer): string?
    local set = peer.cookie_set
    if set == nil or self.clock() - set > COOKIE_REFRESH_TIME then return nil end
    return peer.cookie
  end

  --- Internal: schedules the next handshake retry with `peer` after the last message sent (this side's answer).
  function retry_after_answer(self, peer: Peer)
    self:arm(peer, "retransmit_handshake",
      peer.last_sent_handshake! + REKEY_TIMEOUT + self:jitter() + peer.held_ns)
  end

  --- Internal: sends a handshake initiation to `peer`, at most once per REKEY_TIMEOUT plus `held_ns`. When both sides
  --- send continuously, each packet comes here, and without `held_ns` their initiations would keep crossing. A hybrid
  --- initiation sets the retry bit if `retry` is true, or (as in wireguard-go) if a handshake went out within
  --- REKEY_AFTER_TIME. In that case it may race the retry timer, and the retry bit causes the socket to send it over
  --- DERP too.
  function send_initiation(self, peer: Peer, retry: boolean)
    if not retry then peer.attempts = 0 end
    local now = self.clock()
    local last = peer.last_sent_handshake
    if last ~= nil and now - last < REKEY_TIMEOUT + peer.held_ns then
      -- The last handshake message may be this side's unconfirmed answer. Without a scheduled retry (as in
      -- wireguard-go), staged packets would wait until another packet is sent.
      if retry or (#peer.staged > 0 and peer.timers["retransmit_handshake"] == nil) then
        self:retry_after_answer(peer)
      end
      return
    end
    if retry then peer.attempts = peer.attempts + 1 end
    peer.held_ns = 0
    local marked = retry or (last ~= nil and now - last < REKEY_AFTER_TIME)
    peer.last_sent_handshake = now
    local static_static = peer.static_static
    if static_static == nil then return end
    self:drop_handshake_index(peer)
    local index = self:new_index({ peer = peer })
    -- Held at once, so that a raise below leaves the index for
    -- drop_handshake_index to free.
    peer.local_index = index
    local kem: Key.Secret? = nil
    if peer.hybrid then kem = Key.generate("ml-kem-768") end
    local message, state = Noise.initiation({
      static = self.secret, remote_static = peer.public, static_static = static_static,
      ephemeral = Key.generate("x25519"), index = index, timestamp = Noise.tai64n(self.wall_clock()),
      kem = kem, retry = marked,
    })
    if message == nil then
      self:drop_handshake_index(peer)
      return
    end
    peer.handshake = state
    peer.state = "initiation_created"
    local sealed, mac1 = Noise.add_macs(message, peer.mac1_key, self:fresh_cookie(peer))
    peer.last_mac1 = mac1
    self:traversal(peer)
    self:any_sent(peer)
    self:emit(peer, sealed)
    self:handshake_initiated(peer)
  end

  --- Internal: answers the initiation from `peer`. `crossed` is true when this side already had an initiation under
  --- way. This side now drops the response to its own initiation, as the peer does with the response to its own.
  function send_response(self, peer: Peer, crossed: boolean)
    peer.last_sent_handshake = self.clock()
    local state = peer.handshake
    if peer.state ~= "initiation_consumed" or state == nil then return end
    self:drop_handshake_index(peer)
    local index = self:new_index({ peer = peer })
    peer.local_index = index
    local message = Noise.response(state, { ephemeral = Key.generate("x25519"), index = index, psk = peer.psk })
    if message == nil then
      self:drop_handshake_index(peer)
      return
    end
    peer.state = "response_created"
    local sealed, mac1 = Noise.add_macs(message, peer.mac1_key, self:fresh_cookie(peer))
    peer.last_mac1 = mac1
    self:begin_session(peer)
    self:session_derived(peer)
    self:traversal(peer)
    self:any_sent(peer)
    self:emit(peer, sealed)
    peer.held_ns = 0
    if crossed then
      -- One side waits two seconds more, and the other waits none or four. That gap keeps the next handshakes from
      -- crossing on a path with a round-trip time under two seconds, except for jitter. Choosing none or four at
      -- random handles a peer that never waits more, such as another implementation. Eventually this side does.
      peer.held_ns = if self.public < peer.public then 2 * SECOND else self.draw:int(0, 1) * 4 * SECOND end
    end
    if peer.timers["retransmit_handshake"] ~= nil then self:retry_after_answer(peer) end
  end

  --- Internal: makes a session of `peer`'s finished handshake and
  --- rotates its sessions.
  function begin_session(self, peer: Peer)
    local state = peer.handshake
    local index = peer.local_index
    if state == nil or index == nil then return end
    local initiator = peer.state == "response_consumed"
    if not initiator and peer.state ~= "response_created" then return end
    local first, second = Noise.keys(state)
    local keypair: Keypair = {
      send_key = if initiator then first else second end, receive_key = if initiator then second else first end,
      send_nonce = 0, filter = Replay.new(), initiator = initiator, hybrid = state.hybrid, created = self.clock(), local_index = index,
      remote_index = state.remote_index!,
    }
    peer.handshake = nil
    peer.state = "zeroed"
    peer.local_index = nil
    self.indices[index] = { peer = peer, keypair = keypair }
    local previous, pending, current = peer.previous, peer.next, peer.current
    if initiator then
      if pending ~= nil then
        peer.next = nil
        peer.previous = pending
        self:drop_keypair(current)
      else
        peer.previous = current
      end
      self:drop_keypair(previous)
      peer.current = keypair
    else
      peer.next = keypair
      self:drop_keypair(pending)
      peer.previous = nil
      self:drop_keypair(previous)
    end
  end

  --- Internal: promotes `keypair` to `peer`'s current session if it is the unconfirmed session this side answered.
  --- Returns true if promoted.
  function received_with(self, peer: Peer, keypair: Keypair): boolean
    if peer.next ~= keypair then return false end
    local old = peer.previous
    peer.previous = peer.current
    self:drop_keypair(old)
    peer.current = keypair
    peer.next = nil
    return true
  end

  --- Internal: returns `peer`'s current session if it is fit to send under, or nil.
  function sendable(self, peer: Peer): Keypair?
    local keypair = peer.current
    if keypair == nil or keypair == peer.doubted or not math.ult(keypair.send_nonce, REJECT_AFTER_MESSAGES) or
        self.clock() - keypair.created >= REJECT_AFTER_TIME then
      return nil
    end
    return keypair
  end

  --- Internal: seals the packet made of `head` followed by bytes `first` to `last` of `rest` under `keypair`, and
  --- owes it to `peer`. Returns the packet length in bytes.
  function seal(self, peer: Peer, keypair: Keypair, head: string, rest: string, first: integer,
                last: integer): integer
    local nonce = keypair.send_nonce
    keypair.send_nonce = nonce + 1
    local length = #head + last - first + 1
    self:emit(peer, Noise.transport(keypair.send_key, keypair.remote_index, nonce, head, rest, first, last,
      Noise.padding(length, self.mtu)))
    return length
  end

  --- Internal: updates timers after sealing messages for `peer` (`data` is true if at least one was a data packet)
  --- and starts a handshake if the session needs rekeying.
  function sealed(self, peer: Peer, data: boolean)
    self:traversal(peer)
    self:any_sent(peer)
    if data then self:data_sent(peer) end
    self:keep_fresh_sending(peer)
  end

  --- Internal: sends `peer`'s staged packets under its current session, or begins a handshake if no session is fit to
  --- send under.
  function send_staged(self, peer: Peer)
    local staged = peer.staged
    if #staged == 0 then return end
    local keypair = self:sendable(peer)
    if keypair == nil then
      self:send_initiation(peer, false)
      return
    end
    local left: mut {Staged} = {}
    peer.staged = left
    local data = false
    for _, p in ipairs(staged) do
      if not math.ult(keypair.send_nonce, REJECT_AFTER_MESSAGES) then
        -- The session has no messages left, so the remaining packets wait for the next session.
        left[#left + 1] = p
      elseif self:seal(peer, keypair, p.head, p.rest, p.first, p.last) > 0 then
        data = true
      end
    end
    self:sealed(peer, data)
  end

  --- Internal: begins a handshake if the current session is old or has sent many messages.
  function keep_fresh_sending(self, peer: Peer)
    local keypair = peer.current
    if keypair == nil then return end
    if math.ult(REKEY_AFTER_MESSAGES, keypair.send_nonce) or
        (keypair.initiator and self.clock() - keypair.created > REKEY_AFTER_TIME) then
      self:send_initiation(peer, false)
    end
  end

  --- Internal: as the initiator, begins a handshake once a session is
  --- close to being refused.
  function keep_fresh_receiving(self, peer: Peer)
    if peer.sent_last_minute_handshake then return end
    local keypair = peer.current
    if keypair ~= nil and keypair.initiator and
        self.clock() - keypair.created > REJECT_AFTER_TIME - KEEPALIVE_TIMEOUT - REKEY_TIMEOUT then
      peer.sent_last_minute_handshake = true
      self:send_initiation(peer, false)
    end
  end

  --- Internal: queues the packet made of `head` followed by bytes `first` to `last` of `rest` for `peer`, dropping
  --- the oldest when full. If the range is under half of `rest`, it is copied out so a waiting packet does not retain
  --- all of `rest`.
  function stage(self, peer: Peer, head: string, rest: string, first: integer, last: integer)
    local staged = peer.staged
    if #staged >= STAGED then table.remove(staged, 1) end
    local length = last - first + 1
    if length < #rest // 2 then rest, first, last = rest:sub(first, last), 1, length end
    staged[#staged + 1] = { head = head, rest = rest, first = first, last = last }
  end

  --- Internal: sends a keepalive, unless packets wait to go anyway.
  function send_keepalive(self, peer: Peer)
    if #peer.staged == 0 then self:stage(peer, "", "", 1, 0) end
    self:send_staged(peer)
  end

  --- Internal: forgets every session, handshake and staged packet of `peer`.
  function zero(self, peer: Peer)
    self:drop_keypair(peer.previous)
    self:drop_keypair(peer.current)
    self:drop_keypair(peer.next)
    peer.previous, peer.current, peer.next, peer.doubted = nil, nil, nil, nil
    self:drop_handshake_index(peer)
    peer.handshake = nil
    peer.state = "zeroed"
    peer.staged = {}
  end

  --- Internal: runs `timer` of `peer`, now due.
  function expire(self, peer: Peer, timer: Timer)
    if timer == "retransmit_handshake" then
      if peer.attempts > MAX_TIMER_HANDSHAKES then
        peer.timers["send_keepalive"] = nil
        peer.staged = {}
        if peer.timers["zero_key_material"] == nil then
          self:arm(peer, "zero_key_material", self.clock() + REJECT_AFTER_TIME * 3)
        end
      else
        self:send_initiation(peer, true)
      end
    elseif timer == "send_keepalive" then
      self:send_keepalive(peer)
      if peer.need_another_keepalive then
        peer.need_another_keepalive = false
        self:arm(peer, "send_keepalive", self.clock() + KEEPALIVE_TIMEOUT)
      end
    elseif timer == "new_handshake" then
      self:send_initiation(peer, false)
    elseif timer == "zero_key_material" then
      self:zero(peer)
    elseif peer.keepalive_seconds > 0 then
      -- The next is due even if sending this one raises.
      self:traversal(peer)
      self:send_keepalive(peer)
    end
  end

  --- Internal: returns whether the device is under load, counting a handshake message arriving now.
  function loaded(self): boolean
    local now = self.clock()
    if now - self.load_start >= SECOND then
      self.load_start = now
      self.load_count = 0
    end
    self.load_count = self.load_count + 1
    if self.load_count >= self.load_limit then self.load_until = now + UNDER_LOAD_AFTER_TIME end
    return now < self.load_until
  end

  --- Internal: returns whether `message` from `endpoint` carries a valid mac2 under load. If not, queues a cookie
  --- reply.
  function cookie_checked(self, message: string, endpoint: string): boolean
    local now = self.clock()
    local secret = self.cookie_secret
    local set = self.cookie_secret_set
    if secret ~= nil and set ~= nil and now - set <= COOKIE_REFRESH_TIME and
        Noise.check_mac2(message, Noise.cookie(secret, endpoint)) then
      return true
    end
    if secret == nil or set == nil or now - set > COOKIE_REFRESH_TIME then
      secret = assert(Rand.entropy(32))
      self.cookie_secret, self.cookie_secret_set = secret, now
    end
    local reply = Noise.cookie_reply(message, (string.unpack("<I4", message, 5)), self.cookie_key,
      Noise.cookie(secret, endpoint), assert(Rand.entropy(Cipher.extended_nonce_length)))
    self:owe(false, reply, nil, endpoint)
    return false
  end

  --- Internal: takes a handshake initiation. Returns "" if accepted, or the reason it was rejected.
  function take_initiation(self, message: string, endpoint: string): string
    if #message ~= Noise.INITIATION_SIZE and #message ~= Noise.HYBRID_INITIATION_SIZE then
      return "an initiation of the wrong size"
    end
    if not Noise.check_mac1(message, self.mac1_key) then return "a bad mac1" end
    if self:loaded() and not self:cookie_checked(message, endpoint) then
      return "under load: sent a cookie"
    end
    local state, why = Noise.read_initiation(self.secret, message)
    if state == nil then return why end
    local peer = self.peers[state.remote_static!]
    if peer == nil then return "an initiation from an unknown peer" end
    if peer.hybrid ~= state.hybrid then return "an initiation of the other kind of handshake" end
    local static_static = peer.static_static
    if static_static == nil then return "a peer of low order" end
    local timestamp, bad = Noise.finish_initiation(state, message, static_static)
    if timestamp == nil then return bad end
    local now = self.clock()
    local seconds, nanos = string.unpack(">I8I4", timestamp)
    local last_seconds, last_nanos = string.unpack(">I8I4", peer.last_timestamp)
    if not (math.ult(last_seconds, seconds) or (seconds == last_seconds and math.ult(last_nanos, nanos))) then
      return "a replayed initiation"
    end
    local last = peer.last_initiation
    if last ~= nil and now - last <= HANDSHAKE_INITIATION_RATE then return "an initiation flood" end
    local crossed = peer.state == "initiation_created"
    peer.handshake = state
    peer.last_timestamp = timestamp
    peer.last_initiation = now
    peer.state = "initiation_consumed"
    peer.endpoint = endpoint
    peer.received = peer.received + #message
    self:traversal(peer)
    self:any_received(peer)
    self:send_response(peer, crossed)
    return ""
  end

  --- Internal: takes a handshake response.
  function take_response(self, message: string, endpoint: string): string
    if #message ~= Noise.RESPONSE_SIZE and #message ~= Noise.HYBRID_RESPONSE_SIZE then
      return "a response of the wrong size"
    end
    if not Noise.check_mac1(message, self.mac1_key) then return "a bad mac1" end
    if self:loaded() and not self:cookie_checked(message, endpoint) then
      return "under load: sent a cookie"
    end
    local index = Noise.receiver(message)
    local entry = if index ~= nil then self.indices[index] else nil end
    if entry == nil or entry.keypair ~= nil then return "a response to no handshake" end
    local peer = entry.peer
    local state = peer.handshake
    if state == nil or peer.state ~= "initiation_created" or peer.local_index ~= index then
      return "a response to no handshake"
    end
    local ok, why = Noise.read_response(state, self.secret, message, peer.psk)
    if ok == nil then return why end
    peer.state = "response_consumed"
    peer.endpoint = endpoint
    peer.received = peer.received + #message
    self:traversal(peer)
    self:any_received(peer)
    self:begin_session(peer)
    self:session_derived(peer)
    self:handshake_complete(peer)
    self:send_keepalive(peer)
    return ""
  end

  --- Internal: takes a cookie reply.
  function take_cookie(self, message: string): string
    if #message ~= Noise.COOKIE_REPLY_SIZE then return "a cookie reply of the wrong size" end
    local index = Noise.receiver(message)
    local entry = if index ~= nil then self.indices[index] else nil end
    if entry == nil then return "a cookie reply to nothing" end
    local peer = entry.peer
    local last_mac1 = peer.last_mac1
    if last_mac1 == nil then return "a cookie reply to nothing sent" end
    local cookie = Noise.open_cookie(message, peer.cookie_key, last_mac1)
    if cookie == nil then return "a cookie reply that does not open" end
    peer.cookie = cookie
    peer.cookie_set = self.clock()
    return ""
  end

  --- Internal: returns the IP packet `packet` from `peer`, trimmed to its own length. Returns nil if `packet` is
  --- incomplete or its source address is not in the peer's AllowedIPs.
  function from_peer(self, peer: Peer, packet: string): string?
    local source, _, length = Packet.addresses(packet)
    if source == nil or length > #packet then return nil end
    for _, prefix in ipairs(peer.prefixes) do
      if Ip.contains(prefix, source) then
        -- Cut only when padding follows, because a cut copies.
        return if length < #packet then packet:sub(1, length) else packet end
      end
    end
    return nil
  end

  --- Internal: takes a transport message.
  function take_transport(self, message: string, endpoint: string): string
    if #message < Noise.KEEPALIVE_SIZE then return "a transport message too short" end
    local index = Noise.receiver(message)
    local entry = if index ~= nil then self.indices[index] else nil end
    if entry == nil then return "a transport message to no session" end
    local keypair = entry.keypair
    if keypair == nil then return "a transport message to no session" end
    local now = self.clock()
    if now - keypair.created > REJECT_AFTER_TIME then
      return "a transport message to an expired session"
    end
    local plain, counter = Noise.open_transport(keypair.receive_key, message)
    if plain == nil then return "a transport message that does not open" end
    if not keypair.filter:check(counter!, REJECT_AFTER_MESSAGES) then
      return "a replayed transport message"
    end
    local peer = entry.peer
    peer.endpoint = endpoint
    if peer.doubted == keypair then
      peer.doubted = nil
      self:send_staged(peer)
    end
    if self:received_with(peer, keypair) then
      self:handshake_complete(peer)
      self:send_staged(peer)
    end
    peer.received = peer.received + #message
    local why = ""
    local data = false
    if #plain > 0 then
      data = true
      local packet = self:from_peer(peer, plain)
      if packet == nil then
        why = "a packet from outside its peer's AllowedIPs, or malformed"
      else
        self:owe(true, packet, peer.public)
      end
    end
    self:keep_fresh_receiving(peer)
    self:traversal(peer)
    self:any_received(peer)
    if data then self:data_received(peer) end
    return why
  end

  --- Processes `datagram` received from `endpoint`, which is the caller's name for the sender and where a cookie
  --- reply goes. Drops any datagram that is malformed, fails authentication, is replayed or matches no peer, and
  --- counts it in `counts`.
  function receive(self, datagram: string, endpoint: string)
    if self.closed then return end
    self.counts.received = self.counts.received + 1
    self:enter()
    local ok, err = xpcall(self.take, traced, self, datagram, endpoint)
    self:settle(ok, err)
  end

  --- Internal: the body of [`receive`].
  function take(self, datagram: string, endpoint: string)
    local why: string
    local kind = Noise.kind(datagram)
    if kind == Noise.TRANSPORT then
      why = self:take_transport(datagram, endpoint)
    elseif kind == Noise.INITIATION then
      why = self:take_initiation(datagram, endpoint)
    elseif kind == Noise.RESPONSE then
      why = self:take_response(datagram, endpoint)
    elseif kind == Noise.COOKIE_REPLY then
      why = self:take_cookie(datagram)
    else
      why = "not a WireGuard message"
    end
    if why ~= "" then
      self.counts.dropped = self.counts.dropped + 1
      self.counts.why = why
    end
  end

  --- Sends `packet`, a whole IP packet, to the peer whose AllowedIPs hold its destination. Sends at once under an
  --- existing session, or starts a handshake and sends once it completes. If `rest` is given, `packet` holds at least
  --- the IP header, followed by bytes `first` to `last` of `rest` (all of `rest` when nil), sealed without joining
  --- them. Returns false if no peer's prefixes hold the destination, or if the packet is not an IP packet or is too
  --- long.
  function send(self, packet: string, rest?: string, first?: integer, last?: integer): boolean
    if self.closed then return false end
    self.counts.sent = self.counts.sent + 1
    local more = rest or ""
    local from, to = first or 1, last or #more
    local _, destination = Packet.addresses(packet)
    local public = if destination ~= nil and #packet + to - from + 1 <= MAX_CONTENT then self.allowed:lookup(destination) else nil end
    local peer = if public ~= nil then self.peers[public] else nil end
    if peer == nil then
      self.counts.unrouted = self.counts.unrouted + 1
      return false
    end
    local p = self.sending
    p.head, p.rest, p.first, p.last = packet, more, from, to
    self:enter()
    local ok, err = xpcall(self.send_packet, traced, self, peer, p)
    p.head, p.rest = "", ""
    self:settle(ok, err)
    return true
  end

  --- Internal: the body of [`send`], sending `p` to `peer`.
  function send_packet(self, peer: Peer, p: Staged)
    local keypair = if #peer.staged == 0 then self:sendable(peer) else nil end
    if keypair ~= nil then
      local _ = self:seal(peer, keypair, p.head, p.rest, p.first, p.last)
      self:sealed(peer, true)
      return
    end
    self:stage(peer, p.head, p.rest, p.first, p.last)
    self:send_staged(peer)
  end

  --- Adds or updates the peer whose X25519 public key is `public` (32 bytes), according to `config`. Returns nil and
  --- a [`Failure`] if `public` or the preshared key is not 32 bytes, a prefix is invalid, or the keepalive is out of
  --- range. Turning keepalive on sends a keepalive at once, and raises as [`send`] does.
  function set_peer(self, public: string, config: PeerConfig): (true) | (nil, Failure)
    local key, bad = Key.public("x25519", public)
    if key == nil then return nil, bad end
    local prefixes: {AllowedIps.Prefix}? = nil
    local texts = config.allowed_ips
    if texts ~= nil then
      local list: mut {AllowedIps.Prefix} = {}
      for _, text in ipairs(texts) do
        local prefix = Ip.prefix(text)
        if prefix == nil then
          return nil, Failure.new("wireguard: " .. text .. " is not an IP prefix")
        end
        list[#list + 1] = prefix
      end
      prefixes = list
    end
    local psk = config.psk
    if psk ~= nil and #psk ~= 32 then
      return nil, Failure.new("wireguard: a preshared key is 32 bytes")
    end
    local keepalive = config.keepalive_seconds
    if keepalive ~= nil and (keepalive < 0 or keepalive > 65535) then
      return nil, Failure.new("wireguard: keepalive_seconds is from 0 to 65535")
    end
    local peer = self.peers[public]
    if peer == nil then
      peer = {
        public = public, static_static = Noise.static_static(self.secret, public), psk = ZERO_KEY, hybrid = false,
        mac1_key = Noise.mac1_key(public), cookie_key = Noise.cookie_key(public), prefixes = {},
        keepalive_seconds = 0, state = "zeroed", last_timestamp = ZERO_TIMESTAMP, staged = {}, timers = {}, wake = nil, attempts = 0,
        need_another_keepalive = false, sent_last_minute_handshake = false, held_ns = 0, received = 0, sent = 0,
      }
      self.peers[public] = peer
      local forgotten = self.forgotten[public]
      if forgotten ~= nil then
        self.forgotten[public] = nil
        if self.clock() - forgotten.removed <= REJECT_AFTER_TIME * 3 then
          peer.last_timestamp = forgotten.timestamp
        end
      end
    end
    if prefixes ~= nil then
      peer.prefixes = prefixes
      self.allowed:set(public, prefixes)
    end
    if config.endpoint ~= nil then peer.endpoint = config.endpoint end
    if psk ~= nil then peer.psk = psk end
    if config.hybrid ~= nil then peer.hybrid = config.hybrid! end
    if keepalive ~= nil then
      local on = peer.keepalive_seconds == 0 and keepalive > 0
      -- Arm the timer first, so the next keepalive stays due if sending below raises.
      if on then self:arm(peer, "persistent_keepalive", self.clock() + keepalive * SECOND) end
      peer.keepalive_seconds = keepalive
      if on then
        self:enter()
        local ok, err = xpcall(self.send_keepalive, traced, self, peer)
        self:settle(ok, err)
      end
    end
    return true
  end

  --- Removes the peer `public`, forgetting its sessions and prefixes. Does nothing if no such peer exists. The
  --- timestamp of the peer's newest accepted initiation is kept for REJECT_AFTER_TIME * 3, so an initiation captured
  --- before removal is refused if the peer is added again within that time. wireguard-go forgets this timestamp and
  --- accepts any timestamp from a re-added peer. Here, only a later timestamp is accepted, so a peer whose wall clock
  --- moved back waits for its clock to pass the kept timestamp.
  function remove_peer(self, public: string)
    local peer = self.peers[public]
    if peer == nil then return end
    local now = self.clock()
    if now - self.forgotten_pruned >= REJECT_AFTER_TIME then
      -- Prune at most once per REJECT_AFTER_TIME, so a netmap that drops many peers at once scans the map once.
      self.forgotten_pruned = now
      for key, forgotten in pairs(self.forgotten) do
        if now - forgotten.removed > REJECT_AFTER_TIME * 3 then self.forgotten[key] = nil end
      end
    end
    if peer.last_timestamp ~= ZERO_TIMESTAMP then
      self.forgotten[public] = { timestamp = peer.last_timestamp, removed = now }
    end
    self:zero(peer)
    self.allowed:remove(public)
    self.peers[public] = nil
  end

  --- Tells the device that the peer `public` may have restarted and forgotten its sessions. The next packet to
  --- `public` starts a handshake at once, instead of sending under a dead session and waiting 15 s for WireGuard's
  --- timers. Traffic from the peer under an existing session still decrypts and proves the peer holds that session,
  --- so sending resumes on it; a session the restarted peer made before this call is kept. An in-flight packet from
  --- the old process has the same effect, and WireGuard's timers then find the session dead. If packets are already
  --- waiting for a handshake, this call starts a new handshake at once. Does nothing if no such peer exists, and
  --- raises as [`send`] does.
  function restarted(self, public: string)
    local peer = self.peers[public]
    if peer == nil or self.closed then return end
    peer.doubted = peer.current
    -- The last handshake went to the old process, so REKEY_TIMEOUT does not delay the next one.
    peer.last_sent_handshake = nil
    if #peer.staged == 0 then return end
    self:enter()
    local ok, err = xpcall(self.send_initiation, traced, self, peer, false)
    self:settle(ok, err)
  end

  --- Returns the public key of the peer whose AllowedIPs hold `destination` (a 4-byte or 16-byte address), which is
  --- where [`send`] routes a packet to it. Returns nil if no peer matches.
  function route(self, destination: string): string?
    local public = self.allowed:lookup(destination)
    if public == nil or self.peers[public] == nil then return nil end
    return public
  end

  --- Returns the status of the peer `public`, or nil if no such peer exists.
  function peer(self, public: string): Status?
    local peer = self.peers[public]
    if peer == nil then return nil end
    local current = peer.current
    return {
      endpoint = peer.endpoint, last_handshake_ns = peer.last_handshake_ns, received_bytes = peer.received,
      sent_bytes = peer.sent, established = current ~= nil and current ~= peer.doubted,
      hybrid = current ~= nil and current.hybrid,
    }
  end

  --- Returns when the next timer is due on the device's clock, or nil if no timer is set.
  function deadline(self): integer?
    local _, at = self:earliest(math.maxinteger)
    return at
  end

  --- Runs the timers due now: handshakes sent again, keepalives, rekeys,
  --- and keys zeroed after REJECT_AFTER_TIME * 3 with no new session.
  function tick(self)
    if self.closed then return end
    self:enter()
    local ok, err = xpcall(self.expire_due, traced, self)
    self:settle(ok, err)
  end

  --- Internal: the body of [`tick`].
  function expire_due(self)
    local now = self.clock()
    local due: mut {Due} = {}
    local woken: mut {Peer} = {}
    while true do
      local peer = self:earliest(now)
      if peer == nil then break end
      woken[#woken + 1] = peer
      for timer, at in pairs(peer.timers) do
        if at <= now then due[#due + 1] = { peer = peer, timer = timer } end
      end
      -- Remove from the heap so the next peer is found.
      peer.wake = nil
    end
    -- Re-insert into the heap now rather than after running timers, so that if one timer raises, the rest stay due.
    for _, peer in ipairs(woken) do
      self:wake_at(peer, now)
    end
    for _, item in ipairs(due) do
      local peer, timer = item.peer, item.timer
      local at = peer.timers[timer]
      if self.peers[peer.public] == peer and at ~= nil and at <= now then
        peer.timers[timer] = nil
        self:expire(peer, timer)
      end
    end
  end

  --- Runs the device's timers in a [`Poll.run`] task, calling [`tick`] at each [`deadline`], until the device is
  --- closed or the task is cancelled.
  function run(self)
    self.ticker:run(self.clock, function(): integer? return self:deadline() end, function()
      self:tick()
    end)
  end

  --- Closes the device: every session and handshake is forgotten, and
  --- [`run`] returns. Safe to call more than once.
  function close(self)
    if self.closed then return end
    self.closed = true
    for _, peer in pairs(self.peers) do
      self:zero(peer)
      peer.timers = {}
    end
    self.wakes, self.wakes_size = {}, 0
    self.ticker:stop()
  end
end

local record Wireguard
  type Options = Options
  type PeerConfig = PeerConfig
  type Status = Status
  type Counts = Counts
  type Device = Device
  --- A peer: internal, named for the device fields that hold it.
  type Peer = Peer
  --- One session's keys: internal.
  type Keypair = Keypair
  --- What an index stands for: internal.
  type Entry = Entry
  --- A packet that waits for a session: internal.
  type Staged = Staged
  --- A pending callback: internal.
  type Out = Out
  --- A removed peer's newest initiation time: internal.
  type Forgotten = Forgotten
  --- Where a peer's handshake stands: internal.
  type State = State
  --- A peer's timers: internal.
  type Timer = Timer
  --- An entry of the heap of peers with timers: internal.
  type Wake = Wake
end

--- Returns a new device configured by `opts`. Raises if the key is not X25519 or the MTU is out of range.
function Wireguard.new(opts: Options): Device
  if opts.secret.alg ~= "x25519" then error("wireguard: the device's key is X25519", 2) end
  local mtu = opts.mtu or 1280
  if mtu < 576 or mtu > 65535 then error("wireguard: mtu is from 576 to 65535", 2) end
  local seed = opts.seed
  local index_draw: (function(): integer)? = nil
  if seed == nil then
    seed = string.unpack("<i8", assert(Rand.entropy(8)))
    index_draw = function(): integer return (string.unpack("<I4", assert(Rand.entropy(4)))) end
  end
  local public = opts.secret.public.bytes
  local clock = opts.clock or Clock.monotonic_ns
  return {
    counts = { received = 0, dropped = 0, why = "", sent = 0, unrouted = 0 }, secret = opts.secret,
    public = public, mac1_key = Noise.mac1_key(public), cookie_key = Noise.cookie_key(public), mtu = mtu,
    clock = clock, wall_clock = opts.wall_clock or Clock.now_ns, send_out = opts.send,
    deliver_out = opts.deliver, draw = Rand.new(seed), index_draw = index_draw, load_limit = opts.under_load or 128, peers = {},
    allowed = AllowedIps.new(opts.closed), wakes = {}, wakes_size = 0, wakes_limit = MIN_WAKES,
    sending = { head = "", rest = "", first = 1, last = 0 }, indices = {}, load_start = clock(), load_count = 0, load_until = 0, out = {}, spare = {},
    out_first = 1, out_last = 0,
    depth = 0, flushing = false, cookie_secret = nil, cookie_secret_set = nil, ticker = Tickers.new(),
    closed = false, forgotten = {}, forgotten_pruned = clock(),
  }
end

return Wireguard
