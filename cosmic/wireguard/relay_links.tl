--- Routes a tunnel through a relay ([`cosmic.wireguard.relay`]) instead of UDP. Opens one WebSocket per endpoint and
--- reconnects if a connection is lost. Datagrams sent while no WebSocket is open are dropped, just as a network drops
--- packets, and WireGuard retries its handshake.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Relay = require("cosmic.wireguard.relay")
local Url = require("cosmic.url")
local WebSocket = require("cosmic.http.websocket")

--- Which relay a tunnel goes through.
local record Through
  --- Its URL, `wss://relay.example.com/`, with no query. Over `ws://` the
  --- token crosses the network in the clear.
  url: string
  --- Secret token provided by the relay's owner (`cosmic wireguard relay --token-file`).
  token: string
end

--- Timeout for the relay to complete a WebSocket handshake or accept a message.
local ANSWER_NS <const> = Clock.seconds(15)
--- Initial and maximum backoff before reconnecting a lost WebSocket.
local AGAIN_NS <const>, AGAIN_MOST_NS <const> = Clock.seconds(1), Clock.seconds(30)
--- How long a WebSocket may stay silent after a handshake initiation before it is considered dead. A machine that
--- sleeps or switches networks gets no close notification. A silent tunnel repeatedly initiates handshakes, which are
--- the only messages a peer must reply to.
local SILENCE_NS <const> = Clock.seconds(60)
--- Maximum gap between retries of a single handshake. The device retries every 5 seconds and gives up after 90
--- seconds. An initiation after a longer gap starts a new reply timeout.
local TRIES_NS <const> = Clock.seconds(15)
--- First byte (message type) of a WireGuard handshake initiation.
local INITIATION <const> = 1
--- Maximum queued datagrams per WebSocket. Additional datagrams are dropped.
local WAITING_MOST <const> = 512
--- Maximum bytes written in one WebSocket message, kept below the relay's limit.
local MESSAGE_BYTES <const> = 32 * 1024

--- An open WebSocket, whichever way it was opened.
local record Link
  --- Writes `bytes` as one message.
  write: function(bytes: string): (true) | (nil, Failure)
  --- Reads the next bytes, or returns false at the end of the stream.
  read: function(): (string | false) | (nil, Failure)
  --- Closes it.
  close: function()
end

--- Connection state for one endpoint.
local record Line
  --- The endpoint, as the tunnel's device names it.
  endpoint: string
  --- The active WebSocket, or nil when disconnected.
  mut link?: Link
  --- The last failure when disconnected, or nil while connected.
  mut trouble?: Failure
  --- Framed datagrams queued to be written, in order.
  mut waiting: mut {string}
  --- Wakes the writer task when datagrams are queued.
  wake: Poll.Notifier
  --- Timestamp of the first handshake initiation with no reply since, or nil if none is pending.
  mut unanswered_at?: integer
  --- Timestamp of the most recent handshake initiation.
  mut asked_at?: integer
end

--- Returns the URL and subprotocols to connect to `endpoint` via `through`.
local function asking(through: Through, endpoint: string): string, {string}
  return Url.with_query(through.url, Url.encode_query({ { name = "endpoint", value = endpoint } })), Relay.protocols(through.token)
end

