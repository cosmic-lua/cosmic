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
--- ([`raw.pair`]), sends one end over the channel (`sendfds`), keeps the
--- other, and writes one line on it. It holds the end it sent until the
--- answer comes (macOS shuts a socket in flight that no process holds), so
--- a starter that closes an end unanswered is waited on until the ask's
--- deadline:
---
---     <host> <port> <timeout_ns>\n
---
--- The starter answers that line on the end it received, with `ok\n` once
--- its connection is made, after which each side's bytes are the other
--- side's, or `no <why>\n`, and the end is closed. The relay reads the
--- answer a byte at a time, so no byte of what follows is lost.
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

local raw = require("internal.cosmic.socket")

local record Route
  --- Makes the connection a relay asked the starter for: to `host` (a
  --- name, or a numeric address without brackets) at `port`, waiting at
  --- most `timeout_ns`. The connection, or nil and a Failure saying why.
  type Dial = function(host: string, port: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
end

--- The most bytes of a request or an answer line.
local MOST_LINE <const> = 512

--- The longest the starter waits for a request line, and the longest it
--- lets a dial last, whatever the relay asked.
local MOST_WAIT_NS <const> = Clock.seconds(30)

--- How many bytes a splice moves at a time.
local CHUNK <const> = 65536

--- How long a spliced connection may pass no byte one way before the
--- starter ends it: the relay's own idle wait, so the starter's run is
--- not held by a peer that went quiet after the relay ended.
local IDLE_NS <const> = Clock.seconds(300)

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

  function shutdown(self, how: Stream.Shutdown): boolean, string
    if not self.open then return false, "route: the end is closed" end
    local done, why = raw.shutdown(self.socket:fd(), how)
    if not done then return false, why end
    return true, ""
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
  local pair, pair_why = raw.pair()
  if pair == nil then return nil, "route: a socket pair: " .. pair_why end
  local mine, other = assert(pair[1]), assert(pair[2])
  -- The channel is nonblocking: a full one is waited on, within the ask's time.
  local sent, why, errno = raw.sendfds(channel, { other:fd() })
  while not sent and errno == raw.EAGAIN do
    local left = deadline - Clock.monotonic_ns()
    local ready, _ = Poll.writable(channel, math.max(1, left))
    if not ready or left <= 0 then break end
    sent, why, errno = raw.sendfds(channel, { other:fd() })
  end
  if not sent then
    local _, _ = other:close()
    local _, _ = mine:close()
    return nil, "route: the starter's channel: " .. tostring(why)
  end
  local conn = ends_of(mine, math.max(1, deadline - Clock.monotonic_ns()))
  -- The dial gets what is left of the ask's time, less a margin for the
  -- answer, so that a slow dial's own failure is what the relay reads.
  local dial_ns = math.max(1, deadline - Clock.monotonic_ns() - Clock.ms(100))
  local wrote, write_failure = conn:write(("%s %d %d\n"):format(host, port, dial_ns))
  if wrote == nil then
    local _, _ = other:close()
    local _, _ = conn:close()
    return nil, "route: the request: " .. tostring(write_failure)
  end
  -- The end sent stays held until the starter answers on it: macOS shuts
  -- a socket in flight that no process holds once its sweep of such
  -- sockets runs, which any closed unix socket starts. A starter that
  -- closes it unanswered is then waited on until the deadline.
  local answer, answer_why = line_of(conn, deadline)
  local _, _ = other:close()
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

--- Moves bytes from `from` to `to` until `from` ends, then ends what `to`
--- is sent.
local function carry(from: Stream.Duplex, to: Stream.Duplex)
  while true do
    local data, _ = from:read(CHUNK)
    if data == nil or data == false then break end
    local wrote, _ = to:write(data)
    if wrote == nil then break end
  end
  local _, _ = to:shutdown("write")
end

--- Carries bytes both ways between `a` and `b` until both directions have
--- ended, then closes both.
local function splice(a: Stream.Duplex, b: Stream.Duplex)
  local back = Poll.spawn(function() carry(b, a) end)
  carry(a, b)
  local _, _ = back:join()
  local _, _ = a:close()
  local _, _ = b:close()
end

--- Answers one request, on the end `conn` the relay sent: the target's
--- connection once `ok` is written, or nil once a refusal is (both ends
--- then closed).
local function answered(conn: Stream.Duplex, dial: Route.Dial): Stream.Duplex?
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
  local far, failure = dial(host, port, math.max(1, math.min(timeout_ns, MOST_WAIT_NS)))
  if far == nil then
    local words = (tostring(failure):gsub("%c", " "))
    local _, _ = conn:write("no " .. words:sub(1, MOST_LINE - 4) .. "\n")
    local _, _ = conn:close()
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
--- byte one way for five minutes. At most 64 requests are answered (read
--- and dialled) at once; the connections made are not counted. In a task
--- of [`Poll.run`].
--- @param channel integer The starter's end of the channel
--- @param dial Route.Dial What makes each connection
function Route.serve(channel: integer, dial: Route.Dial)
  local busy = 0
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
      local made, far = pcall(answered, conn, dial)
      busy = busy - 1
      if not made or far == nil then
        -- A raising dial is answered too: the relay holds the end it sent
        -- until an answer, so an unanswered close costs it its whole wait.
        if not made then
          local _, _ = conn:write("no route: the dial failed\n")
        end
        local _, _ = conn:close()
        live[conn] = nil
        return
      end
      live[far] = true
      -- The dial's timeout held the connecting; from here each side
      -- waits only as long as a tunnel may idle.
      conn:set_timeout(IDLE_NS)
      far:set_timeout(IDLE_NS)
      local _, _ = pcall(splice, conn, far)
      local _, _ = conn:close()
      local _, _ = far:close()
      live[conn], live[far] = nil, nil
    end)
  end
  while true do
    if busy >= MOST_AT_ONCE then
      local slept, _ = Clock.sleep(Clock.ms(20))
      if not slept then break end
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
  -- The relay is gone: nothing it carried may hold the run.
  for conn in pairs(live) do
    local _, _ = conn:close()
  end
end

return Route
