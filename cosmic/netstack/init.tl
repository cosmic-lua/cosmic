--- A TCP/IP stack in userspace: a [`Netstack.Stack`] holds addresses of
--- its own, IPv4 and IPv6, takes whole IP packets in and gives whole IP
--- packets out, and between the two it answers pings, carries UDP
--- datagrams and runs TCP connections -- what gVisor's netstack is to Go's
--- tsnet, for a program that joins a network with no kernel interface
--- (a WireGuard tunnel carries the packets).
---
---     local stack = assert(Netstack.new({ addresses = { "100.64.0.5", "fd7a:115c:a1e0::5" } }))
---     Poll.run(function()
---       Poll.spawn(function() stack:run() end) -- its timers
---       Poll.spawn(function() -- what goes out
---         while true do tunnel_send(assert(stack:next_packet())) end
---       end)
---       Poll.spawn(function() -- what comes in
---         while true do stack:input(tunnel_receive()) end
---       end)
---       local listener <close> = assert(stack:listen(80))
---       local conn <close> = assert(listener:accept())
---       -- ... what talks over conn ...
---     end)
---
--- A connection is a [`Net.Conn`], so what serves or speaks over a
--- [`cosmic.net`] connection does over this one: [`Net.serve`] and
--- [`Server.serve`] take a stack's listener in `listening`. Its reads,
--- writes and accepts wait as [`cosmic.net`]'s do in a task of
--- [`Poll.run`], the run's other tasks going on meanwhile; outside a task
--- nothing would feed the stack while one waited, so there a call that
--- would wait fails at once ("timeout" for a wait of 0, else "other").
---
--- Packets go out to `output` where [`Netstack.Options`] gives one, called
--- once the stack's own work on a call is done (so `output` may hand a
--- packet straight to another stack's `input`); otherwise they queue for
--- [`next_packet`] and [`packets`]. Time is the stack's `clock`, so a test
--- that moves its own clock and calls [`tick`] runs retransmissions as it
--- likes.
---
--- No fragment is sent or reassembled: a datagram is held to the MTU,
--- and a fragment that comes is dropped. TCP takes RFC 9293 with MSS and
--- window scaling, a window that a loss cuts to what the path carries
--- (much as Westwood's; NewReno's to a peer without SACK), and a TIME-WAIT,
--- and a FIN-WAIT-2 after a close, of 1 second.
---
--- [`cosmic.http`]'s client sends a request over a stack connection
--- when [`Http.Options.dial`] is the stack's `dial`.
---
--- A packet's source is what a connection's `peer` says, so the layer
--- beneath must vouch for it: WireGuard is to drop a packet whose source
--- is not among the AllowedIPs of the peer it came from, as
--- wireguard-go does, or one peer could speak as another. The stack
--- itself drops a packet from no address a peer could have: the
--- unspecified address, the loopback, multicast or broadcast, an
--- IPv4-mapped IPv6 address, one of the stack's own, or one a listener
--- holds ([`Netstack.ListenOptions.addresses`]).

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

--- Asked each time before accept, receive or read takes what is queued: one that finds
--- something there never waits, where a cancel is otherwise seen, and
--- one whose wait has ended may be cancelled before it goes on.
local task_cancelled = assert(Waits.cancelled, "netstack: cosmic.poll sets cancelled as it loads")

--- Called before accept or receive takes anything: a loop that always has
--- something queued never waits, so no other task could run to cancel it.
local give_way = assert(Waits.give_way, "netstack: cosmic.poll sets give_way as it loads")

--- The longest read a connection gives by default.
local DEFAULT_READ <const> = 64 * 1024
--- Packets a stack made without `output` holds unsent before it drops
--- what it sends: TCP sends again what is lost.
local OUT_QUEUE <const> = 4096
--- Entries of its queue a stack keeps to fill again: more than a burst
--- queues at once, mostly.
local MAX_SPARE <const> = 64
--- Datagrams a UDP socket holds unread before it drops what comes.
local DATAGRAM_QUEUE <const> = 256
--- The first port of the ephemeral range (RFC 6335).
local EPHEMERAL <const> = 49152
--- Whether `source`, an address's bytes, is none a peer could send
--- from: unspecified, "this network" (0/8), the loopback, multicast or
--- broadcast (224/4 and past), IPv6's ::/96 (unspecified, loopback,
--- IPv4-compatible) or IPv4-mapped ::ffff:0:0/96, or IPv6 multicast.
local function martian(source: string): boolean
  local first = string.byte(source, 1)!
  if #source == 4 then return first == 0 or first == 127 or first >= 224 end
  if first == 0xff then return true end
  local prefix = source:sub(1, 10)
  if prefix ~= string.rep("\0", 10) then return false end
  local mark = source:sub(11, 12)
  return mark == "\0\0" or mark == "\xff\xff"
