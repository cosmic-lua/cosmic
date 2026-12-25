--- A tunnel's way through a relay ([`cosmic.wireguard.relay`]), in place of
--- UDP: one WebSocket for each endpoint, which is opened again where it is
--- lost. A datagram that finds none open is dropped, as a network drops
--- one, and WireGuard sends its handshake again.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Relay = require("cosmic.wireguard.relay")
local type Stream = require("cosmic.stream")
local Url = require("cosmic.url")
local WebSocket = require("cosmic.http.websocket")

--- Opens a WebSocket to a URL, offering subprotocols, as a stream of the bytes its binary messages hold.
local type Dial = function(url: string, protocols: {string}): (Stream.Duplex) | (nil, Failure)

--- Which relay a tunnel goes through.
local record Through
  --- Its URL, `wss://relay.example.com/`, with no query. Over `ws://` the
  --- token crosses the network in the clear.
  url: string
  --- The token its owner gave (`cosmic wireguard relay --token-file`), a secret.
  token: string
  --- What opens the WebSocket, for a program whose host has its own, as a
  --- web page has: a stream of what the binary messages hold, once the relay
  --- has taken it. Its task is cancelled where it takes too long. Nil for [`WebSocket.connect`].
  web_socket?: Dial
end

--- How long the relay may take to answer a WebSocket's handshake, and to take a message.
local ANSWER_NS <const> = Clock.seconds(15)
--- How long the first wait before a lost WebSocket is opened again is, and the longest.
local AGAIN_NS <const>, AGAIN_MOST_NS <const> = Clock.seconds(1), Clock.seconds(30)
--- How long nothing may come back after a handshake was asked for, before the WebSocket is taken for dead: a machine
--- that slept or changed its network is told of no end. A tunnel that hears nothing asks for a handshake again and
--- again; no other message is one that the peer must answer.
local SILENCE_NS <const> = Clock.seconds(60)
--- The longest between two tries of one handshake, which the device makes 5 seconds apart, and gives up after 90. A
--- try after a longer time begins a new wait for an answer.
local TRIES_NS <const> = Clock.seconds(15)
--- The type of WireGuard's message that asks for a handshake, its first byte.
local INITIATION <const> = 1
--- The most datagrams that wait for a WebSocket to take them; past it one is dropped.
local WAITING_MOST <const> = 512
--- The most bytes written in one message, less than the relay takes.
local MESSAGE_BYTES <const> = 32 * 1024

--- An open WebSocket, whichever way it was opened.
local record Link
  --- Writes `bytes` as one message.
  write: function(bytes: string): (true) | (nil, Failure)
  --- The next bytes, or false at the end.
  read: function(): (string | false) | (nil, Failure)
  --- Closes it.
  close: function()
end

--- The way to one endpoint.
local record Line
  --- The endpoint, as the tunnel's device names it.
  endpoint: string
  --- The WebSocket; nil while there is none.
  mut link?: Link
  --- Why there is none; nil while there is one.
  mut trouble?: Failure
  --- The datagrams that wait to be written, in order, each framed.
  mut waiting: mut {string}
  --- Wakes the task that writes them.
  wake: Poll.Notifier
  --- When the first handshake was asked for that nothing has come after; nil for none.
  mut unanswered_at?: integer
  --- When the last handshake was asked for.
  mut asked_at?: integer
end

--- The URL and the subprotocols that ask `through` for `endpoint`.
local function asking(through: Through, endpoint: string): string, {string}
  return Url.with_query(through.url, Url.encode_query({ { name = "endpoint", value = endpoint } })), Relay.protocols(through.token)
end

--- Opens a WebSocket for `endpoint`.
local function connected(through: Through, endpoint: string): (Link) | (nil, Failure)
  local url, protocols = asking(through, endpoint)
  local dial = through.web_socket
  if dial ~= nil then
    local stream, why = dial(url, protocols)
    if stream == nil then
      return nil, Failure.within(why, "the relay at " .. through.url .. " took no WebSocket for " .. endpoint)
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
          -- A stream that a write's timeout ended fails so at once, for good.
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

--- [`connected`], in at most `timeout_ns` in all, whatever `through`'s WebSocket does.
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
    -- One that a kill of this task kept from being handed over.
    local link = made.link
    if link ~= nil then link.close() end
  end)
  local _, slow = task:join(timeout_ns)
  local link = made.link
  made.link = nil
  if link ~= nil then return link end
  return nil, made.why or Failure.within(slow or Failure.closed("the task ended"), "the relay at " .. through.url)
end

--- The ways to a tunnel's endpoints.
local class Links
  --- Internal: how long is too quiet, [`SILENCE_NS`].
  mut silence_ns: integer
  --- Internal: [`TRIES_NS`].
  mut tries_ns: integer
  --- Internal: the relay.
  through: Through
  --- Internal: each endpoint's, by its name.
  lines: mut {string: Line}
  --- Internal: takes a datagram that came, and the endpoint it is from.
  take: function(datagram: string, endpoint: string)

  --- Opens a WebSocket for each of `endpoints`, until `deadline`: nil and why where the relay refuses one. What it
  --- opened then lasts until the task that keeps it ends ([`Links.keep`]), or [`close`].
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

  --- Sends `datagram` to `endpoint`: whether it is on its way.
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

  --- Why nothing goes to `endpoint` now; nil where it does.
  function trouble(self, endpoint: string): Failure?
    local line = self.lines[endpoint]
    return if line ~= nil then line.trouble else nil end
  end

  --- Internal: reads what comes for `line` over `link` until it ends: why.
  function read(self, line: Line, link: Link): Failure
    local frames = Relay.frames()
    while true do
      local bytes, why = link.read()
      if bytes == nil then return why end
      if bytes == false then return Failure.closed("the relay closed the WebSocket") end
      line.unanswered_at = nil
      if not frames:feed(bytes, function(datagram: string) self.take(datagram, line.endpoint) end) then
        return Failure.new("it sent what is no datagram")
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

  --- Internal: writes what waits for `line` to `link`, until a write fails or the task is cancelled.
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
  type Dial = Dial
  type Line = Line
  type Link = Link
  type Links = Links
  type Through = Through
end

--- The ways through `through`, none of them open yet; `take` is given each datagram that comes and its endpoint. Nil and
--- a [`Failure`] where its URL is no `ws://` or `wss://` one with no query, or its token has the wrong form.
function RelayLinks.new(through: Through, take: function(datagram: string, endpoint: string)): (Links) | (nil, Failure)
  local parts = Url.parse(through.url)
  if parts == nil or (parts.scheme ~= "wss" and parts.scheme ~= "ws") or parts.query ~= nil or parts.fragment ~= nil or
      parts.userinfo ~= nil then
    return nil, Failure.new("wireguard: the relay's URL is a wss:// or ws:// one, with no query")
  end
  if not Relay.is_token(through.token) then
    return nil, Failure.new("wireguard: the relay's token is at least " .. tostring(Relay.TOKEN_LEAST) ..
        " letters, digits, - or _")
  end
  return { through = through, lines = {}, take = take, silence_ns = SILENCE_NS, tries_ns = TRIES_NS }
end

return RelayLinks
