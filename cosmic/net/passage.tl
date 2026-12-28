--- Passes accepted connections into a sandboxed child over a unix stream socket. A process that listens where its
--- child cannot (for example, on a tailnet node) accepts and filters connections, then sends each admitted connection
--- over the channel. The child accepts them like any listener without holding the listener, the node, or its keys.
---
--- The starter opens a passage, passes its child end as a file descriptor ([`Child.Options.fds`]), and serves a
--- listener into it in a task:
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
--- The child wraps the passage as a listener for [`Net.serve`] or [`cosmic.web`]:
---
---     local listener <close> = assert(Passage.listen(3))
---     local conn = assert(listener:accept())
---     print(conn:peer().host) -- the tailnet peer's address, as the starter named it
---
--- For each connection, the starter creates a connected socket pair and sends one end over the channel (`sendfds`).
--- Before forwarding any connection bytes, it writes a five-digit length followed by one header line on the other
--- end, so the child reads the exact line and nothing past it:
---
---     <length><peer host> <peer port> <at host> <at port>[ <whois>]
---
--- The line gives the peer and local addresses, which the child's connection returns from `peer` and `address`. When
--- [`Gate.serve`] has a `whois` callback, the line ends with the peer identity encoded by
--- [`cosmic.tailscale.Tailscale.whois_encode`], or `null` for a non-tailnet peer; [`cosmic.web.Web.tailnet`] reads
--- this in the child, which has no tailnet node of its own.
---
--- The child writes `+` on the channel for each socket end it receives. The starter holds the sent end until that `+`
--- arrives (macOS closes an in-flight socket if no process holds it) and stops passing once 64 ends are waiting. When
--- the starter sends `-` and 0 (no TCP address, or a host over 64 bytes), `peer` and `address` return the socket's
--- own unnamed unix address.
---
--- The starter then carries bytes in both directions. A connection that `accept` refuses is closed in the starter and
--- never reaches the child. Once the starter closes the passage, every `accept` in the child fails immediately.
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

--- Checked before accept takes a queued item. An accept that finds an item ready never waits (where cancellation is
--- normally observed), and one waking from a wait may be cancelled before continuing.
local task_cancelled = assert(Waits.cancelled, "passage: cosmic.poll sets cancelled as it loads")

--- Called before accept takes a queued item. Otherwise, a loop with work always queued yields (and observes
--- cancellation) only while reading an opening line, which drops that connection.
local give_way = assert(Waits.give_way, "passage: cosmic.poll sets give_way as it loads")

--- Maximum byte length of a passed connection's opening line, including whois. A connection with a longer line is not
--- passed.
local MOST_LINE <const> = 16384

--- Number of length digits preceding the opening line.
local LENGTH_DIGITS <const> = 5

--- Maximum host length in the opening line; longer hosts are sent as `-`.
local MOST_HOST <const> = 64

--- Maximum connections the starter carries at once, from `accept` until they finish. Beyond this limit, it stops
--- accepting until one ends.
local MOST_AT_ONCE <const> = 64

--- Maximum sent socket ends the starter holds waiting for the child. Beyond this limit, it stops passing new ones.
local MOST_HELD <const> = 64

--- How long the child waits for the opening line after receiving a socket end.
local LINE_NS <const> = Clock.seconds(10)

--- Idle timeout before the starter closes a carried connection with no traffic in either direction.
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

--- Returns the address for `host` and `port`, or nil for `-`.
local function address_of(host: string, port: integer): Net.Address?
  if host == "-" then return nil end
  return { kind = "tcp", host = host, port = port }
end

--- How [`Gate.serve`] admits connections.
local record ServeOptions
  --- Decides whether a connection may reach the child, called before any of its bytes do. Its `peer` is where it came
  --- from, and over a [`cosmic.tailnet`] node's listener, [`cosmic.web.tailnet.Node.whois`] says who that is. Nil
  --- admits every connection.
  accept?: function(conn: Net.Conn): boolean
  --- Identifies who an admitted connection comes from, sent to the child on its opening line
  --- ([`cosmic.net.passage`]). Over a [`cosmic.tailnet`] node's listener, this is [`cosmic.web.tailnet.Node.whois`]
  --- of its `peer` and `address` hosts. Returning false or a whois with `own` true tells the child the peer is not a
  --- tailnet node. Returning nil and a Failure, or raising, closes the connection because an app that cannot tell who
  --- asks admits nobody. Nil omits the caller identity.
  whois?: function(conn: Net.Conn): (Tailscale.WhoIs | false) | (nil, Failure)
  --- Called when a connection closes for a reason other than `accept` refusing it (its `whois` failed, a callback
  --- raised with its stack, or the child took no end), or on the first of consecutive listener accept failures. Nil
  --- writes each message to stderr, as [`Net.ServeSpec.on_error`] does. Anything `on_error` raises ends the run.
  on_error?: function(trouble: string)
