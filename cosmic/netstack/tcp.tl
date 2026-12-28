--- TCP state machine for [`cosmic.netstack`] (RFC 9293). Each connection has one [`Tcb`], which takes checked, parsed
--- segments from the stack and writes segments back through its [`Link`]. Nothing here waits or reads a clock of its
--- own: the stack passes the time to each call and handles waits, so a test can drive two stacks with its own clock.
---
--- Supported features:
---
--- - Three-way handshake in both directions and simultaneous open.
--- - MSS and window scale options.
--- - Sliding window in both directions, with flow control and zero-window probes.
--- - Retransmission on a timer (RFC 6298).
--- - Selective acknowledgments in both directions (RFC 2018) when the peer supports them, with time-based loss
---   detection (RACK, in [`cosmic.netstack.rack`]), tail loss probes (TLP, both RFC 8985), and rate-based window
---   reduction on loss ([`cosmic.netstack.rate`]).
--- - When the peer does not support SACK, loss detection by three duplicate ACKs and NewReno (RFC 6582).
--- - Out-of-order segments held until the gap fills.
--- - Every close order (including simultaneous close) and a short TIME_WAIT.
--- - Reset checks per RFC 5961.
--- - Keepalive probes (RFC 9293 3.8.4) that end a connection when the peer goes silent.
--- - Data held unsent while the outgoing path is full ([`Link.ready`]), instead of being dropped.

local Failure = require("cosmic.failure")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local rack = require("cosmic.netstack.rack")
local rate = require("cosmic.netstack.rate")
local raw = require("internal.cosmic.text")
local sys = require("cosmic.sys")

local FIN <const> = 0x01
local SYN <const> = 0x02
local RST <const> = 0x04
local PSH <const> = 0x08
local ACK <const> = 0x10

local MASK <const> = 0xffffffff
local HALF <const> = 0x80000000
local SPAN <const> = 0x100000000

local MS <const> = 1000000
local SECOND <const> = 1000 * MS

--- Error message for a wait called outside a task.
local OUTSIDE <const> = "netstack: waiting on a stack requires a Poll.run task"

--- The clock's granularity RFC 6298 adds to an RTO, 1 ms.
local GRANULARITY <const> = MS
--- The RTO before any round trip is measured (RFC 6298 2.1).
local INITIAL_RTO <const> = SECOND
--- The minimum an RTO extends past the round trip, as in Linux and gVisor.
local MIN_RTO <const> = 200 * MS
--- The longest RTO, once backed off.
local MAX_RTO <const> = 60 * SECOND
--- How many retransmissions of one segment a connection makes before it
--- gives up and fails "timed out".
local MAX_RETRIES <const> = 12
--- How many SYNs a connection sends in all before connecting fails.
local MAX_SYNS <const> = 6
--- How long an ACK of a lone segment waits for another to ride with.
local DELAYED_ACK <const> = 40 * MS
--- Duration of TIME-WAIT and of FIN-WAIT-2 after a close. This is short, like tsnet's, because tunnel peers rarely
--- reuse a port pair at once.
local TIME_WAIT <const> = SECOND
--- Maximum multiple of its own length that TIME-WAIT may last when a peer re-sends its FIN, so a peer cannot hold a
--- connection forever.
local MAX_TIME_WAITS <const> = 4
--- Maximum value a window field can hold before scaling.
local MAX_WINDOW <const> = 0xffff
--- Maximum out-of-order segments a connection holds. A 256 KiB window of 1240-byte segments is 212 segments, so a
--- peer sending tiny segments hits this limit before filling the window.
local MAX_HELD <const> = 1024
--- Maximum SACK ranges a Tcb keeps for a peer. Each ACK walks these ranges, and a peer offering a tiny MSS could
--- otherwise report thousands.
local MAX_SACKED <const> = 128
--- Maximum unacknowledged retransmitted segments to track. Each ACK walks them, and a peer offering a tiny MSS could
--- otherwise produce thousands.
local MAX_AGAIN <const> = 256
--- Extra time a tail loss probe waits past two round trips: for clock granularity, and for a peer that may delay its
--- ACK when only one segment is in flight (RFC 8985 7.2).
local PROBE_SLACK <const> = 2 * MS
local PEER_DELAYED_ACK <const> = 200 * MS
--- A segment shorter than this joins the last chunk received, and a
--- chunk takes such joins until it is this long.
local SMALL_SEGMENT <const> = 256
local JOINED_CHUNK <const> = 4096
--- How long a connection waiting for outgoing room ([`Link.ready`]) waits before checking again if the stack has not
--- woken it sooner.
local STALL_RETRY <const> = 100 * MS
--- How many keepalive probes go unanswered before a connection fails
--- "timed out", as Go's and Linux's.
local KEEPALIVE_PROBES <const> = 9
-- TODO: keepalive set per connection (a Net.Conn option, as Go's
-- SetKeepAlive), not only per stack; waits on a Net.Conn option for it.
--- How many zero-window probes a closed connection sends before giving up, matching Linux's tcp_orphan_retries.
--- Without this limit, a peer that keeps its window shut would hold the connection and its unsent data forever.
local MAX_ORPHAN_PROBES <const> = 8
--- The most SACK blocks a segment carries: four fill 34 of a header's
--- 40 bytes of options (RFC 2018 3).
local MAX_SACK_BLOCKS <const> = 4
--- Minimum time between two ACKs on a connection that were not triggered by data: challenge ACKs (RFC 5961 7), and
--- ACKs for out-of-window segments that carry no data and are not probes, matching Linux's tcp_invalid_ratelimit. A
--- peer that floods resets, SYNs, or stale ACKs gets one ACK per half second instead of one per segment. A segment is
--- also not treated as a probe when [`Tcb.bare_seq`] is held back.
local CHALLENGE_INTERVAL <const> = 500 * MS
--- The largest window scale (RFC 7323 2.3).
local MAX_SCALE <const> = 14
--- Default peer MSS by address family when the peer's SYN omits the MSS option (RFC 9293 3.7.1).
local DEFAULT_MSS4 <const> = 536
local DEFAULT_MSS6 <const> = 1220

--- Returns the sequence number `n` past `a`.
local function add(a: integer, n: integer): integer
  return (a + n) & MASK
end

--- Returns `a - b` as sequence numbers: the signed distance from `b` to `a`.
local function diff(a: integer, b: integer): integer
  local d = (a - b) & MASK
  if d >= HALF then d = d - SPAN end
  return d
end

--- A connection's states (RFC 9293 3.3.2). LISTEN is the stack's
--- listener, not a Tcb's.
local enum State
  "SYN-SENT"
  "SYN-RECEIVED"
  "ESTABLISHED"
  "FIN-WAIT-1"
  "FIN-WAIT-2"
  "CLOSE-WAIT"
  "CLOSING"
  "LAST-ACK"
  "TIME-WAIT"
  "CLOSED"
end

--- Returns the first index in the ascending list `rising` whose value is greater than `at`, or one past the end if
--- none is.
local function first_past(rising: {integer}, at: integer): integer
  local lo, hi = 1, #rising + 1
  while lo < hi do
    local mid = (lo + hi) // 2
    if rising[mid]! <= at then lo = mid + 1 else hi = mid end
  end
  return lo
end

