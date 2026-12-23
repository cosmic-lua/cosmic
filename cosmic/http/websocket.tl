--- WebSocket (RFC 6455): a two-way stream of messages over one HTTP/1.1
--- connection. [`WebSocket.accept`] answers a request that asks for one
--- with the 101 that [`cosmic.http.server`] (and so [`cosmic.web`]) hands
--- the connection over with; [`WebSocket.connect`] dials a `ws://` or
--- `wss://` URL, and [`WebSocket.client`] does the client's handshake
--- over a connection already open (a tailnet node's). [`WebSocket.over`]
--- takes a stream whose handshake is done. Either end then
--- holds a [`Socket`] that sends and receives whole messages, text or
--- binary, and answers pings and the close handshake itself.
---
---     -- A server: echo every message back.
---     handle = function(req: Server.Request): Server.Reply
---       return WebSocket.accept(req, function(ws: WebSocket.Socket)
---         while true do
---           local message = ws:receive()
---           if message == nil or message.kind == "close" then return end
---           assert(ws:send(message.data, message.kind))
---         end
---       end)
---     end
---
---     -- A client.
---     local ws = assert(WebSocket.connect("wss://example.com/chat"))
---     assert(ws:send("hello"))
---     local reply = assert(ws:receive())
---     assert(ws:close())
---
--- A browser's request from a page of another site is refused (403)
--- unless [`AcceptOptions.origins`] names that site, so a page cannot
--- open a socket with the cookies of a user of this one. No extension
--- (compression) is offered or taken.
--- @public

local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Hash = require("cosmic.hash")
local Message = require("cosmic.http.message")
local Ip = require("internal.cosmic.ip")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local type Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Clock = require("cosmic.clock")
local type Server = require("cosmic.http.server")
local Tls = require("cosmic.tls")
local Url = require("cosmic.url")
local raw = require("internal.cosmic.text")

--- What kind a [`Message`] is.
local enum Kind
  "text"
  "binary"
  "close"
end

--- One message received, whole: its fragments joined.
local record Received
  --- "text" (`data` is UTF-8), "binary", or "close": the peer closed,
  --- `code` and `data` saying why, and every receive after fails.
  kind: Kind
  --- The message's bytes; a close's reason, "" for none.
  data: string
  --- A close's status code (1000 for a normal close, 1001 for a peer
  --- that goes away); nil for a close that named none, and for any
  --- other message.
  code?: integer
end

--- The most bytes of a message a socket takes by default.
local DEFAULT_MESSAGE_BYTES <const> = 1024 * 1024

--- The most frames a message received may come in.
local MAX_FRAGMENTS <const> = 4096

--- The GUID RFC 6455 joins to a key to make the accept value.
local GUID <const> = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

local CONTINUATION <const> = 0x0
local TEXT <const> = 0x1
local BINARY <const> = 0x2
local CLOSE <const> = 0x8
local PING <const> = 0x9
local PONG <const> = 0xA

--- What a length written in more bytes than it needs is refused with (RFC 6455 5.2).
local LONG_FORM <const> = "a frame's length is not in its shortest form"

--- A [`Socket`]'s failure with close code `code`.
local function failed(words: string, code: integer): Failure
  return Failure.coded("websocket: " .. words, code)
end

--- Whether `code` is one a close frame may carry (RFC 6455 7.4): the
--- defined codes but those never sent, and 3000 to 4999.
local function sendable_code(code: integer): boolean
  if code >= 3000 and code <= 4999 then return true end
  return code >= 1000 and code <= 1014 and code ~= 1004 and code ~= 1005 and code ~= 1006
end

