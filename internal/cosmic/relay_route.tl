--- The route between a sandbox's relay and the process that started it:
--- how the relay has its starter make a connection the relay may not make
--- itself, such as one through a tailnet node the starter holds
--- ([`Child.Options.tailnet`]). The relay judges each request against
--- the policy's grants first, as for any connection
--- ([`internal.cosmic.relay_server`]); a granted target the starter routes
--- goes here, never to the network.
---
--- The two share a channel, a unix stream socket each holds one end of.
--- For each connection the relay makes a pair of connected sockets
--- and sends one end over the channel ([`Handoff.pass`]), keeps the
--- other, and writes one line on it. It holds the end it sent until the
--- answer comes (macOS shuts a socket in flight that no process holds), so
--- a starter that closes an end unanswered is waited on until the ask's
--- deadline:
---
---     <host> <port> <timeout_ns>\n
---
--- The starter answers that line on the end it received, with `ok\n` once
--- its connection is made, after which each side's bytes are the other
--- side's, or `no <why>\n`, and the end is closed. `<why>` is one of a
--- few fixed texts, never a failure's own words: the relay passes it on to
--- the sandboxed program, which must not read there what the starter knows
--- of its own network; the starter is told those in its own process
--- ([`Route.Failed`]). The relay reads the answer a byte at a time, so no
--- byte of what follows is lost.
---
---     -- the starter, in a task of its run:
---     Route.serve(channel, function(host, port, timeout_ns)
---       -- the relay's word is not taken: refuse what is not routed
---       if not routed(host, port) then return nil, Failure.new("not routed") end
---       return node:dial_duplex(host, port, timeout_ns)
---     end)
---     -- the relay:
---     local socket, why = Route.ask(channel, "100.64.0.3", 5432, Clock.seconds(10))
---
--- Neither side needs [`cosmic.net`]: the ends are read and written as
--- plain sockets here, so [`cosmic.child`], which serves the route, does
--- not load the network or TLS for it. The relay makes its own
--- connection of the socket [`Route.ask`] returns.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

local Handoff = require("internal.cosmic.handoff")
local raw = require("internal.cosmic.socket")
local Splice = require("internal.cosmic.splice")

local record Route
  --- Makes the connection a relay asked the starter for: to `host` (a
  --- name, or a numeric address without brackets) at `port`, waiting at
  --- most `timeout_ns`. The connection, or nil and a Failure, of which the
  --- relay learns only whether it timed out, was refused or was
  --- unreachable.
  type Dial = function(host: string, port: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)

  --- Told in the starter, in a task of its run, why a dial of `host` at
  --- `port` made no connection, once the relay is answered. The relay
  --- chose both, so `host` is any bytes but white space. What it raises is
  --- dropped.
  type Failed = function(host: string, port: integer, failure: Failure)
end

--- The most bytes of a request or an answer line.
local MOST_LINE <const> = 512

--- The longest the starter waits for a request line, and the longest it
--- lets a dial last, whatever the relay asked.
local MOST_WAIT_NS <const> = Clock.seconds(30)

--- How many bytes a read takes at most.
local CHUNK <const> = 65536

--- How long a spliced connection may pass no byte either way before the
--- starter ends it: the relay's own idle wait, so the starter's run is
--- not held by a peer that went quiet after the relay ended.
local IDLE_NS <const> = Clock.seconds(300)

--- How often a starter answering all it may looks for the channel's end,
--- which no event tells while requests wait on the channel unread.
local LOOK_NS <const> = Clock.seconds(1)

--- How many requests the starter answers at once; past that it takes no
--- more from the channel until one is done.
local MOST_AT_ONCE <const> = 64