end

--- What [`Netstack.new`] takes.
local record Options
  --- The stack's own numeric addresses, at most one IPv4 and one IPv6
  --- (`100.64.0.5`, `fd7a:115c:a1e0::5`): the packets it takes are
  --- those sent to one of them, and what it sends comes from them.
  addresses: {string}
  --- The largest packet it sends, from 1280 (IPv6's least) to 65535;
  --- 1280 by default, as a Tailscale interface's is.
  mtu?: integer
  --- Called with each packet the stack sends, once its work on the call
  --- that sent it is done; nil, with no [`output_parts`], to queue them
  --- for [`Stack.next_packet`]. It may call another stack's `input`, or
  --- this one's.
  output?: function(packet: string)
  --- In place of `output`: called with each packet in two parts, `head`
  --- and then bytes `first` to `last` of `rest`, so that a way out that
  --- copies the packet anyway (a cipher's seal) need not have it joined
  --- first. `rest` may hold far more than the packet's range of it, such
  --- as all of a write to the connection, so what keeps it a while should
  --- cut the range out; it is "", from 1 to 0, where `head` is all of the
  --- packet. A stack takes one of the two, not both.
  output_parts?: function(head: string, rest: string, first: integer, last: integer)
  --- How many more packets to `destination` (an address's 4 or 16
  --- bytes) `output` (or [`output_parts`]) takes now without dropping
  --- one; nil for no limit.
  --- Where it takes no more, a TCP connection holds its data unsent, as
  --- Linux's does at a full device queue, rather than losing it and
  --- waiting out a retransmission; [`Stack.writable`] has it send once
  --- there is room. For a way out with a queue of its own, as a relay's
  --- connection has.
  room?: function(destination: string): integer
  --- Called with the message of an error the stack's own work raised, a
  --- defect that a peer's packet may have reached, once the stack has
  --- dropped the packet and ended the connection at fault; it goes on
  --- with the others. Where one call meets several, the first is told.
  --- Nil to have the call raise the error instead, the stack as fit for
  --- the next.
  on_error?: function(message: string)
  --- The time, in nanoseconds of a monotonic clock:
  --- [`Clock.monotonic_ns`] by default. A test gives its own.
  clock?: function(): integer
  --- Draws sequence numbers and ports from this seed, for a test that
  --- must see the same packets each run; nil to draw from entropy.
  seed?: integer
  --- What each TCP connection holds of what has arrived and not been
  --- read, and so the window it advertises: 256 KiB by default.
  receive_bytes?: integer
  --- What each TCP connection holds of what was written and not acked:
  --- 256 KiB by default.
  send_bytes?: integer
  --- How many connections TIME-WAIT holds at once: 4096 by default.
  --- A connection that would enter TIME-WAIT past them ends at once,
  --- as Linux's past tcp_max_tw_buckets, so a peer that closes many
  --- connections holds no more. A peer re-sending its FIN restarts
  --- TIME-WAIT, up to 4 times its length.
  time_wait_limit?: integer
  --- How long a TCP connection is quiet before it sends a keepalive
  --- probe, and how long between probes; past 9 unanswered it fails
  --- "connection timed out", so that one whose peer vanished without a
  --- FIN or RST ends. 60 seconds by default, so that a dead peer's
  --- connection ends in 10 minutes and an idle one sends a probe a
  --- minute; 0 for none. Raises for less than 0.
  keepalive_ns?: integer
  --- Whether TCP offers and takes selective acknowledgments (RFC 2018),
  --- which recover several segments lost from a window in one round
  --- trip, and with which a lost segment is found by when it went and
  --- not by the retransmission timer (RACK-TLP, RFC 8985): true by
  --- default; false for a stack whose peers see none, as one without
  --- them.
  sack?: boolean
end

--- What [`Stack.listen`] takes.
local record ListenOptions
  --- How many connections may wait, handshaking or to be accepted
  --- (128 by default); a SYN past them is dropped, and its sender tries
  --- again.
  backlog?: integer
  --- How long `accept` waits, and then each read and write of the
  --- connections it gives; nil for no limit.
  timeout_ns?: integer
  --- Numeric addresses past the stack's own, at which this listener
  --- alone takes connections (a Tailscale Service's addresses): the
  --- stack takes TCP to them while a listener holds them, or a
  --- connection taken there lasts, and those connections send from
  --- them. A listener with `addresses` takes nothing at the stack's own
  --- addresses; one with none takes nothing at these.
  addresses?: {string}
end

--- What [`Stack.dial`] takes.
local record DialOptions
  --- How long connecting waits, and then each read and write; nil for
  --- no limit but TCP's own (about a minute of SYNs).
  timeout_ns?: integer
end

--- Counts of what a stack has done, for a caller watching it.
local record Counts
  --- Packets taken by `input`, and dropped there: malformed, of a bad
  --- checksum, to another address, or of a protocol not served.
  mut received: integer
  --- Of those, the packets dropped.
  mut dropped: integer
  --- Packets sent.
  mut sent: integer
  --- Packets dropped on their way out: a stack without `output` or
  --- [`output_parts`] whose queue for [`Stack.next_packet`] was full.
  mut unsent: integer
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

  -- TODO: reset the connection of a Net.Conn dropped unclosed, as a
  -- socket's is closed by the collector; a finalizer here would send a
  -- packet from wherever the collector runs, so it waits on a queue of
  -- dropped connections the stack drains at its next call, which waits
  -- on a caller that drops one (Net.serve and Server.serve close theirs).

  --- Sets how long a whole `read` or `write` may take, in nanoseconds;
  --- nil for no limit. A peer that sends segments with nothing to read
  --- in them does not hold a read past it.
  function set_timeout(self, wait_ns: integer?)
    self.limit = wait_ns
  end

  --- What has arrived, at most `max_bytes` (64 KiB by default), once
  --- something has; `false` once the peer has ended what it sends. Nil
  --- and a [`Failure`]: "timeout" or "cancelled" takes nothing, and a
  --- later read may succeed; a cancelled task's fails so even where
  --- something has arrived. A reset is every read's after.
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

  --- Sends all of `data`, waiting while the send buffer is full, at most
  --- the timeout in all. Nil and a [`Failure`] may leave part of it
  --- queued.
  function write(self, data: string): (true) | (nil, Failure)
    local tcb = self.tcb
    local limit = self.limit
    local deadline = Clock.deadline(limit)
    local at = 1
    while true do
      if self.closed then return nil, Failure.new("netstack: the connection is closed") end
      if tcb.failure ~= "" then return nil, tcb:failed() end
      if tcb.fin_queued or tcb.state == "CLOSED" then
        return nil, Failure.new("netstack: the connection is shut for writing")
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
      -- The peer's ACKs may have come within the push (a peer that
      -- answers at once, as a stack joined back to back does), and
      -- their wake with them: wait only where there is still no room.
      if at <= #data and (tcb:room() <= 0 or tcb.state == "SYN-SENT" or tcb.state == "SYN-RECEIVED") then
        local ok, why = tcb.waiters:wait(Clock.left(deadline))
        if ok == nil then return nil, why end
      end
    end
  end

  --- The peer's address and port, as a "tcp" address.
  function peer(self): (Net.Address) | (nil, Failure)
    if self.closed then return nil, Failure.new("netstack: the connection is closed") end
    return Net.tcp(Packet.text(self.tcb.destination), self.tcb.destination_port)
  end

  --- This end's address and port.
  function address(self): (Net.Address) | (nil, Failure)
    if self.closed then return nil, Failure.new("netstack: the connection is closed") end
    return Net.tcp(Packet.text(self.tcb.source), self.tcb.source_port)
  end

  --- Nil and a Failure: a peer over a stack has no user here.
  function peer_user(self): (integer) | (nil, Failure)
    return nil, Failure.new("netstack: a stack connection's peer has no user here")
  end

  --- Whether the peer has ended what it sends or reset the connection,
  --- or it was closed or its reading shut here.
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

  --- Ends one direction or both: "write" sends a FIN after what is
  --- queued; "read" drops what has come and what comes.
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

  --- Closes the connection: what was written still goes, then a FIN;
  --- unread data, or data that comes after, resets it. Safe to call
  --- more than once.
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

--- A TCP listener of a stack, from [`Stack.listen`]: it takes
--- connections to its port at any of the stack's addresses, or at the
--- addresses of its [`ListenOptions.addresses`].
local class Listener is Net.Acceptor
  --- Where it listens: the stack's first address, or the first of its
  --- own addresses, and the port.
  address: Net.Address
  --- Every address it listens at with the port, `address` first: for a
  --- listener of the stack's own addresses, `address` alone. A
  --- connection it takes names the one it came to as its listener.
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

  --- The next connection, waiting as long as `wait_ns` (this call's, or
  --- the listener's). Nil and a [`Failure`] where none comes: "timeout",
  --- "cancelled", or "closed" for a closed listener. A cancelled task's
  --- call fails so even where a connection is there to take, and leaves
  --- it to the next call.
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

  --- Stops listening: connections not yet accepted are reset. Safe to
  --- call more than once.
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

  --- Sends `data` as one datagram to `to`, a [`Net.udp`] address of the
  --- family of one of the stack's addresses. Nil and a [`Failure`] where
  --- it cannot go: a closed socket, no address of that family, or more
  --- than one packet of the MTU holds.
  function send(self, data: string, to: Net.Address): (true) | (nil, Failure)
    if not self.open then return nil, Failure.new("netstack: the socket is closed") end
    local host, port = to.host, to.port
    if to.kind ~= "udp" or host == nil or port == nil or port < 0 or port > 65535 then
      error("netstack: a datagram is sent to a udp address, from Net.udp", 2)
    end
    local destination = Packet.address(host)
    if destination == nil then
      return nil, Failure.new("netstack: " .. host .. " is no numeric address")
    end
    local stack = self.stack
    local source = if #destination == 4 then stack.v4 else stack.v6 end
    if source == nil then
      return nil, Failure.new("netstack: the stack has no address of " .. host .. "'s family")
    end
    local most = stack.mtu - (if #destination == 4 then 20 else 40 end) - 8
    if #data > most then
      return nil, Failure.new("netstack: a datagram of " .. String.counted(#data, "byte") .. " is past the " ..
          tostring(most) .. " the MTU holds")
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

  --- The next datagram, with the address it came from, waiting as long
  --- as `wait_ns` (this call's or the socket's). Nil and a [`Failure`]
  --- where none comes. A cancelled task's call fails so even where a
  --- datagram is there to take, and leaves it to the next call.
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

--- The entry at `i` of a heap that holds one there.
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
  --- The last, less than `first` where none is.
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
  --- Internal: where packets go, if not to the queue.
  output?: function(packet: string)
  --- Internal: see [`Options.output_parts`].
  output_parts?: function(head: string, rest: string, first: integer, last: integer)
  --- Internal: see [`Options.room`].
  room?: function(destination: string): integer
  --- Internal: see [`Options.on_error`].
  on_error?: function(message: string)
  --- Internal: the first error the stack's work raised in the call under
  --- way, for [`settle`]; nil for none.
  mut fault?: string
  --- Internal: the keys of connections holding data for want of room
  --- on the way out, in the order they are to send, and the set of them.
  mut stalled: mut {string}
  --- Internal: see `stalled`.
  mut stalling: mut {string: boolean}
  --- Internal: how many packets of `out` go to each destination, by
  --- its address's bytes, while there is a `room` to count against.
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
  --- Internal: how deep the stack's own calls are; packets go to
  --- `output` once it is back to 0, and while `flushing` they queue.
  mut depth: integer
  --- Internal: see `depth`.
  mut flushing: boolean
  --- Internal: connections by key, listeners and sockets by port.
  tcbs: mut {string: tcp.Tcb}
  --- Internal: see `tcbs`.
  listeners: mut {integer: Listener}
  --- Internal: listeners of [`ListenOptions.addresses`], by an address's
  --- bytes and the port's two; and how many of them, and of the
  --- connections they took, hold each address.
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
  --- Internal: tasks waiting for a packet, and the timer task.
  out_waiters: Poll.Waiters
  --- Internal: a min-heap of when a connection's timer is due, by `at`.
  --- Each running timer has an entry, pushed when its Tcb arms it; an
  --- entry goes stale when its connection ends or its timer moves, and is
  --- dropped when it reaches the top. [`deadline`] and [`tick`] take the
  --- earliest without looking at every connection.
  mut timers: mut {integer: Due}
  --- Internal: how many entries `timers` holds, and held after its last
  --- rebuild.
  mut timers_size: integer
  --- Internal: see `timers_size`.
  mut timers_kept: integer
  --- Internal: the timer loop [`run`] runs, which a newly armed timer wakes.
  ticker: Tickers.Ticker
  --- Internal: whether [`close`] has run.
  mut closed: boolean
  --- Internal: what its connections call it by.
  mut link: tcp.Link

  --- Internal: queues the packet of `head` and then bytes `first` to
  --- `last` of `rest`, where given, to go to `destination`.
  function send(self, destination: string, head: string, rest?: string, first?: integer, last?: integer)
    if self.output == nil and self.output_parts == nil and self.out_last - self.out_first + 1 >= OUT_QUEUE then
      self.counts.unsent = self.counts.unsent + 1
      return
    end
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

  --- Internal: takes the oldest packet off `out`, which holds one: its
  --- head, its rest and the range of that.
  function pop(self): string, string, integer, integer
    local at = self.out_first
    local q = self.out[at]!
    local head, rest, first, last = q.head, q.rest, q.first, q.last
    self.out[at] = nil
    self.out_first = at + 1
    if #self.spare < MAX_SPARE then
      -- What it held is not kept till it is filled again.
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

  --- Internal: takes the oldest packet off `out` as [`pop`] does, whole.
  function pop_whole(self): string
    local head, rest, first, last = self:pop()
    return if last < first then head else head .. rest:sub(first, last) end
  end

  --- Internal: whether the way out takes another packet to
  --- `destination` now, past those to it queued to go at the end of this
  --- call. Datagrams WireGuard holds until its own call ends, or until a
  --- handshake completes, are not counted: what the way out keeps past
  --- its room absorbs them.
  function ready(self, destination: string): boolean
    local room = self.room
    if room == nil then return true end
    return room(destination) > (self.pending[destination] or 0)
  end

  --- Internal: the connection of `key` holds data for want of room.
  function stall(self, key: string)
    if self.stalling[key] == true then return end
    self.stalling[key] = true
    self.stalled[#self.stalled + 1] = key
  end

  --- Tells the stack that the way out ([`Options.output`] or
  --- [`Options.output_parts`]) has room
  --- again: each connection that held data for want of it sends what it
  --- can, the one that waited longest first, those that sent and still
  --- hold data then after those that did not.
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

  --- Internal: ends one of the stack's own calls; at the outermost,
  --- hands the queued packets to `output`, or wakes a task waiting for
  --- them.
  function leave(self)
    self.depth = self.depth - 1
    if self.depth > 0 or self.out_first > self.out_last then return end
    local output, parts = self.output, self.output_parts
    if output == nil and parts == nil then
      self.out_waiters:wake()
      return
    end
    if self.flushing then return end
    self.flushing = true
    while self.out_first <= self.out_last do
      local ok, err: boolean, any
      if parts ~= nil then
        ok, err = pcall(parts, self:pop())
      else
        ok, err = pcall(output!, self:pop_whole())
      end
      if not ok then
        self.flushing = false
        error(err, 0)
      end
    end
    self.flushing = false
  end

  --- Internal: notes `err`, which the stack's work raised, and drops the
  --- connection `tcb` it was on, whose state may be half changed, with
  --- what it held unread, which may miss a part.
  function broke(self, tcb: tcp.Tcb?, err: any)
    if self.fault == nil then self.fault = tostring(err) end
    if tcb == nil then return end
    local _, _ = pcall(tcb.finish, tcb, "netstack: an error in the stack")
    -- Where the error was in ending it, the above does nothing, or raises.
    if self.tcbs[tcb.key] == tcb then self.tcbs[tcb.key] = nil end
    tcb:drop_unread()
    -- A read then fails, not ends as if all had come.
    tcb.fin_received = false
    tcb.waiters:wake()
  end

  --- Internal: resets the connection `tcb`, `why` its failure.
  function cut(self, tcb: tcp.Tcb, why: string)
    local ok, err = pcall(tcb.reset, tcb, why)
    if not ok then self:broke(tcb, err) end
  end

  --- Internal: ends a call as [`leave`] does, then hands the error noted
  --- by [`broke`], if any, to [`Options.on_error`], or raises it.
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

  --- Takes `packet`, one whole IP packet from the network. What is not
  --- for the stack, or malformed, is dropped and counted in `counts`.
  --- `header` is what [`Packet.parse`] read off it, from a caller that
  --- has parsed it; nil to parse it here.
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

  --- Internal: takes `packet`; "" where it was taken, else why it was
  --- dropped.
  function take(self, packet: string, parsed?: Packet.Header): string
    local header = parsed
    if header == nil then
      local read, bad = Packet.parse(packet)
      if read == nil then return bad.message end
      header = read
    end
    local destination = header.destination
    local protocol = header.protocol
    -- At an address a listener or a connection it took holds, TCP alone
    -- is taken.
    local foreign = destination ~= self.v4 and destination ~= self.v6
    if foreign and (protocol ~= Packet.TCP or self.held[destination] == nil) then
      return "not to this stack"
    end
    local source = header.source
    if source == self.v4 or source == self.v6 or self.held[source] ~= nil or martian(source) then
      return "from no peer's address"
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

  --- Internal: answers an echo request (`request`) with an echo reply.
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
      return "an echo request whose reply is past the MTU"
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

  --- Internal: routes a TCP segment to its connection or listener, or
  --- refuses it: "" where it was taken or refused, else why it was
  --- dropped. `foreign` says `destination` is none of the stack's own,
  --- but one held.
  function take_tcp(self, source: string, destination: string, s: tcp.Segment, foreign: boolean): string
    local key = destination .. source .. string.pack(">I2I2", s.destination_port, s.source_port)
    local now = self.clock()
    local tcb = self.tcbs[key]
    if tcb ~= nil and tcb.state == "TIME-WAIT" and (s.flags & tcp.SYN) ~= 0 and (s.flags & tcp.ACK) == 0 and
        self:listener_at(destination, s.destination_port) ~= nil and tcp.after(s.seq, tcb.rcv_nxt) then
      -- A new connection on the pair of ports TIME-WAIT holds, its
      -- sequence numbers past the old one's (RFC 9293 3.6.1); any other
      -- SYN is the old connection's, which TIME-WAIT answers.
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

  --- Internal: counts `by` more (or fewer) listeners or connections
  --- holding `address` (its bytes), which is forgotten at none.
  function hold(self, address: string, by: integer)
    local held = (self.held[address] or 0) + by
    if held > 0 then self.held[address] = held else self.held[address] = nil end
  end

  --- Internal: the listener that takes a connection to `destination`
  --- (an address's bytes) at `port`, if any.
  function listener_at(self, destination: string, port: integer): Listener?
    local bound = self.bound[destination .. string.pack(">I2", port)]
    if bound ~= nil then return bound end
    if destination == self.v4 or destination == self.v6 then return self.listeners[port] end
    return nil
  end

  --- The next packet the stack sends, waiting for one as long as
  --- `wait_ns` (nil for no limit) where none is queued: for a stack made
  --- without `output`. Nil and a [`Failure`] where none comes.
  function next_packet(self, wait_ns?: integer): (string) | (nil, Failure)
    while true do
      if self.out_first <= self.out_last then return self:pop_whole() end
      if self.closed then return nil, Failure.new("netstack: the stack is closed") end
      local ok, why = self.out_waiters:wait(wait_ns)
      if ok == nil then return nil, why end
    end
  end

  --- Every packet queued to go, oldest first, taken without waiting.
  function packets(self): {string}
    local all: mut {string} = {}
    while self.out_first <= self.out_last do
      all[#all + 1] = self:pop_whole()
    end
    return all
  end

  --- Internal: puts an entry in `timers` for the connection of `key`,
  --- due at `at`. Stale entries pile up as timers move (one per ACK that
  --- restarts a retransmission timer), so when the heap has grown to
  --- twice what its last rebuild kept, it is made again from the entries
  --- whose timers still run, a sort of what it held. A rebuild drops the
  --- entry of a Tcb the stack does not hold yet: an accepted Tcb arms its
  --- SYN-ACK's timer once before it is put in `tcbs`, and the rebuild
  --- comes before that push.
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

  --- Internal: the earliest entry of `timers` still running, with the
  --- stale ones above it dropped; nil when none runs.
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

  --- Internal: takes the top entry off `timers`, which holds one.
  function drop_earliest(self)
    local _ = Heap.pop(self.timers, self.timers_size, sooner)
    self.timers_size = self.timers_size - 1
  end

  --- When the next timer is due, on the stack's clock; nil when none runs.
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

  --- Runs the stack's timers, in a task of [`Poll.run`], until the stack
  --- is closed or the task cancelled: [`tick`] at each [`deadline`].
  function run(self)
    self.ticker:run(self.clock, function(): integer? return self:deadline() end, function()
      self:tick()
    end)
  end

  -- TODO: TCP timestamps (RFC 7323) and RFC 6191's TIME-WAIT reuse by
  -- them, for a port pair reused after a connection that sent faster
  -- than the ISN clock moves; waits on a service that reconnects so.

  --- Internal: the initial sequence number of the connection keyed
  --- `key` (this end's address, the peer's, this end's port, the peer's),
  --- as RFC 6528 draws one: a clock ticking every 64 ns, as Linux's
  --- does, plus a keyed hash of the four. A new connection on a port
  --- pair so starts past the sequence numbers of the last one, which a
  --- peer still holding that one in TIME-WAIT needs before it takes the
  --- new SYN, unless the last one carried more than about 15 MB a second
  --- of its life.
  function isn(self, key: string): integer
    local tag: integer = string.unpack("<I4", Hash.siphash(self.secret, key))
    return (self.clock() // 64 + tag) & 0xffffffff
  end

  --- A new port for an active open or a socket at port 0.
  function ephemeral(self, taken: function(port: integer): boolean): integer?
    local start = self.draw:int(EPHEMERAL, 65535)
    for i = 0, 65535 - EPHEMERAL do
      local port = EPHEMERAL + (start - EPHEMERAL + i) % (65536 - EPHEMERAL)
      if not taken(port) then return port end
    end
    return nil
  end

  --- Listens for TCP connections at `port` (0 for one the stack chooses)
  --- on every address of the stack, or at `opts.addresses` alone. Nil
  --- and a [`Failure`] where the port is taken there, or where
  --- `opts.addresses` is empty, or one of them is not numeric, is the
  --- stack's own, is none a peer could reach, or is given twice.
  function listen(self, port: integer, opts?: ListenOptions): (Listener) | (nil, Failure)
    opts = opts or {}
    if port < 0 or port > 65535 then error("netstack: a port is from 0 to 65535", 2) end
    Poll.checked_ns(opts.timeout_ns, "netstack", "timeout_ns", 2)
    if self.closed then return nil, Failure.new("netstack: the stack is closed") end
    local addresses: mut {string}? = nil
    local given = opts.addresses
    if given ~= nil then
      if #given == 0 then return nil, Failure.new("netstack: a listener's addresses are none") end
      local list: mut {string} = {}
      local seen: mut {string: boolean} = {}
      for _, text in ipairs(given) do
        local bytes = Packet.address(text)
        if bytes == nil then
          return nil, Failure.new("netstack: " .. text .. " is no numeric address")
        end
        if bytes == self.v4 or bytes == self.v6 then
          return nil, Failure.new("netstack: " .. text .. " is the stack's own address: listen without addresses")
        end
        if martian(bytes) then
          return nil, Failure.new("netstack: " .. text .. " is no address a peer could reach")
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

  --- Binds a UDP socket at `port` (0 for one the stack chooses) on every
  --- address of the stack. Nil and a [`Failure`] where the port is taken.
  function datagram(self, port: integer): (Datagram) | (nil, Failure)
    if port < 0 or port > 65535 then error("netstack: a port is from 0 to 65535", 2) end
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

  --- Starts a TCP connection to `host` (numeric) at `port` and returns it
  --- at once, its SYN sent: its first read or write waits for the
  --- handshake. Nil and a [`Failure`] where the stack has no address of
  --- `host`'s family. Raises for a `host` that is no numeric address, a
  --- `port` not from 1 to 65535, or a `timeout_ns` less than 0.
  function open(self, host: string, port: integer, opts?: DialOptions): (Net.Conn) | (nil, Failure)
    local conn, why = self:opened(host, port, opts)
    if conn == nil then return nil, why end
    return Connection.over(conn, nil, conn.limit)
  end

  --- Internal: [`open`]'s connection, its carrier. What it raises is put
  --- on the caller of [`open`] or [`dial`].
  function opened(self, host: string, port: integer, opts?: DialOptions): (Conn) | (nil, Failure)
    opts = opts or {}
    local destination = Packet.address(host)
    if destination == nil then error("netstack: " .. host .. " is no numeric address", 3) end
    if port < 1 or port > 65535 then error("netstack: a port to dial is from 1 to 65535", 3) end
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

  --- Connects to `host` (numeric) at `port`, waiting for the handshake
  --- as long as `opts.timeout_ns`. Nil and a [`Failure`] where it fails:
  --- "connection refused" for a reset, "timeout" for no answer. Raises as
  --- [`open`] does.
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

  --- Resets every connection whose far address, in bytes, `lost` holds
  --- for: it leads elsewhere now. `why` is what they fail with.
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

  --- Closes the stack: every connection is reset, every listener and
  --- socket closed, and waits on it end. Safe to call more than once.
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
    self.out_waiters:wake()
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
  --- What carries a stack's [`Net.Conn`]: internal, named for the
  --- methods that take it.
  type Conn = Conn
  --- An entry of a stack's timer heap: internal.
  type Due = Due
  --- A packet of a stack's queue: internal.
  type Queued = Queued
end

--- What the connections of `stack` call it by.
local function link_of(stack: Stack): tcp.Link
  return {
    emit = function(source: string, destination: string, head: string, data: string, first: integer, last: integer)
      local ip = Packet.header(source, destination, Packet.TCP, #head + last - first + 1)
      if last < first then
        stack:send(destination, ip .. head)
      elseif stack.output_parts ~= nil then
        stack:send(destination, ip .. head, data, first, last)
      else
        stack:send(destination, ip .. head .. data:sub(first, last))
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
      -- One that ends before it is accepted leaves the queue, and with
      -- it what it had received.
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

--- A link that does nothing, which a stack holds until its own is made.
local UNLINKED: tcp.Link = {
  emit = function(_source: string, _destination: string, _head: string, _data: string) end,
  ready = function(_destination: string): boolean return true end,
  stalled = function(_key: string) end,
  armed = function(_key: string, _at: integer) end,
  established = function(_key: string) end,
  closed = function(_key: string) end,
  time_wait = function(_entering: boolean): boolean return false end,
}

--- A stack as `opts` says. Nil and a [`Failure`] for an address that is no
--- numeric IPv4 or IPv6 address, two of one family, or none; raises for
--- an MTU or a buffer out of range.
function Netstack.new(opts: Options): (Stack) | (nil, Failure)
  local mtu = opts.mtu or 1280
  if mtu < 1280 or mtu > 65535 then error("netstack: mtu is from 1280 to 65535", 2) end
  local v4, v6: string?, string? = nil, nil
  for _, text in ipairs(opts.addresses) do
    local bytes = Packet.address(text)
    if bytes == nil then
      return nil, Failure.new("netstack: " .. text .. " is no numeric address")
    end
    if #bytes == 4 then
      if v4 ~= nil then return nil, Failure.new("netstack: a stack holds one IPv4 address") end
      v4 = bytes
    else
      if v6 ~= nil then return nil, Failure.new("netstack: a stack holds one IPv6 address") end
      v6 = bytes
    end
  end
  if v4 == nil and v6 == nil then return nil, Failure.new("netstack: a stack needs an address") end
  local receive_bytes = opts.receive_bytes or (256 * 1024)
  local send_bytes = opts.send_bytes or (256 * 1024)
  if receive_bytes < 1024 or receive_bytes > 0x3fffffff then
    error("netstack: receive_bytes is from 1024 to 2^30", 2)
  end
  if send_bytes < 1024 then error("netstack: send_bytes is from 1024", 2) end
  if opts.output ~= nil and opts.output_parts ~= nil then
    error("netstack: a stack takes output or output_parts, not both", 2)
  end
  local time_wait_limit = opts.time_wait_limit or 4096
  if time_wait_limit < 0 then error("netstack: time_wait_limit is from 0", 2) end
  local keepalive_ns = opts.keepalive_ns or Clock.seconds(60)
  if keepalive_ns < 0 then error("netstack: keepalive_ns is from 0", 2) end
  local seed = opts.seed
  local secret: string
  if seed == nil then
    -- The key of each ISN, from entropy: ports drawn below show the
    -- draw's outputs to peers, and Rand's generator is not cryptographic.
    secret = assert(Rand.entropy(16))
    seed = string.unpack("<i8", assert(Rand.entropy(8)))
  else
    local d = Rand.new(seed ~ 0x5ec7e7)
    secret = string.pack(">I4I4I4I4", d:int(0, 0xffffffff), d:int(0, 0xffffffff), d:int(0, 0xffffffff),
      d:int(0, 0xffffffff))
  end
  local draw = Rand.new(seed)
  local stack: Stack = {
    counts = { received = 0, dropped = 0, sent = 0, unsent = 0, why = "" }, mtu = mtu, v4 = v4, v6 = v6,
    clock = opts.clock or Clock.monotonic_ns, output = opts.output, output_parts = opts.output_parts, room = opts.room, on_error = opts.on_error, fault = nil, stalled = {}, stalling = {}, pending = {},
    options = {
      receive_bytes = receive_bytes, send_bytes = send_bytes, mss = mtu - 40,
      keepalive_ns = keepalive_ns, sack = opts.sack ~= false,
    },
    draw = draw, secret = secret, out = {}, spare = {}, out_first = 1, out_last = 0, depth = 0, flushing = false, tcbs = {},
    listeners = {}, bound = {}, held = {}, sockets = {}, timers = {}, timers_size = 0, timers_kept = 0, time_waiting = 0, time_wait_limit = time_wait_limit, out_waiters = Poll.waiters(tcp.OUTSIDE), ticker = Tickers.new(), closed = false,
    link = UNLINKED,
  }
  stack.link = link_of(stack)
  return stack
end

return Netstack