--- Opens a WebSocket for `endpoint`.
local function connected(through: Through, endpoint: string): (Link) | (nil, Failure)
  local url, protocols = asking(through, endpoint)
  local dial = Pages.web_socket
  if dial ~= nil then
    local stream, why = dial(url, protocols, ANSWER_NS)
    if stream == nil then
      return nil, Failure.within(why, "the relay at " .. through.url .. " did not open a WebSocket for " .. endpoint)
    end
    stream:set_timeout(ANSWER_NS)
    return {
      write = function(bytes: string): (true) | (nil, Failure) return stream:write(bytes) end,
      read = function(): (string | false) | (nil, Failure)
        -- The limit is for writes: a relay may be quiet as long as it likes.
        while true do
          local began = Clock.monotonic_ns()
          local bytes, lost = stream:read()
          if bytes ~= nil then return bytes end
          -- A stream ended by a write timeout fails immediately on read, so treat a fast timeout as permanent.
          if lost.kind ~= "timeout" or Clock.monotonic_ns() - began < ANSWER_NS // 2 then
            return nil, lost
          end
        end
      end,
      close = function() local _, _ = stream:close() end,
    }
  end
  local ws, why = WebSocket.connect(url, { protocols = protocols, timeout_ns = ANSWER_NS })
  if ws == nil then
    if why.code == 401 then
      return nil, Failure.new("the relay at " .. through.url .. " refuses the token")
    end
    if why.code == 403 then
      return nil, Failure.new("the relay at " .. through.url .. " does not serve " .. endpoint .. ": its owner names each endpoint")
    end
    return nil, Failure.within(why, "the relay at " .. through.url)
  end
  return {
    write = function(bytes: string): (true) | (nil, Failure) return ws:send(bytes, "binary") end,
    read = function(): (string | false) | (nil, Failure)
      local message, lost = ws:receive()
      if message == nil then return nil, lost end
      if message.kind == "binary" then return message.data end
      return nil, Failure.new(("it closed the WebSocket (%d %s)"):format(message.code or 1005, message.data))
    end,
    close = function() local _, _ = ws:close() end,
  }
end

--- Calls [`connected`] with an overall limit of `timeout_ns`, regardless of how `through`'s WebSocket behaves.
local function open(through: Through, endpoint: string, timeout_ns: integer): (Link) | (nil, Failure)
  local record Made
    mut link?: Link
    mut why?: Failure
    mut late: boolean
  end
  local made: Made = { late = false }
  local task = Poll.spawn(function()
    local link, why = connected(through, endpoint)
    if link == nil then
      made.why = why
    elseif made.late then
      link.close()
    else
      made.link = link
    end
  end)
  local _ <close> = Defer.new(function()
    made.late = true
    task:cancel()
    -- Close a link that was created before this task was cancelled and never handed over.
    local link = made.link
    if link ~= nil then link.close() end
  end)
  local _, slow = task:join(timeout_ns)
  local link = made.link
  made.link = nil
  if link ~= nil then return link end
  return nil, made.why or Failure.within(slow or Failure.closed("the task ended"), "the relay at " .. through.url)
end

