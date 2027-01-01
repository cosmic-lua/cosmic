--- A userspace TCP/IP stack for programs that join a network without a kernel interface (such as over a WireGuard
--- tunnel), like gVisor's netstack for Go's tsnet.
---
--- A [`Netstack.Stack`] holds its own IPv4 and IPv6 addresses. It takes whole IP packets in and emits whole IP
--- packets out, handling pings, UDP datagrams and TCP connections in between.
---
---     local stack = assert(Netstack.new({
---       addresses = { "100.64.0.5", "fd7a:115c:a1e0::5" },
---       output = function(head: string, rest: string, first: integer, last: integer) -- what goes out
---         tunnel_send(head .. rest:sub(first, last))
---       end,
---     }))
---     Poll.run(function()
---       Poll.spawn(function() stack:run() end) -- its timers
---       Poll.spawn(function() -- what comes in
---         while true do stack:input(tunnel_receive()) end
---       end)
---       local listener <close> = assert(stack:listen(80))
---       local conn <close> = assert(listener:accept())
---       -- ... what talks over conn ...
---     end)
---
--- Each connection is a [`Net.Conn`], so anything that works with a [`cosmic.net`] connection works here.
--- [`Net.serve`] and [`Server.serve`] accept a stack listener in `listening`. Inside a [`Poll.run`] task, reads,
--- writes and accepts yield to other tasks while waiting, just like [`cosmic.net`]. Outside a task, nothing feeds the
--- stack while a call waits, so any blocking call fails immediately ("timeout" for a 0 wait, "other" otherwise).
---
--- Outbound packets go to [`Netstack.Options`]'s `output` callback after the stack finishes its own work for a call,
--- so `output` can pass a packet straight to another stack's `input`. The stack reads time from its `clock`, so a
--- test can advance its own clock and call [`tick`] to drive retransmissions.
---
--- The stack neither sends nor reassembles fragments: datagrams are limited to the MTU, and incoming fragments are
--- dropped. TCP follows RFC 9293 with MSS and window scaling. On packet loss, the congestion window shrinks to the
--- path's capacity (like Westwood, or NewReno for a peer without SACK). Both TIME-WAIT and post-close FIN-WAIT-2 last
--- 1 second.
---
--- [`cosmic.http`]'s client sends requests over a stack connection when [`Http.Options.dial`] is set to the stack's
--- `dial`.
---
--- A connection's `peer` comes from the packet's source address, so the layer beneath must verify it. WireGuard must
--- drop any packet whose source is not in the sending peer's AllowedIPs (as wireguard-go does), or one peer could
--- impersonate another. The stack itself drops packets from addresses no peer can have: unspecified, loopback,
--- multicast, broadcast, IPv4-mapped IPv6, the stack's own addresses, and listener addresses
--- ([`Netstack.ListenOptions.addresses`]).

