--- The types of a connection, which [`cosmic.net`] re-exports as
--- [`Net.Conn`] and [`Net.ConnectOptions`], and the connection over a
--- connected socket that [`Net.connect`] and a listener's `accept`
--- return.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Tls = require("cosmic.tls")
local sys = require("cosmic.sys")
local type Codec = require("cosmic.codec")
local type Stream = require("cosmic.stream")
local type raw_socket = require("internal.cosmic.socket")
local type raw_tls = require("internal.cosmic.tls")

local raw = require("internal.cosmic.socket")
local tls = require("internal.cosmic.tls")
local Waits = require("internal.cosmic.waits")

--- Waits for a connection's socket: whatever closes it (this module, after
--- Poll.closing, or the collector) does so through the core, which notes it.
local owned_wait = assert(Waits.owned, "net: cosmic.poll sets owned as it loads")

--- Called once a call has read or written: a peer that keeps a socket
--- full, or empty, lets none of them wait, and would hold the run. Not
--- before, for the calling task's [`SocketConn.set_timeout`] and the call
--- after it are one step, which no other task's may come between.
local give_way = assert(Waits.give_way, "net: cosmic.poll sets give_way as it loads")

--- Asked each time before a read takes anything: one that finds bytes
--- there never waits, where a cancel is otherwise seen, and one whose wait
--- has ended may be cancelled before it goes on.
local task_cancelled = assert(Waits.cancelled, "net: cosmic.poll sets cancelled as it loads")

local DEFAULT_READ <const> = 64 * 1024

--- Over a carrier, the most plaintext one step of a write encrypts
--- before its records are handed to the carrier.
local WRITE_SLICE <const> = 64 * 1024

--- Over a carrier, the most bytes of records a read leaves waiting
--- behind another call's hand-over before it waits too.
local OUTGOING_MOST <const> = 64 * 1024

--- The words of a wait for another call's flush outside a task.
local OUTSIDE <const> = "net: a wait over a carrier runs only in a task of Poll.run"

--- The words of a write after the peer ended its session.
local ENDED <const> = "tls: the peer ended the session"

--- How often [`SocketConn.wait_gone`] asks whether the peer has gone,
--- where the system has no event that says it (macOS).
local GONE_SLICE_NS <const> = Clock.ms(250)

--- Waits for `fd` to be readable, or writable, at most `timeout_ns`, which
--- the caller has held to what a wait can last, as [`Poll.wait`] does: in a
--- task of a run, through it; anywhere else, holding the thread, until a
--- signal the innermost [`Signal.guard`] caught ends it ("interrupted").
local function waited(fd: integer, writable: boolean, timeout_ns: integer?): (true) | (nil, Failure)
  local ready, why = owned_wait(fd, if writable then sys.POLLOUT else sys.POLLIN end, timeout_ns)
  if not ready then return nil, Failure.of_words(why) end
  return true
end

local type Shutdown = Stream.Shutdown

local type Duplex = Stream.Duplex

--- What carries a connection that is no socket of the system's (a
--- [`cosmic.netstack`] stack's TCP connection): a [`SocketConn`] made by
--- [`Connection.over`] hands each call of its own to the carrier's
--- method of the same name, so whatever takes a [`Net.Conn`] takes one
--- over it. Each method is as [`SocketConn`]'s is documented. TLS is the
--- connection's own: once [`SocketConn.start_tls`] or
--- [`SocketConn.serve_tls`] secures it, its reads and writes go through
--- a session over memory, whose records the carrier's `read` and
--- `write` carry.
local interface Carrier is Duplex
  peer: function(Carrier): (raw_socket.Address) | (nil, Failure)
  peer_user: function(Carrier): (integer) | (nil, Failure)
  peer_process: function(Carrier): (integer) | (nil, Failure)
  gone: function(Carrier): boolean
  wait_gone: function(Carrier, timeout_ns?: integer): (true) | (nil, Failure)
  address: function(Carrier): (raw_socket.Address) | (nil, Failure)
end

