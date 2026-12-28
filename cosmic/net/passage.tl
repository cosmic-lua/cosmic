--- Connections handed into a sandbox: a process that listens where its
--- sandboxed child may not (at a tailnet node it holds, say) passes each
--- connection it accepts and admits to the child over a channel, a unix
--- stream socket whose other end the child holds. The child accepts them
--- there as at any listener, and never holds the listener, the node or
--- its keys.
---
--- The starting process opens a passage, hands its child end to the
--- child as a descriptor ([`Child.Options.fds`]), and serves it from a
--- listener in a task of its run:
---
---     local gate <close> = assert(Passage.open())
---     local child = assert(Child.start(argv, { timeout_ns = Child.FOREVER, policy = policy,
---       fds = { [3] = gate.child_fd } }))
---     gate:started()
---     Poll.spawn(function()
---       gate:serve(node_listener, { accept = function(conn: Net.Conn): boolean
---         local peer, _ = conn:peer()
---         local who = peer ~= nil and node:whois(tostring(peer.host)) or nil
---         return who ~= nil and who ~= false and who.user.login_name == "will@example.com"
---       end })
---     end)
---
--- The child takes the passage as a listener, which [`Net.serve`] and
--- [`cosmic.web`] serve as any:
---
---     local listener <close> = assert(Passage.listen(3))
---     local conn = assert(listener:accept())
---     print(conn:peer().host) -- the tailnet peer's address, as the starter named it
---
--- For each connection the starter makes a pair of connected sockets,
--- sends one end over the channel (`sendfds`), and writes one line on the
--- other before any byte of the connection, after its length in five
--- digits (so that the child reads the line whole, and nothing past it):
---
---     <length><peer host> <peer port> <at host> <at port>[ <whois>]
---
--- naming the peer and the address it reached, which the child's
--- connection answers as its `peer` and `address`. Where [`Gate.serve`]
--- is given `whois`, the line ends with who the peer is, as
--- [`cosmic.tailscale.Tailscale.whois_encode`] writes it, or `null`
--- for no node of the tailnet; [`cosmic.web.Web.tailnet`] reads it in the
--- child, which has no tailnet node of its own to ask. The child writes one
--- `+` on the channel for each end it receives; the starter holds the
--- end it sent until then, as macOS shuts a socket in flight that no
--- process holds, and passes no more once 64 ends wait for that. Where the starter
--- names none (`-` and 0: no TCP address, or a host past 64 bytes), they
--- answer the socket's own, a unix address naming no file. The starter
--- then carries bytes both ways. A connection `accept` refuses is closed
--- in the starter and never reaches the child. After the starter closes
--- the passage, every `accept` of the child's fails at once.
--- @public

local Clock = require("cosmic.clock")
local Connection = require("internal.cosmic.connection")
local Defer = require("cosmic.defer")
local errors = require("internal.cosmic.errors")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local type Net = require("cosmic.net")
local type Stream = require("cosmic.stream")
local Poll = require("cosmic.poll")
local type Tailscale = require("cosmic.tailscale")
local Handoff = require("internal.cosmic.handoff")
local raw = require("internal.cosmic.socket")
local Splice = require("internal.cosmic.splice")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")

--- Asked each time before accept takes what is queued: one that finds
--- something there never waits, where a cancel is otherwise seen, and
--- one whose wait has ended may be cancelled before it goes on.
local task_cancelled = assert(Waits.cancelled, "passage: cosmic.poll sets cancelled as it loads")

--- Called before accept takes anything: a loop that always has
--- something queued would otherwise let other tasks run, and cancel it,
--- only in the read of an opening line, which loses that connection.
local give_way = assert(Waits.give_way, "passage: cosmic.poll sets give_way as it loads")

--- The most bytes of the line that opens a passed connection, whois
--- included: a connection whose line would be longer is not passed.
local MOST_LINE <const> = 16384

--- How many digits say that line's length, before it.
local LENGTH_DIGITS <const> = 5

--- The longest host the line names; a longer one is named `-`.
local MOST_HOST <const> = 64

--- How many connections the starter passes at once, from its `accept`
--- to the end of their carrying; past that it accepts no more until one
--- ends.
local MOST_AT_ONCE <const> = 64

--- How many sent ends the starter holds for the child to take; past
--- that it passes no more.
local MOST_HELD <const> = 64