-- TODO: reassemble IPv4 and IPv6 fragments (RFC 791, RFC 8200 4.5), as
-- gVisor does for tsnet, for a peer whose MTU is past this stack's;
-- waits on a peer that sends one (Tailscale's own clients keep to 1280).
-- TODO: SYN cookies (RFC 4987), or a backlog counted per source, so one
-- peer sending SYNs it never completes cannot keep a listener's backlog
-- full; waits on tsnet's port, where the WireGuard layer names the peer
-- a packet came from and a limit can be per peer.
-- TODO: bound how many connections closed by their owner a stack holds
-- while they still send (Linux's tcp_max_orphans): a peer that opens
-- its window a byte at a time keeps each one going; waits on a limit
-- Net.serve and the tsnet port agree on.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Net = require("cosmic.net")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local String = require("cosmic.string")
local Connection = require("internal.cosmic.connection")
local Heap = require("internal.cosmic.heap")
local Tickers = require("internal.cosmic.ticker")
local tcp = require("cosmic.netstack.tcp")
local Waits = require("internal.cosmic.waits")

--- Checked before accept, receive or read takes a queued item. A call that finds queued data never waits (where
--- cancellation is otherwise checked), and a call whose wait just ended may be cancelled before continuing.
local task_cancelled = assert(Waits.cancelled, "netstack: cosmic.poll sets cancelled as it loads")

--- Called before accept or receive takes anything: a loop that always has
--- something queued never waits, so no other task could run to cancel it.
local give_way = assert(Waits.give_way, "netstack: cosmic.poll sets give_way as it loads")

--- The longest read a connection gives by default.
local DEFAULT_READ <const> = 64 * 1024
--- Queue entries a stack keeps to reuse, usually more than a burst queues at once.
local MAX_SPARE <const> = 64
--- Unread datagrams a UDP socket holds before dropping new ones.
local DATAGRAM_QUEUE <const> = 256
--- The first port of the ephemeral range (RFC 6335).
local EPHEMERAL <const> = 49152
--- What [`Netstack.new`] takes.
local record Options
  --- The stack's own numeric addresses, at most one IPv4 and one IPv6 (`100.64.0.5`, `fd7a:115c:a1e0::5`). The stack
  --- takes packets sent to these addresses and sends packets from them.
  addresses: {string}
  --- The largest packet the stack sends, from 1280 (the IPv6 minimum) to 65535. Defaults to 1280, matching a
  --- Tailscale interface.
  mtu?: integer
  --- Called with each packet the stack sends, after its work on the call that sent it is done. The packet is `head`
  --- followed by bytes `first` to `last` of `rest`. This avoids joining them when the output copies the packet anyway
  --- (such as a cipher's seal). `rest` may hold far more than that range, such as a whole connection write, so slice
  --- out the range if you keep it. When `head` is the whole packet, `rest` is "", from 1 to 0. `output` may call
  --- `input` on this stack or another.
  output: function(head: string, rest: string, first: integer, last: integer)
  --- How many more packets to `destination` (an address's 4 or 16 bytes) `output` can take now without dropping one.
  --- Nil means no limit. When `output` can take no more, a TCP connection holds its data unsent instead of losing it
  --- and waiting for retransmission, like Linux at a full device queue. [`Stack.writable`] resumes sending once there
  --- is room. Use this when `output` has its own queue, such as a relay connection.
  room?: function(destination: string): integer
  --- Called with the message of an error raised by the stack's own work, such as a defect triggered by a peer's
  --- packet. The stack drops the packet, ends the affected connection, and continues with the others. If one call
  --- hits several errors, `on_error` is called with the first. If nil, the call raises the error instead, and the
  --- stack stays usable for later calls.
  on_error?: function(message: string)
  --- Monotonic clock in nanoseconds. Defaults to [`Clock.monotonic_ns`]; a test can supply its own.
  clock?: function(): integer
  --- Seed for sequence numbers and ports, for tests that need the same packets each run. Nil draws from entropy.
  seed?: integer
  --- Maximum unread bytes each TCP connection buffers, which also sets its advertised window. Defaults to 256 KiB.
  receive_bytes?: integer
  --- Maximum unacknowledged written bytes each TCP connection buffers. Defaults to 1 MiB.
  send_bytes?: integer
  --- Maximum number of connections held in TIME-WAIT at once. Defaults to 4096. A connection that would enter
  --- TIME-WAIT past this limit ends immediately (like Linux past tcp_max_tw_buckets), so a peer closing many
  --- connections cannot hold more. A peer resending its FIN restarts TIME-WAIT, up to 4 times its length.
  time_wait_limit?: integer
  --- Idle time before a TCP connection sends a keepalive probe, and the interval between probes. After 9 unanswered
  --- probes, the connection fails with "connection timed out", ending connections whose peer vanished without a FIN
  --- or RST. Defaults to 60 seconds (a dead peer ends in 10 minutes; an idle connection probes once a minute). Set to
  --- 0 to disable. Raises if less than 0.
  keepalive_ns?: integer
  --- Whether TCP offers and accepts selective acknowledgments (RFC 2018). SACK recovers several segments lost from a
  --- window in one round trip and detects loss by send time rather than the retransmission timer (RACK-TLP, RFC
  --- 8985). Defaults to true; set to false so peers see a stack without SACK.
  sack?: boolean
end

--- What [`Stack.listen`] takes.
local record ListenOptions
  --- Maximum connections waiting in handshake or accept queue (128 by default). A SYN past this limit is dropped, and
  --- its sender retries.
  backlog?: integer
  --- Default timeout for `accept` and for each read and write on accepted connections. Nil means no limit.
  timeout_ns?: integer
  --- Extra numeric addresses beyond the stack's own where only this listener accepts connections (such as a Tailscale
  --- Service's addresses). The stack accepts TCP to these addresses while a listener holds them or an accepted
  --- connection remains open, and those connections send from them. A listener with `addresses` accepts nothing on
  --- the stack's own addresses; a listener without `addresses` accepts nothing on these.
  addresses?: {string}
end

--- What [`Stack.dial`] takes.
local record DialOptions
  --- Timeout for connecting and for each read and write. Nil means no limit beyond TCP's own (about a minute of
  --- SYNs).
  timeout_ns?: integer
end

--- Counts of what a stack has done, for a caller watching it.
local record Counts
  --- Packets taken by `input`, including those dropped there (malformed, bad checksum, another address, or a protocol
  --- not served).
  mut received: integer
  --- Of those, the packets dropped.
  mut dropped: integer
  --- Packets sent.
  mut sent: integer
  --- Why the last packet was dropped.
  mut why: string
end

--- A TCP connection of a stack, which carries the [`Net.Conn`] the
--- stack hands out ([`Connection.over`]). Its caller is that
--- connection, which has checked the arguments.
local class Conn is Connection.Carrier
  --- Internal: the stack.
  stack: Stack
  --- Internal: the connection's state machine.
  tcb: tcp.Tcb
  --- Internal: the timeout of each wait.
  mut limit?: integer
  --- Never present.
  skip?: function(Conn, n: integer): (true) | (nil, Failure)
  --- Internal: whether `close` has run.
  mut closed: boolean

  -- TODO: reset the connection when a Net.Conn is dropped unclosed, like the collector closes a socket. A finalizer
  -- would send a packet from wherever the collector runs, so this waits on a queue of dropped connections that the
  -- stack drains on its next call. That in turn waits on a caller that drops one (Net.serve and Server.serve close
  -- theirs).

  --- Sets the timeout in nanoseconds for a whole `read` or `write`, or nil for no limit. A peer sending segments with
  --- no data to read does not hold a read past the timeout.
  function set_timeout(self, wait_ns: integer?)
    self.limit = wait_ns
  end

  --- Returns up to `max_bytes` (64 KiB by default) of arrived data once available, or `false` once the peer ends what
  --- it sends. Returns nil and a [`Failure`] on error. A "timeout" or "cancelled" failure takes nothing, and a later
  --- read may succeed; a cancelled task fails even when data has arrived. After a reset, every later read fails with
  --- it.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local tcb = self.tcb
    local limit = self.limit
    local deadline = Clock.deadline(limit)
    while true do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      if self.closed then return nil, Failure.new("netstack: the connection is closed") end
      local stack = self.stack
      stack.depth = stack.depth + 1
      local ok, chunk = pcall(tcb.take, tcb, max_bytes or DEFAULT_READ, stack.clock())
      if not ok then stack:broke(tcb, chunk) end
      stack:settle()
      if ok and chunk is string then return chunk end
      if tcb.read_shut or tcb.fin_received then return false end
      if tcb.failure ~= "" then return nil, tcb:failed() end
      if tcb.state == "CLOSED" then return false end
      local waited, why = tcb.waiters:wait(Clock.left(deadline))
      if waited == nil then return nil, why end
    end
  end

  --- Sends all of `data`, waiting while the send buffer is full, up to the timeout in total. Returning nil and a
  --- [`Failure`] may leave part of `data` queued.
  function write(self, data: string): (true) | (nil, Failure)
    local tcb = self.tcb
    local limit = self.limit
    local deadline = Clock.deadline(limit)
    local at = 1
    while true do
      if self.closed then return nil, Failure.new("netstack: the connection is closed") end
      if tcb.failure ~= "" then return nil, tcb:failed() end
      if tcb.fin_queued or tcb.state == "CLOSED" then
        return nil, Failure.new("netstack: the connection is closed for writing")
      end
      if at > #data then return true end
      if tcb.state ~= "SYN-SENT" and tcb.state ~= "SYN-RECEIVED" then
        local room = tcb:room()
        if room > 0 then
          local piece = if at == 1 and #data <= room then data else data:sub(at, at + room - 1) end
          at = at + #piece
          local stack = self.stack
          stack.depth = stack.depth + 1
          local ok, err = pcall(tcb.push, tcb, piece, stack.clock())
          if not ok then stack:broke(tcb, err) end
          stack:settle()
          if not ok then return nil, tcb:failed() end
        end
      end
      -- The peer's ACKs and their wake may have arrived during the push (for example, a stack joined back to back).
      -- Wait only if there is still no room.
      if at <= #data and (tcb:room() <= 0 or tcb.state == "SYN-SENT" or tcb.state == "SYN-RECEIVED") then
        local ok, why = tcb.waiters:wait(Clock.left(deadline))
        if ok == nil then return nil, why end
      end
    end
  end

  --- Returns the peer's address and port as a "tcp" address.
  function peer(self): (Net.Address) | (nil, Failure)
    if self.closed then return nil, Failure.new("netstack: the connection is closed") end
    return Net.tcp(Packet.text(self.tcb.destination), self.tcb.destination_port)
  end

  --- Returns this end's address and port.
  function address(self): (Net.Address) | (nil, Failure)
    if self.closed then return nil, Failure.new("netstack: the connection is closed") end
    return Net.tcp(Packet.text(self.tcb.source), self.tcb.source_port)
  end

  --- Returns nil and a Failure, because a peer over a stack has no local user.
  function peer_user(self): (integer) | (nil, Failure)
    return nil, Failure.new("netstack: a stack connection has no peer user")
  end

  --- Returns nil and a Failure, because a peer over a stack has no local process.
  function peer_process(self): (integer) | (nil, Failure)
    return nil, Failure.new("netstack: a stack connection has no peer process")
  end

  --- Returns whether the peer has ended its stream or reset the connection, or this end has closed or shut down
  --- reading.
  function gone(self): boolean
    local tcb = self.tcb
    return self.closed or tcb.fin_received or tcb.read_shut or tcb.state == "CLOSED"
  end

  --- Waits until [`gone`], at most `timeout_ns`.
  function wait_gone(self, timeout_ns?: integer): (true) | (nil, Failure)
    while not self:gone() do
      local ok, why = self.tcb.waiters:wait(timeout_ns)
      if ok == nil then return nil, why end
    end
    if self.closed then return nil, Failure.new("netstack: the connection is closed") end
    return true
  end

  --- Shuts down one direction or both. "write" sends a FIN after queued data; "read" drops unread and future incoming
  --- data.
  function shutdown(self, how: Net.Shutdown): (true) | (nil, Failure)
    if self.closed then return nil, Failure.new("netstack: the connection is closed") end
    local stack = self.stack
    stack.depth = stack.depth + 1
    local tcb, now = self.tcb, stack.clock()
    if how == "read" or how == "both" then
      local ok, err = pcall(tcb.shutdown_read, tcb, now)
      if not ok then stack:broke(tcb, err) end
    end
    if how == "write" or how == "both" then
      local ok, err = pcall(tcb.shutdown_write, tcb, now)
      if not ok then stack:broke(tcb, err) end
    end
    stack:settle()
    tcb.waiters:wake()
    return true
  end

  --- Closes the connection. Queued writes are still sent, followed by a FIN. Unread data, or data that arrives later,
  --- resets the connection. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    local stack = self.stack
    stack.depth = stack.depth + 1
    local tcb = self.tcb
    local ok, err = pcall(tcb.release, tcb, stack.clock())
    if not ok then stack:broke(tcb, err) end
    stack:settle()
    tcb.waiters:wake()
    return true
  end

  --- Resets the connection at once, dropping what was not sent.
  function abort(self): (true) | (nil, Failure)
    if not self.closed then
      self.closed = true
      local stack = self.stack
      stack.depth = stack.depth + 1
      stack:cut(self.tcb, "")
      stack:settle()
    end
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- A TCP listener of a stack, created by [`Stack.listen`]. It accepts connections on its port at any of the stack's
--- addresses, or at [`ListenOptions.addresses`].
local class Listener is Net.Acceptor
  --- The stack's first address (or the first of this listener's own addresses) and the port.
  address: Net.Address
  --- Every address the listener listens on with its port, `address` first. For a listener on the stack's own
  --- addresses, this is `address` alone. An accepted connection reports the address it arrived on as its listener.
  all: {Net.Address}
  --- Internal: the bytes of its own addresses; nil for the stack's.
  addresses?: {string}
  --- Internal.
  stack: Stack
  --- Internal: the port, the backlog and the timeout of `accept`.
  port: integer
  --- Internal: see `port`.
  backlog: integer
  --- Internal: see `port`.
  mut limit?: integer
  --- Connections established and not yet accepted, in order.
  mut queue: mut {tcp.Tcb}
  --- Connections of this listener not yet accepted: handshaking or queued.
  mut pending: integer
  --- Internal: whether it still listens.
  mut open: boolean
  --- Internal: the tasks waiting in `accept`.
  waiters: Poll.Waiters

  --- Sets how long `accept` waits by default; nil for no limit.
  function set_timeout(self, wait_ns: integer?)
    Poll.checked_ns(wait_ns, "netstack", "timeout_ns", 2)
    self.limit = wait_ns
  end

  --- Returns the next connection, waiting up to `wait_ns` (or the listener's timeout). Returns nil and a [`Failure`]
  --- ("timeout", "cancelled", or "closed") if none arrives. A cancelled task fails even if a connection is ready,
  --- leaving that connection for the next call.
  function accept(self, wait_ns?: integer): (Net.Conn) | (nil, Failure)
    Poll.checked_ns(wait_ns, "netstack", "timeout_ns", 2)
    local wait = wait_ns or self.limit
    give_way()
    local deadline = Clock.deadline(wait)
    while true do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      if not self.open then return nil, Failure.closed("netstack: the listener is closed") end
      while #self.queue > 0 do
        local tcb = table.remove(self.queue, 1)!
        self.pending = self.pending - 1
        if tcb.state ~= "CLOSED" then
          local conn: Conn = { stack = self.stack, tcb = tcb, limit = self.limit, skip = nil, closed = false }
          local at = self.address
          for _, a in ipairs(self.all) do
            if Packet.address(a.host!) == tcb.source then at = a end
          end
          return Connection.over(conn, at, conn.limit)
        end
      end
      local ok, why = self.waiters:wait(Clock.left(deadline))
      if ok == nil then return nil, why end
    end
  end

  --- Stops listening and resets connections not yet accepted. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    if not self.open then return true end
    self.open = false
    local stack = self.stack
    local mine: mut {tcp.Tcb} = {}
    for _, tcb in pairs(stack.tcbs) do
      if tcb.listener == self.port and not tcb.queued and stack:listener_at(tcb.source, self.port) == self then
        mine[#mine + 1] = tcb
      end
    end
    local addresses = self.addresses
    if addresses == nil then
      stack.listeners[self.port] = nil
    else
      for _, bytes in ipairs(addresses) do
        stack.bound[bytes .. string.pack(">I2", self.port)] = nil
        stack:hold(bytes, -1)
      end
    end
    stack.depth = stack.depth + 1
    for _, tcb in ipairs(mine) do
      stack:cut(tcb, "")
    end
    for _, tcb in ipairs(self.queue) do
      stack:cut(tcb, "")
    end
    self.queue = {}
    stack:settle()
    self.waiters:wake()
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- A UDP socket of a stack, from [`Stack.datagram`].
local class Datagram
  --- Where it is bound: the stack's first address and the port.
  address: Net.Address
  --- Internal.
  stack: Stack
  --- Internal: the port, and the timeout of `receive`.
  port: integer
  --- Internal: see `port`.
  mut limit?: integer
  --- Internal: datagrams received and not yet taken, oldest first.
  queue: mut {Net.Packet}
  --- Internal: whether it is still bound.
  mut open: boolean
  --- Internal: the tasks waiting in `receive`.
  waiters: Poll.Waiters

  --- Sets how long `receive` waits by default; nil for no limit.
  function set_timeout(self, wait_ns: integer?)
    Poll.checked_ns(wait_ns, "netstack", "timeout_ns", 2)
    self.limit = wait_ns
  end

  --- Sends `data` as one datagram to `to`, a [`Net.udp`] address matching the family of one of the stack's addresses.
  --- Returns nil and a [`Failure`] if the socket is closed, the stack has no address of that family, or `data`
  --- exceeds one MTU packet.
  function send(self, data: string, to: Net.Address): (true) | (nil, Failure)
    if not self.open then return nil, Failure.new("netstack: the socket is closed") end
    local host, port = to.host, to.port
    if to.kind ~= "udp" or host == nil or port == nil or port < 0 or port > 65535 then
      error("netstack: destination must be a udp address from Net.udp", 2)
    end
    local destination = Packet.address(host)
    if destination == nil then
      return nil, Failure.new("netstack: " .. host .. " is not a numeric address")
    end
    local stack = self.stack
    local source = if #destination == 4 then stack.v4 else stack.v6 end
    if source == nil then
      return nil, Failure.new("netstack: the stack has no address of " .. host .. "'s family")
    end
    local most = stack.mtu - (if #destination == 4 then 20 else 40 end) - 8
    if #data > most then
      return nil, Failure.new("netstack: a datagram of " .. String.counted(#data, "byte") .. " exceeds the " ..
          tostring(most) .. " allowed by the MTU")
    end
    local length = 8 + #data
    local check = Packet.transport(source, destination, Packet.UDP,
      string.pack(">I2I2I2I2", self.port, port, length, 0), data, 1, #data)
    stack.depth = stack.depth + 1
    stack:send(destination, Packet.ip(source, destination, Packet.UDP,
      string.pack(">I2I2I2I2", self.port, port, length, check) .. data))
    stack:leave()
    return true
  end

  --- Returns the next datagram and its source address, waiting up to `wait_ns` (or the socket's timeout). Returns nil
  --- and a [`Failure`] if none arrives. A cancelled task fails even if a datagram is ready, leaving that datagram for
  --- the next call.
  function receive(self, wait_ns?: integer): (Net.Packet) | (nil, Failure)
    Poll.checked_ns(wait_ns, "netstack", "timeout_ns", 2)
    local wait = wait_ns or self.limit
    give_way()
    while true do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      if not self.open then return nil, Failure.new("netstack: the socket is closed") end
      if #self.queue > 0 then return table.remove(self.queue, 1)! end
      local ok, why = self.waiters:wait(wait)
      if ok == nil then return nil, why end
    end
  end

  --- Unbinds the socket. Safe to call more than once.
  function close(self)
    if not self.open then return end
    self.open = false
    self.stack.sockets[self.port] = nil
    self.waiters:wake()
  end

  function __close(self)
    self:close()
  end
end

--- A connection's timer in a stack's heap: the connection's key and when
--- it is due.
local record Due
  --- When the timer is due, on the stack's clock.
  at: integer
  --- The connection's key in [`Stack.tcbs`].
  key: string
end

--- Returns the entry at `i` of `heap`, which must exist.
local function due_at(heap: {integer: Due}, i: integer): Due
  return (assert(heap[i], "netstack: the timer heap holds an entry in every slot to its size"))
end

--- Whether timer `a` is due before `b`: the order of a stack's heap.
local function sooner(a: Due, b: Due): boolean
  return a.at < b.at
end

--- A packet waiting to go: `head`, then bytes `first` to `last` of
--- `rest`.
local record Queued
  --- Its headers, and data of its own where it is whole.
  mut head: string
  --- What holds the rest.
  mut rest: string
  --- The first byte of `rest` in the packet.
  mut first: integer
  --- The last, or less than `first` when there is none.
  mut last: integer
  --- The destination address's bytes.
  mut destination: string
end

--- A userspace TCP/IP stack, from [`Netstack.new`].
local class Stack
  --- What it has done: see [`Netstack.Counts`].
  counts: Counts
  --- Internal: the configuration.
  mtu: integer
  --- Internal: the IPv4 address's bytes, if it has one.
  v4?: string
  --- Internal: the IPv6 address's bytes, if it has one.
  v6?: string
  --- Internal: the clock every timer reads.
  clock: function(): integer
  --- Internal: where packets go: see [`Options.output`].
  output: function(head: string, rest: string, first: integer, last: integer)
  --- Internal: see [`Options.room`].
  room?: function(destination: string): integer
  --- Internal: see [`Options.on_error`].
  on_error?: function(message: string)
  --- Internal: the first error raised during the current call, for [`settle`], or nil if none.
  mut fault?: string
  --- Internal: keys of connections waiting for output room, in send order, and `stalling` as the set of them.
  mut stalled: mut {string}
  --- Internal: see `stalled`.
  mut stalling: mut {string: boolean}
  --- Internal: count of queued packets in `out` per destination (by address bytes), tracked when `room` is set.
  mut pending: mut {string: integer}
  --- Internal: what each TCP connection is made with.
  options: tcp.Options
  --- Internal: draws ports, and the key of [`isn`].
  draw: Rand.Source
  --- Internal: the SipHash key of [`isn`].
  secret: string
  --- Internal: packets waiting to go, from `out_first` to `out_last`.
  out: mut {integer: Queued}
  --- Internal: up to [`MAX_SPARE`] entries taken off `out`, for [`send`]
  --- to fill again.
  spare: mut {Queued}
  --- Internal: see `out`.
  mut out_first: integer
  --- Internal: see `out`.
  mut out_last: integer
  --- Internal: nesting depth of stack calls. Packets flush to `output` when `depth` returns to 0, and queue while
  --- `flushing` is true.
  mut depth: integer
  --- Internal: see `depth`.
  mut flushing: boolean
  --- Internal: connections by key, listeners and sockets by port.
  tcbs: mut {string: tcp.Tcb}
  --- Internal: see `tcbs`.
  listeners: mut {integer: Listener}
  --- Internal: listeners from [`ListenOptions.addresses`], keyed by address bytes and two port bytes. `held` counts
  --- how many of those listeners and their accepted connections hold each address.
  bound: mut {string: Listener}
  --- Internal: see `bound`.
  held: mut {string: integer}
  --- Internal: how many connections are in TIME-WAIT, and the most
  --- there may be.
  mut time_waiting: integer
  --- Internal: see `time_waiting`.
  time_wait_limit: integer
  --- Internal: see `tcbs`.
  sockets: mut {integer: Datagram}
  --- Internal: a min-heap of connection timer deadlines, ordered by `at`. Each running timer has an entry pushed when
  --- its Tcb arms it. An entry becomes stale when its connection ends or its timer moves, and is dropped when it
  --- reaches the top. [`deadline`] and [`tick`] find the earliest timer without scanning every connection.
  mut timers: mut {integer: Due}
  --- Internal: number of entries in `timers`, and the count kept after the last rebuild.
  mut timers_size: integer
  --- Internal: see `timers_size`.
  mut timers_kept: integer
  --- Internal: the timer loop [`run`] runs, which a newly armed timer wakes.
  ticker: Tickers.Ticker
  --- Internal: whether [`close`] has run.
  mut closed: boolean
  --- Internal: what its connections call it by.
  mut link: tcp.Link

  --- Internal: queues a packet to `destination` consisting of `head` followed by bytes `first` to `last` of `rest`
  --- (when given).
  function send(self, destination: string, head: string, rest?: string, first?: integer, last?: integer)
    local at = self.out_last + 1
    local more = rest or ""
    local from, to = first or 1, last or #more
    local q = table.remove(self.spare)
    if q == nil then
      q = { head = head, rest = more, first = from, last = to, destination = destination }
    else
      q.head, q.rest, q.first, q.last, q.destination = head, more, from, to, destination
    end
    self.out[at] = q
    self.out_last = at
    self.counts.sent = self.counts.sent + 1
    if self.room ~= nil then self.pending[destination] = (self.pending[destination] or 0) + 1 end
  end

  --- Internal: removes and returns the oldest packet from `out` (`head`, `rest`, `first`, `last`), which must be
  --- non-empty.
  function pop(self): string, string, integer, integer
    local at = self.out_first
    local q = self.out[at]!
    local head, rest, first, last = q.head, q.rest, q.first, q.last
    self.out[at] = nil
    self.out_first = at + 1
    if #self.spare < MAX_SPARE then
      -- Drop string references so they are not retained while cached.
      q.head, q.rest = "", ""
      self.spare[#self.spare + 1] = q
    end
    if self.room ~= nil then
      local to = q.destination
      local n = (self.pending[to] or 1) - 1
      if n > 0 then self.pending[to] = n else self.pending[to] = nil end
    end
    return head, rest, first, last
  end

  --- Internal: returns whether the output can take another packet to `destination` now, beyond those already queued
  --- for it in this call. Datagrams that WireGuard holds until its own call ends or a handshake completes are not
  --- counted; what the output holds past `room` absorbs them.
  function ready(self, destination: string): boolean
    local room = self.room
    if room == nil then return true end
    return room(destination) > (self.pending[destination] or 0)
  end

  --- Internal: marks the connection for `key` as waiting for output room.
  function stall(self, key: string)
    if self.stalling[key] == true then return end
    self.stalling[key] = true
    self.stalled[#self.stalled + 1] = key
  end

  --- Tells the stack that [`Options.output`] has room again. Connections waiting for output room send what they can,
  --- starting with the one that waited longest. Connections that sent data and still have more to send move behind
  --- those that did not send.
  function writable(self)
    if #self.stalled == 0 or self.closed then return end
    local keys = self.stalled
    self.stalled, self.stalling = {}, {}
    self.depth = self.depth + 1
    local now = self.clock()
    local sent: mut {string: boolean} = {}
    for _, key in ipairs(keys) do
      local tcb = self.tcbs[key]
      if tcb ~= nil and tcb.state ~= "CLOSED" then
        local before = tcb.snd_nxt
        local ok, err = pcall(tcb.output, tcb, now)
        if not ok then self:broke(tcb, err) end
        if tcb.snd_nxt ~= before then sent[key] = true end
      end
    end
    -- Those that sent go to the back, so that one with a wide window
    -- does not take all the room each time.
    local first: mut {string} = {}
    local last: mut {string} = {}
    for _, key in ipairs(self.stalled) do
      if sent[key] == true then last[#last + 1] = key else first[#first + 1] = key end
    end
    for _, key in ipairs(last) do
      first[#first + 1] = key
    end
    self.stalled = first
    self:settle()
  end

  --- Internal: ends a stack call. At the outermost call, flushes queued packets to `output`.
  function leave(self)
    self.depth = self.depth - 1
    if self.depth > 0 or self.flushing then return end
    self.flushing = true
    while self.out_first <= self.out_last do
      local ok, err = pcall(self.output, self:pop())
      if not ok then
        self.flushing = false
        error(err, 0)
      end
    end
    self.flushing = false
  end

  --- Internal: records `err` raised during stack work and drops `tcb` (if any), whose state may be partly updated.
  --- Also discards its unread data, which may be incomplete.
  function broke(self, tcb: tcp.Tcb?, err: any)
    if self.fault == nil then self.fault = tostring(err) end
    if tcb == nil then return end
    local _, _ = pcall(tcb.finish, tcb, "netstack: an error in the stack")
    -- If the error came from ending it, the above does nothing or raises.
    if self.tcbs[tcb.key] == tcb then self.tcbs[tcb.key] = nil end
    tcb:drop_unread()
    -- Makes reads fail instead of ending as if all data arrived.
    tcb.fin_received = false
    tcb.waiters:wake()
  end

  --- Internal: resets `tcb` with `why` as the failure message.
  function cut(self, tcb: tcp.Tcb, why: string)
    local ok, err = pcall(tcb.reset, tcb, why)
    if not ok then self:broke(tcb, err) end
  end

  --- Internal: ends a call like [`leave`], then passes any error recorded by [`broke`] to [`Options.on_error`], or
  --- raises it.
  function settle(self)
    local fault = self.fault
    if fault == nil then
      self:leave()
      return
    end
    self.fault = nil
    local ok, err = pcall(self.leave, self)
    local on_error = self.on_error
    if on_error == nil then error(fault, 0) end
    on_error(fault)
    if not ok then error(err, 0) end
  end

  --- Processes one whole IP `packet` from the network. Packets that are malformed or not for this stack are dropped
  --- and counted in `counts`. Pass `header` from [`Packet.parse`] if already parsed, or nil to parse it here.
  function input(self, packet: string, header?: Packet.Header)
    self.counts.received = self.counts.received + 1
    self.depth = self.depth + 1
    local ok, got = pcall(self.take, self, packet, header)
    if not ok then self:broke(nil, got) end
    local why = if ok and got is string then got else "an error in the stack" end
    if why ~= "" then
      self.counts.dropped = self.counts.dropped + 1
      self.counts.why = why
    end
    self:settle()
  end

  --- Internal: processes `packet`. Returns "" if accepted, or the reason it was dropped.
  function take(self, packet: string, parsed?: Packet.Header): string
    local header = parsed
    if header == nil then
      local read, bad = Packet.parse(packet)
      if read == nil then return bad.message end
      header = read
    end
    local destination = header.destination
    local protocol = header.protocol
    -- Only TCP is accepted for an address held by a listener or its connections.
    local foreign = destination ~= self.v4 and destination ~= self.v6
    if foreign and (protocol ~= Packet.TCP or self.held[destination] == nil) then
      return "not to this stack"
    end
    local source = header.source
    if source == self.v4 or source == self.v6 or self.held[source] ~= nil or Packet.martian(source) then
      return "not from a peer address"
    end
    if protocol == Packet.TCP then
      -- Read in place: nothing of the segment is copied.
      local first, last = header.first, header.last
      local pseudo = Packet.pseudo(source, destination, Packet.TCP, last - first + 1)
      if Packet.sum(packet, pseudo, first, last) ~= 0xffff then
        return "a bad TCP checksum"
      end
      local segment, why = tcp.parse(packet, first, last)
      if segment == nil then return why end
      return self:take_tcp(source, destination, segment, foreign)
    elseif protocol == Packet.UDP then
      return self:take_udp(source, destination, Packet.payload(header))
    elseif protocol == Packet.ICMP and header.version == 4 then
      return self:take_icmp(source, destination, Packet.payload(header), 8, 0)
    elseif protocol == Packet.ICMPV6 and header.version == 6 then
      return self:take_icmp(source, destination, Packet.payload(header), 128, 129)
    end
    return "protocol " .. tostring(protocol)
  end

  --- Internal: replies to an echo request (`request`) with an echo reply.
  function take_icmp(self, source: string, destination: string, payload: string, request: integer,
                     reply: integer): string
    if #payload < 8 then return "shorter than an ICMP header" end
    local pseudo = if #source == 16 then Packet.pseudo(source, destination, Packet.ICMPV6, #payload) else 0 end
    if Packet.checksum(payload, pseudo) ~= 0 then return "a bad ICMP checksum" end
    local kind, code = string.unpack("BB", payload)
    if kind ~= request then
      if kind == reply then return "" end
      return "ICMP type " .. tostring(kind)
    end
    if code ~= 0 then return "ICMP echo code " .. tostring(code) end
    if #payload + (if #source == 16 then 40 else 20 end) > self.mtu then
      return "echo request whose reply exceeds the MTU"
    end
    local rest = payload:sub(5)
    local protocol = if #source == 16 then Packet.ICMPV6 else Packet.ICMP end
    local check = Packet.transport(destination, source, protocol, string.pack("BBI2", reply, 0, 0), rest, 1, #rest)
    self:send(source, Packet.ip(destination, source, protocol, string.pack(">BBI2", reply, 0, check) .. rest))
    return ""
  end

  --- Internal: hands a datagram to the socket bound to its port.
  function take_udp(self, source: string, destination: string, payload: string): string
    if #payload < 8 then return "shorter than a UDP header" end
    local source_port, destination_port, length, check = string.unpack(">I2I2I2I2", payload)
    if length < 8 or length > #payload then return "a UDP length that does not fit" end
    if length < #payload then payload = payload:sub(1, length) end
    if check == 0 then
      if #source == 16 then return "an IPv6 UDP datagram without a checksum" end
    elseif Packet.checksum(payload, Packet.pseudo(source, destination, Packet.UDP, length)) ~= 0 then
      return "a bad UDP checksum"
    end
    local socket = self.sockets[destination_port]
    if socket == nil then return "no socket at UDP port " .. tostring(destination_port) end
    if #socket.queue >= DATAGRAM_QUEUE then return "a full UDP socket" end
    local datagram: Net.Packet = { data = payload:sub(9), address = Net.udp(Packet.text(source), source_port) }
    socket.queue[#socket.queue + 1] = datagram
    socket.waiters:wake()
    return ""
  end

  --- Internal: routes a TCP segment to its connection or listener, or refuses it. Returns "" if accepted or refused,
  --- or the reason it was dropped. `foreign` is true when `destination` is a held address rather than one of the
  --- stack's own.
  function take_tcp(self, source: string, destination: string, s: tcp.Segment, foreign: boolean): string
    local key = destination .. source .. string.pack(">I2I2", s.destination_port, s.source_port)
    local now = self.clock()
    local tcb = self.tcbs[key]
    if tcb ~= nil and tcb.state == "TIME-WAIT" and (s.flags & tcp.SYN) ~= 0 and (s.flags & tcp.ACK) == 0 and
        self:listener_at(destination, s.destination_port) ~= nil and tcp.after(s.seq, tcb.rcv_nxt) then
      -- A new connection reusing the port pair in TIME-WAIT with sequence numbers past the old one (RFC 9293 3.6.1).
      -- Any other SYN belongs to the old connection and is handled by TIME-WAIT.
      tcb:finish("")
      tcb = nil
    end
    if tcb ~= nil then
      local ok, err = pcall(tcb.input, tcb, s, now)
      if not ok then
        self:broke(tcb, err)
        return "an error in the stack"
      end
      return ""
    end
    local listener = self:listener_at(destination, s.destination_port)
    if listener ~= nil and (s.flags & (tcp.SYN | tcp.ACK | tcp.RST)) == tcp.SYN then
      if listener.pending >= listener.backlog then return "a full backlog" end
      local made = tcp.accepted(self.link, key, destination, source, s, self:isn(key),
        self.options, now, s.destination_port)
      if made.state ~= "CLOSED" then
        self.tcbs[key] = made
        listener.pending = listener.pending + 1
        if foreign then self:hold(destination, 1) end
      end
      return ""
    end
    local refusal = tcp.refusal(destination, source, s)
    if refusal ~= nil then
      self:send(source, Packet.ip(destination, source, Packet.TCP, refusal))
    end
    return ""
  end

  --- Internal: adds `by` to the count of listeners or connections holding `address` (its bytes), and drops it when
  --- none remain.
  function hold(self, address: string, by: integer)
    local held = (self.held[address] or 0) + by
    if held > 0 then self.held[address] = held else self.held[address] = nil end
  end

  --- Internal: returns the listener for `destination` (in bytes) and `port`, or nil if none.
  function listener_at(self, destination: string, port: integer): Listener?
    local bound = self.bound[destination .. string.pack(">I2", port)]
    if bound ~= nil then return bound end
    if destination == self.v4 or destination == self.v6 then return self.listeners[port] end
    return nil
  end

  --- Internal: pushes an entry into `timers` for `key`, due at `at`. Stale entries accumulate as timers move (one per
  --- ACK that restarts a retransmission timer). When the heap grows to twice what the last rebuild kept, it is
  --- rebuilt from entries whose timers still run. A rebuild drops entries for any Tcb not yet in `tcbs`. An accepted
  --- Tcb arms its SYN-ACK timer once before being added to `tcbs`, so the rebuild runs before pushing the new entry.
  function due(self, key: string, at: integer)
    if self.timers_size >= 2 * self.timers_kept + 64 then
      local heap: mut {integer: Due} = {}
      local kept = 0
      local held: mut {string: boolean} = {}
      for n = 1, self.timers_size do
        local entry = due_at(self.timers, n)
        local tcb = self.tcbs[entry.key]
        local id = entry.key .. string.pack("<i8", entry.at)
        if tcb ~= nil and tcb:runs(entry.at) and held[id] == nil then
          held[id] = true
          kept = kept + 1
          heap[kept] = entry
        end
      end
      Heap.make(heap, kept, sooner)
      self.timers, self.timers_size, self.timers_kept = heap, kept, kept
    end
    self.timers_size = self.timers_size + 1
    Heap.push(self.timers, self.timers_size, { at = at, key = key }, sooner)
  end

  --- Internal: returns the earliest still-running entry in `timers`, dropping stale entries above it, or nil if none
  --- run.
  function earliest(self): Due?
    while self.timers_size > 0 do
      local top = due_at(self.timers, 1)
      local tcb = self.tcbs[top.key]
      -- Not deadline() == at: in a tick, a later timer's entry comes up
      -- while the Tcb's earlier timer is still set, and is no less due.
      if tcb ~= nil and tcb:runs(top.at) then return top end
      self:drop_earliest()
    end
    return nil
  end

  --- Internal: removes the top entry from `timers`, which must be non-empty.
  function drop_earliest(self)
    local _ = Heap.pop(self.timers, self.timers_size, sooner)
    self.timers_size = self.timers_size - 1
  end

  --- Returns when the next timer is due on the stack's clock, or nil if none are running.
  function deadline(self): integer?
    local top = self:earliest()
    if top == nil then return nil end
    return top.at
  end

  --- Runs the timers due now: retransmissions, delayed ACKs, window
  --- probes, keepalive probes, TIME-WAIT's end.
  function tick(self)
    self.depth = self.depth + 1
    local now = self.clock()
    local due: mut {tcp.Tcb} = {}
    local seen: mut {string: boolean} = {}
    while true do
      local top = self:earliest()
      if top == nil or top.at > now then break end
      self:drop_earliest()
      if seen[top.key] == nil then
        seen[top.key] = true
        due[#due + 1] = self.tcbs[top.key]!
      end
    end
    for _, tcb in ipairs(due) do
      local ok, err = pcall(tcb.tick, tcb, now)
      if not ok then self:broke(tcb, err) end
    end
    self:settle()
  end

  --- Runs the stack's timers in a [`Poll.run`] task until the stack closes or the task is cancelled, calling [`tick`]
  --- at each [`deadline`].
  function run(self)
    self.ticker:run(self.clock, function(): integer? return self:deadline() end, function()
      self:tick()
    end)
  end

  -- TODO: TCP timestamps (RFC 7323) and RFC 6191's TIME-WAIT reuse by
  -- them, for a port pair reused after a connection that sent faster
  -- than the ISN clock moves; waits on a service that reconnects so.

  --- Internal: returns the RFC 6528 initial sequence number for `key` (local address, peer address, local port, peer
  --- port). It adds a 64 ns clock (matching Linux) to a keyed hash of those four fields. A new connection on the same
  --- port pair starts past the old connection's sequence numbers, which a peer in TIME-WAIT requires before accepting
  --- the SYN, unless the old connection averaged more than about 15 MB/s.
  function isn(self, key: string): integer
    local tag: integer = string.unpack("<I4", Hash.siphash(self.secret, key))
    return (self.clock() // 64 + tag) & 0xffffffff
  end

  --- Returns a free ephemeral port for an active open or a port-0 socket, or nil if none is free.
  function ephemeral(self, taken: function(port: integer): boolean): integer?
    local start = self.draw:int(EPHEMERAL, 65535)
    for i = 0, 65535 - EPHEMERAL do
      local port = EPHEMERAL + (start - EPHEMERAL + i) % (65536 - EPHEMERAL)
      if not taken(port) then return port end
    end
    return nil
  end

  --- Listens for TCP connections at `port` (0 to let the stack choose) on every stack address, or only on
  --- `opts.addresses`. Returns nil and a [`Failure`] if the port is taken there, or if `opts.addresses` is empty or
  --- contains an address that is not numeric, is the stack's own, no peer could reach, or is repeated.
  function listen(self, port: integer, opts?: ListenOptions): (Listener) | (nil, Failure)
    opts = opts or {}
    if port < 0 or port > 65535 then error("netstack: port must be 0 to 65535", 2) end
    Poll.checked_ns(opts.timeout_ns, "netstack", "timeout_ns", 2)
    if self.closed then return nil, Failure.new("netstack: the stack is closed") end
    local addresses: mut {string}? = nil
    local given = opts.addresses
    if given ~= nil then
      if #given == 0 then return nil, Failure.new("netstack: listener addresses list is empty") end
      local list: mut {string} = {}
      local seen: mut {string: boolean} = {}
      for _, text in ipairs(given) do
        local bytes = Packet.address(text)
        if bytes == nil then
          return nil, Failure.new("netstack: " .. text .. " is not a numeric address")
        end
        if bytes == self.v4 or bytes == self.v6 then
          return nil, Failure.new("netstack: " .. text .. " is the stack's own address: listen without addresses")
        end
        if Packet.martian(bytes) then
          return nil, Failure.new("netstack: " .. text .. " is not reachable by a peer")
        end
        if seen[bytes] == true then
          return nil, Failure.new("netstack: " .. text .. " is given twice")
        end
        seen[bytes] = true
        list[#list + 1] = bytes
      end
      addresses = list
    end
    local function taken(p: integer): boolean
      if addresses == nil then return self.listeners[p] ~= nil end
      for _, bytes in ipairs(addresses) do
        if self.bound[bytes .. string.pack(">I2", p)] ~= nil then return true end
      end
      return false
    end
    if port == 0 then
      local chosen = self:ephemeral(taken)
      if chosen == nil then return nil, Failure.new("netstack: no port is free") end
      port = chosen
    end
    if taken(port) then
      return nil, Failure.new("netstack: TCP port " .. tostring(port) .. " is taken")
    end
    local all: mut {Net.Address} = {}
    for _, bytes in ipairs(addresses or { self.v4 or self.v6 or "" }) do
      all[#all + 1] = Net.tcp(Packet.text(bytes), port)
    end
    local listener: Listener = {
      address = all[1]!, all = all, addresses = addresses, stack = self, port = port,
      backlog = opts.backlog or 128, limit = opts.timeout_ns, queue = {}, pending = 0, open = true,
      waiters = Poll.waiters(tcp.OUTSIDE),
    }
    if addresses == nil then
      self.listeners[port] = listener
    else
      for _, bytes in ipairs(addresses) do
        self.bound[bytes .. string.pack(">I2", port)] = listener
        self:hold(bytes, 1)
      end
    end
    return listener
  end

  --- Binds a UDP socket at `port` (0 to let the stack choose) on every stack address. Returns nil and a [`Failure`]
  --- if the port is taken.
  function datagram(self, port: integer): (Datagram) | (nil, Failure)
    if port < 0 or port > 65535 then error("netstack: port must be 0 to 65535", 2) end
    if self.closed then return nil, Failure.new("netstack: the stack is closed") end
    if port == 0 then
      local chosen = self:ephemeral(function(p: integer): boolean return self.sockets[p] ~= nil end)
      if chosen == nil then return nil, Failure.new("netstack: no port is free") end
      port = chosen
    end
    if self.sockets[port] ~= nil then
      return nil, Failure.new("netstack: UDP port " .. tostring(port) .. " is taken")
    end
    local socket: Datagram = {
      address = Net.udp(Packet.text(self.v4 or self.v6 or ""), port), stack = self, port = port, limit = nil,
      queue = {}, open = true, waiters = Poll.waiters(tcp.OUTSIDE),
    }
    self.sockets[port] = socket
    return socket
  end

  --- Starts a TCP connection to numeric `host` at `port`, sends SYN, and returns immediately. The first read or write
  --- waits for the handshake. Returns nil and a [`Failure`] if the stack has no address of `host`'s family. Raises if
  --- `host` is not a numeric address, `port` is outside 1 to 65535, or `timeout_ns` is less than 0.
  function open(self, host: string, port: integer, opts?: DialOptions): (Net.Conn) | (nil, Failure)
    local conn, why = self:opened(host, port, opts)
    if conn == nil then return nil, why end
    return Connection.over(conn, nil, conn.limit)
  end

  --- Internal: returns the underlying connection for [`open`]. Errors are raised at the caller of [`open`] or
  --- [`dial`].
  function opened(self, host: string, port: integer, opts?: DialOptions): (Conn) | (nil, Failure)
    opts = opts or {}
    local destination = Packet.address(host)
    if destination == nil then error("netstack: " .. host .. " is not a numeric address", 3) end
    if port < 1 or port > 65535 then error("netstack: dial port must be 1 to 65535", 3) end
    Poll.checked_ns(opts.timeout_ns, "netstack", "timeout_ns", 3)
    if self.closed then return nil, Failure.new("netstack: the stack is closed") end
    local source = if #destination == 4 then self.v4 else self.v6 end
    if source == nil then
      return nil, Failure.new("netstack: the stack has no address of " .. host .. "'s family")
    end
    local function key_of(p: integer): string
      return source .. destination .. string.pack(">I2I2", p, port)
    end
    local local_port = self:ephemeral(function(p: integer): boolean
      return self.tcbs[key_of(p)] ~= nil
    end)
    if local_port == nil then return nil, Failure.new("netstack: no port is free") end
    local key = key_of(local_port)
    local tcb = tcp.new(self.link, key, source, local_port, destination, port, self:isn(key),
      self.options)
    self.tcbs[key] = tcb
    self.depth = self.depth + 1
    local ok, err = pcall(tcp.open, tcb, self.clock())
    if not ok then self:broke(tcb, err) end
    self:settle()
    local conn: Conn = { stack = self, tcb = tcb, limit = opts.timeout_ns, skip = nil, closed = false }
    return conn
  end

  --- Connects to numeric `host` at `port`, waiting up to `opts.timeout_ns` for the handshake. Returns nil and a
  --- [`Failure`] on failure: "connection refused" on a reset, or "timeout" if there is no reply. Raises as [`open`]
  --- does.
  function dial(self, host: string, port: integer, opts?: DialOptions): (Net.Conn) | (nil, Failure)
    local conn, why = self:opened(host, port, opts)
    if conn == nil then return nil, why end
    local tcb = conn.tcb
    local limit = conn.limit
    local deadline = Clock.deadline(limit)
    while tcb.state == "SYN-SENT" or tcb.state == "SYN-RECEIVED" do
      local ok, waiting = tcb.waiters:wait(Clock.left(deadline))
      if ok == nil then
        local _, _ = conn:abort()
        return nil, waiting
      end
    end
    if tcb.failure ~= "" then return nil, tcb:failed() end
    if tcb.state == "CLOSED" then
      return nil, Failure.new("netstack: the connection closed as it opened")
    end
    return Connection.over(conn, nil, conn.limit)
  end

  --- Resets every connection whose remote address (in bytes) satisfies `lost`, because it leads elsewhere now. Each
  --- connection fails with `why`.
  function reset_to(self, lost: function(address: string): boolean, why: string)
    local cut: mut {tcp.Tcb} = {}
    for _, tcb in pairs(self.tcbs) do
      if lost(tcb.destination) then cut[#cut + 1] = tcb end
    end
    self.depth = self.depth + 1
    for _, tcb in ipairs(cut) do
      self:cut(tcb, why)
    end
    self:settle()
  end

  --- Closes the stack. Resets every connection, closes every listener and socket, and ends all waits on the stack.
  --- Safe to call more than once.
  function close(self)
    if self.closed then return end
    self.closed = true
    self.ticker:stop()
    self.depth = self.depth + 1
    for _, tcb in pairs(self.tcbs) do
      self:cut(tcb, "netstack: the stack is closed")
    end
    self:settle()
    local listening: mut {Listener} = {}
    for _, listener in pairs(self.listeners) do
      listening[#listening + 1] = listener
    end
    for _, listener in pairs(self.bound) do
      listening[#listening + 1] = listener
    end
    for _, listener in ipairs(listening) do
      local _, _ = listener:close()
    end
    for _, socket in pairs(self.sockets) do
      socket:close()
    end
  end
end

local record Netstack
  type Options = Options
  type ListenOptions = ListenOptions
  type DialOptions = DialOptions
  type Counts = Counts
  type Stack = Stack
  type Listener = Listener
  type Datagram = Datagram
  --- Internal type backing a stack's [`Net.Conn`], named for the methods that take it.
  type Conn = Conn
  --- An entry of a stack's timer heap: internal.
  type Due = Due
  --- A packet of a stack's queue: internal.
  type Queued = Queued
end

--- Returns the link that connections use to call `stack`.
local function link_of(stack: Stack): tcp.Link
  return {
    emit = function(source: string, destination: string, head: string, data: string, first: integer, last: integer)
      local ip = Packet.header(source, destination, Packet.TCP, #head + last - first + 1)
      if last < first then
        stack:send(destination, ip .. head)
      else
        stack:send(destination, ip .. head, data, first, last)
      end
    end,
    ready = function(destination: string): boolean return stack:ready(destination) end,
    stalled = function(key: string) stack:stall(key) end,
    armed = function(key: string, at: integer)
      stack:due(key, at)
      stack.ticker:armed(at)
    end,
    established = function(key: string)
      local tcb = stack.tcbs[key]
      if tcb == nil then return end
      local port = tcb.listener
      if port == nil then
        -- A simultaneous open: this end dialed, and the dial waits.
        tcb.waiters:wake()
        return
      end
      local listener = stack:listener_at(tcb.source, port)
      if listener == nil then return end
      tcb.queued = true
      listener.queue[#listener.queue + 1] = tcb
      listener.waiters:wake()
    end,
    closed = function(key: string)
      local tcb = stack.tcbs[key]
      if tcb == nil then return end
      stack.tcbs[key] = nil
      if tcb.source ~= stack.v4 and tcb.source ~= stack.v6 then stack:hold(tcb.source, -1) end
      local port = tcb.listener
      if port == nil then return end
      local listener = stack:listener_at(tcb.source, port)
      if listener == nil then return end
      if not tcb.queued then
        listener.pending = listener.pending - 1
        return
      end
      -- A connection that closes before it is accepted leaves the queue, discarding what it received.
      for i, waiting in ipairs(listener.queue) do
        if waiting == tcb then
          table.remove(listener.queue, i)
          listener.pending = listener.pending - 1
          return
        end
      end
    end,
    time_wait = function(entering: boolean): boolean
      if not entering then
        stack.time_waiting = stack.time_waiting - 1
        return true
      end
      if stack.time_waiting >= stack.time_wait_limit then return false end
      stack.time_waiting = stack.time_waiting + 1
      return true
    end,
  }
end

--- Placeholder link that does nothing until a stack creates its own.
local UNLINKED: tcp.Link = {
  emit = function(_source: string, _destination: string, _head: string, _data: string) end,
  ready = function(_destination: string): boolean return true end,
  stalled = function(_key: string) end,
  armed = function(_key: string, _at: integer) end,
  established = function(_key: string) end,
  closed = function(_key: string) end,
  time_wait = function(_entering: boolean): boolean return false end,
}

--- Returns a stack configured by `opts`. Returns nil and a [`Failure`] if an address is not a numeric IPv4 or IPv6
--- address, if two addresses share a family, or if no address is given. Raises if the MTU or a buffer size is out of
--- range.
function Netstack.new(opts: Options): (Stack) | (nil, Failure)
  local mtu = opts.mtu or 1280
  if mtu < 1280 or mtu > 65535 then error("netstack: mtu must be 1280 to 65535", 2) end
  local v4, v6: string?, string? = nil, nil
  for _, text in ipairs(opts.addresses) do
    local bytes = Packet.address(text)
    if bytes == nil then
      return nil, Failure.new("netstack: " .. text .. " is not a numeric address")
    end
    if #bytes == 4 then
      if v4 ~= nil then
        return nil, Failure.new("netstack: a stack accepts at most one IPv4 address")
      end
      v4 = bytes
    else
      if v6 ~= nil then
        return nil, Failure.new("netstack: a stack accepts at most one IPv6 address")
      end
      v6 = bytes
    end
  end
  if v4 == nil and v6 == nil then return nil, Failure.new("netstack: a stack needs an address") end
  local receive_bytes = opts.receive_bytes or (256 * 1024)
  local send_bytes = opts.send_bytes or (1024 * 1024)
  if receive_bytes < 1024 or receive_bytes > 0x3fffffff then
    error("netstack: receive_bytes must be 1024 to 2^30", 2)
  end
  if send_bytes < 1024 then error("netstack: send_bytes must be at least 1024", 2) end
  local time_wait_limit = opts.time_wait_limit or 4096
  if time_wait_limit < 0 then error("netstack: time_wait_limit must be at least 0", 2) end
  local keepalive_ns = opts.keepalive_ns or Clock.seconds(60)
  if keepalive_ns < 0 then error("netstack: keepalive_ns must be at least 0", 2) end
  local seed = opts.seed
  local secret: string
  if seed == nil then
    -- The ISN key comes from entropy directly: ports drawn below expose the generator's output to peers, and Rand's
    -- generator is not cryptographic.
    secret = assert(Rand.entropy(16))
    seed = string.unpack("<i8", assert(Rand.entropy(8)))
  else
    local d = Rand.new(seed ~ 0x5ec7e7)
    secret = string.pack(">I4I4I4I4", d:int(0, 0xffffffff), d:int(0, 0xffffffff), d:int(0, 0xffffffff),
      d:int(0, 0xffffffff))
  end
  local draw = Rand.new(seed)
  local stack: Stack = {
    counts = { received = 0, dropped = 0, sent = 0, why = "" }, mtu = mtu, v4 = v4, v6 = v6,
    clock = opts.clock or Clock.monotonic_ns, output = opts.output, room = opts.room, on_error = opts.on_error, fault = nil, stalled = {}, stalling = {}, pending = {},
    options = {
      receive_bytes = receive_bytes, send_bytes = send_bytes, mss = mtu - 40,
      keepalive_ns = keepalive_ns, sack = opts.sack ~= false,
    },
    draw = draw, secret = secret, out = {}, spare = {}, out_first = 1, out_last = 0, depth = 0, flushing = false, tcbs = {},
    listeners = {}, bound = {}, held = {}, sockets = {}, timers = {}, timers_size = 0, timers_kept = 0, time_waiting = 0, time_wait_limit = time_wait_limit, ticker = Tickers.new(), closed = false,
    link = UNLINKED,
  }
  stack.link = link_of(stack)
  return stack
end

return Netstack