--- Manages relay connections to a tunnel's endpoints.
local class Links
  --- Internal: silence timeout ([`SILENCE_NS`]).
  mut silence_ns: integer
  --- Internal: [`TRIES_NS`].
  mut tries_ns: integer
  --- Internal: the relay.
  through: Through
  --- Internal: connection state for each endpoint, keyed by endpoint name.
  lines: mut {string: Line}
  --- Internal: callback invoked with each received datagram and its source endpoint.
  take: function(datagram: string, endpoint: string)

  --- Opens a WebSocket for each endpoint in `endpoints` before `deadline`. Returns nil and a failure if the relay
  --- refuses any endpoint. Opened connections stay open until their [`Links.keep`] task ends or [`close`] is called.
  function open(self, endpoints: {string}, deadline?: integer): (true) | (nil, Failure)
    for _, endpoint in ipairs(endpoints) do
      if self.lines[endpoint] == nil then
        local left = Clock.left(deadline)
        local link, why = open(self.through, endpoint, if left ~= nil then math.min(left, ANSWER_NS) else ANSWER_NS end)
        if link == nil then return nil, why end
        self.lines[endpoint] = { endpoint = endpoint, link = link, waiting = {}, wake = Poll.notifier() }
      end
    end
    return true
  end

  --- Queues `datagram` to send to `endpoint`. Returns true if it was accepted, or false if it was dropped.
  function send(self, endpoint: string, datagram: string): boolean
    local line = self.lines[endpoint]
    if line == nil or line.link == nil or #line.waiting >= WAITING_MOST or #datagram > Relay.DATAGRAM_MOST then
      return false
    end
    if datagram:byte(1) == INITIATION then
      local now, asked_at = Clock.monotonic_ns(), line.asked_at
      if line.unanswered_at == nil or asked_at == nil or now - asked_at > self.tries_ns then
        line.unanswered_at = now
      end
      line.asked_at = now
    end
    local framed = Relay.framed(datagram)
    line.waiting[#line.waiting + 1] = framed
    line.wake:notify_all()
    return true
  end

  --- Returns the current failure preventing traffic to `endpoint`, or nil if the connection is up.
  function trouble(self, endpoint: string): Failure?
    local line = self.lines[endpoint]
    return if line ~= nil then line.trouble else nil end
  end

  --- Internal: reads datagrams for `line` from `link` until the connection ends, and returns the failure.
  function read(self, line: Line, link: Link): Failure
    local frames = Relay.frames()
    while true do
      local bytes, why = link.read()
      if bytes == nil then return why end
      if bytes == false then return Failure.closed("the relay closed the WebSocket") end
      line.unanswered_at = nil
      if not frames:feed(bytes, function(datagram: string) self.take(datagram, line.endpoint) end) then
        return Failure.new("it sent an invalid datagram")
      end
    end
  end

  --- Keeps `line` open, in a task of its own, until the task is cancelled.
  function keep(self, line: Line)
    local again = AGAIN_NS
    while true do
      local link = line.link
      if link ~= nil then
        local opened_at = Clock.monotonic_ns()
        local lost: Failure
        do
          local writer = Poll.spawn(function() self:write(line, link) end)
          local _ <close> = Defer.new(function()
            writer:cancel()
            line.link, line.waiting, line.unanswered_at = nil, {}, nil
            link.close()
          end)
          lost = self:read(line, link)
        end
        if lost.kind == "cancelled" then return end
        line.trouble = Failure.within(lost, "the relay at " .. self.through.url)
        if Clock.monotonic_ns() - opened_at > AGAIN_MOST_NS then again = AGAIN_NS end
      end
      local slept, _ = Clock.sleep(again)
      if not slept then return end
      again = math.min(again * 2, AGAIN_MOST_NS)
      local made, why = open(self.through, line.endpoint, ANSWER_NS)
      if made == nil then
        if why.kind == "cancelled" then return end
        line.trouble = why
      else
        line.link, line.trouble = made, nil
      end
    end
  end

  --- Internal: writes queued datagrams for `line` to `link` until a write fails or the task is cancelled.
  function write(self, line: Line, link: Link)
    while line.link == link do
      if #line.waiting == 0 then
        local ok, _ = line.wake:wait()
        if ok == nil then return end
      else
        local waiting = line.waiting
        line.waiting = {}
        local since = line.unanswered_at
        if since ~= nil and Clock.monotonic_ns() - since > self.silence_ns then
          link.close()
          return
        end
        local first, size = 1, 0
        for i, framed in ipairs(waiting) do
          size = size + #framed
          if size >= MESSAGE_BYTES or i == #waiting then
            local ok, _ = link.write(table.concat(waiting, "", first, i))
            if ok == nil then
              link.close()
              return
            end
            first, size = i + 1, 0
          end
        end
      end
    end
  end

  --- Closes what [`open`] opened and no task keeps.
  function close(self)
    for _, line in pairs(self.lines) do
      local link = line.link
      line.link = nil
      if link ~= nil then link.close() end
    end
  end
end

local record RelayLinks
  type Line = Line
  type Link = Link
  type Links = Links
  type Through = Through
end

--- Returns the links for `through`, none of them open yet. Calls `take` with each incoming datagram and its endpoint.
--- Returns nil and a [`Failure`] if the URL is not `ws://` or `wss://` with no query, or if the token has the wrong
--- form.
function RelayLinks.new(through: Through, take: function(datagram: string, endpoint: string)): (Links) | (nil, Failure)
  local parts = Url.parse(through.url)
  if parts == nil or (parts.scheme ~= "wss" and parts.scheme ~= "ws") or parts.query ~= nil or parts.fragment ~= nil or
      parts.userinfo ~= nil then
    return nil, Failure.new("wireguard: the relay's URL uses wss:// or ws://, with no query")
  end
  if not Relay.is_token(through.token) then
    return nil, Failure.new("wireguard: the relay's token is at least " .. tostring(Relay.TOKEN_LEAST) ..
        " letters, digits, - or _")
  end
  return { through = through, lines = {}, take = take, silence_ns = SILENCE_NS, tries_ns = TRIES_NS }
end

return RelayLinks