end

--- Returns what `accept` or `whois` raised with the stack it raised from, which is gone once xpcall returns.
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

--- Returns the next `count` bytes of `from`'s opening line, or nil and a Failure if fewer arrive. Preserves a
--- "cancelled" failure so the caller can distinguish it.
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

--- Returns the opening line of `from`, reading only its declared length and nothing past it.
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

  --- Returns the next connection the starter passes once it arrives and its opening line is read. Waits up to
  --- `wait_ns` (nil uses the listener's limit) for the connection, then at most ten seconds at a time for the opening
  --- line, which the starter writes at once. Returns nil and a [`Failure`] if none arrives in time, the starter
  --- closed its end, or what arrived is not a connection of this protocol; an invalid connection is closed, as is one
  --- with no free descriptor. A cancelled task fails "cancelled" even if a connection is ready, leaving it for the
  --- next call. A task cancelled while reading the opening line also fails "cancelled" and closes that connection.
  function accept(self, wait_ns?: integer): (Net.Conn) | (nil, Failure)
    Poll.checked_ns(wait_ns, "net", "wait_ns", 2)
    local wait = wait_ns or self.limit
    give_way()
    local deadline = Clock.deadline(wait)
    while self.open do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      -- If the starter is gone, receiving reports it.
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
        -- The starter is gone, or its frame gave no end this process can hold. Tell the starter one end is done
        -- either way; that fails if it is gone, because a Gate closes its channel both ways.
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

  --- Internal: sends one `+` for each unacknowledged end so the starter releases its copy. Does not wait; any `+` a
  --- full channel rejects is sent on the next `accept`.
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

  --- Internal: returns the connection over `socket` once its opening line is read.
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

  --- Stops listening and closes the channel so the starter stops serving. Safe to call more than once.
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
  --- Whether serving has ended; any connection admitted afterward is closed.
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

  --- Closes this process's copy of the child's end once the child holds it (after [`Child.start`] returns). From then
  --- on, the channel closes when the child ends; until then, [`serve`] cannot detect that the child has ended.
  function started(self)
    local _, _ = self.theirs:close()
  end

  --- Internal: reads from the child on the channel. Each `+` releases the oldest held end; the child closing its end
  --- or sending any other byte marks it gone and ends every serving. Stops when nothing is held and nothing is being
  --- served.
  function hear(self)
    while not self.closed and not self.gone do
      local data, _, errno = raw.recv(self.mine:fd(), 256)
      if data == nil and errno == raw.EAGAIN then
        local ready, _ = Poll.readable(self.mine:fd())
        -- Cancelled by `quiet` or `close`, which already cleared it (a new task may be hearing by now).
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

  --- Internal: stops hearing when nothing is held and nothing is being served.
  function quiet(self)
    local hearing = self.hearing
    if hearing ~= nil and #self.held == 0 and next(self.serving) == nil then
      self.hearing = nil
      hearing:cancel()
    end
  end

  --- Internal: marks the child gone, releases all held ends, and ends every serving.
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

  --- Internal: starts hearing the child if not already doing so.
  function listening(self)
    local hearing = self.hearing
    -- A task from a previous run that ended (because a task raised) hears no more.
    if (hearing == nil or hearing:has_ended()) and not self.gone and not self.closed then
      self.hearing = Poll.spawn(function() self:hear() end)
    end
  end

  --- Internal: sends the child one end of a new socket pair with an opening line for `peer`, `at`, and optional
  --- `whois`. Returns the other end, or nil and a Failure.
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
    -- Ensure a hearing task is running: after a run that raised, acknowledgments that free slots may wait unread.
    if #self.held >= MOST_HELD then self:listening() end
    -- Waits on a child that is slow to accept, as with a full channel.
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

  --- Internal: passes `conn` to the child unless `serving` has ended, forwarding data until both directions end. If
  --- `whois` is given, sends the caller identity to the child. Returns true once done or when `serving` or the child
  --- ends, or nil and a Failure if passing fails.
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

  --- Accepts connections on `listener` and passes each to the child in its own task. Must run in a task of
  --- [`Poll.run`]. Stops when the child ends (its channel end closes after [`started`], or it writes anything other
  --- than one `+` per end sent), [`close`] is called, `listener` closes for good ([`Failure.closed`]), or this task
  --- is cancelled. When serving stops, every connection this call carries or is still admitting is closed. For each
  --- connection, `opts.accept` runs first, before any byte reaches the child; if it returns false or raises, the
  --- connection closes. Then `opts.whois` runs and its result is sent to the child. Any failure or raise goes to
  --- `opts.on_error`. A failed listener `accept` retries immediately on a timeout or after a tenth of a second
  --- otherwise, as [`Net.serve`] does, except [`Failure.closed`], which ends serving. At most 64 connections are
  --- passed at once; beyond that, the next connection waits to be accepted. The listener stays the caller's.
  function serve(self, listener: Net.Acceptor, opts?: ServeOptions)
    local accept = if opts ~= nil then opts.accept else nil end
    local whois = if opts ~= nil then opts.whois else nil end
    local serving: Serving = { ended = false, busy = 0, live = {}, tasks = {}, backs = {} }
    self.serving[serving] = true
    -- Clean up however this ends, including when the run closes its tasks on a raise. A serving left in the gate
    -- would keep a later run hearing forever.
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

  --- Internal: ends `serving`, closing every connection it carries now and any it admits afterward.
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

  --- Opens a direct connection to the child without a listener. `peer` is the address reported to the child; if nil,
  --- the child's connection returns its socket's own address. The connection has no read or write timeout (set one
  --- with `set_timeout`). Returns nil and a [`Failure`] if the gate is closed, the child's end is gone, or 64 ends
  --- wait unaccepted for ten seconds. Until the child takes the end, the gate reads its channel in a task of the run;
  --- close the gate within the run.
  function dial(self, peer?: Net.Address): (Net.Conn) | (nil, Failure)
    local conn, failure = self:handed(peer, nil)
    if conn == nil then return nil, failure end
    conn:set_timeout(nil)
    return conn
  end

  --- Returns a route function for [`Child.Options.routes`] that connects another child to this one. Each connection
  --- calls [`dial`] with `peer` as the reported origin (nil reports none), letting sandboxes reach each other without
  --- using the host network. The target's host, port, and timeout are ignored; each connection waits as [`dial`]
  --- does.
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

  --- Closes both ends of the channel, ends every [`serve`], and closes the connections they carry. Safe to call more
  --- than once.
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

--- Opens a new passage whose `child_fd` can be handed to a child. Returns nil and a [`Failure`] if no socket pair can
--- be created.
function passage.open(): (Gate) | (nil, Failure)
  local pair, why = raw.pair()
  if pair == nil then return nil, Failure.new("passage: cannot create socket pair: " .. why) end
  local mine, theirs = pair[1]!, pair[2]!
  local made: Gate = { child_fd = theirs:fd(), mine = mine, theirs = theirs, closed = false, serving = {}, held = {}, hearing = nil, gone = false }
  return made
end

--- Returns a listener for the child's side of the passage at descriptor `fd`. Takes ownership of `fd`, closing it and
--- holding a close-on-exec copy so that closing the listener ends the starter's serving. `opts.timeout_ns` sets the
--- default wait for `accept`. Returns nil and a [`Failure`] if `fd` is not a unix stream socket, leaving `fd` open.
function passage.listen(fd: integer, opts?: Net.ListenOptions): (Listener) | (nil, Failure)
  local adopted, why = raw.adopt_unix(fd)
  if adopted == nil then
    return nil, Failure.new("passage: descriptor " .. tostring(fd) .. " is not a unix stream socket: " .. why)
  end
  -- The listener holds the only copy of the channel, closed on exec. That way, its `close` or this process exiting
  -- ends the starter's serving. A copy left at `fd` or inherited by a child process would not.
  local _, _ = sys.close(fd)
  local made: Listener = {
    address = { kind = "unix", path = "passage:" .. tostring(fd) },
    socket = adopted, open = true, owed = 0, limit = if opts ~= nil then opts.timeout_ns else nil end,
  }
  return made
end

return passage