--- How long the child waits for that line once the end has arrived.
local LINE_NS <const> = Clock.seconds(10)

--- How long a carried connection may pass no byte either way before the
--- starter ends it.
local IDLE_NS <const> = Clock.seconds(300)

--- A field of the opening line: a host, which holds no space or control
--- byte, or `-`.
local function host_of(address: Net.Address?): string, integer
  if address == nil or address.kind ~= "tcp" then return "-", 0 end
  local host = address.host
  if host == nil or host == "" or #host > MOST_HOST or host:find("[%c ]") ~= nil then
    return "-", 0
  end
  return host, address.port or 0
end

--- The address a pair of fields names, or nil for `-`.
local function address_of(host: string, port: integer): Net.Address?
  if host == "-" then return nil end
  return { kind = "tcp", host = host, port = port }
end

--- How [`Gate.serve`] admits connections.
local record ServeOptions
  --- Whether a connection may reach the child, asked before any of its
  --- bytes do: its `peer` is where it came from, and over a
  --- [`cosmic.tailnet`] node's listener, [`cosmic.web.tailnet.Node.whois`] says who that is.
  --- Nil admits every connection.
  accept?: function(conn: Net.Conn): boolean
  --- Who a connection admitted comes from, told to the child on its
  --- opening line ([`cosmic.net.passage`]): over a [`cosmic.tailnet`]
  --- node's listener, [`cosmic.web.tailnet.Node.whois`] of its `peer` and `address`
  --- hosts. False, or a whois whose `own` is true, is told as no node
  --- of the tailnet; nil and a Failure, or a raise, closes the
  --- connection, as an app that cannot tell who asks admits nobody.
  --- Nil tells the child nothing of who.
  whois?: function(conn: Net.Conn): (Tailscale.WhoIs | false) | (nil, Failure)
  --- Given why a connection was closed that `accept` did not refuse (its
  --- `whois` failed, a raise with its stack, the child took no end), or
  --- why the listener failed to accept, the first of failures in a row;
  --- nil to write each to stderr, as [`Net.ServeSpec.on_error`]. What it
  --- raises ends the run.
  on_error?: function(trouble: string)
end

--- What `accept` or `whois` raised, with the stack it raised from, which
--- is gone once xpcall returns.
local function traced(err: any): string
  return errors.trace(tostring(err), 2)
end

--- Gives `trouble` to `opts`'s `on_error`, or stderr.
local function report(opts: ServeOptions?, trouble: string)
  local on_error = if opts ~= nil then opts.on_error else nil end
  if on_error ~= nil then
    on_error(trouble)
    return
  end
  local _, _ = Fs.stderr:write("passage: " .. trouble .. "\n")
end