--- One end of a WebSocket connection, made by [`WebSocket.accept`]'s
--- handler, [`WebSocket.connect`], [`WebSocket.client`] or
--- [`WebSocket.over`]. One task may
--- receive while others send: sends wait their turn, and each message
--- goes out whole.
local class Socket
  --- The subprotocol the ends agreed on (`Sec-WebSocket-Protocol`), ""
  --- for none.
  protocol: string
  --- Internal: the connection.
  conn: Stream.Duplex
  --- Internal: whether this end is the client, which masks what it sends.
  client: boolean
  --- Internal: bytes read and not yet taken, from `at`.
  mut buf: string
  --- Internal: where in `buf` the bytes not yet taken start.
  mut at: integer
  --- Internal: the most bytes of a message.
  max_bytes: integer
  --- Internal: how long a write, and the close handshake, take at most.
  timeout_ns: integer
  --- Internal: where reads stop waiting, during the close handshake.
  mut deadline?: integer
  --- Internal: a send is writing; others wait on `turn`.
  mut writing: boolean
  --- Internal: where sends wait for the one writing.
  mut turn?: Poll.Notifier
  --- Internal: a receive is reading; a close waits on `heard` for it.
  mut reading: boolean
  --- Internal: where a close waits for the task receiving.
  mut heard?: Poll.Notifier
  --- Internal: this end has decided to close: sends and pings fail.
  mut sent_close: boolean
  --- Internal: the close frame is written, or being written: no frame follows it.
  mut close_written: boolean
  --- Internal: the connection is closed.
  mut closed: boolean
  --- Internal: why each receive and send fails from now on.
  mut ended?: Failure

  --- Closes the connection, once.
  function shut(self)
    if self.closed then return end
    self.closed = true
    local _, _ = self.conn:close()
    local heard = self.heard
    if heard ~= nil then heard:notify_all() end
    -- Senders waiting their turn find the socket closed.
    local turn = self.turn
    if turn ~= nil then turn:notify_all() end
  end

  --- Internal: `n` bytes, read as they come.
  function take(self, n: integer): (string) | (nil, Failure)
    local have = #self.buf - self.at + 1
    if have >= n then
      local out = self.buf:sub(self.at, self.at + n - 1)
      self.at = self.at + n
      return out
    end
    local parts: mut {string} = { self.buf:sub(self.at) }
    local asked = false
    while have < n do
      local deadline = self.deadline
      if deadline ~= nil then
        local left = deadline - Clock.monotonic_ns()
        if left <= 0 then
          return nil, Failure.timeout("websocket: the peer did not close in time")
        end
        self.conn:set_timeout(math.min(left, self.timeout_ns))
      end
      local chunk, why = self.conn:read()
      if chunk == false then
        return nil, failed("the peer ended the connection without a close frame", 1006)
      end
      if chunk == nil then
        -- A quiet peer is no failure, for a socket may idle for hours. Each
        -- wait is the connection's timeout long, so the close handshake's
        -- deadline is seen.
        if why.kind ~= "timeout" or self.deadline ~= nil then return nil, why end
        -- One that does not answer a ping either is gone, and would hold
        -- one of a server's connections for ever.
        if not self.client then
          if asked then
            return nil, Failure.timeout("websocket: the peer did not answer a ping in time")
          end
          asked = true
          local ok, ping_why = self:write_frame(PING, "")
          -- Refused for a close sent while the ping waited its turn, there
          -- is the peer's own to read yet.
          if not ok and not self.close_written then return nil, ping_why end
        end
      else
        asked = false
        parts[#parts + 1] = chunk
        have = have + #chunk
      end
    end
    local all = table.concat(parts)
    if #all == n then
      self.buf, self.at = "", 1
      return all
    end
    -- Only what follows is kept: a large payload is held once, by the caller.
    self.buf, self.at = all:sub(n + 1), 1
    return all:sub(1, n)
  end

  --- Internal: fails the connection: sends a close frame of `code`
  --- where one may still go and none has (not for 1006, a connection
  --- already broken), closes it, and returns `why` as every later call's.
  function fail(self, why: Failure): (nil, Failure)
    local code = why.code
    if code ~= nil and code ~= 1006 and not self.sent_close and not self.closed then
      self.sent_close = true
      local _, _ = self:write_frame(CLOSE, string.pack(">I2", code))
    end
    local ended = self.ended or why
    self.ended = ended
    self:shut()
    return nil, ended
  end

  --- Internal: writes one frame, waiting for its turn.
  function write_frame(self, opcode: integer, data: string): (true) | (nil, Failure)
    while self.writing do
      local turn = self.turn
      if turn == nil then
        turn = Poll.notifier()
        self.turn = turn
      end
      local ok, why = turn:wait()
      if not ok then return nil, why end
    end
    local refused: Failure? = nil
    if self.closed then
      refused = self.ended or failed("the connection is closed", 1006)
    elseif self.close_written then
      -- RFC 6455 5.5.1: nothing follows a close frame.
      refused = failed("the connection is closing", 1000)
    end
    if refused ~= nil then
      -- The next waiter finds the same.
      local turn = self.turn
      if turn ~= nil then turn:notify_one() end
      return nil, refused
    end
    if opcode == CLOSE then self.close_written = true end
    self.writing = true
    local _release <close> = Defer.new(function()
      self.writing = false
      local turn = self.turn
      if turn ~= nil then turn:notify_one() end
    end)
    local size = #data
    local mask_bit = if self.client then 0x80 else 0 end
    local head: string
    if size < 126 then
      head = string.pack("BB", 0x80 | opcode, mask_bit | size)
    elseif size < 0x10000 then
      head = string.pack(">BBI2", 0x80 | opcode, mask_bit | 126, size)
    else
      head = string.pack(">BBI8", 0x80 | opcode, mask_bit | 127, size)
    end
    if self.client then
      local key, why = Rand.entropy(4)
      if key == nil then return nil, why end
      head = head .. key
      data = raw.mask(data, key)
    end
    self.conn:set_timeout(self.timeout_ns)
    local ok, why = self.conn:write(head)
    if ok and size > 0 then ok, why = self.conn:write(data) end
    if not ok then
      local trouble = Failure.within(why or Failure.new("the write failed"), "websocket")
      if self.ended == nil then self.ended = trouble end
      self:shut()
      return nil, trouble
    end
    return true
  end

  --- Sends `data` as one message: "text" (the default), which must be
  --- UTF-8, or "binary". Nil and a [`Failure`] once the connection is
  --- closing or closed, or the write fails, which closes it. Text that
  --- is not UTF-8, and another kind, raise.
  function send(self, data: string, kind?: string): (true) | (nil, Failure)
    kind = kind or "text"
    if kind ~= "text" and kind ~= "binary" then
      error("websocket: send's kind is \"text\" or \"binary\", not " .. tostring(kind), 2)
    end
    if kind == "text" and utf8.len(data) == nil then
      error("websocket: a text message is UTF-8: send it as \"binary\"", 2)
    end
    local ended = self.ended
    if ended ~= nil then return nil, ended end
    if self.sent_close then return nil, failed("the connection is closing", 1000) end
    return self:write_frame(if kind == "text" then TEXT else BINARY end, data)
  end

  --- Sends a ping with `data` (at most 125 bytes, "" when nil); the peer
  --- answers with a pong, which a receive takes and drops. Fails as
  --- `send` does.
  function ping(self, data?: string): (true) | (nil, Failure)
    data = data or ""
    if #data > 125 then error("websocket: a ping's data is at most 125 bytes", 2) end
    local ended = self.ended
    if ended ~= nil then return nil, ended end
    if self.sent_close then return nil, failed("the connection is closing", 1000) end
    return self:write_frame(PING, data)
  end

  --- Internal: the next frame's FIN bit, opcode and payload, unmasked.
  --- A data frame's payload is held to `room` bytes.
  function read_frame(self, room: integer): (boolean, integer, string) | (nil, Failure)
    local two, why = self:take(2)
    if two == nil then return nil, why end
    local b1, b2 = string.unpack("BB", two)
    local fin = b1 & 0x80 ~= 0
    local opcode = b1 & 0x0F
    if b1 & 0x70 ~= 0 then return nil, failed("a frame sets a reserved bit", 1002) end
    if opcode > BINARY and opcode < CLOSE or opcode > PONG then
      return nil, failed(("a frame has the unknown opcode %d"):format(opcode), 1002)
    end
    local masked = b2 & 0x80 ~= 0
    if masked == self.client then
      return nil, failed(if self.client then "the server masked a frame" else "the client sent a frame unmasked" end,
        1002)
    end
    local size = b2 & 0x7F
    if opcode >= CLOSE then
      if not fin then return nil, failed("a control frame is fragmented", 1002) end
      if size > 125 then return nil, failed("a control frame holds more than 125 bytes", 1002) end
    elseif size == 126 then
      local more, more_why = self:take(2)
      if more == nil then return nil, more_why end
      size = string.unpack(">I2", more)
      if size < 126 then return nil, failed(LONG_FORM, 1002) end
    elseif size == 127 then
      local more, more_why = self:take(8)
      if more == nil then return nil, more_why end
      size = string.unpack(">i8", more)
      if size < 0 then return nil, failed("a frame's length sets the top bit", 1002) end
      if size < 0x10000 then return nil, failed(LONG_FORM, 1002) end
    end
    if opcode < CLOSE and size > room then
      return nil, failed("a message is longer than the " .. String.counted(self.max_bytes, "byte") .. " taken", 1009)
    end
    local key = ""
    if masked then
      local got, key_why = self:take(4)
      if got == nil then return nil, key_why end
      key = got
    end
    local payload = ""
    if size > 0 then
      local got, payload_why = self:take(size)
      if got == nil then return nil, payload_why end
      payload = if masked then raw.mask(got, key) else got end
    end
    return fin, opcode, payload
  end

  --- Internal: the peer's close frame `payload`, read: answers it where
  --- this end sent none, and closes the connection.
  function closing(self, payload: string): (Received) | (nil, Failure)
    local code: integer? = nil
    local reason = ""
    if #payload == 1 then return self:fail(failed("a close frame holds one byte", 1002)) end
    if #payload >= 2 then
      code = string.unpack(">I2", payload)
      reason = payload:sub(3)
      if not sendable_code(code) then
        return self:fail(failed(("a close frame has the code %d, which no peer sends"):format(code), 1002))
      end
      if utf8.len(reason) == nil then
        return self:fail(failed("a close frame's reason is not UTF-8", 1007))
      end
    end
    if not self.sent_close and not self.closed then
      self.sent_close = true
      local _, _ = self:write_frame(CLOSE, if code ~= nil then payload:sub(1, 2) else "" end)
    end
    self.ended = failed("the connection is closed", code or 1005)
    self:shut()
    return { kind = "close", data = reason, code = code }
  end

  --- The next message, whole, waiting for it as long as it takes: a
  --- "text" or "binary" one, or "close" once the peer closes (answered
  --- here), after which every receive fails. A ping is answered and a
  --- pong dropped here, unseen. Nil and a [`Failure`] where the
  --- connection fails: a frame RFC 6455 refuses (`code` 1002), text
  --- that is not UTF-8 (1007), a message past `max_message_bytes`
  --- (1009) -- each of which this end closes with that code -- the
  --- connection broken (1006), cancelled or closed here, or, on a
  --- server's socket, a client gone quiet: one that sends nothing for
  --- `timeout_ns` is sent a ping, and one that sends nothing for as long
  --- again fails the connection (kind "timeout"). A client's socket waits
  --- on however quiet its server is. Only one task receives at a time: a
  --- second raises.
  function receive(self): (Received) | (nil, Failure)
    local ended = self.ended
    if ended ~= nil then return nil, ended end
    if self.reading then error("websocket: another task is receiving from this socket", 2) end
    self.reading = true
    local _done <close> = Defer.new(function()
      self.reading = false
      local heard = self.heard
      if heard ~= nil then heard:notify_all() end
    end)
    local parts: mut {string} = {}
    local total = 0
    local kind: Kind? = nil
    while true do
      local fin, opcode, payload = self:read_frame(self.max_bytes - total)
      if fin == nil then
        local why: Failure = opcode
        return self:fail(why)
      end
      if opcode == CLOSE then
        return self:closing(payload)
      elseif opcode == PING then
        if not self.sent_close then
          local ok, why = self:write_frame(PONG, payload)
          if not ok then return self:fail(why) end
        end
      elseif opcode == PONG then
        -- An answer to a ping, or a heartbeat: nothing to do.
      else
        if opcode == CONTINUATION then
          if kind == nil then
            return self:fail(failed("a continuation frame begins no message", 1002))
          end
        else
          if kind ~= nil then return self:fail(failed("a message begins inside another", 1002)) end
          kind = if opcode == TEXT then "text" else "binary" end
        end
        -- Empty fragments hold no bytes, but each costs a list entry.
        if #parts >= MAX_FRAGMENTS then
          return self:fail(failed("a message is more than " .. String.counted(MAX_FRAGMENTS, "fragment"), 1009))
        end
        parts[#parts + 1] = payload
        total = total + #payload
        if fin then
          local data = table.concat(parts)
          if kind == "text" and utf8.len(data) == nil then
            return self:fail(failed("a text message is not UTF-8", 1007))
          end
          return { kind = kind, data = data, code = nil }
        end
      end
    end
  end

  --- Closes the connection with `code` (1000, a normal close, when nil)
  --- and `reason` (UTF-8, at most 123 bytes): sends the close frame,
  --- waits as long as the socket's `timeout_ns` for the peer's, dropping
  --- what comes before it (or for the task receiving to read it), and
  --- closes. True where it was already closed. Nil and a [`Failure`]
  --- where the close frame could not be sent or the peer did not
  --- answer in time; the connection is closed all the same. A code no
  --- close frame may carry, and a bad reason, raise.
  function close(self, code?: integer, reason?: string): (true) | (nil, Failure)
    code = code or 1000
    reason = reason or ""
    if not sendable_code(code) then
      error(("websocket: %d is no code a close sends: 1000, 1001, 1002, 1003, 1007 to 1014 or 3000 to 4999")
          :format(code), 2)
    end
    if #reason > 123 or utf8.len(reason) == nil then
      error("websocket: a close's reason is UTF-8 of at most 123 bytes", 2)
    end
    if self.closed then return true end
    if not self.sent_close then
      self.sent_close = true
      local ok, why = self:write_frame(CLOSE, string.pack(">I2", code) .. reason)
      if not ok then
        self:shut()
        return nil, why
      end
    end
    local deadline = Clock.monotonic_ns() + self.timeout_ns
    -- A task receiving stops at the deadline too.
    self.deadline = deadline
    while not self.closed do
      local left = deadline - Clock.monotonic_ns()
      if left <= 0 then break end
      if self.reading then
        -- The task receiving reads the peer's close, and closes.
        local heard = self.heard
        if heard == nil then
          heard = Poll.notifier()
          self.heard = heard
        end
        local _, _ = heard:wait(left)
      else
        local message, why = self:receive()
        if message == nil then
          self:shut()
          if why.kind == "timeout" then return nil, why end
          return true
        end
      end
    end
    local answered = self.closed
    self:shut()
    if not answered then
      return nil, Failure.timeout("websocket: the peer did not close in time")
    end
    return true
  end
end

--- What both ends of a socket take.
local record SocketOptions
  --- The most bytes of a message received, its fragments joined (1 MiB):
  --- past it the socket closes with 1009.
  max_message_bytes?: integer
  --- How long a write, the handshake's answer, and the close handshake
  --- take at most (30 seconds), and how long a server's receive waits on a
  --- quiet client before it pings it, and then for the answer. A browser
  --- answers by itself, and this module's client only while it receives:
  --- one that goes twice the server's `timeout_ns` without a receive or a
  --- send is taken for gone.
  timeout_ns?: integer
end

--- What [`WebSocket.accept`] takes, besides [`SocketOptions`]' fields.
local record AcceptOptions
  --- As [`SocketOptions.max_message_bytes`].
  max_message_bytes?: integer
  --- As [`SocketOptions.timeout_ns`].
  timeout_ns?: integer
  --- The subprotocols this server speaks, preferred first: the first
  --- one the client offers is agreed on, and none where it offers none
  --- of them (the socket's `protocol` is then "").
  protocols?: {string}
  --- Origins, as a browser sends them (`https://app.example.com`), whose
  --- pages may open a socket here besides this server's own; `"*"` for
  --- any. A request with no Origin (no browser's) is taken; one whose
  --- Origin's host and port are not `host`, nor listed, gets 403.
  origins?: {string}
  --- The host and port the browser asked for, where a proxy did not keep
  --- them in the Host header, which nil reads. [`Web.websocket`] sets it.
  host?: string
  --- Whether the browser asked over TLS, so that a page of the same host
  --- over http://, which a network attacker writes, is refused. Nil is
  --- whether this connection is TLS, which is false behind a proxy that
  --- ends it. [`Web.websocket`] sets it.
  secure?: boolean
  --- More headers for the 101: a `Set-Cookie`.
  headers?: {string: string | {string}}
end

--- What [`WebSocket.connect`] and [`WebSocket.client`] take, besides
--- [`SocketOptions`]' fields.
local record DialOptions
  --- As [`SocketOptions.max_message_bytes`].
  max_message_bytes?: integer
  --- As [`SocketOptions.timeout_ns`]; for [`WebSocket.connect`], each
  --- name lookup and connect too.
  timeout_ns?: integer
  --- Subprotocols to offer, preferred first.
  protocols?: {string}
  --- The Origin header to send, as a page of that origin would.
  origin?: string
  --- More request headers: an `Authorization`, a `Cookie`. Those the
  --- handshake writes itself raise.
  headers?: {string: string}
  --- The TLS client for a `wss://` URL ([`Tls.client`]'s defaults when
  --- nil).
  tls?: Tls.Client
end

--- Which end of a connection a [`Socket`] is: a client masks what it
--- sends, and a server refuses what comes unmasked.
local enum End
  "client"
  "server"
end

--- What [`WebSocket.over`] takes, besides [`SocketOptions`]' fields.
local record OverOptions
  --- As [`SocketOptions.max_message_bytes`].
  max_message_bytes?: integer
  --- As [`SocketOptions.timeout_ns`].
  timeout_ns?: integer
  --- The subprotocol the handshake agreed on, for the socket's
  --- `protocol`; "" when nil.
  protocol?: string
  --- What was read past the handshake: the peer's first frames, read
  --- before any from the stream.
  buffered?: string
end

local record WebSocket
  type Kind = Kind
  type Message = Received
  type Socket = Socket
  type SocketOptions = SocketOptions
  type AcceptOptions = AcceptOptions
  type DialOptions = DialOptions
  type End = End
  type OverOptions = OverOptions
end

--- Raises, at the caller of the function at `level`, for `max_message_bytes`
--- or `timeout_ns` of the wrong shape.
local function check_options(max_message_bytes: integer?, timeout_ns: integer?, level: integer)
  if max_message_bytes ~= nil and not (math.type(max_message_bytes) == "integer" and max_message_bytes >= 1) then
    error("websocket: opts.max_message_bytes must be nil or an integer from 1", level + 1)
  end
  Poll.checked_ns(timeout_ns, "websocket", "opts.timeout_ns", level + 1)
end

--- A socket over `conn`, reading `buffered` first.
local function socket_over(conn: Stream.Duplex, buffered: string, client: boolean, protocol: string,
                           opts: SocketOptions): Socket
  local timeout_ns = opts.timeout_ns or Clock.seconds(30)
  conn:set_timeout(timeout_ns)
  local ws: Socket = {
    protocol = protocol, conn = conn, client = client, buf = buffered, at = 1,
    max_bytes = opts.max_message_bytes or DEFAULT_MESSAGE_BYTES, timeout_ns = timeout_ns, deadline = nil,
    writing = false, turn = nil, reading = false, heard = nil, sent_close = false, close_written = false,
    closed = false, ended = nil,
  }
  return ws
end

--- A [`Socket`] over `conn`, a stream whose handshake is done: one another
--- program did, or none, between two programs that agree to speak
--- WebSocket's frames. `side` is the end this one is. The socket holds
--- `conn` from here, sets its timeout and closes it. `conn` keeps to the
--- timeout, and can be read again after a read that failed with kind
--- "timeout", as a [`Net.Conn`] can: the socket tries again after one.
---
---     local ws = WebSocket.over(stream, "client")
---     assert(ws:send("hello"))
function WebSocket.over(conn: Stream.Duplex, side: End, opts?: OverOptions): Socket
  opts = opts or {}
  check_options(opts.max_message_bytes, opts.timeout_ns, 2)
  return socket_over(conn, opts.buffered or "", side == "client", opts.protocol or "",
    { max_message_bytes = opts.max_message_bytes, timeout_ns = opts.timeout_ns })
end

--- Whether the comma-separated `value` lists `token`, in any case.
local function lists(value: string?, token: string): boolean
  if value == nil then return false end
  for member in value:gmatch("[^,]+") do
    if Fields.trim(member):lower() == token then return true end
  end
  return false
end

--- The comma-separated members of `value`, trimmed, none empty.
local function members(value: string?): {string}
  local out: mut {string} = {}
  if value == nil then return out end
  for member in value:gmatch("[^,]+") do
    local trimmed = Fields.trim(member)
    if trimmed ~= "" then out[#out + 1] = trimmed end
  end
  return out
end

--- The `Sec-WebSocket-Accept` value for `key`.
local function accept_value(key: string): string
  return Codec.base64(Hash.digest("unsafe-sha1", key .. GUID))
end

local DEFAULT_PORTS <const>: {string:integer} = { http = 80, https = 443, ws = 80, wss = 443 }

--- Whether `origin`, an Origin header's value, names the host and port
--- of `host`, a Host header's.
local function same_host(origin: string, host: string, secure: boolean): boolean
  local parts = Url.parse(origin)
  if parts == nil or DEFAULT_PORTS[parts.scheme] == nil then return false end
  -- A page in the clear is no page of a server that serves TLS: a
  -- network attacker writes it.
  if secure and parts.scheme ~= "https" then return false end
  local name = parts.host
  if name:find(":", 1, true) ~= nil then name = "[" .. name .. "]" end
  local port = parts.port or DEFAULT_PORTS[parts.scheme]
  host = host:lower()
  if host == name .. ":" .. tostring(port) then return true end
  -- A Host with no port names the scheme's own: the same where the
  -- origin's port is its scheme's default.
  return host == name and port == DEFAULT_PORTS[parts.scheme]
end

--- A refusal of a handshake, with `status`.
local function refusal(status: integer, why: string, headers?: {string:string}): Server.Reply
  local out: mut {string: string | {string}} = { ["Content-Type"] = "text/plain; charset=utf-8" }
  for name, value in pairs(headers or {}) do
    out[name] = value
  end
  return { status = status, headers = out, body = "websocket: " .. why .. "\n" }
end

--- Answers `req`, a request that asks for a WebSocket: a 101 whose
--- connection `serve` then holds, as a [`Socket`], in the connection's
--- task, until it returns, when the socket is closed (1000; 1011 where
--- `serve` raised, which goes to the server's `on_error`). As the server
--- stops, each socket is sent a close 1001, so `serve`'s receive returns
--- the peer's answering "close". A request that is no WebSocket
--- handshake gets 400 (426 for a version other than 13, 405 for a
--- method but GET), and one from a page of another origin 403 (see
--- [`AcceptOptions.origins`]): return the reply from the handler as it
--- is. The server holds at most `limits.upgrades` sockets, half its
--- connections by default, and a [`cosmic.web`] app counts them with its
--- event streams, for each client too ([`Web.AppSpec.max_streams`]): one
--- more gets 503. A [`cosmic.web`] handler calls [`Web.websocket`]
--- instead, which knows the scheme and host a trusted proxy was asked for.
function WebSocket.accept(req: Server.Request, serve: function(Socket), opts?: AcceptOptions): Server.Reply
  opts = opts or {}
  check_options(opts.max_message_bytes, opts.timeout_ns, 2)
  for name in pairs(opts.headers or {}) do
    local lower = name:lower()
    if lower == "upgrade" or lower == "connection" or lower:find("^sec%-websocket%-") ~= nil then
      error("websocket: the 101 writes the " .. name .. " header itself", 2)
    end
  end
  local headers = req.headers
  if req.method ~= "GET" then
    return refusal(405, "a WebSocket handshake is a GET", { Allow = "GET" })
  end
  if req.version ~= "HTTP/1.1" or not lists(headers["upgrade"], "websocket") or
      not lists(headers["connection"], "upgrade") then
    return refusal(400, "this is no WebSocket handshake: it needs HTTP/1.1, `Upgrade: websocket` and " ..
        "`Connection: Upgrade`")
  end
  if headers["sec-websocket-version"] ~= "13" then
    return refusal(426, "the WebSocket version served is 13", { ["Sec-WebSocket-Version"] = "13" })
  end
  local key = headers["sec-websocket-key"]
  local decoded = if key ~= nil then Codec.unbase64(key) else nil end
  if key == nil or decoded == nil or #decoded ~= 16 then
    return refusal(400, "Sec-WebSocket-Key is not 16 bytes in base64")
  end
  local origin = headers["origin"]
  if origin ~= nil then
    local secure = if opts.secure ~= nil then opts.secure else req.tls ~= nil end
    local allowed = same_host(origin, opts.host or headers["host"] or "", secure)
    for _, listed in ipairs(opts.origins or {}) do
      if listed == "*" or listed:lower() == origin:lower() then allowed = true end
    end
    if not allowed then
      return refusal(403, "a page of " .. origin .. " may not open a socket here")
    end
  end
  local protocol = ""
  local offered = members(headers["sec-websocket-protocol"])
  for _, served in ipairs(opts.protocols or {}) do
    for _, asked in ipairs(offered) do
      if protocol == "" and asked == served then protocol = served end
    end
  end
  local out: mut {string: string | {string}} = {}
  for name, value in pairs(opts.headers or {}) do
    out[name] = value
  end
  out["Upgrade"] = "websocket"
  out["Sec-WebSocket-Accept"] = accept_value(key)
  if protocol ~= "" then out["Sec-WebSocket-Protocol"] = protocol end
  local options: SocketOptions = { max_message_bytes = opts.max_message_bytes, timeout_ns = opts.timeout_ns }
  return {
    status = 101,
    headers = out,
    upgrade = function(handed: Server.Upgraded)
      local ws = socket_over(handed.conn, handed.buffered, false, protocol, options)
      -- The server stopping: a close 1001, and the connection closed
      -- once the peer answers or `timeout_ns` passes, so a peer that
      -- never answers holds the stop no longer.
      local going = function()
        if ws.closed then return end
        ws.deadline = Clock.monotonic_ns() + ws.timeout_ns
        if not ws.sent_close then
          ws.sent_close = true
          local _, _ = ws:write_frame(CLOSE, string.pack(">I2", 1001))
        end
        local waited = Poll.notifier()
        while not ws.closed do
          local left = (ws.deadline or 0) - Clock.monotonic_ns()
          if left <= 0 then break end
          local _, _ = waited:wait(math.min(left, Clock.ms(50)))
        end
        ws:shut()
      end
      handed.on_stop = going
      -- A stop that began as the 101 went out found no `on_stop` yet.
      if handed.stopped then Poll.spawn(going) end
      -- Closed as `serve` ends, by a raise too, which reaches the
      -- server's report with its stack.
      local served = false
      local _closing <close> = Defer.new(function()
        local _, _ = pcall(function() local _, _ = ws:close(if served then 1000 else 1011 end) end)
      end)
      serve(ws)
      served = true
    end,
  }
end

--- The names [`WebSocket.client`] writes itself, lowercased.
local OWN_HEADERS <const>: {string:boolean} = {
  host = true, upgrade = true, connection = true, origin = true, ["sec-websocket-key"] = true,
  ["sec-websocket-version"] = true, ["sec-websocket-protocol"] = true, ["sec-websocket-extensions"] = true,
  ["content-length"] = true, ["transfer-encoding"] = true,
}

--- Does a client's handshake over `conn`, an open connection to the
--- server (TLS done, where it is `wss`): asks for `target` (`/chat?room=1`)
--- of `host` (the Host header: a name, with `:port` where it is not the
--- scheme's default), and reads the 101. A [`Socket`], or nil and a
--- [`Failure`] saying why the server did not agree (the status it
--- answered with, or the header it got wrong); `conn` is closed then.
--- A header of `opts.headers` the handshake writes itself raises.
function WebSocket.client(conn: Stream.Duplex, host: string, target: string, opts?: DialOptions): (Socket) | (nil, Failure)
  opts = opts or {}
  check_options(opts.max_message_bytes, opts.timeout_ns, 2)
  local headers: mut {string: string | {string}} = {}
  for name, value in pairs(opts.headers or {}) do
    if OWN_HEADERS[name:lower()] == true then
      error("websocket: the handshake writes the " .. name .. " header itself", 2)
    end
    headers[name] = value
  end
  local fail = function(why: Failure): (nil, Failure)
    local _, _ = conn:close()
    return nil, why
  end
  local nonce, nonce_why = Rand.entropy(16)
  if nonce == nil then return fail(Failure.within(nonce_why, "websocket")) end
  local key = Codec.base64(nonce)
  headers["Host"] = host
  headers["Upgrade"] = "websocket"
  headers["Connection"] = "Upgrade"
  headers["Sec-WebSocket-Key"] = key
  headers["Sec-WebSocket-Version"] = "13"
  local offered = opts.protocols or {}
  if #offered > 0 then
    for _, protocol in ipairs(offered) do
      if not Fields.token(protocol) then
        error("websocket: the protocol " .. protocol .. " is no token", 2)
      end
    end
    headers["Sec-WebSocket-Protocol"] = table.concat(offered, ", ")
  end
  if opts.origin ~= nil then headers["Origin"] = opts.origin end
  local request, format_why = Message.format_request({ method = "GET", target = target, headers = headers })
  if request == nil then error("websocket: " .. tostring(format_why), 2) end
  local timeout_ns = opts.timeout_ns or Clock.seconds(30)
  conn:set_timeout(timeout_ns)
  local sent, write_why = conn:write(request)
  if not sent then return fail(Failure.within(write_why, "websocket: sending the handshake")) end
  local reader = Message.response_reader({ head_only = true })
  local read: Message.ResponseRead
  local rest = ""
  -- One deadline for the answer's head, however its bytes trickle in.
  local deadline = Clock.monotonic_ns() + timeout_ns
  while true do
    local left = deadline - Clock.monotonic_ns()
    if left <= 0 then
      return fail(Failure.timeout("websocket: the handshake's answer took too long"))
    end
    conn:set_timeout(left)
    local chunk, why = conn:read()
    if chunk == nil then
      return fail(Failure.within(why, "websocket: reading the handshake's answer"))
    end
    if chunk == false then
      read = reader:finish()
    else
      read = reader:feed(chunk)
    end
    if read.status ~= "more" then
      if read.status == "done" and chunk ~= false then rest = chunk:sub(read.next) end
      break
    end
  end
  local response = read.response
  if read.status ~= "done" or response == nil then
    return fail(Failure.new("websocket: the server's answer is no HTTP response: " ..
        (if read.reason ~= "" then read.reason else "it ended first" end)))
  end
  if response.status ~= 101 then
    return fail(Failure.coded(("websocket: the server answered %d %s, not 101"):format(response.status,
      response.reason), response.status))
  end
  local got = response.headers
  if not lists(got["upgrade"], "websocket") or not lists(got["connection"], "upgrade") then
    return fail(Failure.new("websocket: the server's 101 does not upgrade to websocket"))
  end
  if got["sec-websocket-accept"] ~= accept_value(key) then
    return fail(Failure.new("websocket: the server's Sec-WebSocket-Accept is not the one the key asks for"))
  end
  if got["sec-websocket-extensions"] ~= nil then
    return fail(Failure.new("websocket: the server took an extension, and none was offered"))
  end
  local protocol = got["sec-websocket-protocol"] or ""
  if protocol ~= "" then
    local chosen = false
    for _, asked in ipairs(offered) do
      if asked == protocol then chosen = true end
    end
    if not chosen then
      return fail(Failure.new("websocket: the server chose the protocol " .. protocol .. ", which was not offered"))
    end
  end
  return socket_over(conn, rest, true, protocol,
    { max_message_bytes = opts.max_message_bytes, timeout_ns = opts.timeout_ns })
end

--- Opens a socket to `url`, `ws://` (or `wss://`, over TLS), as
--- [`WebSocket.client`] does over a connection to its host: looks the
--- host up and tries each of its addresses in turn. Nil and a
--- [`Failure`] where no connection is made or the handshake fails. A
--- URL with a fragment, or of another scheme, fails. It goes through no
--- proxy: where the proxy variable of the URL's scheme is set, `http_proxy`
--- for `ws://` and `https_proxy` for `wss://` (`no_proxy` is not read), a
--- socket to a host off this machine fails.
---
---     local ws = assert(WebSocket.connect("ws://127.0.0.1:8080/echo", { protocols = { "chat" } }))
function WebSocket.connect(url: string, opts?: DialOptions): (Socket) | (nil, Failure)
  opts = opts or {}
  check_options(opts.max_message_bytes, opts.timeout_ns, 2)
  local parts, why = Url.parse(url)
  if parts == nil then return nil, Failure.within(why, "websocket") end
  if parts.scheme ~= "ws" and parts.scheme ~= "wss" then
    return nil, Failure.new("websocket: the URL is no ws:// or wss:// URL")
  end
  if parts.fragment ~= nil then
    return nil, Failure.new("websocket: a WebSocket URL has no fragment")
  end
  if parts.userinfo ~= nil then
    return nil, Failure.new("websocket: a WebSocket URL has no user info")
  end
  -- As HTTP/2's path: where a proxy is set, whatever `no_proxy` says,
  -- only this machine is reached direct.
  local local_only = Url.loopback(parts.host, true)
  if not local_only then
    local variable = require("cosmic.http.proxy").variable(if parts.scheme == "wss" then "https" else "http" end)
    if variable ~= nil then
      return nil, Failure.new(("websocket: WebSocket.connect goes through no proxy, and %s is set; " ..
        "unset it, or hand WebSocket.client a connection"):format(variable))
    end
  end
  local default_port = DEFAULT_PORTS[parts.scheme]
  local port: integer = parts.port or default_port or 0
  local name = if parts.host:find(":", 1, true) ~= nil then "[" .. parts.host .. "]" else parts.host end
  local host = if port == default_port then name else name .. ":" .. tostring(port) end
  local query = parts.query
  local target = (if parts.path == "" then "/" else parts.path end) ..
    (if query ~= nil then "?" .. query else "" end)
  local client: Tls.Client? = nil
  if parts.scheme == "wss" then
    client = opts.tls
    if client == nil then
      local made, tls_why = Tls.client()
      if made == nil then return nil, Failure.within(tls_why, "websocket") end
      client = made
    end
  end
  local timeout_ns = opts.timeout_ns or Clock.seconds(30)
  local found, resolve_why = Net.resolve(parts.host, { timeout_ns = timeout_ns })
  if found == nil then
    return nil, Failure.within(resolve_why, "websocket: looking up " .. parts.host)
  end
  local last: Failure = Failure.new("websocket: " .. parts.host .. " has no address")
  for _, resolved in ipairs(found) do
    -- A DNS answer for *.localhost must not lead off the machine.
    if not local_only or Ip.loopback(resolved.address) then
      local conn, connect_why = Net.connect(Net.tcp(resolved.address, port),
        { timeout_ns = timeout_ns, tls = client, server_name = if client ~= nil then parts.host else nil end })
      if conn ~= nil then return WebSocket.client(conn, host, target, opts) end
      last = Failure.within(connect_why, "websocket")
    end
  end
  return nil, last
end

return WebSocket