--- One end of a pair the route made, read and written as a plain socket:
--- what the starter carries a routed connection on, and what both sides
--- write their lines on. Each read and send asks not to wait
--- (MSG_DONTWAIT) and Poll waits instead: the relay made the end the
--- starter holds, and may have left it, or later set it, blocking, which
--- must not hold the starter's thread.
local class Ends is Stream.Duplex
  socket: raw.Socket
  mut open: boolean
  mut limit?: integer

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    while self.open do
      if max_bytes ~= nil and max_bytes < 1 then
        error("route: read's max_bytes must be positive", 2)
      end
      local data, why, errno = raw.recv(self.socket:fd(), math.min(max_bytes or CHUNK, CHUNK))
      if data == "" then return false end
      if data ~= nil then return data end
      if errno ~= raw.EAGAIN then return nil, Failure.of_words(why) end
      local ready, failure = Poll.readable(self.socket:fd(), self.limit)
      if not ready then return nil, failure end
    end
    return nil, Failure.of_words("route: the end is closed")
  end

  function write(self, data: string): (true) | (nil, Failure)
    local limit = self.limit
    local deadline: integer? = if limit ~= nil then Clock.monotonic_ns() + limit else nil end
    local from = 1
    while from <= #data do
      if not self.open then return nil, Failure.of_words("route: the end is closed") end
      local sent, why, errno = raw.send(self.socket:fd(), data, from, #data)
      if sent ~= nil then
        from = from + sent
      elseif errno ~= raw.EAGAIN then
        return nil, Failure.of_words(why)
      else
        local left: integer? = if deadline ~= nil then math.max(deadline - Clock.monotonic_ns(), 0) else nil end
        local ready, failure = Poll.writable(self.socket:fd(), left)
        if not ready then return nil, failure end
      end
    end
    return true
  end

  function set_timeout(self, wait_ns: integer?)
    Poll.checked_ns(wait_ns, "route", "timeout_ns", 2)
    self.limit = wait_ns
  end

  function shutdown(self, how: Stream.Shutdown): (true) | (nil, Failure)
    if not self.open then return nil, Failure.new("route: the end is closed") end
    local done, why, errno = raw.shutdown(self.socket:fd(), how)
    if not done then return nil, Failure.of_errno(errno, why) end
    return true
  end

  function close(self): (true) | (nil, Failure)
    if self.open then
      self.open = false
      -- A task waiting on the descriptor wakes now, before its number
      -- can be another's.
      Poll.closing(self.socket:fd())
      local _, _ = self.socket:close()
    end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end
end

--- `socket` as an end of the route, waiting at most `limit` each read
--- and write.
local function ends_of(socket: raw.Socket, limit: integer?): Ends
  return { socket = socket, open = true, limit = limit, skip = nil }
end

--- One line read from `conn` a byte at a time within `deadline`, without
--- its newline, or nil and why. Bytes after the line stay unread.
local function line_of(conn: Stream.Duplex, deadline: integer): string?, string
  local got: mut {string} = {}
  while #got < MOST_LINE do
    local left = deadline - Clock.monotonic_ns()
    if left <= 0 then return nil, "no answer in time" end
    conn:set_timeout(left)
    local byte, why = conn:read(1)
    if byte == nil then return nil, tostring(why) end
    if byte == false then return nil, "the other side closed before its line" end
    if byte == "\n" then return table.concat(got), "" end
    got[#got + 1] = byte
  end
  return nil, "a line past the longest a line may be, " .. String.counted(MOST_LINE, "byte")
end

--- Whether `text` is safe on one line of the route: no control byte and no
--- space, which separates its fields.
local function one_word(text: string): boolean
  return text ~= "" and not text:find("[%c ]")
end

--- Asks the starter at the far end of `channel` (a descriptor) for a
--- connection to `host` at `port`, as [`Route.Dial`] says. The
--- connection, which carries the target's bytes once the starter has
--- answered, or nil and why. In a task of [`Poll.run`].
--- @param channel integer The relay's end of the channel
--- @param host string The target's host: a name or a numeric address
--- @param port integer The target's port
--- @param timeout_ns integer The longest the whole ask may take
--- @return raw.Socket|nil The relay's end, nonblocking, to make a connection of
--- @return string Why there is none, "" otherwise
function Route.ask(channel: integer, host: string, port: integer, timeout_ns: integer): raw.Socket?, string
  if not one_word(host) then return nil, "route: the host is no single word" end
  if #host > MOST_LINE - 32 then
    return nil, "route: the host is longer than a request line holds"
  end
  local deadline = Clock.monotonic_ns() + timeout_ns
  -- The channel is nonblocking: a full one is waited on, within the ask's time.
  local passed, pass_why = Handoff.pass(channel, deadline)
  if passed == nil then return nil, "route: the starter's channel: " .. pass_why end
  local mine, sent = passed.mine, passed.sent
  local conn = ends_of(mine, math.max(1, deadline - Clock.monotonic_ns()))
  -- The dial gets what is left of the ask's time, less a margin for the
  -- answer, so that a slow dial's own failure is what the relay reads.
  local dial_ns = math.max(1, deadline - Clock.monotonic_ns() - Clock.ms(100))
  local wrote, write_failure = conn:write(("%s %d %d\n"):format(host, port, dial_ns))
  if wrote == nil then
    sent:release()
    local _, _ = conn:close()
    return nil, "route: the request: " .. tostring(write_failure)
  end
  -- The end sent stays held until the starter answers on it
  -- ([`Handoff`]): a starter that closes it unanswered is then waited on
  -- until the deadline.
  local answer, answer_why = line_of(conn, deadline)
  sent:release()
  if answer == nil then
    local _, _ = conn:close()
    return nil, "route: the starter's answer: " .. answer_why
  end
  if answer ~= "ok" then
    local _, _ = conn:close()
    local said = answer:match("^no (.*)$")
    return nil, said or ("route: the starter answered " .. answer)
  end
  return mine, ""
end

--- Carries bytes both ways between `a` and `b` until both directions have
--- ended, or neither has moved a byte for `idle_ns`, then closes both.
local function splice(a: Stream.Duplex, b: Stream.Duplex, idle_ns: integer)
  -- The dial's timeout held the connecting; from here each side waits
  -- only as long as a tunnel may idle.
  a:set_timeout(idle_ns)
  b:set_timeout(idle_ns)
  local moved = Splice.moved(idle_ns)
  local back = Poll.spawn(function() Splice.carry(b, a, moved) end)
  Splice.carry(a, b, moved)
  local _, _ = back:join()
  local _, _ = a:close()
  local _, _ = b:close()
end

--- What the relay is told of a dial that failed with `failure`: one of
--- the kinds of failure it answers a program differently for. A failure's
--- own words may name the starter's node, its peers or its files, and stay
--- in this process.
local function told_of(failure: Failure): string
  if failure.kind == "timeout" then return Poll.TIMEOUT end
  -- A connection's failure has no errno, but its message ends in the
  -- cause; the target's name, which the relay chose, may be before it.
  local cause = if failure.errno ~= 0 then sys.errno_message(failure.errno) else failure.message end
  local words = cause:lower()
  if words:find("timed out$") ~= nil then return Poll.TIMEOUT end
  if words:find("connection refused$") ~= nil then return "connection refused" end
  if words:find(" unreachable$") ~= nil then return "the target is unreachable" end
  return "the starter made no connection"
end

--- A dial that made no connection.
local record Missed
  host: string
  port: integer
  failure: Failure
end

--- Answers one request, on the end `conn` the relay sent: the target's
--- connection once `ok` is written, or nil once a refusal is (both ends
--- then closed), `missed` told of a dial that failed or raised.
local function answered(conn: Stream.Duplex, dial: Route.Dial, missed: function(Missed)): Stream.Duplex?
  local line, _ = line_of(conn, Clock.monotonic_ns() + MOST_WAIT_NS)
  if line == nil then
    local _, _ = conn:close()
    return nil
  end
  local host, port_text, timeout_text = line:match("^(%S+) (%d+) (%d+)$")
  local port = math.tointeger(tonumber(port_text))
  local timeout_ns = math.tointeger(tonumber(timeout_text))
  if host == nil or port == nil or port < 1 or port > 65535 or timeout_ns == nil then
    local _, _ = conn:write("no route: the request is malformed\n")
    local _, _ = conn:close()
    return nil
  end
  local failure: Failure? = nil
  local made, far = pcall(function(): Stream.Duplex?
    local conn_made, why = dial(host, port, math.max(1, math.min(timeout_ns, MOST_WAIT_NS)))
    if conn_made == nil then failure = why end
    return conn_made
  end)
  if not made or far == nil then
    local why = failure
    -- A raise is answered too: the relay holds the end it sent until an
    -- answer, so an unanswered close costs it its whole wait.
    local _, _ = conn:write("no " .. (if made and why ~= nil then told_of(why) else "route: the dial failed" end) .. "\n")
    local _, _ = conn:close()
    missed({ host = host, port = port, failure = why or Failure.new(tostring(far)) })
    return nil
  end
  local told, _ = conn:write("ok\n")
  if told == nil then
    local _, _ = far:close()
    local _, _ = conn:close()
    return nil
  end
  return far
end

--- Serves the relay at the far end of `channel` (a descriptor this process
--- holds): each request is answered in a task of its own, by `dial`,
--- which must refuse what the starter does not route (the relay asks only
--- for what the grants allow, but the starter does not take its word).
--- A descriptor the relay sends that is no Unix stream socket is closed
--- unanswered. Returns once the channel ends, which the relay's end does,
--- or fails (a descriptor this process refuses to take, such as one of
--- its own program's file), or this task is cancelled; every connection
--- it carries is closed then, and each before that once it has passed no
--- byte either way for `idle_ns`. At most 64 requests are answered (read
--- and dialled) at once; the connections made are not counted. `failed`
--- holds none of those requests back: while 64 calls of it wait, a further
--- failure is not told, and none is once the channel has ended. In a task
--- of [`Poll.run`].
--- @param channel integer The starter's end of the channel
--- @param dial Route.Dial What makes each connection
--- @param idle_ns integer|nil How long a connection may pass no byte either way; nil for five minutes
--- @param failed Route.Failed|nil Told why each dial that made no connection did not
function Route.serve(channel: integer, dial: Route.Dial, idle_ns?: integer, failed?: Route.Failed)
  local busy = 0
  -- Told of each request answered.
  local freed = Poll.notifier()
  -- The calls of `failed` that have not returned.
  local telling = 0
  local over = false
  local live: mut {Stream.Duplex: boolean} = {}
  local function take(socket: raw.Socket)
    local checked, _ = raw.unix_stream(socket:fd())
    if not checked then
      local _, _ = socket:close()
      return
    end
    local conn = ends_of(socket, MOST_WAIT_NS)
    busy = busy + 1
    live[conn] = true
    Poll.spawn(function()
      local lost: Missed? = nil
      local made, far = pcall(answered, conn, dial, function(missed: Missed) lost = missed end)
      busy = busy - 1
      freed:notify_all()
      if not made or far == nil then
        local _, _ = conn:close()
        live[conn] = nil
        -- A dial cut short by the end of the run is no failure to tell.
        local miss = lost
        if miss ~= nil and failed ~= nil and not over and telling < MOST_AT_ONCE then
          telling = telling + 1
          local _, _ = pcall(failed, miss.host, miss.port, miss.failure)
          telling = telling - 1
        end
        return
      end
      live[far] = true
      local _, _ = pcall(splice, conn, far, idle_ns or IDLE_NS)
      local _, _ = conn:close()
      local _, _ = far:close()
      live[conn], live[far] = nil, nil
    end)
  end
  while true do
    if busy >= MOST_AT_ONCE then
      local _, why = freed:wait(LOOK_NS)
      if why ~= nil and (why.kind ~= "timeout" or raw.peer_gone(channel)) then break end
    else
      local ready, _ = Poll.readable(channel)
      if not ready then break end
      -- recvfds raises for a descriptor this process keeps for itself,
      -- which the relay, running the same program, could send; and its
      -- end of the channel ending reads as a frame with no descriptor
      -- (EPROTO): either ends the serving.
      local errno = 0
      local taken, received = pcall(function(): {raw.Socket}?
        local got, _, number = raw.recvfds(channel, 1)
        errno = number or 0
        return got
      end)
      if not taken then break end
      if received == nil then
        if errno ~= raw.EAGAIN then break end
      else
        for _, socket in ipairs(received) do
          take(socket)
        end
      end
    end
  end
  over = true
  -- The relay is gone: nothing it carried may hold the run.
  for conn in pairs(live) do
    local _, _ = conn:close()
  end
end

return Route