--- The next `count` bytes of the opening line of `from`, or nil and why
--- it gave fewer: "cancelled" as such, for its caller to tell.
local function exactly(from: Stream.Reader, count: integer): (string) | (nil, Failure)
  local got = ""
  while #got < count do
    local data, why = from:read(count - #got)
    if data == nil and why.kind == "cancelled" then return nil, why end
    if not data is string then
      return nil, Failure.new("passage: the connection ended before its opening line: " ..
          (if data == nil then why.message else "the starter closed it" end))
    end
    got = got .. data
  end
  return got
end

--- The opening line `from` begins with, read by its length, and nothing
--- past it.
local function opening(from: Stream.Reader): (string) | (nil, Failure)
  local digits, digits_why = exactly(from, LENGTH_DIGITS)
  if digits == nil then return nil, digits_why end
  local length = if digits:find("^%d+$") ~= nil then math.tointeger(tonumber(digits)) else nil end
  if length == nil or length < 1 or length > MOST_LINE then
    return nil, Failure.new("passage: a connection opened with no length of its line, up to " ..
        String.counted(MOST_LINE, "byte"))
  end
  local line, line_why = exactly(from, length)
  if line == nil then return nil, line_why end
  return line
end

--- The child's side: a listener over the channel at a descriptor, whose
--- `accept` takes the next connection the starter passes.
local class Listener is Net.Acceptor
  --- Where it listens: a unix address naming no file, `passage:<fd>`.
  address: Net.Address
  --- Internal: the channel's descriptor, held as a socket.
  socket: raw.Socket
  --- Internal: whether it is open.
  mut open: boolean
  --- Internal: the default wait of `accept`, nil for none.
  limit?: integer
  --- Internal: how many ends were taken that the starter was not told of.
  mut owed: integer

  --- The next connection the starter passes, once it has come and its
  --- opening line has been read, waiting as long as `wait_ns` (nil for
  --- the listener's own limit) for it to come, and then at most ten
  --- seconds at a time for that line, which the starter writes at once.
  --- Nil and a [`Failure`] where none comes in time, the starter has
  --- closed its end, or what came is no connection of this protocol,
  --- whose end is closed, as one there was no descriptor free for is.
  --- A cancelled task's call fails "cancelled" even where a connection
  --- is there to take, and leaves it to the next call. One cancelled
  --- while it reads the opening line fails so too, and closes that
  --- connection.
  function accept(self, wait_ns?: integer): (Net.Conn) | (nil, Failure)
    Poll.checked_ns(wait_ns, "net", "wait_ns", 2)
    local wait = wait_ns or self.limit
    give_way()
    local deadline = Clock.deadline(wait)
    while self.open do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      -- Where the starter is gone, receiving says so.
      local _, _ = self:tell()
      local errno = 0
      local taken, received = pcall(function(): {raw.Socket}?
        local got, _, number = raw.recvfds(self.socket:fd(), 1)
        errno = number or 0
        return got
      end)
      local ends: {raw.Socket}? = if taken then received else nil end
      if ends ~= nil then
        local socket = ends[1]!
        self.owed = self.owed + 1
        local heard, heard_why = self:tell()
        if not heard then
          local _, _ = socket:close()
          return nil, heard_why
        end
        local checked, why = raw.unix_stream(socket:fd())
        if not checked then
          local _, _ = socket:close()
          return nil, Failure.new("passage: the starter did not send a unix stream socket: " .. why)
        end
        return self:opened(socket)
      end
      if not taken or errno == raw.EPROTO then
        -- The starter has gone, or its frame gave no end this process can
        -- hold: the starter is told that one is done with all the same, which
        -- fails where it has gone: a Gate closes its channel both ways.
        self.owed = self.owed + 1
        local heard, _ = self:tell()
        if not heard then
          local _, _ = self:close()
          return nil, Failure.closed("passage: the starter closed the passage")
        end
        return nil, Failure.new("passage: the starter sent what this process could not take: no descriptor was free, or " ..
            (if taken then "it is not a connection" else "it is one this process keeps" end))
      end
      if errno ~= raw.EAGAIN then return nil, Failure.new("passage: " .. tostring(errno)) end
      local left: integer? = if deadline ~= nil then math.max(deadline - Clock.monotonic_ns(), 0) else nil end
      local ready, failure = Poll.readable(self.socket:fd(), left)
      if not ready then return nil, failure end
    end
    return nil, Failure.closed("passage: the listener is closed")
  end

  --- Internal: tells the starter of each end taken that it was not told
  --- of, with one `+`, so that it lets go of its own. It waits for
  --- nothing: what a full channel does not take, the next `accept` tells.
  function tell(self): (true) | (nil, Failure)
    while self.owed > 0 do
      local sent, why, errno = raw.send(self.socket:fd(), string.rep("+", self.owed))
      if sent == nil then
        if errno == raw.EAGAIN then return true end
        self.owed = 0
        return nil, Failure.new("passage: the starter's channel: " .. tostring(why))
      end
      self.owed = self.owed - sent
    end
    return true
  end

  --- Internal: the connection over `socket`, once its opening line is read.
  function opened(self, socket: raw.Socket): (Net.Conn) | (nil, Failure)
    local reading = Connection.new(socket, LINE_NS)
    local line, why = opening(reading)
    if line == nil then
      local _, _ = reading:close()
      return nil, why
    end
    local peer_host, peer_port, at_host, at_port, whois = line:match("^(%S+) (%d+) (%S+) (%d+) (.+)$")
    if peer_host == nil then
      peer_host, peer_port, at_host, at_port = line:match("^(%S+) (%d+) (%S+) (%d+)$")
    end
    local peer_number, at_number = math.tointeger(tonumber(peer_port)), math.tointeger(tonumber(at_port))
    if peer_host == nil or peer_number == nil or at_number == nil or at_host == nil or peer_number > 65535 or
        at_number > 65535 then
      local _, _ = reading:close()
      return nil, Failure.new("passage: connection opening line has no valid peer address")
    end
    -- The bytes after the line are the connection's: none was read past it.
    local conn = Connection.passed(socket, address_of(peer_host, peer_number), address_of(at_host, at_number), self.limit,
      whois)
    return conn
  end

  function __close(self)
    local _, _ = self:close()
  end

  --- Stops listening, closing the channel: the starter serves no more.
  --- Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    if self.open then
      self.open = false
      Poll.closing(self.socket:fd())
      local _, _ = self.socket:close()
    end
    return true
  end
end

--- What one [`Gate.serve`] call holds: whether it has ended, how many
--- connections it is passing, and what it must close or cancel at its end.
local record Serving
  --- Whether it has ended: what it admits from then is closed.
  mut ended: boolean
  --- How many connections it is passing now.
  mut busy: integer
  --- The connections it holds now, accepted or carried.
  live: mut {Net.Conn: boolean}
  --- Each accepted connection's task, from its `accept` to the end of its
  --- carrying.
  tasks: mut {Net.Conn: Poll.Task}
  --- The tasks carrying a connection's bytes back from the child.
  backs: mut {Poll.Task: boolean}
  --- The task accepting connections, which ends the serving.
  mut accepting?: Poll.Task
end

--- The starter's side, which [`passage.open`] returns.
local class Gate
  --- The descriptor to hand the child, as one of its
  --- [`Child.Options.fds`]; closed in this process by [`started`].
  child_fd: integer
  --- Internal: this process's end of the channel, and the child's.
  mine: raw.Socket
  --- Internal: see `mine`.
  theirs: raw.Socket
  --- Internal: whether it is closed.
  mut closed: boolean
  --- Internal: the serving calls running, each ended by [`close`].
  serving: mut {Serving: boolean}
  --- Internal: the ends sent to the child and held until it says it took
  --- them, oldest first.
  mut held: mut {Handoff.Sent}
  --- Internal: the task reading the child's word on the channel, while
  --- an end is held or a serving runs.
  mut hearing?: Poll.Task
  --- Internal: whether the child's end is gone, or it broke the protocol.
  mut gone: boolean

  --- Closes this process's copy of the child's end, once the child holds
  --- it (once [`Child.start`] returns): from then the channel ends when
  --- the child does. Until then [`serve`] cannot see the child end.
  function started(self)
    local _, _ = self.theirs:close()
  end

  --- Internal: reads the child's word on the channel: each `+` lets go of
  --- the oldest end held; its end closing, or any other byte, is the
  --- child gone, which ends every serving. Stops once nothing is held and
  --- nothing served.
  function hear(self)
    while not self.closed and not self.gone do
      local data, _, errno = raw.recv(self.mine:fd(), 256)
      if data == nil and errno == raw.EAGAIN then
        local ready, _ = Poll.readable(self.mine:fd())
        -- Cancelled by `quiet` or `close`, which have let it go already
        -- (a new one may hear by now).
        if not ready then return end
      elseif data == nil or data == "" or data:find("[^+]") ~= nil then
        self:went()
      elseif #data > #self.held then
        -- More words than ends sent: no honest child says that, and
        -- reading on would let one keep this loop from yielding.
        self:went()
      else
        for _ = 1, #data do
          local oldest = table.remove(self.held, 1)!
          oldest:release()
        end
        if #self.held == 0 and next(self.serving) == nil then break end
      end
    end
    self.hearing = nil
  end

  --- Internal: stops hearing where nothing is held and nothing served.
  function quiet(self)
    local hearing = self.hearing
    if hearing ~= nil and #self.held == 0 and next(self.serving) == nil then
      self.hearing = nil
      hearing:cancel()
    end
  end

  --- Internal: the child is gone: let go of what is held, end each serving.
  function went(self)
    self.gone = true
    for _, held in ipairs(self.held) do
      held:release()
    end
    self.held = {}
    for serving in pairs(self.serving) do
      local accepting = serving.accepting
      if accepting ~= nil then accepting:cancel() end
    end
  end

  --- Internal: starts hearing the child, unless it is already.
  function listening(self)
    local hearing = self.hearing
    -- One of a run that has ended (a task of it raised) hears no more.
    if (hearing == nil or hearing:has_ended()) and not self.gone and not self.closed then
      self.hearing = Poll.spawn(function() self:hear() end)
    end
  end

  --- Internal: sends the child one end of a new pair, opened with the
  --- line naming `peer` and `at`, and `whois` where given; the other
  --- end, or nil and why.
  function handed(self, peer: Net.Address?, at: Net.Address?, whois?: string): (Net.Conn) | (nil, Failure)
    local peer_host, peer_port = host_of(peer)
    local at_host, at_port = host_of(at)
    local line = ("%s %d %s %d"):format(peer_host, peer_port, at_host, at_port)
    if whois ~= nil then line = line .. " " .. whois end
    if #line > MOST_LINE then
      return nil, Failure.new("passage: a connection's opening line would be longer than " ..
          String.counted(MOST_LINE, "byte"))
    end
    if self.closed then return nil, Failure.new("passage: the gate is closed") end
    if self.gone then return nil, Failure.new("passage: the child's end is gone") end
    -- Heard from here on: after a run that raised, what frees the places
    -- may wait unread.
    if #self.held >= MOST_HELD then self:listening() end
    -- A child slow to accept is waited on, as a full channel is.
    local waited = Clock.monotonic_ns() + LINE_NS
    while #self.held >= MOST_HELD and not self.closed and not self.gone do
      if Clock.monotonic_ns() >= waited then
        return nil, Failure.new("passage: the child has taken none of " .. String.counted(MOST_HELD, "end") .. " sent")
      end
      local slept, failure = Clock.sleep(Clock.ms(20))
      if not slept then return nil, failure end
    end
    if self.closed or self.gone then return nil, Failure.new("passage: the child's end is gone") end
    local passed, why = Handoff.pass(self.mine:fd(), Clock.monotonic_ns() + LINE_NS,
      function(): boolean return self.closed end)
    if passed == nil then return nil, Failure.new("passage: the child's end: " .. why) end
    local near, far = passed.mine, passed.sent
    if self.closed or self.gone then
      far:release()
      local _, _ = near:close()
      return nil, Failure.new("passage: the child's end is gone")
    end
    -- Held until the child says it took it (see the module's note).
    self.held[#self.held + 1] = far
    self:listening()
    local conn = Connection.new(near, LINE_NS)
    local wrote, failure = conn:write(("%0" .. tostring(LENGTH_DIGITS) .. "d"):format(#line) .. line)
    if wrote == nil then
      local _, _ = conn:close()
      return nil, failure
    end
    return conn
  end

  --- Internal: passes `conn` to the child, unless `serving` has ended, and
  --- carries it until both directions end; with `whois`, telling the
  --- child who it comes from. True once it was carried, or `serving` or
  --- the child ended; nil and why where it could not be passed.
  function pass(self, conn: Net.Conn, serving: Serving, whois?: function(conn: Net.Conn): (Tailscale.WhoIs | false) | (nil, Failure)): (true) | (nil, Failure)
    local told: string? = nil
    if whois ~= nil then
      local who, who_why = whois(conn)
      if who == nil then
        if serving.ended then return true end
        return nil, Failure.new("whois: " .. tostring(who_why))
      end
      if who == false or who.own then
        told = "null"
      else
        -- Required here, so that a child that only listens loads none of it.
        local Encoder = require("cosmic.tailscale")
        told = Encoder.whois_encode(who)
      end
    end
    if serving.ended then return true end
    local peer, _ = conn:peer()
    local at, _ = conn:address()
    local inside, handed_why = self:handed(peer, at, told)
    if inside == nil then
      if serving.ended or self.gone or self.closed then return true end
      return nil, handed_why
    end
    if serving.ended then
      local _, _ = inside:close()
      return true
    end
    serving.live[inside], serving.live[conn] = true, true
    inside:set_timeout(IDLE_NS)
    conn:set_timeout(IDLE_NS)
    local moved = Splice.moved(IDLE_NS)
    local back = Poll.spawn(function() Splice.carry(inside, conn, moved) end)
    serving.backs[back] = true
    Splice.carry(conn, inside, moved)
    local _, _ = back:join()
    serving.backs[back] = nil
    local _, _ = inside:close()
    serving.live[inside], serving.live[conn] = nil, nil
    return true
  end

  --- Accepts connections at `listener` and passes each to the child, in a
  --- task of its own, until the child ends (its end of the channel closes,
  --- once [`started`], or it writes anything but one `+` per end sent),
  --- [`close`] is called, `listener` is closed for good, or this task is
  --- cancelled;
  --- then every connection this call carries, or is still admitting, is
  --- closed. `opts.accept` is asked of each connection first, before any
  --- byte reaches the child: one it answers false for, or raises for, is
  --- closed; then `opts.whois`, whose answer the child is told. What
  --- fails or raises goes to `opts.on_error`. A failed
  --- `accept` of the listener is waited out (a timeout at once, any other
  --- a tenth of a second later) and asked again, as
  --- [`Net.serve`] does, but for one closed for good ([`Failure.closed`]),
  --- which ends serving. At most 64 connections are passed at once; past
  --- that the next waits to be accepted. The listener stays the caller's.
  --- In a task of [`Poll.run`].
  function serve(self, listener: Net.Acceptor, opts?: ServeOptions)
    local accept = if opts ~= nil then opts.accept else nil end
    local whois = if opts ~= nil then opts.whois else nil end
    local serving: Serving = { ended = false, busy = 0, live = {}, tasks = {}, backs = {} }
    self.serving[serving] = true
    -- However this ends, as the run closing its tasks for a raise does: a
    -- serving left in the gate would keep a later run hearing for ever.
    local _ <close> = Defer.new(function()
      self:ended(serving)
      local accepting = serving.accepting
      if accepting ~= nil then accepting:cancel() end
      self:quiet()
    end)
    if self.gone then return end
    local failing = false
    local accepting = Poll.spawn(function()
      while not self.closed and not serving.ended do
        if serving.busy >= MOST_AT_ONCE then
          local slept, _ = Clock.sleep(Clock.ms(20))
          if not slept then return end
        else
          local conn, failure = listener:accept()
          if conn == nil then
            if failure.kind == "cancelled" or failure.kind == "closed" then return end
            if failure.kind ~= "timeout" then
              if not failing then report(opts, "accepting: " .. failure.message) end
              failing = true
              local slept, _ = Clock.sleep(Clock.ms(100))
              if not slept then return end
            end
          else
            failing = false
            serving.busy = serving.busy + 1
            serving.live[conn] = true
            serving.tasks[conn] = Poll.spawn(function()
              -- Named before it is closed.
              local peer, _ = conn:peer()
              local passed, trouble = true, ""
              local admitted = true
              if accept ~= nil then
                local asked, answer = xpcall(accept, traced, conn)
                admitted = asked and answer == true
                if not asked then
                  passed, trouble = serving.ended, "accept: " .. tostring(answer)
                end
              end
              if admitted and not serving.ended then
                local ran, why = xpcall(function()
                  local carried, unpassed = self:pass(conn, serving, whois)
                  passed, trouble = carried == true, if carried == true then "" else tostring(unpassed) end
                end, traced)
                if not ran then passed, trouble = serving.ended, tostring(why) end
              end
              local _, _ = conn:close()
              serving.live[conn] = nil
              serving.tasks[conn] = nil
              serving.busy = serving.busy - 1
              if not passed then
                local host, port = host_of(peer)
                report(opts, "a connection from " .. host .. ":" .. tostring(port) .. " was closed: " .. trouble)
              end
            end)
          end
        end
      end
    end)
    -- The child's end closing, or its breaking the protocol, ends serving
    -- (see `hear`).
    serving.accepting = accepting
    self:listening()
    local _, _ = accepting:join()
  end

  --- Internal: ends `serving`: what it admits from now is closed, and what
  --- it carries is closed now.
  function ended(self, serving: Serving)
    serving.ended = true
    self.serving[serving] = nil
    for _, task in pairs(serving.tasks) do
      task:cancel()
    end
    for task in pairs(serving.backs) do
      task:cancel()
    end
    for conn in pairs(serving.live) do
      local _, _ = conn:close()
    end
  end

  --- A connection to the child made here, with no listener: what this
  --- process reaches the child at itself. `peer` is the address the child
  --- is told it came from; nil names none, and the child's connection
  --- then answers its socket's own. It waits for no read or write (set
  --- one with `set_timeout`). Nil and a [`Failure`] where the gate is
  --- closed, the child's end is gone, or 64 ends wait for the child to
  --- take them for ten seconds. Until the child takes the end, the gate
  --- reads its channel in a task of the run: close the gate in the run.
  function dial(self, peer?: Net.Address): (Net.Conn) | (nil, Failure)
    local conn, failure = self:handed(peer, nil)
    if conn == nil then return nil, failure end
    conn:set_timeout(nil)
    return conn
  end

  --- What makes another child's connections to this one, as that
  --- child's start routes a target ([`Child.Options.routes`]): each is a
  --- [`dial`], this child told it came from `peer` (nil names none), so
  --- that sandboxes reach each other with no network of the host's
  --- between them. The target's host and port are not passed on, and
  --- its timeout is not: a dial waits as [`dial`] does.
  ---
  ---     local b = assert(Passage.open())
  ---     -- child b listens at descriptor 3: Passage.listen(3)
  ---     local server = assert(Child.start(serve_b, { timeout_ns = Child.FOREVER, policy = policy_b,
  ---       fds = { [3] = b.child_fd } }))
  ---     b:started()
  ---     local client = assert(Child.start(client_a, { timeout_ns = Child.FOREVER,
  ---       policy = { grants = { { connect = "b:8080" } } },
  ---       routes = { ["b:8080"] = b:route(Net.tcp("a", 0)) } }))
  function route(self, peer?: Net.Address): function(string, integer, integer): (Stream.Duplex) | (nil, Failure)
    return function(_: string, _: integer, _: integer): (Stream.Duplex) | (nil, Failure)
      local conn, failure = self:dial(peer)
      if conn == nil then return nil, failure end
      local duplex: Stream.Duplex = conn
      return duplex
    end
  end

  --- Closes both ends of the channel and ends every [`serve`]: what they
  --- carry is closed. Safe to call more than once.
  function close(self)
    if not self.closed then
      self.closed = true
      for serving in pairs(self.serving) do
        self:ended(serving)
      end
      local hearing = self.hearing
      if hearing ~= nil then hearing:cancel() end
      for _, held in ipairs(self.held) do
        held:release()
      end
      self.held = {}
      Poll.closing(self.mine:fd())
      local _, _ = self.mine:close()
      local _, _ = self.theirs:close()
    end
  end

  function __close(self)
    self:close()
  end
end

local record passage
  type Gate = Gate
  type Listener = Listener
  type ServeOptions = ServeOptions
  type Serving = Serving
  --- Internal: the opening line a connection begins with.
  opening: function(from: Stream.Reader): (string) | (nil, Failure)
end

passage.opening = opening

--- A new passage: a channel whose `child_fd` a child is handed. Nil and
--- a [`Failure`] where no socket pair can be made.
function passage.open(): (Gate) | (nil, Failure)
  local pair, why = raw.pair()
  if pair == nil then return nil, Failure.new("passage: cannot create socket pair: " .. why) end
  local mine, theirs = pair[1]!, pair[2]!
  local made: Gate = { child_fd = theirs:fd(), mine = mine, theirs = theirs, closed = false, serving = {}, held = {}, hearing = nil, gone = false }
  return made
end

--- The child's side: the passage at descriptor `fd`, as a listener, which
--- takes `fd` over: it is closed here, and the listener holds a copy
--- closed on exec, so that closing the listener ends the starter's
--- serving. `opts.timeout_ns` is how long its `accept` waits by default.
--- Anything but a unix stream socket fails nil and a [`Failure`], and
--- leaves `fd` open.
function passage.listen(fd: integer, opts?: Net.ListenOptions): (Listener) | (nil, Failure)
  local adopted, why = raw.adopt_unix(fd)
  if adopted == nil then
    return nil, Failure.new("passage: descriptor " .. tostring(fd) .. " is not a unix stream socket: " .. why)
  end
  -- The listener holds the channel alone, closed on exec, so that its
  -- `close`, or this process's end, ends the starter's serving: a copy
  -- left at `fd`, or one a program this one starts inherits, would not.
  local _, _ = sys.close(fd)
  local made: Listener = {
    address = { kind = "unix", path = "passage:" .. tostring(fd) },
    socket = adopted, open = true, owed = 0, limit = if opts ~= nil then opts.timeout_ns else nil end,
  }
  return made
end

return passage