--- Replaces `gone` items in `list` starting at `from` with `item` (or removes them if `item` is nil). Modifies `list`
--- in place for small removals, or returns a copy for larger ones so removal takes one pass instead of one per item.
local function spliced<T>(list: mut {T}, from: integer, gone: integer, item?: T): mut {T}
  if gone <= 2 then
    for _ = 1, gone do
      table.remove(list, from)
    end
    if item ~= nil then table.insert(list, from, item) end
    return list
  end
  local kept: mut {T} = {}
  for i = 1, from - 1 do
    kept[#kept + 1] = list[i]!
  end
  if item ~= nil then kept[#kept + 1] = item end
  for i = from + gone, #list do
    kept[#kept + 1] = list[i]!
  end
  return kept
end

--- A TCP segment as the stack parsed it.
local record Segment
  source_port: integer
  destination_port: integer
  seq: integer
  ack: integer
  flags: integer
  window: integer
  --- Packet buffer holding the segment's data from byte `first` to byte `last`, read in place. [`tcp.data`] copies it
  --- out.
  bytes: string
  --- See `bytes`.
  first: integer
  --- See `bytes`. One before `first` when there is no data.
  last: integer
  --- The MSS option, on a SYN that has one.
  mss?: integer
  --- The window scale option, on a SYN that has one.
  scale?: integer
  --- Whether a SYN has the SACK-permitted option.
  sack_permitted?: boolean
  --- The SACK option's blocks, left and right edges in turn, on a
  --- segment that has one.
  sacks?: {integer}
end

--- What a Tcb needs of its stack.
local record Link
  --- Sends a segment from `source` to `destination` using TCP header `head` (with checksum filled in) and bytes
  --- `first` to `last` of `data`. The header and data are passed separately to avoid copying data before needed.
  emit: function(source: string, destination: string, head: string, data: string, first: integer, last: integer)
  --- Returns whether the outgoing path to `destination` can accept another data segment now. If not, the segment
  --- stays unsent rather than lost and the Tcb calls `stalled`. ACKs, resets, and retransmissions on duplicate ACKs
  --- still go out.
  ready: function(destination: string): boolean
  --- The Tcb of `key` holds data because there is no room to send. The stack calls its `output` once there is room.
  stalled: function(key: string)
  --- The Tcb of `key` has a timer due at `at`, which may be earlier than
  --- any the stack knew of.
  armed: function(key: string, at: integer)
  --- The Tcb has reached ESTABLISHED from SYN-RECEIVED. A listener's accept queue takes it. If this end dialed and
  --- the peer's bare SYN crossed its own, the waiting dial wakes.
  established: function(key: string)
  --- The Tcb is CLOSED and holds nothing more: the stack forgets it.
  closed: function(key: string)
  --- The Tcb enters TIME-WAIT when `entering` is true, or leaves it otherwise. Returns whether the stack has room for
  --- another TIME-WAIT. If not, the Tcb ends at once.
  time_wait: function(entering: boolean): boolean
end

--- What a connection is made with.
local record Options
  --- The bytes the receive buffer holds, and so the most this end
  --- advertises.
  receive_bytes: integer
  --- The bytes the send buffer holds: what a write may queue unacked.
  send_bytes: integer
  --- The MSS this end takes over IPv4, from the stack's MTU: 20 less over IPv6.
  mss: integer
  --- How long a connection is quiet before a keepalive probe, and
  --- between probes; 0 for none.
  keepalive_ns: integer
  --- Whether a connection offers and takes selective acknowledgments.
  sack: boolean
end

--- Returns the segment's header and options from `source_port` to `destination_port` with `seq`, `ack`, `flags` and
--- `window`. The checksum includes the pseudo-header of `source` and `destination` and bytes `first` to `last` of
--- `data`. Those bytes are not in the result.
local function header(source: string, destination: string, source_port: integer, destination_port: integer,
                      seq: integer, ack: integer, flags: integer, window: integer, options: string,
                      data: string, from: integer, to: integer): string
  local offset = (20 + #options) // 4
  local first = string.pack(">I2I2I4I4BBI2", source_port, destination_port, seq, ack, offset << 4, flags, window)
  local check = Packet.transport(source, destination, Packet.TCP, first .. "\0\0\0\0" .. options, data, from, to)
  return first .. string.pack(">I2I2", check, 0) .. options
end

--- Returns a reset segment from `source` to `destination` in reply to `s`, which no connection takes (RFC 9293
--- 3.10.7.1). Returns nil if `s` is already a reset.
local function refusal(source: string, destination: string, s: Segment): string?
  if (s.flags & RST) ~= 0 then return nil end
  if (s.flags & ACK) ~= 0 then
    return header(source, destination, s.destination_port, s.source_port, s.ack, 0, RST, 0, "", "", 1, 0)
  end
  local length = s.last - s.first + 1 + (if (s.flags & SYN) ~= 0 then 1 else 0 end) + (if (s.flags & FIN) ~= 0 then 1 else 0 end)
  return header(source, destination, s.destination_port, s.source_port, 0, add(s.seq, length), RST | ACK, 0, "", "",
    1, 0)
end

--- One connection's state.
local class Tcb
  link: Link
  --- This end's address and port, and the peer's.
  source: string
  source_port: integer
  destination: string
  destination_port: integer
  mut state: State
  --- What the stack's table keys it by.
  key: string
  --- Whether a listener made it (a passive open).
  mut passive: boolean
  --- The listener's key, where a listener made it, for its accept queue.
  mut listener?: integer

  -- Sending.
  iss: integer
  mut snd_una: integer
  mut snd_nxt: integer
  mut snd_max: integer
  mut snd_wnd: integer
  mut snd_wl1: integer
  mut snd_wl2: integer
  --- The most the peer's window has said, for sending a segment
  --- shorter than an MSS.
  mut max_snd_wnd: integer
  --- The stream offset of `snd_una`: -1 while the SYN is unacked, and
  --- one past the data once the FIN is acked.
  mut una_at: integer
  --- How many bytes have been written in all: the offset the FIN takes.
  mut written: integer
  --- Unacked and unsent bytes, one chunk per write, starting at `send_first`.
  send: mut {integer: string}
  --- The stream offset each chunk of `send` starts at.
  send_at: mut {integer: integer}
  mut send_first: integer
  mut send_last: integer
  --- The chunk where the last segment was cut, where the next is likely cut.
  mut send_cursor: integer
  send_bytes: integer
  --- Set once this end has nothing more to send: the FIN goes out
  --- after the data.
  mut fin_queued: boolean
  --- The MSS this end sends with, and the one it takes.
  mut snd_mss: integer
  rcv_mss: integer
  mut snd_scale: integer
  mut rcv_scale: integer
  --- Whether both ends sent the window scale option.
  mut scaling: boolean
  --- Whether this end offers selective acknowledgments, and whether
  --- both ends do.
  sack_offered: boolean
  mut sack_ok: boolean
  --- The sender's scoreboard (RFC 6675 3): sorted, disjoint stream-offset ranges past `una_at` that the peer reported
  --- holding, and their total byte count.
  mut sacked_at: mut {integer}
  mut sacked_end: mut {integer}
  mut sacked_bytes: integer
  --- The stream offset below which SACK recovery has resent every hole (RFC 6675's HighRxt), including holes from a
  --- prior recovery.
  mut high_rxt: integer
  --- With SACK, when what is in flight went, and what of it is lost.
  rack: rack.Times
  --- With SACK, what the path carries, and so what a loss leaves of `cwnd`.
  rate: rate.Estimate
  --- The stream offset reached at the last timeout. An ACK below it may be for either transmission.
  mut went_back: integer
  --- When a round trip may next be taken into `srtt`, with SACK.
  mut sample_at: integer
  --- What the last tail loss probe reached, -1 for none, and whether it
  --- sent the last segment again, not a new one.
  mut tlp_end: integer
  mut tlp_again: boolean
  --- How many probes resent data since the last round-trip measurement. Each doubles the wait before the next. An ACK
  --- after a resent probe may be for either copy and measures nothing, so probes sent too soon on a slower path would
  --- otherwise never learn the new round-trip time.
  mut tlp_backoff: integer
  --- When a tail loss probe is due, or 0 for never. `tlp_at` is set to this time or an earlier one, so an ACK does
  --- not need to arm a timer.
  mut tlp_due: integer
  --- Whether `rto` is backed off, and whether a backoff ended with no
  --- round trip measured since.
  mut backed: boolean
  mut guessed: boolean
  --- Congestion control.
  mut cwnd: integer
  mut ssthresh: integer
  --- When [`cut`] last cut `cwnd`.
  mut cut_at: integer
  --- `snd_max` when [`output`] last stopped at `cwnd` with more data to send, never behind `snd_una`. Only an ACK of
  --- data before it grows `cwnd`, because later ACKs do not show whether a larger `cwnd` would be used.
  mut limited_at: integer
  --- Bytes acked in congestion avoidance since `cwnd` last grew.
  mut avoided: integer
  mut dupacks: integer
  mut recovering: boolean
  mut recover: integer
  --- Round-trip time, in nanoseconds; `srtt` 0 before a sample.
  mut srtt: integer
  mut rttvar: integer
  mut rto: integer
  mut retries: integer
  --- The segment being timed, and when it went, while one is.
  mut timing: boolean
  mut rtt_seq: integer
  mut rtt_at: integer

  -- Receiving.
  mut irs: integer
  mut rcv_nxt: integer
  --- The right edge of the widest window advertised. It never moves
  --- back, though a scaled field, rounded down, may say less: the peer
  --- may have sent up to it (RFC 7323 2.4).
  mut rcv_adv: integer
  --- The stream offset of `rcv_nxt`.
  mut rcv_at: integer
  --- In-order bytes not yet read, one chunk per segment, starting at `recv_first`. Each index gives bytes `recv_from`
  --- to `recv_to` of `recv`, which is either the incoming packet or a copy.
  mut recv: mut {integer: string}
  mut recv_from: mut {integer: integer}
  mut recv_to: mut {integer: integer}
  mut recv_first: integer
  mut recv_last: integer
  mut recv_len: integer
  receive_bytes: integer
  --- Out-of-order data held until the gap before it fills. `ooo_at` and `ooo_data` hold non-overlapping segments in
  --- stream-offset order, `ooo_bytes` is their total size, and `ooo_fin` is the offset of a FIN past a gap.
  mut ooo_at: mut {integer}
  mut ooo_data: mut {string}
  mut ooo_bytes: integer
  mut ooo_fin?: integer
  --- Contiguous runs of held segments: `runs_at` holds each start offset and `runs_end` holds the offset past its
  --- end. Updated as segments change, because each ACK sent while any segment is held lists some of them.
  mut runs_at: mut {integer}
  mut runs_end: mut {integer}
  --- Where the out-of-order segment that came last starts, held already
  --- or not: the SACK block it is in goes first (RFC 2018 4).
  mut ooo_last: integer
  --- Set once the peer's FIN is in order: a read past the data ends.
  mut fin_received: boolean
  --- Set once the reader has shut reading: what comes is dropped.
  mut read_shut: boolean
  --- Set once the connection is closed by its owner: data that comes
  --- resets it.
  mut released: boolean
  --- In-order segments not yet acked, and whether an ACK goes out now.
  mut unacked: integer
  mut ack_now: boolean

  -- Timers, as stack clock readings; nil when not running.
  mut rto_at?: integer
  mut persist_at?: integer
  mut delack_at?: integer
  --- TIME-WAIT's end, or FIN-WAIT-2's limit after a close.
  mut wait_at?: integer
  --- When the keepalive timer looks at the connection next.
  mut keep_at?: integer
  --- When a connection stalled for lack of room to send retries, if the stack has not called `output` sooner.
  mut stalled_at?: integer
  --- When the oldest segment that others overtook is lost.
  mut reo_at?: integer
  mut tlp_at?: integer
  --- When the peer last sent an acceptable segment.
  mut heard_at: integer
  --- Keepalive probes sent since the peer was last heard.
  mut probes: integer
  --- How long the connection is quiet before a keepalive probe, and
  --- between probes; 0 for none.
  keepalive: integer
  --- When TIME-WAIT began: a re-sent FIN restarts it, but never past
  --- MAX_TIME_WAITS of its length from here.
  mut wait_since: integer
  --- When it last sent a reply [`limited`] limits; nil before it has.
  mut challenged_at?: integer
  mut persist_backoff: integer
  --- Zero-window probes sent since the peer was last heard, and whether
  --- one carried the FIN.
  mut unheard: integer
  mut fin_probed: boolean

  --- Why the connection failed: "" until it does. Set with CLOSED.
  mut failure: string
  --- The errno a kernel's stack would give for `failure`, 0 for none.
  mut errno: integer
  --- Tasks waiting on a change: data, room, a state.
  waiters: Poll.Waiters
  --- Set once a passive open is on its listener's accept queue, or
  --- taken: the stack's to set.
  mut queued: boolean

  --- Arms a timer at `at` and notifies the stack. Every write of a time to `rto_at`, `persist_at`, `delack_at`,
  --- `wait_at`, `keep_at`, `stalled_at`, `reo_at` or `tlp_at` must call this. The stack's timer heap holds only armed
  --- timers, and an unarmed timer never fires.
  function arm(self, at: integer)
    self.link.armed(self.key, at)
  end

  --- Returns the window to advertise now and its scaled header field. It moves the right edge back by at most what
  --- scaling rounds off, and does not open by less than an MSS at a time (receiver-side silly window avoidance, RFC
  --- 9293 3.8.6.2.2).
  function window(self): integer, integer
    local room = self.receive_bytes - self.recv_len
    if self.read_shut then room = self.receive_bytes end
    if room < self.rcv_mss and room < self.receive_bytes // 2 then room = 0 end
    local held = diff(self.rcv_adv, self.rcv_nxt)
    if room < held then room = held end
    local scale = if self.scaling then self.rcv_scale else 0 end
    local field = room >> scale
    if field > MAX_WINDOW then field = MAX_WINDOW end
    return field << scale, field
  end

  --- Sends a segment with `flags` at `seq` carrying bytes `first` to `last` of `data` (all of `data` if nil). Fills
  --- in the ACK and window when `flags` includes ACK.
  function emit(self, seq: integer, flags: integer, data: string, options?: string, first?: integer, last?: integer)
    local from, to = first or 1, last or #data
    local ack, field = 0, 0
    if (flags & ACK) ~= 0 then
      ack = self.rcv_nxt
      local room: integer
      room, field = self:window()
      if (flags & SYN) ~= 0 then field = math.min(room, MAX_WINDOW) end
      local edge = add(self.rcv_nxt, room)
      if diff(edge, self.rcv_adv) > 0 then self.rcv_adv = edge end
      self.ack_now = false
      self.unacked = 0
      self.delack_at = nil
    elseif (flags & SYN) ~= 0 then
      field = math.min(self.receive_bytes, MAX_WINDOW)
    end
    local o = options or ""
    if (flags & ACK) ~= 0 and (flags & (SYN | RST)) == 0 and self.sack_ok and #self.ooo_at > 0 then
      o = self:sack_option(to - from + 1)
    end
    self.link.emit(self.source, self.destination, header(self.source, self.destination, self.source_port,
      self.destination_port, seq, ack, flags, field, o, data, from, to), data, from, to)
  end

  --- Returns the SYN options: MSS, this end's receive window scale, and SACK-permitted if this end offers it. On a
  --- SYN-ACK, SACK-permitted is included only if the peer's SYN offered it (RFC 2018 2).
  function syn_options(self): string
    local o = string.pack(">BBI2BBBB", 2, 4, self.rcv_mss, 1, 3, 3, self.rcv_scale)
    if self.sack_offered and (self.state == "SYN-SENT" or self.sack_ok) then o = o .. "\1\1\4\2" end
    return o
  end

  --- Returns the SACK option for held out-of-order data (RFC 2018 4). Lists the block of the most recent segment
  --- first, then the remaining blocks from highest to lowest, up to as many as fit beside `data_bytes` in an MSS.
  function sack_option(self, data_bytes: integer): string
    local most = MAX_SACK_BLOCKS
    if data_bytes > 0 then most = math.min(most, (self.snd_mss - data_bytes - 4) // 8) end
    if most <= 0 then return "" end
    local runs_at, runs_end = self.runs_at, self.runs_end
    local first = first_past(runs_end, self.ooo_last)
    local order: mut {integer} = {}
    if first <= #runs_at and runs_at[first]! <= self.ooo_last then order[1] = first end
    local run = #runs_at
    while run >= 1 and #order < most do
      if run ~= order[1] then order[#order + 1] = run end
      run = run - 1
    end
    local parts: mut {string} = { string.pack(">BBBB", 1, 1, 5, 2 + 8 * #order) }
    for _, i in ipairs(order) do
      parts[#parts + 1] = string.pack(">I4I4", add(self.rcv_nxt, runs_at[i]! - self.rcv_at),
        add(self.rcv_nxt, runs_end[i]! - self.rcv_at))
    end
    return table.concat(parts)
  end

  --- Returns the sequence number for a segment carrying no data, matching Linux's tcp_acceptable_seq. Uses the end of
  --- sent data so a peer that received everything accepts the ACK even after a timeout moved `snd_nxt` back. If the
  --- peer has since moved the window edge earlier than sent data by more than window-scale rounding, uses the window
  --- edge instead.
  function bare_seq(self): integer
    -- Before the handshake ends, no window is known.
    if self.una_at < 0 then return self.snd_nxt end
    local past = self:max_at() - self.una_at - self.snd_wnd
    if past <= 0 or (self.scaling and past < (1 << self.snd_scale)) then return self.snd_max end
    return add(self.snd_una, self.snd_wnd)
  end

  --- Sends an ACK that carries nothing.
  function emit_ack(self)
    self:emit(self:bare_seq(), ACK, "")
  end

  --- Returns the stream offset of `snd_nxt`.
  function nxt_at(self): integer
    return self.una_at + diff(self.snd_nxt, self.snd_una)
  end

  --- Returns `n` bytes of the stream from offset `at` in `send` as a string and its byte range. Copies only when the
  --- bytes cross from one write to the next.
  function slice(self, at: integer, n: integer): string, integer, integer
    local i = self.send_cursor
    if i < self.send_first or i > self.send_last or self.send_at[i]! > at then
      i = self.send_first
    end
    while i < self.send_last and self.send_at[i + 1]! <= at do i = i + 1 end
    self.send_cursor = i
    local chunk = self.send[i]!
    local start = at - self.send_at[i]!
    if start + n <= #chunk then return chunk, start + 1, start + n end
    local parts: mut {string} = { chunk:sub(start + 1) }
    local got = #chunk - start
    while got < n do
      i = i + 1
      local next_chunk = self.send[i]!
      if got + #next_chunk <= n then
        parts[#parts + 1] = next_chunk
        got = got + #next_chunk
      else
        parts[#parts + 1] = next_chunk:sub(1, n - got)
        got = n
      end
    end
    return table.concat(parts), 1, n
  end

  --- Returns whether the FIN can go at stream offset `at`. It must be queued, follow all written data, and either
  --- have been sent before or fit inside the peer's window (where it takes one byte). A FIN past the window may be
  --- dropped, and later ACKs sent from after it would be dropped too.
  function fin_goes(self, at: integer): boolean
    return self.fin_queued and at == self.written and
      (self:max_at() > at or at - self.una_at < self.snd_wnd)
  end

  --- Sends the segment of the `n` data bytes at stream offset `at`, with
  --- the FIN where it goes after them ([`fin_goes`]).
  function transmit(self, at: integer, n: integer)
    local seq = add(self.snd_una, at - self.una_at)
    local flags = ACK
    local data, first, last = "", 1, 0
    if n > 0 then data, first, last = self:slice(at, n) end
    if at + n == self.written then
      if n > 0 then flags = flags | PSH end
      if self:fin_goes(at + n) then flags = flags | FIN end
    end
    self:emit(seq, flags, data, nil, first, last)
  end

  --- Starts the retransmission timer if it is not running.
  function start_rto(self, now: integer)
    if self.rto_at == nil then
      local at = now + self.rto
      self.rto_at = at
      self:arm(at)
    end
  end

  --- Holds remaining outbound data when there is no room to send. The stack calls `output` once room opens, and a
  --- timer retries if it does not.
  function stall(self, now: integer)
    self.link.stalled(self.key)
    -- In-flight data still times out, so a link that never drains (such as a relay that is gone) ends the connection
    -- after MAX_RETRIES. Linux keeps its retransmit timer on a full device queue the same way.
    if self.snd_una ~= self.snd_max then self:start_rto(now) end
    if self.stalled_at == nil then
      local at = now + STALL_RETRY
      self.stalled_at = at
      self:arm(at)
    end
  end

  --- Whether data or a FIN has yet to go.
  function unsent(self): boolean
    return self:nxt_at() < self.written + (if self.fin_queued then 1 else 0 end)
  end

  --- Sends what the windows and the link allow, then an ACK if one is due and no segment carried it.
  function output(self, now: integer)
    local state = self.state
    if state == "SYN-SENT" or state == "SYN-RECEIVED" then
      if self.snd_nxt == self.iss then
        local flags = if state == "SYN-SENT" then SYN else SYN | ACK end
        self:emit(self.iss, flags, "", self:syn_options())
        self.snd_nxt = add(self.iss, 1)
        if diff(self.snd_nxt, self.snd_max) > 0 then self.snd_max = self.snd_nxt end
        self:start_rto(now)
      end
      return
    end
    if state == "CLOSED" or state == "TIME-WAIT" then
      if self.ack_now and state == "TIME-WAIT" then self:emit_ack() end
      return
    end
    local sacking = self.sack_ok and self.recovering
    local sent = false
    if sacking then self:sack_output(now, false) end
    while true do
      local at = self:nxt_at()
      -- Do not resend data the peer already holds, such as after a timeout.
      local skip, bound = self:sacked_from(at)
      if skip > 0 then
        self.snd_nxt = add(self.snd_nxt, skip)
        at = at + skip
      end
      local unsent = self.written - at
      if unsent < 0 then break end
      local flight = diff(self.snd_nxt, self.snd_una)
      -- Limited transmit (RFC 3042): each of the first two duplicate ACKs allows one more segment, so a small window
      -- can still draw the three duplicate ACKs that start a fast retransmit.
      local extra = if self.recovering then 0 else math.min(self.dupacks, 2) * self.snd_mss end
      -- In SACK recovery, pipe counts against cwnd instead of flight.
      local cwnd_room = if sacking then self.cwnd - self:pipe() else self.cwnd + extra - flight end
      local wnd_room = self.snd_wnd - flight
      local n = math.min(unsent, self.snd_mss, cwnd_room, wnd_room, bound - at)
      if unsent > 0 then
        if n < self.snd_mss and n < unsent and n < bound - at and cwnd_room <= wnd_room then
          self.limited_at = self.snd_max
        end
        if n <= 0 then break end
        -- Sender-side silly window avoidance: a segment shorter than an MSS waits while data is in flight, unless it
        -- ends the written data or the peer's window is that small.
        if n < self.snd_mss and n < unsent and n < bound - at and flight > 0 and n < self.max_snd_wnd // 2 then
          break
        end
      else
        if not self:fin_goes(at) then break end
        n = 0
      end
      if n > 0 and not self.link.ready(self.destination) then
        self:stall(now)
        break
      end
      local fin = self:fin_goes(at + n)
      self:transmit(at, n)
      local before_max = self.snd_max
      self.snd_nxt = add(self.snd_nxt, n + (if fin then 1 else 0 end))
      if diff(self.snd_nxt, self.snd_max) > 0 then
        self.snd_max = self.snd_nxt
        if not self.sack_ok and not self.timing and n > 0 and diff(self.snd_nxt, before_max) > 0 then
          self.timing, self.rtt_seq, self.rtt_at = true, self.snd_nxt, now
        end
      end
      if self.sack_ok then self.rack:sent(self:nxt_at(), self.una_at + self.sacked_bytes, now) end
      sent = true
      self:start_rto(now)
      if fin then break end
    end
    if sent then self:start_probe(now) end
    -- The peer's window is shut and nothing is in flight: probe it.
    if self.snd_wnd == 0 and self:unsent() and self.snd_nxt == self.snd_una and
        self.persist_at == nil then
      local at = now + self.rto * (1 << math.min(self.persist_backoff, 6))
      self.persist_at = at
      self:arm(at)
    end
    if self.ack_now then
      self:emit_ack()
    elseif self.unacked > 0 and self.delack_at == nil then
      local at = now + DELAYED_ACK
      self.delack_at = at
      self:arm(at)
    end
  end

  --- Returns `failure` (when not "") as a Failure.
  function failed(self): Failure
    if self.errno ~= 0 then return Failure.broken(self.errno, self.failure) end
    return Failure.of_words(self.failure)
  end

  --- Ends the connection with failure `why` ("" for none) and `errno` (0 when nil), and notifies the stack and all
  --- waiters.
  function finish(self, why: string, errno?: integer)
    if self.state == "CLOSED" then return end
    if self.state == "TIME-WAIT" then self.link.time_wait(false) end
    self.state = "CLOSED"
    if self.failure == "" then self.failure, self.errno = why, errno or 0 end
    self.rto_at, self.persist_at, self.delack_at, self.wait_at, self.keep_at = nil, nil, nil, nil, nil
    self.stalled_at, self.reo_at, self.tlp_at = nil, nil, nil
    self.link.closed(self.key)
    self.waiters:wake()
  end

  --- Sends a reset at [`bare_seq`] and ends the connection, passing `why` and `errno` to [`finish`].
  function reset(self, why: string, errno?: integer)
    local state = self.state
    if state ~= "CLOSED" and state ~= "SYN-SENT" and state ~= "TIME-WAIT" then
      self:emit(self:bare_seq(), RST | ACK, "")
    end
    self:finish(why, errno)
  end

  --- Internal: returns true if a reply not triggered by data was sent within CHALLENGE_INTERVAL and must wait.
  --- Otherwise records one at `now` and returns false.
  function limited(self, now: integer): boolean
    local last = self.challenged_at
    if last ~= nil and now - last < CHALLENGE_INTERVAL then return true end
    self.challenged_at = now
    return false
  end

  --- Internal: sends a challenge ACK (RFC 5961) or an ACK for a segment outside the window, unless [`limited`]
  --- returns true.
  function challenge(self, now: integer)
    if not self:limited(now) then self:emit_ack() end
  end

  --- Restarts the timer that ends TIME-WAIT (or FIN-WAIT-2 after a close) from `now`.
  function restart_wait(self, now: integer)
    local at = now + TIME_WAIT
    self.wait_at = at
    self:arm(at)
  end

  --- Enters TIME-WAIT and starts its timer at `now`. If the stack is at its TIME-WAIT limit, ACKs the peer's FIN and
  --- ends the connection instead, like Linux past tcp_max_tw_buckets.
  function enter_time_wait(self, now: integer)
    if not self.link.time_wait(true) then
      if self.ack_now then self:emit_ack() end
      self:finish("")
      return
    end
    self.state = "TIME-WAIT"
    self.wait_since = now
    self.rto_at, self.persist_at, self.reo_at, self.tlp_at = nil, nil, nil, nil
    self:restart_wait(now)
    self.waiters:wake()
  end

  --- Updates the round-trip estimate with a sample `r` (RFC 6298 2).
  function sample(self, r: integer)
    if r < 0 then r = 0 end
    if self.srtt == 0 then
      self.srtt, self.rttvar = math.max(r, 1), r // 2
    else
      local delta = self.srtt - r
      if delta < 0 then delta = -delta end
      self.rttvar = (3 * self.rttvar + delta) // 4
      self.srtt = math.max((7 * self.srtt + r) // 8, 1)
    end
    self:estimate()
    self.guessed, self.tlp_backoff = false, 0
  end

  --- Sets the RTO from the round-trip estimate and clears backoff. Like Linux, MIN_RTO applies on top of the round
  --- trip rather than to the total: a peer's delayed ACK can arrive that much later, and a timer that never waits for
  --- one never learns it.
  function estimate(self)
    self.rto = math.min(self.srtt + math.max(MIN_RTO, 4 * self.rttvar), MAX_RTO)
    self.backed = false
  end

  --- Returns the stream offset of `snd_max`.
  function max_at(self): integer
    return self.una_at + diff(self.snd_max, self.snd_una)
  end

  --- Merges the SACK blocks in `sacks` that fall within the sent and unacked range into the scoreboard. Returns the
  --- end of the last block that adds new data, or 0 if none does.
  function take_sacks(self, sacks: {integer}): integer
    local top = self:max_at()
    local high = 0
    for i = 1, #sacks - 1, 2 do
      local left = self.una_at + diff(sacks[i]!, self.snd_una)
      local right = self.una_at + diff(sacks[i + 1]!, self.snd_una)
      if left < self.una_at then left = self.una_at end
      if right > top then right = top end
      if left < right then
        local held = self.sacked_bytes
        self:mark_sacked(left, right)
        if self.sacked_bytes > held and right > high then high = right end
      end
    end
    return high
  end

  --- Adds the range from `left` to `right` to the scoreboard.
  function mark_sacked(self, left: integer, right: integer)
    local at, ends = self.sacked_at, self.sacked_end
    -- The first range that ends at `left` or past it.
    local i = 1
    while i <= #at and ends[i]! < left do i = i + 1 end
    -- Merge any ranges that overlap or touch.
    local j = i
    while j <= #at and at[j]! <= right do
      if at[j]! < left then left = at[j]! end
      if ends[j]! > right then right = ends[j]! end
      j = j + 1
    end
    -- Cap ranges at the send buffer's segment count (which an honest peer never exceeds) and at MAX_SACKED (which a
    -- peer may exceed under heavy loss with a larger send buffer). Any range past the limit is dropped; unless
    -- reported again, its segments are sent twice.
    if j == i and #at >= math.min(self.send_bytes // self.snd_mss + 1, MAX_SACKED) then return end
    for _ = i, j - 1 do
      self.sacked_bytes = self.sacked_bytes - (ends[i]! - at[i]!)
      table.remove(at, i)
      table.remove(ends, i)
    end
    table.insert(at, i, left)
    table.insert(ends, i, right)
    self.sacked_bytes = self.sacked_bytes + right - left
  end

  --- Drops acked ranges (below `una_at`) from the scoreboard.
  function prune_sacked(self)
    local at, ends = self.sacked_at, self.sacked_end
    local una = self.una_at
    local gone = 0
    while gone < #at and ends[gone + 1]! <= una do
      gone = gone + 1
      self.sacked_bytes = self.sacked_bytes - (ends[gone]! - at[gone]!)
    end
    if gone > 0 then
      local keep_at: mut {integer} = {}
      local keep_end: mut {integer} = {}
      for k = gone + 1, #at do
        keep_at[#keep_at + 1] = at[k]!
        keep_end[#keep_end + 1] = ends[k]!
      end
      self.sacked_at, self.sacked_end = keep_at, keep_end
      at = keep_at
    end
    if #at > 0 and at[1]! < una then
      self.sacked_bytes = self.sacked_bytes - (una - at[1]!)
      at[1] = una
    end
  end

  --- Returns how far past `at` the scoreboard range containing `at` reaches (0 if none), and where the next range
  --- after it starts.
  function sacked_from(self, at: integer): (integer, integer)
    local starts, ends = self.sacked_at, self.sacked_end
    local skip = 0
    for i = 1, #starts do
      local a, e = starts[i]!, ends[i]!
      if a > at + skip then return skip, a end
      if e > at + skip then skip = e - at end
    end
    return skip, math.maxinteger
  end

  --- Clears the scoreboard, as on a timeout (RFC 2018 8): the peer may have dropped what it said it held.
  function clear_sacked(self)
    self.sacked_at, self.sacked_end, self.sacked_bytes = {}, {}, 0
  end

  --- Returns the bytes from `left` to `right` that the peer has not SACKed.
  function unsacked(self, left: integer, right: integer): integer
    if left >= right then return 0 end
    local n = right - left
    local at, ends = self.sacked_at, self.sacked_end
    for i = 1, #at do
      local a, e = at[i]!, ends[i]!
      if a >= right then break end
      if e > left then n = n - (math.min(e, right) - math.max(a, left)) end
    end
    return n
  end

  --- Returns the bytes in flight during SACK recovery (RFC 6675 SetPipe): unsacked bytes not marked lost, plus bytes
  --- sent again.
  function pipe(self): integer
    return self:unsacked(math.max(self.rack.lost_to, self.una_at), self:nxt_at()) + self.rack:flying()
  end

  --- Returns the start and end stream offsets of the next hole to resend in SACK recovery (RFC 6675 NextSeg (1)), or
  --- equal offsets if none. The end includes the FIN if it is sent too. A resent range that was lost again comes
  --- first and leaves `high_rxt` unchanged, because holes before a lost probe may not have been resent yet.
  function next_hole(self): (integer, integer)
    local from, to = self.rack:take_lost()
    if from < to then return from, to end
    local at, ends = self.sacked_at, self.sacked_end
    local edge, top = self.rack.lost_to, self:max_at()
    local x = math.max(self.high_rxt, self.una_at)
    for i = 1, #at + 1 do
      if x >= edge then break end
      local a = at[i] or top
      if x < a then
        -- Include what the peer holds after a hole shorter than a quarter segment, so scattered SACKs do not trigger
        -- a flood of tiny segments.
        local whole = math.min(self.snd_mss, self.written - x, top - x)
        if a - x >= whole // 4 then whole = math.min(whole, a - x) end
        local fin = x + whole == self.written and top > self.written and self:fin_goes(self.written)
        self.high_rxt = x + whole + (if fin then 1 else 0 end)
        return x, self.high_rxt
      end
      if ends[i]! > x then x = ends[i]! end
    end
    return x, x
  end

  --- Resends the stream from `from` to `to`, with any FIN past what was written.
  function send_again(self, from: integer, to: integer, now: integer, probe: boolean)
    local data_to = math.min(to, self.written)
    self:transmit(from, data_to - from)
    self.rack:resent(from, to, data_to, now, probe)
    -- Give the oldest unacked segment a full RTO from now to be acked (RFC 6675 5).
    if from == self.una_at or probe then self.rto_at = nil end
    self:start_rto(now)
  end

  --- Resends holes, then sends new data, while the congestion window exceeds the pipe (RFC 6675 5 (C)). When `first`
  --- is true, sends the first hole regardless of the window, as required on entering recovery.
  function sack_output(self, now: integer, first: boolean)
    if self.snd_wnd == 0 then return end
    local pipe = self:pipe()
    local forced = first
    -- A segment's room, less the FIN, which the pipe may count twice.
    local room = self.snd_mss - 2
    while (forced or self.cwnd - pipe >= room) and #self.rack.again < MAX_AGAIN do
      if not self.link.ready(self.destination) then
        self:stall(now)
        break
      end
      local from, to = self:next_hole()
      if from >= to then break end
      self:send_again(from, to, now, false)
      pipe = pipe + to - from
      forced = false
      self:start_probe(now)
    end
  end

  --- Cuts the window for a loss to what the path carries.
  function cut(self, now: integer)
    -- Data in flight past `cwnd` is either lost or held by the peer, so a loss must not widen the window to include
    -- it.
    local window = math.min(diff(self.snd_max, self.snd_una), self.cwnd)
    self.ssthresh = math.max(self.rate:after_loss(window, now), 2 * self.snd_mss)
    self.cwnd = math.min(self.cwnd, self.ssthresh)
    self.avoided = 0
    self.cut_at = now
  end

  --- Enters SACK loss recovery (RFC 6675 5): cuts the window to what the path carries and resends the first hole. A
  --- loss of data sent before an earlier loss (such as after a timeout) does not cut the window again.
  function enter_sack_recovery(self, now: integer)
    if diff(self.snd_una, self.recover) >= 0 then self:cut(now) end
    self.recover = self.snd_max
    self.recovering = true
    self.timing = false
    self.tlp_end, self.tlp_due = -1, 0
    self:sack_output(now, true)
  end

  --- Finds lost segments by send time (RFC 8985 6.2) and starts recovery if any are lost.
  function find_lost(self, now: integer)
    self.reo_at = nil
    if self.snd_una == self.snd_max then return end
    -- Three segments past the first hole confirm it is lost rather than late.
    local sure = self.recovering or self.dupacks >= 3 or self.sacked_bytes > 2 * self.snd_mss
    local at = self.rack:detect(sure, now)
    if at ~= nil then
      self.reo_at = at
      self:arm(at)
    end
    if not self.recovering and self.rack.lost_to > self.una_at then
      self:enter_sack_recovery(now)
    elseif self.recovering and self.rack.lost_time >= self.cut_at then
      -- Data resent since the last cut is lost too, so halve the window (RFC 5681 4.3). On a path that has slowed,
      -- the window is still too large, and recovery cannot end while resends are lost.
      self.rate.halve_at = now
      self:cut(now)
    end
  end

  --- Returns whether a tail loss probe may be sent (RFC 8985 7.2): data is in flight, not after a timeout, and no
  --- probe has gone since the last one's range was acked. Beyond the RFC, a probe is also allowed when the peer holds
  --- data past a hole: with a small window, a resent segment may be the last sent, and losing it would otherwise wait
  --- for the timer.
  function may_probe(self): boolean
    return self.sack_ok and not self.backed and self.srtt > 0 and self.snd_wnd > 0 and self.snd_una ~= self.snd_max and
      self.snd_nxt == self.snd_max and self.tlp_end <= self.una_at
  end

  --- Schedules a tail loss probe from `now` if it would fire before the retransmission timer.
  function start_probe(self, now: integer)
    self.tlp_due = 0
    if not self:may_probe() then return end
    local alone = diff(self.snd_max, self.snd_una) <= self.snd_mss
    local wait = 2 * self.srtt + PROBE_SLACK + (if alone then PEER_DELAYED_ACK else 0 end)
    local at = now + (wait << math.min(self.tlp_backoff, 10))
    if at >= (self.rto_at or 0) then return end
    self.tlp_due = at
    local running = self.tlp_at
    if running == nil or running > at then
      self.tlp_at = at
      self:arm(at)
    end
  end

  --- Sends a tail loss probe (RFC 8985 7.3): a new segment past the congestion window if one is available, or the
  --- last segment again, so the peer reports which earlier segments were lost.
  function probe_tail(self, now: integer)
    local cwnd, before = self.cwnd, self.snd_max
    local hole = self.recovering or self.sacked_bytes > 0
    self.tlp_due = 0
    if not hole then
      self.cwnd = diff(before, self.snd_una) + self.snd_mss
      self:output(now)
      self.cwnd = cwnd
    end
    self.tlp_again = false
    self.tlp_end = self:max_at()
    if self.snd_max ~= before then
      self.rto_at = nil
      self:start_rto(now)
    elseif self.link.ready(self.destination) then
      local from, to = self.una_at, self.tlp_end
      if hole then
        -- Probe the first hole; do not reduce the window for it outside recovery.
        to = math.min(from + self.snd_mss, self.sacked_at[1] or to, self.written)
        if to == from then to = from + 1 end
        self.tlp_end = to
      else
        from = math.max(math.min(to, self.written) - self.snd_mss, from)
        self.tlp_again = true
      end
      self:send_again(from, to, now, true)
      self.tlp_backoff = self.tlp_backoff + 1
    end
  end

  --- Handles the ACK of a tail loss probe (RFC 8985 7.4). When `duplicate` is true, the ACK adds nothing new, meaning
  --- the peer already had the resent segment. An ACK past the probe with no such duplicate means the probe filled a
  --- loss, which halves the window because what the path carries was measured too long ago.
  function take_probe_ack(self, duplicate: boolean)
    if self.tlp_end < 0 then return end
    if self.una_at > self.tlp_end then
      if self.tlp_again and not self.recovering then
        self.ssthresh = math.max(math.min(self.cwnd, self.ssthresh) // 2, 2 * self.snd_mss)
        self.cwnd = math.min(self.cwnd, self.ssthresh)
        self.avoided = 0
      end
      self.tlp_end = -1
    elseif self.una_at == self.tlp_end and duplicate then
      self.tlp_end = -1
    end
  end

  --- Drops the chunks of `send` the peer has acked, up to `una_at`.
  function drop_acked(self)
    local upto = math.min(self.una_at, self.written)
    while self.send_first <= self.send_last do
      local first = self.send_first
      local chunk = self.send[first]!
      if self.send_at[first]! + #chunk > upto then break end
      self.send[first] = nil
      self.send_at[first] = nil
      self.send_first = first + 1
    end
  end

  --- Returns whether `ack` acknowledges a FIN carried by a zero-window probe.
  function acks_probe(self, ack: integer): boolean
    return self.fin_probed and self:max_at() == self.written and ack == add(self.snd_max, 1)
  end

  --- Takes an ACK of `ack` with `window` (the unscaled field) from a segment at `seq` carrying `length` sequence
  --- numbers. Returns false if the segment must be dropped.
  function take_ack(self, seq: integer, ack: integer, field: integer, length: integer, now: integer,
                    sacks?: {integer}): boolean
    if self:acks_probe(ack) then
      -- The peer took the FIN a zero-window probe carried.
      self.snd_nxt, self.snd_max = ack, ack
    end
    if diff(ack, self.snd_max) > 0 then
      -- An ACK of what was never sent.
      self:challenge(now)
      return false
    end
    local wnd = field << (if self.scaling then self.snd_scale else 0 end)
    local acked = diff(ack, self.snd_una)
    if acked < -self.max_snd_wnd then
      -- ACK is too old for this end to have triggered (RFC 5961 5.2): reply with a challenge ACK and drop the
      -- segment.
      self:challenge(now)
      return false
    end
    local old_wnd = self.snd_wnd
    -- Only an ACK at or past SND.UNA updates the window (RFC 9293 3.10.7.4). An ACK that advances SND.UNA is the
    -- peer's newest regardless of sequence number; like Linux's tcp_may_update_window, it updates the window even if
    -- the segment carried retransmitted data.
    if acked > 0 or (acked == 0 and
        (diff(self.snd_wl1, seq) < 0 or (self.snd_wl1 == seq and diff(self.snd_wl2, ack) <= 0))) then
      self.snd_wnd, self.snd_wl1, self.snd_wl2 = wnd, seq, ack
      if wnd > self.max_snd_wnd then self.max_snd_wnd = wnd end
      if wnd > 0 then
        self.persist_at = nil
        self.persist_backoff = 0
      end
    end
    local mss = self.snd_mss
    local duplicate = false
    local held = self.sacked_bytes
    -- Whether a gap closed without anything past `una_at` having been resent.
    local late = false
    if acked > 0 then
      late = held > 0 and self.sack_ok and not self.recovering and self.tlp_end < 0 and
        self.una_at >= math.max(self.high_rxt, self.went_back)
      local flight = diff(self.snd_max, self.snd_una)
      self.una_at = self.una_at + acked
      self.snd_una = ack
      if diff(self.snd_nxt, ack) < 0 then self.snd_nxt = ack end
      self:drop_acked()
      self:prune_sacked()
      if self.timing and diff(ack, self.rtt_seq) >= 0 then
        self.timing = false
        self:sample(now - self.rtt_at)
      end
      if self.backed and not self.guessed and self.sack_ok and self.srtt > 0 then
        -- The resent segment was acked within the expected RTT range, so the estimate still holds and backoff ends.
        -- An ACK arriving sooner or later may be for the original transmission, so the backed-off RTO stays until a
        -- segment is timed (RFC 6298 5.7). It also stays the second time in a row, because the first may have been
        -- chance on a path that has slowed.
        local took = now - self.rack:when(self.una_at)
        if took >= self.rack.min_rtt and
            took <= self.srtt + math.max(self.srtt, GRANULARITY, 4 * self.rttvar) then
          self:estimate()
          self.guessed = true
        end
      end
      self.retries = 0
      if self.recovering then
        if diff(ack, self.recover) >= 0 then
          -- A full ACK ends recovery (RFC 6582 3.2 step 3, RFC 6675 5).
          self.recovering = false
          -- With SACK the pipe held the window all along.
          if not self.sack_ok then
            self.cwnd = math.min(self.ssthresh, math.max(flight - acked, 0) + mss)
          end
        elseif self.sack_ok then
          -- Partial ACK in SACK recovery: loss detection runs below. Keep cwnd unchanged unless a timeout left it
          -- below ssthresh.
          if self.cwnd < self.ssthresh then self.cwnd = self.cwnd + math.min(acked, mss) end
        else
          -- A partial ACK: the next hole is lost too.
          local at = self.una_at
          local n = math.min(mss, self:nxt_at() - at, self.written - at)
          if n >= 0 then self:transmit(at, math.max(n, 0)) end
          self.cwnd = math.max(self.cwnd - acked + mss, mss)
        end
      elseif diff(self.limited_at, ack) + acked <= 0 then
        -- This ACK covers data sent with nothing more to send or limited by the peer's window, so it does not show
        -- the path can carry more.
      elseif self.cwnd < self.ssthresh then
        self.cwnd = self.cwnd + math.min(acked, mss)
      else
        -- Grow by one segment per window acked regardless of ACK count (RFC 3465 2.1). A peer that acks many segments
        -- at once (such as with receive offload) would restrict ACK-counted growth to a fraction of that.
        self.avoided = self.avoided + acked
        if self.avoided >= self.cwnd then
          self.avoided = self.avoided - self.cwnd
          self.cwnd = self.cwnd + mss
        end
      end
      if diff(self.limited_at, ack) < 0 then self.limited_at = ack end
      self.dupacks = 0
      self.rto_at = nil
      if self.snd_una ~= self.snd_max then self:start_rto(now) end
      self.waiters:wake()
    elseif acked == 0 and length == 0 and wnd == old_wnd and wnd > 0 and self.snd_una ~= self.snd_max then
      -- Duplicate ACK (RFC 5681 2): an ACK that moved the window is a window update. Counting window updates would
      -- resend data that was not lost and halve cwnd each time a reader catches up.
      if self.sack_ok then
        -- Counted below only if it reports new SACKed data.
        duplicate = true
      else
        self.dupacks = self.dupacks + 1
      end
      if self.sack_ok then
        -- Below: the scoreboard decides.
      elseif self.dupacks == 3 and not self.recovering then
        -- Fast retransmit (RFC 5681 3.2, RFC 6582 3.2).
        local flight = diff(self.snd_max, self.snd_una)
        self.ssthresh = math.max(flight // 2, 2 * mss)
        self.recover = self.snd_max
        self.recovering = true
        self.avoided = 0
        self.timing = false
        local at = self.una_at
        local n = math.min(mss, self:nxt_at() - at, self.written - at)
        self:transmit(at, math.max(n, 0))
        self.cwnd = self.ssthresh + 3 * mss
      elseif self.dupacks > 3 and self.recovering then
        self.cwnd = self.cwnd + mss
      end
    end
    if self.sack_ok and acked >= 0 and self.una_at >= 0 then
      local before = self.sacked_bytes
      local high = if sacks ~= nil then self:take_sacks(sacks) else 0 end
      -- A duplicate ACK counts only if it reports new SACKed data (RFC 6675 2). Resending segments the peer already
      -- has draws duplicate ACKs that add nothing new, and three of those do not indicate loss.
      if duplicate and self.sacked_bytes > before then self.dupacks = self.dupacks + 1 end
      -- Advance `recover` on a lossless connection so it never falls 2 GiB behind, where `diff` wraps.
      if not self.recovering and diff(self.snd_una, self.recover) > 0 then
        self.recover = self.snd_una
      end
      if acked > 0 or high > 0 then
        local r = self.rack
        if late then r.reordered = true end
        local measured = r:acked(self.una_at, high, self.sacked_at, self.sacked_end, self.went_back, now)
        if measured then
          self.rate:sample(self.una_at + self.sacked_bytes - r.had_then, r.rtt, now)
        end
        if measured and (now >= self.sample_at or self.backed) then
          self:sample(r.rtt)
          self.sample_at = now + self.srtt
        end
        self:find_lost(now)
      end
      self:take_probe_ack(acked == 0 and length == 0 and wnd == old_wnd and self.sacked_bytes == before)
      if acked > 0 or high > 0 then self:start_probe(now) end
    end
    return true
  end

  --- Accepts bytes `first` to `last` of `bytes` starting at in-window sequence `seq`, followed by a FIN if `fin` is
  --- true.
  function take_data(self, seq: integer, bytes: string, first: integer, last: integer, fin: boolean, now: integer)
    local off = diff(seq, self.rcv_nxt)
    -- Stream offset of a trailing FIN, computed before the data advances `rcv_at`.
    local fin_at = self.rcv_at + off + last - first + 1
    if last >= first then
      if self.released then
        self:reset("")
        return
      end
      if off == 0 then
        self:accept_in_order(bytes, first, last)
        self.unacked = self.unacked + 1
        if self.unacked >= 2 then self.ack_now = true end
        if #self.ooo_at > 0 then
          self:pull_ooo()
          self.ack_now = true
        end
      else
        self:hold(self.rcv_at + off, bytes:sub(first, last))
        self.ack_now = true
      end
    end
    if fin then
      if fin_at == self.rcv_at then
        self:take_fin(now)
      else
        self.ooo_fin = fin_at
        self.ack_now = true
      end
    elseif self.ooo_fin ~= nil and self.ooo_fin == self.rcv_at then
      self:take_fin(now)
    end
  end

  --- Appends bytes `first` to `last` of `bytes`, in order, to the receive buffer. A small segment joins the last
  --- chunk while that chunk is short, because the window counts only bytes and a chunk costs more than a few bytes. A
  --- segment that makes up most of its packet is kept in place rather than copied out; otherwise a peer could pad a
  --- few bytes to hold many.
  function accept_in_order(self, bytes: string, first: integer, last: integer)
    local n = last - first + 1
    self.rcv_nxt = add(self.rcv_nxt, n)
    self.rcv_at = self.rcv_at + n
    if self.read_shut then return end
    local at = self.recv_last
    local held = if at >= self.recv_first then self.recv_to[at]! - self.recv_from[at]! + 1 else 0 end
    if held > 0 and held < JOINED_CHUNK and n < SMALL_SEGMENT then
      bytes = self.recv[at]!:sub(self.recv_from[at]!, self.recv_to[at]!) .. bytes:sub(first, last)
      first, last = 1, held + n
    else
      if n < #bytes // 2 then bytes, first, last = bytes:sub(first, last), 1, n end
      at = at + 1
      self.recv_last = at
    end
    self.recv[at], self.recv_from[at], self.recv_to[at] = bytes, first, last
    self.recv_len = self.recv_len + n
    self.waiters:wake()
  end

  --- Holds out-of-order `data` at stream offset `at` past `rcv_at`, excluding bytes already held. Held segments never
  --- overlap, so together they hold no more than the window they arrived in. A segment past [`MAX_HELD`] is dropped
  --- for the peer to send again.
  function hold(self, at: integer, data: string)
    local starts, held = self.ooo_at, self.ooo_data
    local stop = at + #data
    self.ooo_last = at
    -- The first held segment that ends past `at`.
    local lo, hi = 1, #starts + 1
    while lo < hi do
      local mid = (lo + hi) // 2
      if starts[mid]! + #held[mid]! <= at then lo = mid + 1 else hi = mid end
    end
    local i = lo
    if i <= #starts and starts[i]! <= at then
      -- A held segment covers the front: trim the overlap.
      local ends = starts[i]! + #held[i]!
      if ends >= stop then return end
      data = data:sub(ends - at + 1)
      at = ends
      i = i + 1
    end
    -- `data` replaces any held segments it covers completely.
    local covered = 0
    while i + covered <= #starts and starts[i + covered]! + #held[i + covered]! <= stop do
      covered = covered + 1
    end
    if covered == 0 and #starts >= MAX_HELD then return end
    if i + covered <= #starts and starts[i + covered]! < stop then
      -- A held segment covers the back: trim the overlap.
      data = data:sub(1, starts[i + covered]! - at)
    end
    -- Adjacent held segments met in the middle, so none of `data` is new.
    if data == "" then return end
    for j = i, i + covered - 1 do
      self.ooo_bytes = self.ooo_bytes - #held[j]!
    end
    self.ooo_at = spliced(starts, i, covered, at)
    self.ooo_data = spliced(held, i, covered, data)
    self.ooo_bytes = self.ooo_bytes + #data
    -- Merge all runs that `data` meets, starting from the first run that ends at or past `at`.
    local runs_at, runs_end = self.runs_at, self.runs_end
    local from, to = at, at + #data
    local run = first_past(runs_end, at - 1)
    local met = 0
    while run + met <= #runs_at and runs_at[run + met]! <= to do
      from, to = math.min(from, runs_at[run + met]!), math.max(to, runs_end[run + met]!)
      met = met + 1
    end
    self.runs_at = spliced(runs_at, run, met, from)
    self.runs_end = spliced(runs_end, run, met, to)
  end

  --- Moves the held segments the in-order data now reaches.
  function pull_ooo(self)
    local starts, held = self.ooo_at, self.ooo_data
    local n = #starts
    local reached = 0
    while reached < n and starts[reached + 1]! <= self.rcv_at do
      reached = reached + 1
      local at, data = starts[reached]!, held[reached]!
      self.ooo_bytes = self.ooo_bytes - #data
      if at + #data > self.rcv_at then self:accept_in_order(data, self.rcv_at - at + 1, #data) end
    end
    if reached == 0 then return end
    self.ooo_at = spliced(starts, 1, reached)
    self.ooo_data = spliced(held, 1, reached)
    -- Whole runs are reached: any held segment that met a run is already part of it.
    local runs = first_past(self.runs_end, self.rcv_at) - 1
    self.runs_at = spliced(self.runs_at, 1, runs)
    self.runs_end = spliced(self.runs_end, 1, runs)
  end

  --- Takes the peer's FIN, in order now.
  function take_fin(self, now: integer)
    self.ooo_fin = nil
    self.rcv_nxt = add(self.rcv_nxt, 1)
    self.fin_received = true
    self.ack_now = true
    local state = self.state
    if state == "SYN-RECEIVED" or state == "ESTABLISHED" then
      self.state = "CLOSE-WAIT"
    elseif state == "FIN-WAIT-1" then
      if self:fin_acked() then self:enter_time_wait(now) else self.state = "CLOSING" end
    elseif state == "FIN-WAIT-2" then
      self:enter_time_wait(now)
    end
    self.waiters:wake()
  end

  --- Whether the FIN this end sent is acked.
  function fin_acked(self): boolean
    return self.fin_queued and self.una_at > self.written
  end

  --- Sends a reset in reply to `s`, leaving the connection unchanged.
  function refuse(self, s: Segment)
    local reset = refusal(self.source, self.destination, s)
    if reset ~= nil then self.link.emit(self.source, self.destination, reset, "", 1, 0) end
  end

  --- Whether a segment `off` past `rcv_nxt`, `length` sequence numbers
  --- long, is acceptable (RFC 9293 3.10.7.4): a part of it falls in the
  --- window `wnd`.
  function acceptable(self, off: integer, length: integer, wnd: integer): boolean
    -- At the window's right edge too, as Linux's tcp_sequence: a peer
    -- that filled the window acks from there.
    if length == 0 then return off >= 0 and off <= wnd end
    local ends = off + length - 1
    return wnd > 0 and ((off >= 0 and off < wnd) or (ends >= 0 and ends < wnd))
  end

  --- Whether segment `s` (`off` before the window) advances the ACK past previous ones and is accepted for that, as
  --- in BSD's tcp_input. The peer may not yet know its last data or FIN arrived and sends from before it.
  function stale(self, s: Segment, off: integer): boolean
    return off < 0 and off >= -self.receive_bytes and (s.flags & (SYN | RST | ACK)) == ACK and
      self.state ~= "SYN-RECEIVED" and self.state ~= "TIME-WAIT" and diff(s.ack, self.snd_una) > 0 and
      (diff(s.ack, self.snd_max) <= 0 or self:acks_probe(s.ack))
  end

  --- Takes an acceptable reset, `off` past `rcv_nxt`.
  function take_rst(self, off: integer, now: integer)
    -- TIME-WAIT keeps its time whatever resets come (RFC 1337).
    if self.state == "TIME-WAIT" then return end
    if off == 0 then
      if self.passive and self.state == "SYN-RECEIVED" then
        self:finish("")
      else
        self:finish("connection reset by peer", sys.ECONNRESET)
      end
    else
      -- RFC 5961 3.2: a reset in the window, not at its edge, is
      -- answered with an ACK, in SYN-RECEIVED too.
      self:challenge(now)
    end
  end

  --- Replies to segment `s` (`off` past `rcv_nxt`) when it is unacceptable and not a reset.
  function answer_outside(self, s: Segment, off: integer, now: integer)
    local flags = s.flags
    local size = s.last - s.first + 1
    -- TIME-WAIT restarts only for a retransmitted peer FIN with an acceptable ACK of this end's FIN (RFC 9293
    -- 3.10.7.4, eighth step). Accepting any FIN would let a peer extend TIME-WAIT indefinitely.
    local behind = diff(s.ack, self.snd_nxt)
    if self.state == "TIME-WAIT" and (flags & FIN) ~= 0 and (flags & ACK) ~= 0 and (behind == 0 or behind == -1) and
        off + size == -1 and now - self.wait_since <= (MAX_TIME_WAITS - 1) * TIME_WAIT then
      self:restart_wait(now)
    end
    local again = size > 0 or (flags & FIN) ~= 0
    -- A keepalive or zero-window probe is one before the window, with an ACK neither older than the newest taken nor
    -- of what was never sent. When bare_seq is held back, no segment counts as a probe. Otherwise the reply could
    -- fall before the peer's window and look like a probe, causing both ends to reply to each other forever.
    local probe = off == -1 and self:bare_seq() == self.snd_max and diff(s.ack, self.snd_una) >= 0 and diff(s.ack, self.snd_max) <= 0
    if (flags & SYN) == 0 and (again or probe) then
      -- Retransmitted data or FIN whose ACK was lost is answered each time, as in Linux's tcp_oow_rate_limited.
      -- Probes are answered each time too, even though Linux rate-limits them. Otherwise a flood of the segments
      -- below from someone forging the peer's address would suppress probe replies until the peer assumes this end is
      -- gone.
      self:emit_ack()
    else
      -- A SYN at any sequence number (RFC 5961 4.2), or a bare ACK.
      self:challenge(now)
    end
  end

  --- Completes the handshake in SYN-RECEIVED using the ACK in `s`, trimmed to start at `seq`. Refuses `s` and returns
  --- false if it acks anything other than the SYN.
  function establish(self, s: Segment, seq: integer, now: integer): boolean
    if diff(s.ack, self.snd_una) <= 0 or diff(s.ack, self.snd_max) > 0 then
      self:refuse(s)
      return false
    end
    self.state = "ESTABLISHED"
    self.snd_wnd = s.window << (if self.scaling then self.snd_scale else 0 end)
    self.max_snd_wnd = self.snd_wnd
    self.snd_wl1, self.snd_wl2 = seq, s.ack
    self.link.established(self.key)
    if self.fin_queued then self.state = "FIN-WAIT-1" end
    self:start_keepalive(now)
    return true
  end

  --- Moves on once the FIN this end sent is acked.
  function take_fin_ack(self, now: integer)
    local state = self.state
    if state == "FIN-WAIT-1" then
      self.state = "FIN-WAIT-2"
      if self.released then self:restart_wait(now) end
    elseif state == "CLOSING" then
      self:enter_time_wait(now)
    elseif state == "LAST-ACK" then
      self:finish("")
    end
  end

  --- Takes a segment the stack routed here, at `now`.
  function input(self, s: Segment, now: integer)
    if self.state == "CLOSED" then return end
    if self.state == "SYN-SENT" then
      self:input_syn_sent(s, now)
      self:output(now)
      return
    end
    local flags = s.flags
    local first, last, seq = s.first, s.last, s.seq
    local fin = (flags & FIN) ~= 0
    local size = last - first + 1
    local length = size + (if fin then 1 else 0 end) + (if (flags & SYN) ~= 0 then 1 else 0 end)
    local wnd = math.max(diff(self.rcv_adv, self.rcv_nxt), 0)
    local off = diff(seq, self.rcv_nxt)
    local acceptable = self:acceptable(off, length, wnd)
    local probed = false
    if not acceptable and self:stale(s, off) then
      -- Data, a FIN, or a probe one before the window needs a reply.
      if length > 0 or off == -1 then self.ack_now = true end
      acceptable, last, fin = true, first - 1, false
    elseif not acceptable and wnd == 0 and off == 0 then
      -- A shut window accepts the ACK and RST of a segment at its edge, not its data. It also accepts a FIN alone,
      -- which uses no buffer, because a peer sending one there acks from after it.
      probed = true
      fin = fin and size == 0
      acceptable, last, length = true, first - 1, if fin then 1 else 0 end
    end
    if (flags & RST) ~= 0 then
      if acceptable then self:take_rst(off, now) end
      return
    end
    if self.state == "SYN-RECEIVED" and (flags & SYN) ~= 0 and (flags & ACK) == 0 and seq == self.irs then
      -- The peer resent its SYN because the SYN-ACK was lost. Resend the SYN-ACK, but leave the retransmission timer
      -- running so a peer resending its SYN cannot hold a half-open connection past MAX_SYNS. Limit replies to one
      -- SYN-ACK per CHALLENGE_INTERVAL, as in Linux's tcp_check_req.
      if self:limited(now) then return end
      self.snd_nxt = self.iss
      self:output(now)
      return
    end
    if not acceptable then
      self:answer_outside(s, off, now)
      return
    end
    if (flags & SYN) ~= 0 then
      -- RFC 5961 4.2: a SYN in a synchronized state gets an ACK.
      self:challenge(now)
      return
    end
    if (flags & ACK) == 0 then return end
    -- Trim what is before the window and past it.
    if off < 0 then
      first = math.min(first - off, last + 1)
      seq = self.rcv_nxt
      off = 0
    end
    if off + last - first + 1 > wnd then
      last = first + math.max(wnd - off, 0) - 1
      fin = false
    end
    if self.state == "SYN-RECEIVED" and not self:establish(s, seq, now) then return end
    if not self:take_ack(s.seq, s.ack, s.window, length, now, s.sacks) then
      self:output(now)
      return
    end
    -- Count the peer as heard only on a segment with a valid ACK, which a blind spoofer seldom has.
    self.heard_at = now
    self.probes = 0
    self.unheard = 0
    -- A zero-window probe may carry a byte (RFC 9293 3.8.6.1), as in BSD. ACK the probe without taking the byte.
    if probed then self.ack_now = true end
    local before = self.state
    if self:fin_acked() then self:take_fin_ack(now) end
    local state = self.state
    if state == "ESTABLISHED" or state == "FIN-WAIT-1" or state == "FIN-WAIT-2" then
      self:take_data(seq, s.bytes, first, last, fin, now)
    elseif state == "TIME-WAIT" and before == state then
      -- A FIN past the peer's first FIN is not a retransmission. ACK it without restarting TIME-WAIT.
      if fin then self.ack_now = true end
    elseif state ~= "TIME-WAIT" and (last >= first or fin) then
      -- CLOSE-WAIT, CLOSING, LAST-ACK: the peer's FIN came already, so
      -- this is a retransmission; ACK it again.
      self.ack_now = true
    end
    if self.state ~= "CLOSED" then self:output(now) end
  end

  --- Takes a segment in SYN-SENT (RFC 9293 3.10.7.3).
  function input_syn_sent(self, s: Segment, now: integer)
    local flags = s.flags
    if (flags & ACK) ~= 0 then
      if diff(s.ack, self.iss) <= 0 or diff(s.ack, self.snd_max) > 0 then
        self:refuse(s)
        return
      end
    end
    if (flags & RST) ~= 0 then
      if (flags & ACK) ~= 0 then
        self:finish("connection refused", sys.ECONNREFUSED)
      end
      return
    end
    if (flags & SYN) == 0 then return end
    self.irs = s.seq
    self.rcv_nxt = add(s.seq, 1)
    self.rcv_adv = self.rcv_nxt
    self:take_syn_options(s)
    if (flags & ACK) ~= 0 then
      self.snd_una = s.ack
      self.limited_at = s.ack
      self.una_at = 0
      -- A SYN's window is not scaled (RFC 7323 2.2).
      self.snd_wnd = s.window
      self.max_snd_wnd = self.snd_wnd
      self.snd_wl1, self.snd_wl2 = s.seq, s.ack
      self.rto_at = nil
      if self.timing then
        self.timing = false
        self:sample(now - self.rtt_at)
      end
      self.retries = 0
      self.state = "ESTABLISHED"
      self.heard_at = now
      self:start_keepalive(now)
      self.ack_now = true
      self.waiters:wake()
    else
      -- A simultaneous open: answer the SYN with a SYN-ACK.
      self.state = "SYN-RECEIVED"
      self.snd_nxt = self.iss
      self.rto_at = nil
    end
  end

  --- Takes a SYN's MSS and window scale.
  function take_syn_options(self, s: Segment)
    local default = if #self.source == 4 then DEFAULT_MSS4 else DEFAULT_MSS6 end
    self.snd_mss = math.max(math.min(s.mss or default, self.rcv_mss), 64)
    local scale = s.scale
    if scale ~= nil then
      self.scaling = true
      self.snd_scale = math.min(scale, MAX_SCALE)
    else
      self.scaling = false
      self.snd_scale = 0
    end
    self.cwnd = 10 * self.snd_mss
    self.sack_ok = self.sack_offered and s.sack_permitted == true
  end

  --- The earliest timer running, or nil.
  function deadline(self): integer?
    local best: integer? = nil
    for _, at in ipairs({ self.rto_at or -1, self.persist_at or -1, self.delack_at or -1, self.wait_at or -1,
        self.keep_at or -1, self.stalled_at or -1, self.reo_at or -1, self.tlp_at or -1 }) do
      if at >= 0 and (best == nil or at < best) then best = at end
    end
    return best
  end

  --- Whether one of the timers runs to `at`.
  function runs(self, at: integer): boolean
    return self.rto_at == at or self.persist_at == at or self.delack_at == at or self.wait_at == at or
      self.keep_at == at or self.stalled_at == at or self.reo_at == at or self.tlp_at == at
  end

  --- Starts the keepalive timer if the stack runs one.
  function start_keepalive(self, now: integer)
    if self.keepalive <= 0 then return end
    local at = now + self.keepalive
    self.keep_at = at
    self:arm(at)
  end

  --- Handles a due keepalive timer. If the peer has been quiet for the keepalive interval with nothing in flight,
  --- sends a probe one before the window so the peer replies with an ACK (RFC 9293 3.8.4). Past [`KEEPALIVE_PROBES`]
  --- unanswered probes, the connection fails. A half-closed connection (FIN-WAIT-2) is probed too, as in Linux.
  function keep(self, now: integer)
    local state = self.state
    if state ~= "ESTABLISHED" and state ~= "CLOSE-WAIT" and state ~= "FIN-WAIT-1" and state ~= "FIN-WAIT-2" then
      return
    end
    local at: integer
    if self.snd_una ~= self.snd_max then
      -- Retransmissions find a silent peer.
      self.probes = 0
      at = now + self.keepalive
    elseif self.probes == 0 and now - self.heard_at < self.keepalive then
      at = self.heard_at + self.keepalive
    elseif self.probes >= KEEPALIVE_PROBES then
      self:reset("connection timed out", sys.ETIMEDOUT)
      return
    else
      self:emit(add(self.snd_una, -1), ACK, "")
      self.probes = self.probes + 1
      at = now + self.keepalive
    end
    self.keep_at = at
    self:arm(at)
  end

  --- Runs the timers due at `now`.
  function tick(self, now: integer)
    local wait_at = self.wait_at
    if wait_at ~= nil and wait_at <= now then
      self.wait_at = nil
      if self.state == "TIME-WAIT" then
        self:finish("")
      else
        -- FIN-WAIT-2 past its limit after a close, as Linux's
        -- tcp_fin_timeout ends it.
        self:reset("")
      end
      return
    end
    local reo_at = self.reo_at
    if reo_at ~= nil and reo_at <= now then
      self:find_lost(now)
      self:output(now)
    end
    local tlp_at = self.tlp_at
    if tlp_at ~= nil and tlp_at <= now then
      self.tlp_at = nil
      local due = self.tlp_due
      if due > now then
        self.tlp_at = due
        self:arm(due)
      elseif due > 0 and self:may_probe() then
        self:probe_tail(now)
      end
    end
    local rto_at = self.rto_at
    if rto_at ~= nil and rto_at <= now then
      self.rto_at = nil
      self.retries = self.retries + 1
      local state = self.state
      local limit = if state == "SYN-SENT" or state == "SYN-RECEIVED" then MAX_SYNS - 1 else MAX_RETRIES end
      if self.retries > limit then
        if state == "SYN-SENT" or state == "SYN-RECEIVED" then
          self:reset(Poll.TIMEOUT)
        else
          self:reset("connection timed out", sys.ETIMEDOUT)
        end
        return
      end
      if self.snd_una ~= self.snd_max then
        -- RFC 5681 3.1 (4), RFC 6298 5.5 to 5.7: back off, shrink the
        -- window to one segment, and send again from the oldest unacked.
        local flight = diff(self.snd_max, self.snd_una)
        self.ssthresh = math.max(flight // 2, 2 * self.snd_mss)
        self.cwnd = self.snd_mss
        self.avoided = 0
        self.recovering = false
        self.recover = self.snd_max
        self.dupacks = 0
        self.timing = false
        self:clear_sacked()
        self.rto = math.min(self.rto * 2, MAX_RTO)
        if self.sack_ok and self.una_at >= 0 then
          self.went_back = self:max_at()
          self.rack:start_over(self.una_at)
          self.high_rxt = self.una_at
          self.reo_at, self.tlp_end, self.tlp_due = nil, -1, 0
        end
        self.backed = true
        self.snd_nxt = self.snd_una
        if self.una_at < 0 then self.snd_nxt = self.iss end
        self:output(now)
      end
    end
    local persist_at = self.persist_at
    if persist_at ~= nil and persist_at <= now then
      self.persist_at = nil
      if self.snd_wnd == 0 and self:unsent() then
        if self.released and self.persist_backoff >= MAX_ORPHAN_PROBES then
          self:reset("connection timed out", sys.ETIMEDOUT)
          return
        end
        if self.unheard >= MAX_RETRIES then
          self:reset("connection timed out", sys.ETIMEDOUT)
          return
        end
        self.unheard = self.unheard + 1
        if self.una_at == self.written then
          -- Only the FIN is left, so send it as the probe. A peer that accepts a FIN at a shut window does not need
          -- to read first. It counts as sent only once acked, so if the peer drops it, ACKs continue from before it.
          self.fin_probed = true
          self:emit(self.snd_una, FIN | ACK, "")
        else
          -- A probe one before the window (as Linux sends one): the peer
          -- answers with an ACK that says its window.
          self:emit(add(self.snd_una, -1), ACK, "")
        end
        self.persist_backoff = self.persist_backoff + 1
        self:output(now)
      end
    end
    local delack_at = self.delack_at
    if delack_at ~= nil and delack_at <= now then
      self.delack_at = nil
      if self.unacked > 0 then
        self.ack_now = true
        self:output(now)
      end
    end
    local keep_at = self.keep_at
    if keep_at ~= nil and keep_at <= now then
      self.keep_at = nil
      self:keep(now)
    end
    local stalled_at = self.stalled_at
    if stalled_at ~= nil and stalled_at <= now then
      self.stalled_at = nil
      if self.state ~= "CLOSED" then self:output(now) end
    end
  end

  -- The owner's side.

  --- How many bytes a write may queue now.
  function room(self): integer
    return self.send_bytes - (self.written - math.max(self.una_at, 0))
  end

  --- Queues `data`, at most [`room`] bytes, to send, and sends what the
  --- windows allow.
  function push(self, data: string, now: integer)
    if #data == 0 then return end
    local last = self.send_last + 1
    self.send[last] = data
    self.send_at[last] = self.written
    self.send_last = last
    self.written = self.written + #data
    self:output(now)
  end

  --- Returns at most `most` bytes of in-order data, or nil if none has arrived.
  function take(self, most: integer, now: integer): string?
    if self.recv_len == 0 then return nil end
    local before = self:window()
    local from, to, last = self.recv_from, self.recv_to, self.recv_last
    -- Find the chunks to read (`first` to `upto`) and how much of the last chunk remains unread.
    local first = self.recv_first
    local upto = first
    local got = to[first]! - from[first]! + 1
    while got < most and upto < last do
      upto = upto + 1
      got = got + to[upto]! - from[upto]! + 1
    end
    local over = math.max(got - most, 0)
    got = got - over
    local ends = to[upto]! - over
    to[upto] = ends
    local chunk = self.recv[first]!
    if upto > first then
      chunk = raw.slices(self.recv, from, to, first, upto)
    elseif from[first]! ~= 1 or ends ~= #chunk then
      chunk = chunk:sub(from[first]!, ends)
    end
    if over > 0 then
      from[upto], to[upto] = ends + 1, ends + over
      upto = upto - 1
    end
    for i = first, upto do
      self.recv[i], from[i], to[i] = nil, nil, nil
    end
    -- Reset indices to the start when empty so the tables stay lists.
    if upto == last then self.recv_first, self.recv_last = 1, 0 else self.recv_first = upto + 1 end
    self.recv_len = self.recv_len - got
    -- Tell the peer of the room once it is worth a segment, or once the
    -- window it last heard of was shut or small (a window update).
    local after = self:window()
    local state = self.state
    if after > before and (state == "ESTABLISHED" or state == "FIN-WAIT-1" or state == "FIN-WAIT-2") then
      local advertised = diff(self.rcv_adv, self.rcv_nxt)
      if advertised < self.rcv_mss or after - advertised >= math.min(self.receive_bytes // 2, 2 * self.rcv_mss) then
        self.ack_now = true
        self:output(now)
      end
    end
    return chunk
  end

  --- Ends what this end sends: the FIN goes after what is queued.
  function shutdown_write(self, now: integer)
    if self.fin_queued then return end
    local state = self.state
    if state == "SYN-SENT" then
      self:finish("")
      return
    end
    if state == "CLOSED" or state == "TIME-WAIT" or state == "LAST-ACK" or state == "CLOSING" then
      return
    end
    self.fin_queued = true
    -- In SYN-RECEIVED, the FIN waits until the handshake ends, even though RFC 9293 3.10.4 sends it at once. Until
    -- then the SYN-ACK timer keeps running and ends the connection if the peer never finishes the handshake.
    if state == "ESTABLISHED" then
      self.state = "FIN-WAIT-1"
    elseif state == "CLOSE-WAIT" then
      self.state = "LAST-ACK"
    end
    self:output(now)
  end

  --- Drops what has arrived and is not read.
  function drop_unread(self)
    self.recv, self.recv_from, self.recv_to = {}, {}, {}
    self.recv_first, self.recv_last, self.recv_len = 1, 0, 0
  end

  --- Drops what has arrived and what comes after.
  function shutdown_read(self, now: integer)
    if self.read_shut then return end
    self.read_shut = true
    self:drop_unread()
    self.ack_now = true
    if self.state ~= "CLOSED" then self:output(now) end
  end

  --- Releases the connection for the owner. With unread data, resets the connection (RFC 1122 4.2.2.13). Otherwise
  --- closes the write side as [`shutdown_write`] does, and any data that arrives later resets it.
  function release(self, now: integer)
    if self.released then return end
    self.released = true
    if self.recv_len > 0 or self.state == "SYN-SENT" then
      self:reset("")
      return
    end
    self:shutdown_write(now)
    if self.state == "FIN-WAIT-2" then self:restart_wait(now) end
  end
end

local record tcp
  type State = State
  type Segment = Segment
  type Link = Link
  type Options = Options
  type Tcb = Tcb
  --- The words of a stack's wait outside a task.
  OUTSIDE: string
  --- Whether the sequence number `a` is past `b`.
  after: function(a: integer, b: integer): boolean
  --- Returns a reset from `source` to `destination` in reply to segment `s`, which no connection takes (RFC 9293
  --- 3.10.7.1). Returns nil for a reset, which is never answered.
  refusal: function(source: string, destination: string, s: Segment): string?
  --- The flag bits.
  FIN: integer
  SYN: integer
  RST: integer
  ACK: integer
end

--- A connection from `source`:`source_port` to `destination`:`destination_port`,
--- with its initial sequence number `iss`, before any segment.
function tcp.new(link: Link, key: string, source: string, source_port: integer, destination: string,
                 destination_port: integer, iss: integer, opts: Options): Tcb
  local scale = 0
  while scale < MAX_SCALE and (opts.receive_bytes >> scale) > MAX_WINDOW do scale = scale + 1 end
  local default = if #source == 4 then DEFAULT_MSS4 else DEFAULT_MSS6 end
  local tcb: Tcb = {
    link = link, source = source, source_port = source_port, destination = destination,
    destination_port = destination_port, state = "SYN-SENT", key = key, passive = false, listener = nil,
    iss = iss, snd_una = iss, snd_nxt = iss, snd_max = iss, snd_wnd = 0, snd_wl1 = 0, snd_wl2 = 0,
    max_snd_wnd = 0, una_at = -1, written = 0, send = {}, send_at = {}, send_first = 1, send_last = 0,
    send_cursor = 1, send_bytes = opts.send_bytes, fin_queued = false, snd_mss = default,
    rcv_mss = opts.mss - (if #source == 16 then 20 else 0 end),
    snd_scale = 0, rcv_scale = scale, scaling = false, sack_offered = opts.sack, sack_ok = false, sacked_at = {},
    sacked_end = {}, sacked_bytes = 0, high_rxt = 0, rack = rack.new(), rate = rate.new(), went_back = 0, sample_at = 0,
    tlp_end = -1, tlp_again = false, tlp_due = 0, backed = false, guessed = false, tlp_backoff = 0, cwnd = 10 * default, ssthresh = math.maxinteger,
    cut_at = 0, limited_at = iss, avoided = 0,
    dupacks = 0, recovering = false, recover = iss, srtt = 0, rttvar = 0, rto = INITIAL_RTO,
    retries = 0, timing = false, rtt_seq = 0, rtt_at = 0,
    irs = 0, rcv_nxt = 0, rcv_adv = 0, rcv_at = 0, recv = {}, recv_from = {}, recv_to = {}, recv_first = 1, recv_last = 0,
    recv_len = 0, receive_bytes = opts.receive_bytes, ooo_at = {}, ooo_data = {}, ooo_bytes = 0, runs_at = {}, runs_end = {}, ooo_fin = nil, ooo_last = -1,
    fin_received = false, read_shut = false, released = false, unacked = 0, ack_now = false,
    rto_at = nil, persist_at = nil, delack_at = nil, wait_at = nil, keep_at = nil, stalled_at = nil, reo_at = nil, tlp_at = nil, heard_at = 0, probes = 0,
    keepalive = opts.keepalive_ns, wait_since = 0, challenged_at = nil, persist_backoff = 0, unheard = 0, fin_probed = false,
    failure = "", errno = 0, waiters = Poll.waiters(OUTSIDE), queued = false,
  }
  return tcb
end

--- A connection a listener made for the SYN `s`, in SYN-RECEIVED, its
--- SYN-ACK sent.
function tcp.accepted(link: Link, key: string, source: string, destination: string, s: Segment,
                      iss: integer, opts: Options, now: integer, listener: integer): Tcb
  local tcb = tcp.new(link, key, source, s.destination_port, destination, s.source_port, iss, opts)
  tcb.passive = true
  tcb.listener = listener
  tcb.state = "SYN-RECEIVED"
  tcb.irs = s.seq
  tcb.rcv_nxt = add(s.seq, 1)
  tcb.rcv_adv = tcb.rcv_nxt
  tcb:take_syn_options(s)
  if not tcb.scaling then tcb.rcv_scale = 0 end
  tcb:output(now)
  return tcb
end

--- Starts an active open: the SYN is sent.
function tcp.open(tcb: Tcb, now: integer)
  tcb.timing, tcb.rtt_seq, tcb.rtt_at = true, add(tcb.iss, 1), now
  tcb:output(now)
end

--- Parses the segment in `bytes`, assuming its checksum is already checked. Returns nil and a reason if the header
--- does not fit. With `first` and `last`, reads that range of `bytes` in place, such as an IP packet's payload. The
--- segment's data is not copied, and remains a range of `bytes`.
function tcp.parse(bytes: string, first?: integer, last?: integer): (Segment) | (nil, string)
  local base = (first or 1) - 1
  local stop = last or #bytes
  if base < 0 or stop > #bytes then return nil, "a range past the bytes" end
  local n = stop - base
  if n < 20 then return nil, "shorter than a TCP header" end
  local source_port, destination_port, seq, ack, offset, flags, window =
    string.unpack(">I2I2I4I4BBI2", bytes, base + 1)
  local hlen = (offset >> 4) * 4
  if hlen < 20 or hlen > n then return nil, "a TCP header length that does not fit" end
  local mss: integer? = nil
  local scale: integer? = nil
  local sack_permitted = false
  local sacks: {integer}? = nil
  local at = base + 21
  local head_end = base + hlen
  while at <= head_end do
    local kind = string.byte(bytes, at)!
    if kind == 0 then break end
    if kind == 1 then
      at = at + 1
    else
      if at + 1 > head_end then break end
      local len = string.byte(bytes, at + 1)!
      if len < 2 or at + len - 1 > head_end then break end
      if kind == 2 and len == 4 then
        mss = string.unpack(">I2", bytes, at + 2)
      elseif kind == 3 and len == 3 then
        scale = string.byte(bytes, at + 2)!
      elseif kind == 4 and len == 2 then
        sack_permitted = true
      elseif kind == 5 and len >= 10 and (len - 2) % 8 == 0 then
        local edges: mut {integer} = {}
        for b = at + 2, at + len - 1, 4 do
          edges[#edges + 1] = string.unpack(">I4", bytes, b)
        end
        sacks = edges
      end
      at = at + len
    end
  end
  return {
    source_port = source_port, destination_port = destination_port, seq = seq, ack = ack, flags = flags,
    window = window, bytes = bytes, first = head_end + 1, last = stop, mss = mss, scale = scale,
    sack_permitted = sack_permitted, sacks = sacks,
  }
end

--- The data of the segment `s`, copied out.
function tcp.data(s: Segment): string
  return s.bytes:sub(s.first, s.last)
end

--- Whether the sequence number `a` is past `b`.
function tcp.after(a: integer, b: integer): boolean
  return diff(a, b) > 0
end

tcp.FIN = FIN
tcp.SYN = SYN
tcp.RST = RST
tcp.ACK = ACK

tcp.OUTSIDE = OUTSIDE
tcp.refusal = refusal

return tcp
