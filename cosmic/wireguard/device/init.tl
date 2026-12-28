--- A WireGuard device in userspace, as wireguard-go (Tailscale's fork)
--- runs one: it holds an X25519 key and a table of peers, each named by
--- its public key, and between plaintext IP packets and encrypted
--- datagrams it runs the handshake (Noise_IKpsk2, or Tailscale's hybrid),
--- the keys' rotation and the timers.
---
--- It holds no socket. What moves a datagram is the caller's:
---
--- - [`Device.receive`] takes a datagram that came from `endpoint`, the
---   caller's own name for where it came from (a UDP address, a relay).
--- - `send`, a function of [`Wireguard.Options`], is called with each
---   datagram to go out, the public key of the peer it is for, and the
---   endpoint the device knows for that peer: the one an authenticated
---   datagram from it last came from, else the one configured, as
---   WireGuard roams; nil where there is neither. A caller that routes
---   by public key alone (as Tailscale's magicsock does) may ignore it.
---   A cookie reply goes to the endpoint the handshake came from, with
---   no peer.
--- - [`Device.send`] takes a plaintext IP packet and routes it, by its
---   destination, to the peer whose AllowedIPs hold it.
--- - `deliver`, of [`Wireguard.Options`], is called with each decrypted
---   IP packet and its peer's public key. A packet whose source address
---   is outside the prefixes that peer was configured with is dropped
---   first. As in Tailscale's fork (its `Peer.SetAllowedIPs`), that is
---   the peer's own list, not the peer the table routes the address to:
---   where two peers' prefixes overlap, either may send from the overlap,
---   so give no two peers the same addresses.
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
--- Callbacks run once the device's own work on a call is done, so `send`
--- may hand a datagram straight to another device's `receive`, or
--- `deliver` call back into this one. Time is the device's `clock`: a test
--- that moves its own and calls [`Device.tick`] runs rekeys, keepalives
--- and retransmissions as it likes. A callback that raises does so out
--- of the call that made it ([`Device.receive`], [`Device.send`],
--- [`Device.set_peer`], [`Device.tick`], or [`Device.run`], which then
--- ends), once the device has made the rest of the callbacks it owed;
--- where several raise, the first is raised. Where the device's own work raises, that error is
--- raised once the callbacks owed are made, and the device takes later
--- calls as before.
---
--- Peers are configured, never made from an unknown key's handshake;
--- there is no roaming of the device's own key: make a new device.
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
  --- Prefixes no peer is sent to at or may send from, but by a longer
  --- prefix of its own: none by default. They keep parts of a wide
  --- prefix, such as an exit node's `0.0.0.0/0`, from its peer.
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
  --- Draws indices and timer jitter from this seed, for a test that
  --- replays; nil (the default) to draw indices, which travel in
  --- cleartext, from entropy, as wireguard-go does, and jitter from a
  --- seed drawn from it. Ephemeral keys and cookies always come from
  --- entropy.
  seed?: integer
  --- Handshake messages a second past which the device is under load and
  --- takes a handshake only with a valid mac2, answering one without by a
  --- cookie reply: 128 by default.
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
  --- Whether to use the hybrid post-quantum handshake (ML-KEM-768), as
  --- Tailscale does with a peer whose capability version is 152 or past.
  --- Both sides must agree: false by default.
  hybrid?: boolean
end

--- What [`Device.peer`] tells of a peer.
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
  --- Whether the handshake of its last session was hybrid, whether or not
  --- that one is still sent under; false where it has none.
  hybrid: boolean
end

--- What a device has done.
local record Counts
  --- Datagrams [`Device.receive`] took.
  mut received: integer
  --- Datagrams dropped: malformed, unauthenticated, replayed, or of a
  --- peer it does not know.
  mut dropped: integer
  --- Why the last datagram dropped was.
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
  --- The last, less than `first` where none is.
  mut last: integer
end

--- A peer, by its public key.
local record Peer
  --- Its public key, 32 bytes.
  public: string
  --- The secret this side's static key shares with its static key; nil
  --- where its key is of low order.
  static_static?: string
  --- The preshared key, zeros for none.
  mut psk: string
  --- Whether its handshakes are hybrid.
  mut hybrid: boolean
  --- The key of mac1 of handshake messages to it.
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
  --- The newest TAI64N time of an initiation it took from the peer.
  mut last_timestamp: string
  --- When it last took an initiation from the peer, on the device's clock.
  mut last_initiation?: integer
  --- When it last sent a handshake message to the peer.
  mut last_sent_handshake?: integer
  --- Its sessions.
  mut current?: Keypair
  --- The current session as [`Device.restarted`] found it: the peer may
  --- hold it no more, so nothing is sent under it until the peer sends
  --- under it.
  mut doubted?: Keypair
  --- The session before the current one, still opened under.
  mut previous?: Keypair
  --- The session this side answered and has not yet heard under.
  mut next?: Keypair
  --- Packets waiting for a session.
  mut staged: mut {Staged}
  --- When each timer is due, on the device's clock.
  mut timers: mut {Timer: integer}
  --- Its entry in the device's heap, while it has one; any other there
  --- is stale.
  mut wake?: Wake
  --- Initiations sent again since the last that was not a retry.
  mut attempts: integer
  --- Whether data came while a keepalive was due.
  mut need_another_keepalive: boolean
  --- Whether it began a handshake as its session neared REJECT_AFTER_TIME.
  mut sent_last_minute_handshake: boolean
  --- How much longer than REKEY_TIMEOUT the next initiation to it waits,
  --- where the last crossed one of its own.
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

--- A timer due, of a peer.
local record Due
  peer: Peer
  timer: Timer
end

--- When the first timer of `peer` is due; nil where none is set.
local function first_due(peer: Peer): integer?
  local best: integer? = nil
  for _, at in pairs(peer.timers) do
    if best == nil or at < best then best = at end
  end
  return best
end

--- What was raised, as text with the stack it was raised from, which is
--- gone once `xpcall` returns; text that already holds a stack gets no
--- second one.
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
  --- Internal: the key of mac1 of messages to it.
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
  --- Internal: draws jitter, and indices where `index_draw` is nil.
  draw: Rand.Source
  --- Internal: draws an index from entropy; nil where a seed was given.
  index_draw?: function(): integer
  --- Internal: handshakes a second that put it under load.
  load_limit: integer
  --- Internal: its peers, by public key.
  peers: mut {string: Peer}
  --- Internal: the routes to its peers.
  allowed: AllowedIps.Table
  --- Internal: an entry for each peer with a timer set, by when to look
  --- at it, and stale ones of the peers' before.
  mut wakes: mut {integer: Wake}
  --- Internal: how many entries `wakes` holds.
  mut wakes_size: integer
  --- Internal: how many it may hold before the stale ones are dropped.
  mut wakes_limit: integer
  --- Internal: the packet [`send`] was given, filled again by each.
  sending: Staged
  --- Internal: what each index it chose stands for.
  indices: mut {integer: Entry}
  --- Internal: when the current second of counting handshakes began.
  mut load_start: integer
  --- Internal: handshakes come since `load_start`.
  mut load_count: integer
  --- Internal: until when it is under load.
  mut load_until: integer
  --- Internal: callbacks owed, in order, from `out_first` to
  --- `out_last`.
  out: mut {integer: Out}
  --- Internal: up to [`MAX_SPARE`] entries taken off `out`, for [`owe`]
  --- to fill again.
  spare: mut {Out}
  --- Internal: the first of `out` not yet made.
  mut out_first: integer
  --- Internal: the last of `out`.
  mut out_last: integer
  --- Internal: how deep its own calls are.
  mut depth: integer
  --- Internal: whether it is making the callbacks owed.
  mut flushing: boolean
  --- Internal: the timer loop [`run`] runs, which a newly armed timer wakes.
  ticker: Tickers.Ticker
  --- Internal: whether [`close`] has run.
  mut closed: boolean
  --- Internal: the newest initiation time taken from each removed peer,
  --- by public key, so that [`set_peer`] adding it again does not take
  --- an initiation captured before.
  forgotten: mut {string: Forgotten}
  --- Internal: when `forgotten` was last pruned of what is past keeping.
  mut forgotten_pruned: integer

  --- Internal: one of the device's own calls begins.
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

  --- Internal: one of its own calls ends; at the outermost, makes the
  --- callbacks owed. One that raises does not stop the rest: the first
  --- error is raised once all are made, so none waits for an unrelated
  --- later call.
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
        -- The packet is not kept till the entry is filled again.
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

  --- Internal: ends a call begun with [`enter`] whose body ran under
  --- `xpcall` with [`traced`], given what `xpcall` returned: makes the
  --- callbacks owed, then raises the body's error, if any. A body that
  --- raised so still leaves, and later calls make their callbacks.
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

  --- Internal: sets `timer` of `peer` due at `at`, waking [`run`] if it
  --- plans to wait longer. A timer cleared or put off leaves the peer's
  --- entry in `wakes` as it is, for [`earliest`] to correct, so the
  --- timers each packet moves touch no heap.
  function arm(self, peer: Peer, timer: Timer, at: integer)
    peer.timers[timer] = at
    local wake = peer.wake
    if wake == nil or at < wake.at then
      self:wake_at(peer, at)
      self.ticker:armed(at)
    end
  end

  --- Internal: puts `peer` in `wakes` at `at`, its entry before stale.
  --- Stale entries are dropped once they are most of a large heap, else
  --- one may stay for each time a peer's first timer is cleared and set.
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

  --- Internal: the peer whose timer is due first, and when, where that is
  --- not past `limit`; nil where none is. Stale entries above it are
  --- dropped, and ones too early corrected.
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

  --- Internal: a new index, unused.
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

  --- Internal: sets the next try of a handshake with `peer` for after the
  --- last message sent, this side's answer.
  function retry_after_answer(self, peer: Peer)
    self:arm(peer, "retransmit_handshake",
      peer.last_sent_handshake! + REKEY_TIMEOUT + self:jitter() + peer.held_ns)
  end

  --- Internal: sends a handshake initiation to `peer`, at most one each
  --- REKEY_TIMEOUT and `held_ns`: where both sides send all the time, each
  --- packet given comes here, and without the second the initiations would
  --- cross for good. A hybrid one sets the retry bit where `retry`, or,
  --- as wireguard-go does, where a handshake went out in the last
  --- REKEY_AFTER_TIME: then it may race the retry timer's, and the bit
  --- has the socket send it over DERP too.
  function send_initiation(self, peer: Peer, retry: boolean)
    if not retry then peer.attempts = 0 end
    local now = self.clock()
    local last = peer.last_sent_handshake
    if last ~= nil and now - last < REKEY_TIMEOUT + peer.held_ns then
      -- The last may be this side's answer, never confirmed. With no try set for later, as in
      -- wireguard-go, what waits to go would wait for the next packet given to send.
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

  --- Internal: answers the initiation `peer` sent; `crossed` where one of
  --- this side was under way, whose answer it now drops, as the peer does.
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
      -- One side waits two seconds more, the other none or four, so that
      -- the next do not cross on a path that takes less than that, but for
      -- the jitter, to and fro. None or four, by chance, is for a peer that
      -- never waits more, as another implementation's: in the end this side
      -- does.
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

  --- Internal: where `keypair` is the session `peer` answered and has
  --- not yet heard under, makes it current: true where it did.
  function received_with(self, peer: Peer, keypair: Keypair): boolean
    if peer.next ~= keypair then return false end
    local old = peer.previous
    peer.previous = peer.current
    self:drop_keypair(old)
    peer.current = keypair
    peer.next = nil
    return true
  end

  --- Internal: `peer`'s current session, where it is fit to send under.
  function sendable(self, peer: Peer): Keypair?
    local keypair = peer.current
    if keypair == nil or keypair == peer.doubted or not math.ult(keypair.send_nonce, REJECT_AFTER_MESSAGES) or
        self.clock() - keypair.created >= REJECT_AFTER_TIME then
      return nil
    end
    return keypair
  end

  --- Internal: seals the packet of `head` and then bytes `first` to
  --- `last` of `rest` under `keypair`, and owes it to `peer`: the bytes
  --- of the packet.
  function seal(self, peer: Peer, keypair: Keypair, head: string, rest: string, first: integer,
                last: integer): integer
    local nonce = keypair.send_nonce
    keypair.send_nonce = nonce + 1
    local length = #head + last - first + 1
    self:emit(peer, Noise.transport(keypair.send_key, keypair.remote_index, nonce, head, rest, first, last,
      Noise.padding(length, self.mtu)))
    return length
  end

  --- Internal: sets the timers after messages sealed for `peer`, one or
  --- more of them a packet where `data`, and begins a handshake where the
  --- session has had its time.
  function sealed(self, peer: Peer, data: boolean)
    self:traversal(peer)
    self:any_sent(peer)
    if data then self:data_sent(peer) end
    self:keep_fresh_sending(peer)
  end

  --- Internal: sends what `peer` holds, under its current session, or
  --- begins a handshake where it has none fit to send under.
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
        -- The session has no message left: the rest wait for the next.
        left[#left + 1] = p
      elseif self:seal(peer, keypair, p.head, p.rest, p.first, p.last) > 0 then
        data = true
      end
    end
    self:sealed(peer, data)
  end

  --- Internal: begins a handshake where the current session is old,
  --- or has sent many messages.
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

  --- Internal: puts the packet of `head` and then bytes `first` to `last`
  --- of `rest` in `peer`'s queue, dropping the oldest when full. A range
  --- under half of `rest` is copied out: the packet may wait long, and
  --- would keep all of `rest` till it goes.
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

  --- Internal: forgets every session and handshake of `peer`, and what it
  --- holds to send.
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
      -- The next is due even where sending this one raises.
      self:traversal(peer)
      self:send_keepalive(peer)
    end
  end

  --- Internal: whether the device is under load, counting a handshake
  --- message come now.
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

  --- Internal: under load, whether `message` from `endpoint` carries a
  --- valid mac2; where not, owes a cookie reply.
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

  --- Internal: takes a handshake initiation; "" where it was, else why
  --- not.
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

  --- Internal: the IP packet `packet`, from `peer`, cut to its own
  --- length; nil where it is not whole, or not from an address of the
  --- peer's AllowedIPs.
  function from_peer(self, peer: Peer, packet: string): string?
    local source, _, length = Packet.addresses(packet)
    if source == nil or length > #packet then return nil end
    for _, prefix in ipairs(peer.prefixes) do
      if Ip.contains(prefix, source) then
        -- Cut only where padding follows: a cut copies.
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

  --- Takes `datagram`, which came from `endpoint` (the caller's name for
  --- where; a cookie reply goes back to it). What is malformed, does not
  --- authenticate, is replayed or comes from no peer is dropped and
  --- counted in `counts`.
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

  --- Sends `packet`, a whole IP packet, to the peer whose AllowedIPs
  --- hold its destination: at once under a session, or once a handshake
  --- it begins completes. With `rest`, the packet is `packet` (which
  --- holds at least its IP header) then bytes `first` to `last` of `rest`
  --- (all of it where nil), sealed with no join. False where no peer's
  --- prefixes hold it, or it is no IP packet or too long.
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

  --- Internal: the body of [`send`], of `p` to `peer`.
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

  --- Adds the peer whose X25519 public key is `public` (32 bytes), or
  --- changes it, as `config` says. Nil and a [`Failure`] for a key not 32
  --- bytes, a prefix that is none, a preshared key not 32 bytes, or a
  --- keepalive out of range. Turning keepalive on sends one at once, so
  --- it raises as [`send`] does.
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
      -- Its timer first, so that a raise in sending the one below leaves
      -- the next due.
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

  --- Removes the peer `public`, forgetting its sessions and its
  --- prefixes. Nothing where there is none. The time of the newest
  --- initiation taken from it is kept for REJECT_AFTER_TIME * 3, so an
  --- initiation captured before is refused if it is added again then.
  --- wireguard-go forgets it: a peer added again there takes any
  --- timestamp, here only a later one, so a peer whose wall clock went
  --- back waits for it to pass the one kept.
  function remove_peer(self, public: string)
    local peer = self.peers[public]
    if peer == nil then return end
    local now = self.clock()
    if now - self.forgotten_pruned >= REJECT_AFTER_TIME then
      -- At most once each REJECT_AFTER_TIME, so a netmap that drops many
      -- peers at once scans the map once.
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

  --- Tells the device that the peer `public` may have restarted, and so
  --- forgotten its sessions: the next packet to it begins a handshake at
  --- once, where one sent under a dead session waits 15 s for WireGuard's
  --- timers. What the peer sends under a session still opens, and is
  --- taken to show that it holds that one, which is then sent under again:
  --- a session the restarted peer made before this call is kept. (A packet
  --- of the process before, still on its way, shows the same: WireGuard's
  --- timers then find the session dead.) Packets that
  --- wait for a handshake have it begun anew here. Nothing where there is
  --- no such peer; raises as [`send`] does.
  function restarted(self, public: string)
    local peer = self.peers[public]
    if peer == nil or self.closed then return end
    peer.doubted = peer.current
    -- The last went to the process before, so REKEY_TIMEOUT does not
    -- hold the next back.
    peer.last_sent_handshake = nil
    if #peer.staged == 0 then return end
    self:enter()
    local ok, err = xpcall(self.send_initiation, traced, self, peer, false)
    self:settle(ok, err)
  end

  --- The public key of the peer whose AllowedIPs hold `destination`, an
  --- address's 4 or 16 bytes: where [`send`] sends a packet to it.
  --- Nil where no peer's do.
  function route(self, destination: string): string?
    local public = self.allowed:lookup(destination)
    if public == nil or self.peers[public] == nil then return nil end
    return public
  end

  --- What the device knows of the peer `public`; nil where it has none.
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

  --- When the next timer is due, on the device's clock; nil when none is.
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
      -- Out of the heap, so that the next is found.
      peer.wake = nil
    end
    -- Back at once, not after its timers have run, so that a raise in one
    -- leaves the rest due.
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

  --- Runs the device's timers, in a task of [`Poll.run`], until the
  --- device is closed or the task cancelled: [`tick`] at each
  --- [`deadline`].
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
  --- A callback owed: internal.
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

--- A device as `opts` says. Raises for a key that is not X25519, or an
--- MTU out of range.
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