--- A connection, from `accept` and [`Net.connect`]: a
--- [`Stream.Reader`] of what the peer sends and a [`Stream.Writer`] to
--- it. A class, so a `<close>` local holds one. One dropped unclosed
--- needs no __gc: its socket, which only the connection holds, is closed
--- by the collector.
local class SocketConn is Duplex
  --- Internal: the socket, its descriptor and whether it is open. No caller
  --- reads or writes them. A connection over a `carrier` has no socket, and
  --- its descriptor is -1, or in a web page the carrier's, which can be waited on.
  socket?: raw_socket.Socket
  --- Internal: see `socket`.
  fd: integer
  --- Internal: whether this end made the connection; nil for one
  --- accepted, or of which that is not known.
  dialed?: boolean
  --- Internal: what carries a connection that is no socket's, as
  --- [`Connection.over`] made it; nil for a socket's. Every method of the
  --- connection is the carrier's, but over TLS, whose session is the
  --- connection's.
  carrier?: Carrier
  --- Internal: see `socket`.
  mut open: boolean
  --- Internal: set by [`set_timeout`], and read by each wait, so a change reaches a
  --- wait the next read or write starts. Nil for no limit. No caller reads or writes it.
  mut limit?: integer
  --- Internal: each direction's sticky failure, nil until one: once a read or a
  --- write fails for good, every later one of it says so. No caller reads or writes them.
  mut read_failure?: Failure
  --- Internal: see `read_failure`.
  mut write_failure?: Failure
  --- Never present: [`Stream.skip`] reads and discards a connection's bytes.
  skip?: function(SocketConn, n: integer): (true) | (nil, Failure)
  --- Internal: the TLS session every read and write goes through, on a
  --- connection a TLS listener accepted or [`start_tls`] secured; nil
  --- for one in the clear. Over a carrier, a session over memory. No
  --- caller reads or writes it.
  mut session?: raw_tls.Session
  --- Internal: what the handshake settled, decoded once and kept once
  --- the handshake is done (`shaken`): the peer's certificate cannot
  --- change after it, and a server reads it once per request, so its
  --- Subject Alternative Names are decoded and its key hashed one time,
  --- not per request. Nil until `tls` is first asked after the
  --- handshake. No caller reads it.
  mut secured_info?: Tls.Info
  --- Internal: whether this connection's TLS handshake has completed, so
  --- `tls` may keep what it settled. A call before then is not kept, so
  --- a deferred handshake (a server that reads first) leaves no stale
  --- info. No caller reads it.
  mut shaken: boolean
  --- Internal: over a carrier, the session's records not yet handed to
  --- the carrier's `write`, in order. No caller reads or writes it.
  mut outgoing: mut {string}
  --- Internal: over a carrier, how many bytes of records were queued,
  --- and how many of them the carrier took. No caller reads or writes
  --- them.
  mut queued: integer
  --- Internal: see `queued`.
  mut sent: integer
  --- Internal: the calls waiting for another's [`flush`] to end. No
  --- caller reads or writes it.
  flushed: Poll.Waiters
  --- Internal: whether a call is handing `outgoing` to the carrier, so
  --- that another call's records wait behind it rather than cut into
  --- it. No caller reads or writes it.
  mut flushing: boolean
  --- Internal: set where the TLS handshake failed as the peer closed or
  --- reset the connection, or did not answer in time, rather than by what
  --- it said: another address of its name may do better ([`Net.dial`]).
  mut unanswered: boolean
  --- The address of the listener that accepted it, as the listener
  --- was given it; nil for a connection [`Net.connect`] made.
  mut listener?: raw_socket.Address
  --- Internal: on a connection another process handed over
  --- ([`cosmic.net.passage`]), the peer and the address it reached
  --- there, as that process named them: what [`peer`] and [`address`]
  --- answer instead of the socket's own. Nil elsewhere.
  named_peer?: raw_socket.Address
  --- Internal: see `named_peer`.
  named_at?: raw_socket.Address
  --- On a connection another process handed over ([`cosmic.net.passage`])
  --- with a word on who the peer is: that process's whois of it, as
  --- [`cosmic.tailscale.Tailscale.whois_encode`] writes it, or `null`
  --- where the peer is no node of the tailnet. Nil where none was said,
  --- and on every other connection. [`cosmic.web.Web.tailnet`] reads it.
  whois?: string

  --- Internal: hands the session's records to the carrier, in order,
  --- waiting at most until `deadline`; at once where the connection is
  --- a socket's, whose session writes to it itself. One call hands
  --- them over at a time: where another is, a `whole` call (a write's,
  --- a close's) waits until its own records have gone, and any other
  --- (a read's, which a key update's answer may come of) only while
  --- more than [`OUTGOING_MOST`] bytes wait, so a peer that does not
  --- read cannot make them grow without bound; but with no time to wait
  --- over a socket's carrier it hands over what goes at once. Nil and why where the
  --- carrier's `write` failed, which is every write's after, or where
  --- a `whole` call's wait ended first.
  function flush(self, deadline: integer?, whole: boolean): (true) | (nil, Failure)
    local carrier, session = self.carrier, self.session
    if carrier == nil or session == nil then return true end
    -- Another task may have closed the connection, and freed its session,
    -- while this one gave way or waited.
    if not self.open then return nil, Failure.of_words("net: the connection is closed") end
    local out = session:drain()
    if out ~= "" then
      local outgoing = self.outgoing
      outgoing[#outgoing + 1] = out
      self.queued = self.queued + #out
    end
    -- With no time to wait, only what the carrier takes at once goes: a
    -- write of it cut short would fail every write after.
    if not whole and not self.flushing and Clock.left(deadline) == 0 and carrier is SocketConn and carrier.carrier == nil then
      return self:handed(carrier)
    end
    local target = self.queued
    while self.sent < target do
      local unwritten = self.write_failure
      if unwritten ~= nil then return nil, unwritten end
      if not self.flushing then
        self.flushing = true
        local chunk = table.concat(self.outgoing)
        self.outgoing = {}
        -- Each of the carrier's calls takes its limit as it starts, so
        -- this one is the call's alone.
        carrier:set_timeout(Clock.left(deadline))
        local ok, why = carrier:write(chunk)
        self.flushing = false
        if ok == nil then
          self.write_failure = why
        else
          self.sent = self.sent + #chunk
        end
        self.flushed:wake()
      elseif not whole and self.queued - self.sent <= OUTGOING_MOST then
        return true
      else
        -- With no time left it still gives the call that hands over one turn.
        local left = Clock.left(deadline)
        local ok, why = self.flushed:wait(if left == 0 then 1 else left end)
        if ok == nil then
          if whole then self.write_failure = why end
          return nil, why
        end
      end
    end
    local unwritten = self.write_failure
    if unwritten ~= nil then return nil, unwritten end
    return true
  end

  --- Internal: hands `carrier` what it takes at once of the records
  --- waiting; nil and why where it failed.
  function handed(self, carrier: SocketConn): (true) | (nil, Failure)
    local unwritten = self.write_failure
    if unwritten ~= nil then return nil, unwritten end
    while self:unsent() do
      local chunk = table.concat(self.outgoing)
      local took, why = carrier:offer(chunk, 1, #chunk)
      if took == nil then
        self.write_failure = why
        return nil, why
      end
      self.sent = self.sent + took
      self.outgoing = if took < #chunk then { chunk:sub(took + 1) } else {} end
      if took == 0 then break end
    end
    return true
  end

  --- Internal: whether records of this connection's wait for its carrier
  --- to take them.
  function unsent(self): boolean
    return self.sent < self.queued
  end

  --- Internal: sends, at once and where the carrier takes them, the
  --- records a failed session wrote (its alert), so the peer is told
  --- why; the connection's failures are left as they were.
  function alert(self)
    local failure = self.write_failure
    if failure ~= nil then return end
    local _, _ = self:flush(Clock.deadline(0), false)
    self.write_failure = failure
  end

  --- Internal: waits for what stopped a session's call, until
  --- `deadline`: over a socket, for it to be readable (or writable
  --- where `stop` is WRITE); over a carrier, the session's records
  --- handed to it, and then, where `stop` is READ, what the carrier
  --- reads fed to the session. Nil and why otherwise.
  -- Only after a session call stopped: the library reads ahead
  -- (core/tls.c), so a wait for the socket before a read could hold
  -- for ever on records it already has.
  function pumped(self, stop: integer, deadline: integer?): (true) | (nil, Failure)
    local carrier, session = self.carrier, self.session
    if carrier == nil or session == nil then
      return waited(self.fd, stop == tls.WRITE, Clock.left(deadline))
    end
    local flushed, why = self:flush(deadline, false)
    -- A peer that takes no more may have said why: a failed write leaves
    -- reading be.
    if not flushed and (stop ~= tls.READ or not self.open or self.write_failure == nil) then
      return nil, why
    end
    if stop ~= tls.READ then return true end
    carrier:set_timeout(Clock.left(deadline))
    local data, failure = carrier:read()
    if data == nil then return nil, failure end
    if not self.open then return nil, Failure.of_words("net: the connection is closed") end
    if data == false then session:feed_end() else session:feed(data) end
    return true
  end

  --- Internal: whether a call of this connection is the carrier's
  --- alone: one over a carrier in the clear.
  function carried(self): Carrier?
    if self.session ~= nil then return nil end
    return self.carrier
  end

  --- Internal: whether [`offer`] and [`stirred`] can take turns here for a caller that is no task: over a socket, but over
  --- no other carrier, which waits in a task alone.
  function turns(self): boolean
    local carrier = self.carrier
    return carrier == nil or (carrier is SocketConn and carrier:turns())
  end

  --- Internal: writes what the connection takes at once of the bytes
  --- `from` to `to` of `data`, and says how many: 0 where none, until
  --- [`stirred`]. For a caller that is no task, and so writes and reads
  --- in turns, over a socket or a connection over one. Of the latter,
  --- what it takes may wait here ([`unsent`]) for a later call, one of no
  --- bytes too. A failure is every write's after.
  function offer(self, data: string, from: integer, to: integer): (integer) | (nil, Failure)
    if not self.open then return nil, Failure.of_words("net: the connection is closed") end
    local unwritten = self.write_failure
    if unwritten ~= nil then return nil, unwritten end
    local trouble: Failure
    local session = self.session
    local carrier = self.carrier
    if carrier ~= nil then
      if not (carrier is SocketConn) then return nil, Failure.of_words(OUTSIDE) end
      if session == nil then return carrier:offer(data, from, to) end
      local ok, why = self:flush(Clock.deadline(0), false)
      if not ok then return nil, why end
      if self:unsent() then return 0 end
      to = math.min(to, from + WRITE_SLICE - 1)
    end
    if from > to then return 0 end
    if session ~= nil then
      local took, why, stop, errno = session:write(data, from, to - from + 1)
      if took ~= nil then
        if carrier ~= nil then
          local ok, unhanded = self:flush(Clock.deadline(0), false)
          if not ok then return nil, unhanded end
        end
        return took
      end
      if stop ~= tls.FAILED and stop ~= tls.ENDED then return 0 end
      if stop == tls.FAILED then self:alert() end
      trouble = if stop == tls.ENDED then Failure.new(ENDED) else Failure.broken(errno, why) end
    else
      local sent, why, errno = raw.send(self.fd, data, from, to)
      if sent ~= nil then return sent end
      if errno == raw.EAGAIN then return 0 end
      trouble = Failure.broken(errno, why)
    end
    self.write_failure = trouble
    return nil, trouble
  end

  --- Internal: waits, at most `timeout_ns`, for the socket to have room
  --- to write or, with `reading`, bytes to read.
  function stirred(self, reading: boolean, timeout_ns: integer?): (true) | (nil, Failure)
    local carrier = self.carrier
    if carrier ~= nil then
      if not (carrier is SocketConn) then return nil, Failure.of_words(OUTSIDE) end
      return carrier:stirred(reading, timeout_ns)
    end
    return Poll.wait(self.fd, if reading then sys.POLLIN | sys.POLLOUT else sys.POLLOUT end, timeout_ns)
  end

  --- Internal: whether the connection is open with nothing to read,
  --- asked without a wait or, over a socket, a turn of the run. One that
  --- is not is of no more use: a byte may be taken from it.
  function quiet(self): boolean
    if self.carrier ~= nil then
      self:set_timeout(0)
      local got, why = self:read(1)
      return got == nil and why.kind == "timeout"
    end
    if not self.open or self.read_failure ~= nil or self.write_failure ~= nil then return false end
    local session = self.session
    if session ~= nil then
      local data, _, stop = session:read(1)
      return data == nil and stop == tls.READ
    end
    local data, _, errno = sys.read(self.fd, 1)
    return data == nil and errno == raw.EAGAIN
  end

  --- Internal: reads as [`Connection.take`] does.
  function take(self): string | false
    if not self.open or self.read_failure ~= nil then return false end
    local carrier = self.carrier
    if carrier ~= nil and not (carrier is SocketConn) then return false end
    local session = self.session
    while session ~= nil do
      local data, _, stop = session:read(DEFAULT_READ)
      if data ~= nil then return data end
      if stop ~= tls.READ and stop ~= tls.WRITE then return false end
      if carrier == nil or stop == tls.WRITE then return "" end
      local more = carrier:take()
      if more == false or more == "" then return more end
      session:feed(more)
    end
    if carrier ~= nil then return carrier:take() end
    local data, _, errno = sys.read(self.fd, DEFAULT_READ)
    if data ~= nil then return if data == "" then false else data end end
    return if errno == raw.EAGAIN or errno == sys.EINTR then "" else false end
  end

  --- Sets how long a `read` or a `write` waits, in nanoseconds, from 0;
  --- nil for no limit. It bounds a whole `write`; and a whole `read` on
  --- a connection a TLS listener accepted, the handshake and every wait
  --- for a record's bytes with it, but each wait of a `read` in the
  --- clear. A connection starts with the `timeout_ns` it
  --- was made with: [`Net.connect`]'s, or its listener's or server's.
  --- A value no wait can last raises, naming `timeout_ns`, at the
  --- caller.
  function set_timeout(self, wait_ns: integer?)
    Poll.checked_ns(wait_ns, "net", "timeout_ns", 2)
    self.limit = wait_ns
    local carrier = self.carrier
    if carrier ~= nil then carrier:set_timeout(wait_ns) end
  end

  --- What has arrived, at most `max_bytes` bytes (64 KiB by default), once
  --- something has; `false` once the peer has ended what it sends. Nil
  --- and a [`Failure`] of kind "timeout" or "cancelled" (a caught signal,
  --- or a cancel in a task of [`Poll.run`]) takes nothing, and a later
  --- read may still succeed; a cancelled task's read fails so even where
  --- bytes are there to take. Nil and any other Failure is every read's after, with the errno of the
  --- system call that failed ([`sys.ECONNRESET`]), in the clear and over TLS. A failed read leaves
  --- writing be. A `max_bytes` below 1 raises.
  function read(self, max_bytes?: integer): (Codec.Bytes | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes <= 0 then
      error("net: read's max_bytes must be positive", 2)
    end
    local carrier = self:carried()
    if carrier ~= nil then
      -- A connection [`start_tls`] failed to secure carries nothing in
      -- the clear.
      local unread = self.read_failure
      if unread ~= nil then return nil, unread end
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      local data, failure = carrier:read(max_bytes)
      if data == nil then return nil, failure end
      give_way()
      return data
    end
    if not self.open then return nil, Failure.of_words("net: the connection is closed") end
    local unread = self.read_failure
    if unread ~= nil then return nil, unread end
    local fd = self.fd
    local session = self.session
    if session ~= nil then
      -- One deadline for the call, however many waits a handshake or a
      -- record takes: a peer sending a byte a wait would hold a read for
      -- ever, and the server's head and idle deadlines with it.
      local deadline = Clock.deadline(self.limit)
      while true do
        if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
        local data, why, stop, errno = session:read(max_bytes or DEFAULT_READ)
        if data ~= nil then
          -- A read may write too (a TLS 1.3 key update's answer): over a
          -- carrier that goes out now, and its failure is the next
          -- write's.
          local _, _ = self:flush(deadline, false)
          give_way()
          return data
        end
        -- ENDED is the peer's close_notify alone: a TCP end with none
        -- is FAILED (core/tls.c), so a body read to the connection's end
        -- cannot be cut short there unnoticed.
        if stop == tls.ENDED then return false end
        if stop == tls.FAILED then
          self:alert()
          local trouble = Failure.broken(errno, why)
          self.read_failure = trouble
          return nil, trouble
        end
        local ready, waiting = self:pumped(stop, deadline)
        if not ready then return nil, waiting end
        if not self.open then return nil, Failure.of_words("net: the connection is closed") end
      end
    end
    while true do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      local data, why, errno = sys.read(fd, max_bytes or DEFAULT_READ)
      if data == "" then return false end
      if data ~= nil then
        give_way()
        return data
      end
      if errno ~= raw.EAGAIN then
        local trouble = Failure.broken(errno, why)
        self.read_failure = trouble
        return nil, trouble
      end
      -- Nothing was taken: a deadline or a signal leaves the next
      -- read to try again.
      local ready, waiting = waited(fd, false, self.limit)
      if not ready then return nil, waiting end
      -- Another task may have closed the connection while this one
      -- waited in a run, and its descriptor gone to another socket.
      if not self.open then return nil, Failure.of_words("net: the connection is closed") end
    end
  end

  --- Sends all of `data`, waiting as the peer takes it. Nil and a
  --- [`Failure`] (kind "timeout" for a deadline, "cancelled" for
  --- "interrupted" or a task of [`Poll.run`] cancelled) may leave part of it sent,
  --- so it is every write's after; reading is left be.
  function write(self, data: string): (true) | (nil, Failure)
    return self:write_span(data, 1, #data)
  end

  --- Sends bytes `from` through `to` of `data` as [`write`] sends a
  --- string, copying none of them out of it where the connection is a
  --- socket's, in the clear or over TLS: a large body goes out a span at
  --- a time, each under its own timeout, with no slice made of it. A
  --- span past the string raises.
  function write_span(self, data: string, from: integer, to: integer): (true) | (nil, Failure)
    if from < 1 or to < from - 1 or to > #data then
      error("net: write_span's span is not within the data", 2)
    end
    local carrier = self:carried()
    if carrier ~= nil then
      local unwritten = self.write_failure
      if unwritten ~= nil then return nil, unwritten end
      local ok, failure = carrier:write(if from == 1 and to == #data then data else data:sub(from, to) end)
      if not ok then return nil, failure end
      give_way()
      return true
    end
    if not self.open then return nil, Failure.of_words("net: the connection is closed") end
    local unwritten = self.write_failure
    if unwritten ~= nil then return nil, unwritten end
    local fd = self.fd
    local session = self.session
    if session ~= nil then
      local deadline = Clock.deadline(self.limit)
      -- Over a carrier a slice at a time, each handed over before the
      -- next is encrypted, so a large write is never held whole in
      -- records.
      local slice: integer? = if self.carrier ~= nil then WRITE_SLICE else nil end
      while from <= to do
        local most = to - from + 1
        if slice ~= nil and slice < most then most = slice end
        local took, why, stop, errno = session:write(data, from, most)
        if took ~= nil then
          from = from + took
          if slice ~= nil then
            local flushed, failure = self:flush(deadline, true)
            if not flushed then return nil, failure end
          end
          give_way()
          -- Another task may have closed the connection meanwhile.
          if from <= to and not self.open then
            return nil, Failure.of_words("net: the connection is closed")
          end
        elseif stop == tls.FAILED or stop == tls.ENDED then
          if stop == tls.FAILED then self:alert() end
          local trouble = if stop == tls.ENDED then Failure.new(ENDED) else Failure.broken(errno, why) end
          self.write_failure = trouble
          return nil, trouble
        else
          local ready, waiting = self:pumped(stop, deadline)
          if not ready then
            self.write_failure = waiting
            return nil, waiting
          end
          if not self.open then return nil, Failure.of_words("net: the connection is closed") end
        end
      end
      local flushed, why = self:flush(deadline, true)
      if not flushed then return nil, why end
      return true
    end
    -- One deadline for the call, as over TLS: a peer that takes a byte
    -- each wait would hold the write for ever.
    local deadline = Clock.deadline(self.limit)
    while from <= to do
      local sent, why, errno = raw.send(fd, data, from, to)
      if sent ~= nil then
        from = from + sent
        give_way()
        if from <= to and not self.open then
          return nil, Failure.of_words("net: the connection is closed")
        end
      elseif errno ~= raw.EAGAIN then
        local trouble = Failure.broken(errno, why)
        self.write_failure = trouble
        return nil, trouble
      else
        local ready, waiting = waited(fd, true, Clock.left(deadline))
        if not ready then
          self.write_failure = waiting
          return nil, waiting
        end
        if not self.open then return nil, Failure.of_words("net: the connection is closed") end
      end
    end
    return true
  end

  --- Completes the TLS handshake of a connection a TLS listener
  --- accepted, or [`start_tls`] or [`serve_tls`] secured, waiting as a
  --- read does; true at once for one in the clear, and for one whose
  --- handshake is done. A read or a write
  --- handshakes first by itself: this is for a caller that would know
  --- what [`tls`] says before it reads. Nil and why otherwise, which
  --- is every read's and write's after.
  function handshake(self): (true) | (nil, Failure)
    local session = self.session
    if session == nil then return true end
    if not self.open then return nil, Failure.of_words("net: the connection is closed") end
    local unread = self.read_failure
    if unread ~= nil then return nil, unread end
    local deadline = Clock.deadline(self.limit)
    while true do
      local done, why, stop, errno, dropped = session:handshake()
      -- A client's last flight is written as its handshake ends.
      if done then
        self.shaken = true
        return self:flush(deadline, true)
      end
      if stop == tls.FAILED or stop == tls.ENDED then
        if stop == tls.FAILED then self:alert() end
        local trouble = if stop == tls.ENDED then Failure.new("tls: the peer left during the handshake") else Failure.broken(errno, why) end
        self.read_failure = trouble
        self.write_failure = trouble
        self.unanswered = dropped
        return nil, trouble
      end
      local ready, waiting = self:pumped(stop, deadline)
      if not ready then
        self.unanswered = waiting.kind == "timeout"
        return nil, waiting
      end
      if not self.open then return nil, Failure.of_words("net: the connection is closed") end
    end
  end

  --- What the TLS handshake settled -- the version, the protocol ALPN
  --- chose, the name asked for, the peer's certificate ([`Tls.Info`])
  --- -- on a connection over TLS, once [`handshake`] or a read has
  --- completed it; nil for a connection in the clear, or one closed.
  function tls(self): Tls.Info?
    local session = self.session
    if session == nil or not self.open then return nil end
    -- Decoded once the handshake is done: a server reads this once per
    -- request, and the peer's certificate (its SANs decoded, its key
    -- hashed) cannot change after the handshake. A call before then (a
    -- server whose handshake a read drives has none yet) is not kept, so
    -- the info it settles later is never masked by a stale read.
    if not self.shaken then return Tls.info(session) end
    local info = self.secured_info
    if info == nil then
      info = Tls.info(session)
      self.secured_info = info
    end
    return info
  end

  --- Secures a connection in the clear as the client of a TLS session
  --- of `client`, and completes its handshake, waiting as a read does:
  --- what STARTTLS does once the peer has agreed to it. It asks for
  --- `server_name` (SNI), and, where `client` verifies, the server's
  --- certificate must name it: a DNS name, or an IP address among the
  --- certificate's own. Every read and write after goes through the
  --- session. Bytes the peer sent in the clear after the request to
  --- start TLS were never read here, so they are read as TLS: a buffer
  --- the caller read ahead into ([`Stream.lines`]) must hold none. True,
  --- or nil and why: the handshake failed, the chain or name did not
  --- verify, or the key is not pinned. A connection that fails so is
  --- left of no further use but to close. Raises on one already over
  --- TLS.
  function start_tls(self, client: Tls.Client, server_name?: string): (true) | (nil, Failure)
    if self.session ~= nil then error("net: the connection is already over TLS", 2) end
    if not self.open then return nil, Failure.of_words("net: the connection is closed") end
    local session, why = client:session(if self.carrier ~= nil then false else self.fd end, server_name)
    if session == nil then
      self.read_failure = why
      self.write_failure = why
      return nil, why
    end
    self.session = session
    local done, failed = self:handshake()
    if not done then
      local advice = client:advice(failed.message)
      local trouble = if advice ~= "" then Failure.new(failed.message .. "; " .. advice) else failed end
      self.write_failure = trouble
      self.read_failure = trouble
      return nil, trouble
    end
    local accepted, refused = client:accepts(Tls.info(session))
    if not accepted then
      self.read_failure = refused
      self.write_failure = refused
      return nil, refused
    end
    return true
  end

  --- Secures a connection in the clear as the server of a TLS session,
  --- presenting `certs`'s newest pairs, and completes its handshake,
  --- waiting as a read does: a server's side of STARTTLS. What
  --- [`start_tls`] says of bytes read ahead holds here too. `certs` is
  --- loaded where it is not yet ([`Tls.Certs.load`]), and not renewed
  --- here: a server that holds it renews it. True, or nil and why. A
  --- connection that fails so is of no further use but to close. Raises
  --- on one already over TLS.
  function serve_tls(self, certs: Tls.Certs): (true) | (nil, Failure)
    if self.session ~= nil then error("net: the connection is already over TLS", 2) end
    if not self.open then return nil, Failure.of_words("net: the connection is closed") end
    local config = certs:config()
    if config == nil then
      local loaded, why = certs:load()
      if not loaded then
        -- Not `why` itself, which may be a "timeout" of the source's: a
        -- caller would take it for this connection's, and read again.
        local trouble = Failure.broken(why.errno, tostring(why))
        self.read_failure = trouble
        self.write_failure = trouble
        return nil, trouble
      end
      config = assert(certs:config(), "tls: a load that succeeded left no configuration")
    end
    local session, why = tls.session(config, if self.carrier ~= nil then false else self.fd end)
    if session == nil then
      local trouble = Failure.new(why)
      self.read_failure = trouble
      self.write_failure = trouble
      return nil, trouble
    end
    self.session = session
    return self:handshake()
  end

  --- Where the peer is: its numeric TCP address, as the kernel names it
  --- (an IPv4 client of a dual-stack listener may be an IPv4-mapped
  --- IPv6 one), or over a unix socket a "unix" address. A client's
  --- peer there is its listener's socket file; an accepted
  --- connection's peer is a client bound nowhere, whose `path` is
  --- empty, which is no address to connect to; a socket file whose
  --- path is too long to bind whole is named by its own name alone.
  --- It is no proof of who the peer is. Nil and why where it has none
  --- to give: a peer that has reset the connection (ENOTCONN on Linux,
  --- EINVAL on macOS), or a connection already closed.
  function peer(self): (raw_socket.Address) | (nil, Failure)
    local named = self.named_peer
    if named ~= nil and self.open then return named end
    local carrier = self.carrier
    if carrier ~= nil then return carrier:peer() end
    if not self.open then return nil, Failure.new("net: the connection is closed") end
    local address, why, errno = raw.peer(self.fd)
    if address == nil then return nil, Failure.of_errno(errno, why) end
    return address
  end

  --- The user id that owns the far end, where the kernel says: over a
  --- unix socket the peer's credentials, and over TCP to this host (the
  --- loopback), the owner of the far end's socket, or of the listener
  --- that has yet to accept it -- so a client tells a server of root, or
  --- its own user, from another user's. Nil and a Failure where it cannot
  --- be told: a peer elsewhere (ESRCH), a TCP peer of another process on macOS
  --- 27, which hides those (ESRCH), or a connection closed. A peer that
  --- has closed its end is ESRCH too, even while what it sent is still to be
  --- read, but where the system still names its user.
  function peer_user(self): (integer) | (nil, Failure)
    local carrier = self.carrier
    if carrier ~= nil then return carrier:peer_user() end
    if not self.open then return nil, Failure.new("net: the connection is closed") end
    local uid, why, errno = raw.peer_user(self.fd, self.dialed == true)
    if uid == nil then
      return nil, Failure.within(Failure.of_errno(errno, why), "net: peer_user")
    end
    return uid
  end

  --- The id of the process at the far end of a unix socket, as this
  --- process sees it, where the kernel says. Another pid namespace has
  --- other ids. A program that passes a connection on is the far end
  --- itself. Nil and a Failure where it cannot be told: any other
  --- connection, a process that is not in this one's pid namespace
  --- (ESRCH), or a connection closed.
  function peer_process(self): (integer) | (nil, Failure)
    local carrier = self.carrier
    if carrier ~= nil then return carrier:peer_process() end
    if not self.open then return nil, Failure.new("net: the connection is closed") end
    local pid, why, errno = raw.peer_process(self.fd)
    if pid == nil then
      return nil, Failure.within(Failure.of_errno(errno, why), "net: peer_process")
    end
    return pid
  end

  --- Whether the peer has gone: it has closed the connection, ended
  --- what it sends ([`shutdown`] "write" at its end) or reset it. True
  --- too for a connection closed here, or whose reading was shut down
  --- here. It reads nothing and waits for nothing, so what the peer
  --- sent before its end is still there to read, and a peer that has
  --- sent more but not ended is not gone. Over TLS it is the
  --- connection's end that is seen: a close_notify with the TCP
  --- connection still open is not.
  function gone(self): boolean
    local carrier = self.carrier
    if carrier ~= nil then return carrier:gone() end
    if not self.open then return true end
    return raw.peer_gone(self.fd)
  end

  --- Waits until the peer has gone, as [`gone`] sees it, at most
  --- `timeout_ns` nanoseconds (no limit when nil): true once it has,
  --- nil and a Failure of kind "timeout" once `timeout_ns` passes first,
  --- nil and a Failure of kind "cancelled" once the task is cancelled,
  --- or nil and a Failure once the connection is closed here, as
  --- [`close`] ends the wait. It reads nothing, so bytes the peer sends
  --- meanwhile neither end the wait nor are lost: they wait for the next
  --- read. In a task the other tasks run meanwhile, a [`read`] or
  --- [`write`] of this connection among them. On Linux the wait is the
  --- kernel's ([`sys.POLLRDHUP`]); where the system has no such event
  --- (macOS) it asks [`gone`] each [`GONE_SLICE_NS`], so the end is seen
  --- within that long.
  function wait_gone(self, timeout_ns?: integer): (true) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "net", "timeout_ns", 2)
    local carrier = self.carrier
    if carrier ~= nil then return carrier:wait_gone(timeout_ns) end
    local deadline = Clock.deadline(timeout_ns)
    while true do
      if not self.open then return nil, Failure.new("net: the connection is closed") end
      if raw.peer_gone(self.fd) then return true end
      local rest = Clock.left(deadline)
      if rest == 0 then return nil, Failure.timeout(Poll.TIMEOUT) end
      if sys.POLLRDHUP ~= 0 then
        -- Only the end, a hang-up or an error wakes it: bytes the peer
        -- pipelines behind a request do not.
        local ok, why = Poll.wait(self.fd, sys.POLLRDHUP, rest)
        if not ok then return nil, why end
      else
        local slice = if rest ~= nil then math.min(rest, GONE_SLICE_NS) else GONE_SLICE_NS end
        -- A wait of the run's, which raises in a `<close>` handler of a
        -- task being killed as the Poll.wait above does, where
        -- Clock.sleep would hold the thread.
        if Poll.in_task() and coroutine.isyieldable() then
          local ok, why = Poll.notifier():wait(slice)
          if not ok and why.kind ~= "timeout" then return nil, why end
        else
          local _, _ = Clock.sleep(slice)
        end
      end
    end
  end

  --- Where this end is: its own numeric TCP address, as the kernel
  --- names it (the accepted end of a dual-stack listener may name an
  --- IPv4 address as an IPv4-mapped IPv6 one). A client's is the
  --- address and port it reaches the peer from. An accepted
  --- connection's is the address the connection came to, one of the
  --- host's own where its listener names the wildcard. Over a unix
  --- socket it is a "unix" address: an accepted connection's names
  --- its listener's socket file, and a client's, bound nowhere, has a
  --- `path` that is empty; a socket file whose path is too long to
  --- bind whole is named by its own name alone. Nil and why where it has
  --- none to give: a connection already closed.
  function address(self): (raw_socket.Address) | (nil, Failure)
    local named = self.named_at
    if named ~= nil and self.open then return named end
    local carrier = self.carrier
    if carrier ~= nil then return carrier:address() end
    if not self.open then return nil, Failure.new("net: the connection is closed") end
    local address, why, errno = raw.bound(self.fd)
    if address == nil then return nil, Failure.of_errno(errno, why) end
    return address
  end

  --- Ends one direction, or both: after "write" the peer reads the
  --- end of what was sent, and this side can still read its reply.
  --- A `how` that is none of "read", "write" and "both" is refused where
  --- it is written; a caller the checker does not read raises.
  function shutdown(self, how: Shutdown): (true) | (nil, Failure)
    -- The type refuses a wrong `how` in checked code; this is for a caller
    -- the checker does not read. The test reads `how` as text, which a
    -- wrong value is, so that no narrowing of it is taken as proved.
    local text = tostring(how)
    if text ~= "read" and text ~= "write" and text ~= "both" then
      error("net: how must be \"read\", \"write\" or \"both\"", 2)
    end
    if not self.open then return nil, Failure.new("net: the connection is closed") end
    local session = self.session
    if session ~= nil and how ~= "read" then
      -- The peer reads the end of what was sent from the alert: a TCP
      -- end alone may be an attacker's truncation. Sent if the socket
      -- (or the carrier) takes it now; a TLS session is never resumed,
      -- so one lost costs the peer only that certainty.
      local _, _ = session:close_notify()
      local _, _ = self:flush(Clock.deadline(self.limit), true)
    end
    local carrier = self.carrier
    if carrier ~= nil then return carrier:shutdown(how) end
    local ok, why, errno = raw.shutdown(self.fd, how)
    if not ok then return nil, Failure.of_errno(errno, why) end
    return true
  end

  --- Closes the connection. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    local carrier = self.carrier
    if carrier ~= nil and self.session == nil then return carrier:close() end
    if not self.open then return true end
    local session = self.session
    if carrier ~= nil and session ~= nil then
      -- The alert and what other calls queued go before the carrier's
      -- end, within the connection's timeout: a carrier's buffer may
      -- be full where a socket's would take them at once.
      if self.write_failure == nil then
        local _, _ = session:close_notify()
        local _, _ = self:flush(Clock.deadline(self.limit), true)
      end
      self.open = false
      session:free()
      return carrier:close()
    end
    self.open = false
    Poll.closing(self.fd)
    if session ~= nil then
      -- As in `shutdown`: sent if the socket takes it at once.
      if self.write_failure == nil then local _, _ = session:close_notify() end
      session:free()
    end
    local socket = assert(self.socket, "a connection with no carrier has its socket")
    local ok, why, errno = socket:close()
    if not ok then return nil, Failure.of_errno(errno, why) end
    return true
  end

  --- The same as `close`: nothing sent can be taken back.
  function abort(self): (true) | (nil, Failure)
    local carrier = self.carrier
    if carrier ~= nil then
      local session = self.session
      if session ~= nil and self.open then
        self.open = false
        session:free()
      end
      return carrier:abort()
    end
    return self:close()
  end

  function __close(self)
    local _, _ = self:close()
  end
end

local record Connection
  type Address = raw_socket.Address

  record ConnectOptions
    --- How long connecting, and then any one read or write, waits, in
    --- nanoseconds, from 0; nil for no limit. A TCP connection is
    --- waited on until made or refused. One to a listener whose backlog
    --- is full waits for room where the kernel leaves it waiting
    --- (Linux, macOS 15.8). Where the kernel refuses it (macOS 27.2) it
    --- is reset at once instead: connecting fails "Connection reset by
    --- peer", or the connection is made and its first read fails so, a
    --- write "Broken pipe". Connecting to a unix one waits
    --- for nothing: a listener whose backlog is full fails it at once,
    --- "Resource temporarily unavailable (the listener is busy: its
    --- backlog is full)" on Linux and "Connection refused" on macOS,
    --- which cannot tell a busy listener from none. A caller that would
    --- wait for room connects again.
    timeout_ns?: integer
    --- Connects over TLS as this client: once the connection is made,
    --- its handshake is completed before connecting ends, within
    --- `timeout_ns` too, as [`Net.Conn`]'s [`start_tls`] does. Nil to connect in
    --- the clear.
    tls?: Tls.Client
    --- The name `tls` asks for (SNI) and verifies the server's
    --- certificate against; nil for the address's host, an IP address,
    --- which is then verified against the certificate's own. A
    --- connection to a unix socket that verifies needs one.
    server_name?: string
    --- How long a TCP connection is quiet before the kernel sends a
    --- keepalive probe, and how long between probes, from 0, rounded up
    --- to whole seconds, at most 32767 seconds; past 9 unanswered the
    --- connection fails "Operation timed out" (ETIMEDOUT), so one whose
    --- peer vanished without a FIN or RST ends. 60 seconds by default, so
    --- a dead peer's connection ends in 10 minutes and an idle one sends a
    --- probe a minute; 0 for none. A unix connection ignores it, and a page has none.
    keepalive_ns?: integer
  end

  --- Which direction of a connection [`SocketConn.shutdown`] ends.
  type Shutdown = Shutdown

  --- A connection, from `accept` and [`Net.connect`]: a
  --- [`Stream.Reader`] of what the peer sends and a [`Stream.Writer`] to
  --- it. A class, so a `<close>` local holds one.
  type Conn = SocketConn

  --- The connection over `socket`, waiting `timeout_ns` on its reads and
  --- writes; `dialed` is true for one this end made, not accepted.
  new: function(socket: raw_socket.Socket, timeout_ns: integer?, dialed?: boolean): Conn

  --- The connection over `socket`, which another process handed over
  --- ([`cosmic.net.passage`]), as [`new`]'s, its `peer` and `address`
  --- the ones that process named (nil for the socket's own), and its
  --- `whois` the word it gave on who the peer is. `dialed` is as in [`new`].
  passed: function(socket: raw_socket.Socket, peer: raw_socket.Address?, at: raw_socket.Address?,
    timeout_ns: integer?, whois?: string, dialed?: boolean): Conn

  --- What carries a connection that is no socket's.
  type Carrier = Carrier

  --- The connection over `carrier`, every call of it the carrier's, its
  --- `listener` the address of the listener that accepted it (nil for
  --- one dialed), and `timeout_ns` the carrier's own: how
  --- [`cosmic.netstack`] gives its connections as [`Net.Conn`]s. Its
  --- `peer` is the one given, where the carrier's is only who passed it on.
  over: function(carrier: Carrier, listener?: raw_socket.Address, timeout_ns?: integer, peer?: raw_socket.Address, fd?: integer): Conn

  --- The connection over the accepted `socket`, as [`new`]'s, through
  --- a TLS session of `config`, the server's side; nil and why where
  --- the session cannot be set up, the socket closed.
  secured: function(socket: raw_socket.Socket, timeout_ns: integer?, config: raw_tls.Config): (Conn) | (nil, Failure)

  --- Puts `conn`, accepted at a listener of [`Net.ServeSpec.listening`]
  --- and in the clear, under a TLS session of `config`, the server's
  --- side, whose handshake waits for its first read or write as one
  --- [`secured`] made does. Nil and why where the session cannot be
  --- set up, or the connection is already over TLS.
  serves: function(conn: Conn, config: raw_tls.Config): (true) | (nil, Failure)

  --- Waits for `fd` to be readable, or writable, at most `timeout_ns`.
  waited: function(fd: integer, writable: boolean, timeout_ns: integer?): (true) | (nil, Failure)

  --- Returns the descriptor at which the bytes of `stream` come, for [`take`]. That is the one of its carrier if it is over
  --- another connection of this module. Returns nil if `stream` is no connection of this module, or if something else carries it.
  descriptor: function(stream: Stream.Duplex): integer?

  --- Returns what has come on a `stream` that has a descriptor, "" if nothing has, or false at the end. It never waits,
  --- and no other task runs meanwhile, so a kill loses no bytes. After "", the descriptor tells when there is more.
  take: function(stream: Stream.Duplex): string | false
end

function Connection.new(socket: raw_socket.Socket, timeout_ns: integer?, dialed?: boolean): SocketConn
  local conn: SocketConn = {
    socket = socket, fd = socket:fd(), unanswered = false, dialed = dialed, open = true, limit = timeout_ns,
    read_failure = nil, write_failure = nil, skip = nil, session = nil, secured_info = nil, shaken = false, listener = nil, carrier = nil,
    outgoing = {}, flushing = false, queued = 0, sent = 0, flushed = Poll.waiters(OUTSIDE), named_peer = nil, named_at = nil, whois = nil }
  return conn
end

function Connection.passed(socket: raw_socket.Socket, peer: raw_socket.Address?, at: raw_socket.Address?,
                           timeout_ns: integer?, whois?: string, dialed?: boolean): SocketConn
  local conn: SocketConn = {
    socket = socket, fd = socket:fd(), unanswered = false, dialed = dialed, open = true, limit = timeout_ns,
    read_failure = nil, write_failure = nil, skip = nil, session = nil, secured_info = nil, shaken = false, listener = nil, carrier = nil,
    outgoing = {}, flushing = false, queued = 0, sent = 0, flushed = Poll.waiters(OUTSIDE), named_peer = peer, named_at = at,
    whois = whois }
  return conn
end

function Connection.over(carrier: Carrier, listener?: raw_socket.Address, timeout_ns?: integer,
                         peer?: raw_socket.Address, fd?: integer): SocketConn
  local conn: SocketConn = {
    socket = nil, fd = fd or -1, unanswered = false, dialed = nil, open = true, limit = timeout_ns, read_failure = nil, write_failure = nil, skip = nil, session = nil, secured_info = nil, shaken = false,
    listener = listener, carrier = carrier, outgoing = {}, flushing = false, queued = 0, sent = 0, flushed = Poll.waiters(OUTSIDE),
    named_peer = peer, named_at = nil, whois = nil }
  return conn
end

function Connection.secured(socket: raw_socket.Socket, timeout_ns: integer?, config: raw_tls.Config): (SocketConn) | (nil, Failure)
  local conn = Connection.new(socket, timeout_ns)
  local session, why = tls.session(config, conn.fd)
  if session == nil then
    local _, _ = socket:close()
    return nil, Failure.new(why)
  end
  conn.session = session
  return conn
end

function Connection.serves(conn: SocketConn, config: raw_tls.Config): (true) | (nil, Failure)
  if conn.session ~= nil then return nil, Failure.new("net: the connection is already over TLS") end
  local session, why = tls.session(config, if conn.carrier ~= nil then false else conn.fd end)
  if session == nil then return nil, Failure.new(why) end
  conn.session = session
  return true
end

function Connection.waited(fd: integer, writable: boolean, timeout_ns: integer?): (true) | (nil, Failure)
  return waited(fd, writable, timeout_ns)
end

function Connection.descriptor(stream: Stream.Duplex): integer?
  if not (stream is SocketConn) then return nil end
  local carrier = stream.carrier
  return if carrier ~= nil then Connection.descriptor(carrier) else stream.fd end
end

function Connection.take(stream: Stream.Duplex): string | false
  if not (stream is SocketConn) then return false end
  return stream:take()
end

return Connection
