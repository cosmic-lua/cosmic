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
--- open a socket with the cookies of a user of this one. Messages are
--- compressed (permessage-deflate, RFC 7692) where both ends ask for it:
--- see [`SocketOptions.compress`].
--- @public

local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Hash = require("cosmic.hash")
local Message = require("cosmic.http.message")
local MessageDeflate = require("internal.cosmic.message_deflate")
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
local Waits = require("internal.cosmic.waits")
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

--- The most bytes a receive out of time still reads of what has come.
local MAX_LATE_BYTES <const> = 16 * 1024 * 1024

--- The most bytes of a payload that are joined to the frame's head, to go
--- in one write. A larger one goes in a write of its own, uncopied: an echo
--- of 64 KiB took 23% longer with the two joined (December 2026).
local JOINED_BYTES <const> = 8 * 1024

--- How long a close waits, for one of another task's that goes first,
--- before it looks whether that task still lives.
local CLOSER_SLICE_NS <const> = 100 * 1000 * 1000

--- The most frames a message received may come in.
local MAX_FRAGMENTS <const> = 4096

--- The GUID RFC 6455 joins to a key to make the accept value.
local GUID <const> = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

--- The bit of a message's first frame that says it is compressed.
local PACKED <const> = 0x40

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

--- What a receive that ran out of its own time fails with.
local function out_of_time(): Failure
  return Failure.timeout("websocket: no whole message came in time")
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
  --- Internal: bytes read and not yet taken, from `at`, `more` after them.
  mut buf: string
  --- Internal: where in `buf` the bytes not yet taken start.
  mut at: integer
  --- Internal: what was read since `buf` was joined, in order.
  mut more: mut {string}
  --- Internal: how many bytes are read and not yet taken.
  mut have: integer
  --- Internal: the message being received: its kind once it has begun,
  --- its fragments and how many bytes they hold. It outlives a receive
  --- that ran out of time.
  mut kind?: Kind
  --- Internal: see `kind`.
  mut fragments: mut {string}
  --- Internal: see `kind`.
  mut total: integer
  --- Internal: whether the message being received is compressed.
  mut packed: boolean
  --- Internal: what compresses messages, where the ends agreed on it.
  codec?: MessageDeflate.Codec
  --- Internal: a ping read and not yet answered.
  mut unanswered?: string
  --- Internal: when the peer last sent anything, or was sent a ping for
  --- its silence.
  mut heard_at: integer
  --- Internal: whether that ping has gone, and nothing has come since.
  mut asked: boolean
  --- Internal: when the receive under way gives up; nil for never.
  mut until_ns?: integer
  --- Internal: how many bytes it still reads past `until_ns`.
  mut late: integer
  --- Internal: a close reads what is left itself; a receive waits for it.
  mut draining: boolean
  --- Internal: the most bytes of a message.
  max_bytes: integer
  --- Internal: how long a write, and the close handshake, take at most.
  timeout_ns: integer
  --- Internal: where reads stop waiting, during the close handshake: set
  --- once the close frame is written, or the task writing it has ended.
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
  --- Internal: how many tasks are in [`write_close`].
  mut closers: integer
  --- Internal: the peer closes or broke the protocol, or the server
  --- stops: sends that wait their turn fail, so the close frame goes next.
  mut hung_up: boolean
  --- Internal: the close frame is written, or being written: no frame follows it.
  mut close_written: boolean
  --- Internal: that frame went, whole.
  mut close_sent: boolean
  --- Internal: the connection is closed, or a task is in its close, which may wait.
  mut closed: boolean
  --- Internal: that close is over.
  mut close_over: boolean
  --- Why each receive and send fails from now on; nil while the socket
  --- is open. After a receive that failed, nil says that a later one may
  --- still get a message.
  mut ended?: Failure

  --- Internal: closes the connection, once: at once where `how` is
  --- "cut", with nothing waited for, as a killed task must. Those that wait for the
  --- socket are woken once the connection is closed.
  function shut(self, how?: "cut")
    if self.closed then return end
    self.closed = true
    self.ended = self.ended or failed("the connection is closed", 1006)
    local over = false
    local _over <close> = Defer.new(function()
      -- A close may wait, and this task be killed there.
      if not over then local _, _ = self.conn:abort() end
      self.close_over = true
      local codec = self.codec
      if codec ~= nil then codec:close() end
      local heard = self.heard
      if heard ~= nil then heard:notify_all() end
      -- Senders waiting their turn find the socket closed.
      local turn = self.turn
      if turn ~= nil then turn:notify_all() end
    end)
    if how == "cut" then return end
    local _, _ = self.conn:close()
    over = true
  end

  --- Internal: closes the connection as `shut` does, and waits until the task whose close went first is over with it. Nil
  --- and why where this task is cancelled first. It waits for no other where no wait can be, as in a `<close>` handler of a
  --- task being killed: that other task ends the connection.
  function shut_whole(self): (true) | (nil, Failure)
    self:shut()
    local parks = Waits.parks
    while not self.close_over and parks ~= nil and parks() do
      local ok, why = self:hearing():wait()
      if not ok then return nil, why end
    end
    return true
  end

  --- Internal: has `n` bytes to take in `buf` from `at`, read as they
  --- come. Nil and why otherwise: the connection has failed then, but
  --- where the receive ran out of its own time or was cancelled, when
  --- what came is kept, and the next call goes on from it.
  function fill(self, n: integer): (true) | (nil, Failure)
    while self.have < n do
      local now = Clock.monotonic_ns()
      local wait = self.timeout_ns
      local deadline = self.deadline
      if deadline ~= nil then
        if deadline <= now then
          return self:fail(Failure.timeout("websocket: the peer did not close in time"))
        end
        wait = math.min(wait, deadline - now)
      end
      local until_ns = self.until_ns
      -- Past its time a receive still reads what has come, a message's
      -- worth at most, so a peer that never stops sending does not hold it.
      local past = until_ns ~= nil and until_ns <= now
      if until_ns ~= nil then
        if past and self.late <= 0 then return nil, out_of_time() end
        wait = math.min(wait, math.max(until_ns - now, 0))
      end
      if not self.client then
        wait = math.min(wait, math.max(self.heard_at + self.timeout_ns - now, 0))
      end
      self.conn:set_timeout(wait)
      local chunk, why = self.conn:read()
      if chunk == false then
        return self:fail(failed("the peer ended the connection without a close frame", 1006))
      end
      if chunk ~= nil then
        self.asked, self.heard_at = false, Clock.monotonic_ns()
        local more = self.more
        more[#more + 1] = chunk
        self.have = self.have + #chunk
        if past then self.late = self.late - #chunk end
      elseif self.closed or (why.kind ~= "timeout" and why.kind ~= "cancelled") then
        return self:fail(why)
      elseif why.kind == "cancelled" then
        return nil, why
      elseif not self.client and Clock.monotonic_ns() - self.heard_at >= self.timeout_ns then
        -- A quiet peer is no failure, for a socket may idle for hours. One
        -- that does not answer a ping either is gone, and would hold one
        -- of a server's connections for ever.
        if self.sent_close or self.writing then
          -- No ping goes after a close, and one that waited its turn would
          -- hold up the reading: `deadline`, or the write's own time,
          -- bounds this peer's silence.
          self.heard_at = Clock.monotonic_ns()
          continue
        end
        if self.asked then
          return self:fail(Failure.timeout("websocket: the peer did not answer a ping in time"))
        end
        local ok, ping_why = self:write_frame(PING, "")
        if ok then
          self.asked, self.heard_at = true, Clock.monotonic_ns()
        elseif self.closed or not self.sent_close then
          return self:fail(ping_why)
        else
          -- Refused for a close that goes first: there is the peer's own
          -- to read yet, until `deadline`.
          self.heard_at = Clock.monotonic_ns()
        end
      elseif until_ns ~= nil and until_ns <= Clock.monotonic_ns() then
        return nil, out_of_time()
      end
    end
    if #self.buf - self.at + 1 < n then
      self.buf = self.buf:sub(self.at) .. table.concat(self.more)
      self.at, self.more = 1, {}
    end
    return true
  end

  --- Internal: drops the `n` bytes at `at`, which `fill` had.
  function drop(self, n: integer)
    self.at = self.at + n
    self.have = self.have - n
    -- Only what follows is kept, once it is the lesser part: a large
    -- payload is held once, by the caller.
    if self.at * 2 > #self.buf then
      self.buf, self.at = self.buf:sub(self.at), 1
    end
  end

  --- Internal: where a task waits for the one receiving.
  function hearing(self): Poll.Notifier
    local heard = self.heard
    if heard == nil then
      heard = Poll.notifier()
      self.heard = heard
    end
    return heard
  end

  --- Internal: fails the connection: sends a close frame of `code`
  --- where one may still go and none has (not for 1006, a connection
  --- already broken), closes it, and returns `why` as every later call's.
  function fail(self, why: Failure): (nil, Failure)
    local code = why.code
    if code ~= nil and code ~= 1006 then
      self.hung_up = true
      local _, _ = self:write_close(string.pack(">I2", code))
    end
    local ended = self.ended or why
    self.ended = ended
    self:shut()
    return nil, ended
  end

  --- Internal: writes the bytes of one frame, for the task whose turn it
  --- is. A write that fails closes the connection.
  function put_frame(self, opcode: integer, data: string): (true) | (nil, Failure)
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
    local joined = size <= JOINED_BYTES
    self.conn:set_timeout(self.timeout_ns)
    local ok, why = self.conn:write(if joined then head .. data else head end)
    if ok and not joined then
      -- Set again: a receive may have set its own as the first one waited.
      self.conn:set_timeout(self.timeout_ns)
      ok, why = self.conn:write(data)
    end
    if not ok then
      local trouble = Failure.within(why, "websocket")
      if self.ended == nil then self.ended = trouble end
      self:shut()
      return nil, trouble
    end
    return true
  end

  --- Internal: writes one frame, waiting for its turn, and then the
  --- answer to a ping that came meanwhile. A task killed within either
  --- closes the connection: half a frame has gone, and any frame after it
  --- would be read as the rest.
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
    elseif self.close_written or (self.hung_up and opcode ~= CLOSE) then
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
    local cut = false
    local _release <close> = Defer.new(function()
      self.writing = false
      if cut then
        self.ended = self.ended or failed("a frame was cut off: the task writing it was killed", 1006)
        self:shut("cut")
      end
      local turn = self.turn
      if turn ~= nil then turn:notify_one() end
    end)
    -- Compressed only now: messages go in the order they are packed in.
    local codec = self.codec
    if codec ~= nil and (opcode == TEXT or opcode == BINARY) then
      local packed, why = codec:pack(data)
      if packed == nil then return nil, why end
      -- One that is no shorter goes as it is, where no later one needs it.
      if codec.agreed.send_kept or #packed < #data then
        opcode, data = opcode | PACKED, packed
      end
    end
    cut = true
    local ok, why = self:put_frame(opcode, data)
    if ok and opcode == CLOSE then self.close_sent = true end
    local trouble: Failure? = if ok then nil else why end
    if codec ~= nil and trouble == nil and (opcode & PACKED) ~= 0 then codec:sent() end
    -- The last ping read is answered, and those read as that goes: a peer
    -- that pings as fast as it slowly reads the answers holds this no
    -- longer than about `timeout_ns` more.
    local until_ns = Clock.monotonic_ns() + self.timeout_ns
    while trouble == nil and not self.sent_close and not self.hung_up and Clock.monotonic_ns() < until_ns do
      local ping = self.unanswered
      if ping == nil then break end
      self.unanswered = nil
      ok, why = self:put_frame(PONG, ping)
      if not ok then trouble = why end
    end
    cut = false
    if trouble ~= nil then return nil, trouble end
    return true
  end

  --- Internal: writes a close frame of `payload`, or, where another
  --- goes first, waits until that one's write is over. The connection is
  --- not shut before, which would cut the frame off, and the peer's time to
  --- answer starts no sooner.
  function write_close(self, payload: string): (true) | (nil, Failure)
    self.sent_close = true
    self.closers = self.closers + 1
    -- Run where the task is killed too: before the frame began, another
    -- close may still go.
    local _over <close> = Defer.new(function()
      self.closers = self.closers - 1
      if self.close_written then
        self.deadline = self.deadline or (Clock.monotonic_ns() + self.timeout_ns)
      elseif self.closers == 0 then
        self.sent_close = false
      end
    end)
    local ok, why = self:write_frame(CLOSE, payload)
    if ok or (self.close_written and not self.writing and not self.closed) then return true end
    return nil, why
  end

  --- Sends `data` as one message: "text" (the default), which must be
  --- UTF-8, or "binary". Nil and a [`Failure`] once the connection is
  --- closing or closed, or the write fails, which closes it, as a kill of
  --- the task does within the write. Text that is not UTF-8, and another
  --- kind, raise.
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

  --- Internal: the next frame's FIN bit, opcode (with [`PACKED`] where it
  --- begins a compressed message) and payload, unmasked.
  --- A data frame's payload is held to `room` bytes. Nil and why as
  --- `fill` has them: no byte of a frame is taken before all of it came.
  function read_frame(self, room: integer): (boolean, integer, string) | (nil, Failure)
    local ok, why = self:fill(2)
    if not ok then return nil, why end
    local b1, b2 = string.unpack("BB", self.buf, self.at)
    local fin = (b1 & 0x80) ~= 0
    local opcode = b1 & 0x0F
    local packed = b1 & 0x70
    if packed ~= 0 and not (packed == PACKED and self.codec ~= nil and (opcode == TEXT or opcode == BINARY)) then
      return self:fail(failed("a frame sets a reserved bit", 1002))
    end
    if (opcode > BINARY and opcode < CLOSE) or opcode > PONG then
      return self:fail(failed(("a frame has the unknown opcode %d"):format(opcode), 1002))
    end
    local masked = (b2 & 0x80) ~= 0
    if masked == self.client then
      return self:fail(failed(if self.client then "the server masked a frame" else "the client sent a frame unmasked" end,
        1002))
    end
    local head = 2
    local size = b2 & 0x7F
    if opcode >= CLOSE then
      if not fin then return self:fail(failed("a control frame is fragmented", 1002)) end
      if size > 125 then
        return self:fail(failed("a control frame holds more than 125 bytes", 1002))
      end
    elseif size >= 126 then
      local wide = size == 127
      head = if wide then 10 else 4 end
      local more, more_why = self:fill(head)
      if not more then return nil, more_why end
      if wide then
        size = string.unpack(">i8", self.buf, self.at + 2)
      else
        size = string.unpack(">I2", self.buf, self.at + 2)
      end
      if size < 0 then return self:fail(failed("a frame's length sets the top bit", 1002)) end
      if size < (if wide then 0x10000 else 126 end) then
        return self:fail(failed(LONG_FORM, 1002))
      end
    end
    if packed ~= 0 or (opcode == CONTINUATION and self.packed) then
      -- Bytes that do not compress grow: by a few for each stored block,
      -- which some peers keep short, or by one in eight with fixed codes.
      room = room + (self.max_bytes >> 3) + 64
    end
    if opcode < CLOSE and size > room then
      return self:fail(failed("a message is longer than the " .. String.counted(self.max_bytes, "byte") .. " taken", 1009))
    end
    if masked then head = head + 4 end
    local whole, whole_why = self:fill(head + size)
    if not whole then return nil, whole_why end
    local at = self.at + head
    local payload = self.buf:sub(at, at + size - 1)
    local key = if masked then self.buf:sub(at - 4, at - 1) else "" end
    -- Dropped first, so a large payload is held twice at most.
    self:drop(head + size)
    return fin, opcode | packed, if masked then raw.mask(payload, key) else payload end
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
    self.hung_up = true
    local _, _ = self:write_close(if code ~= nil then payload:sub(1, 2) else "" end)
    self.ended = failed("the connection is closed", code or 1005)
    self:shut()
    return { kind = "close", data = reason, code = code }
  end

  --- The next message, whole, waiting for it as long as it takes, or
  --- `timeout_ns` at most: a "text" or "binary" one, or "close" once the
  --- peer closes (answered here), after which every receive fails. A
  --- ping is answered and a pong dropped here, unseen. Nil and a
  --- [`Failure`] otherwise.
  ---
  --- Where no whole message came within `timeout_ns` (kind "timeout"; 0
  --- takes only what has come), or the task was cancelled (kind
  --- "cancelled"), the socket stays open: `ended` is nil, and a later
  --- receive goes on from the part of a message that came. In a
  --- cancelled task every receive fails so once no whole message is left,
  --- and a loop of them must end there. What is written here, an answer
  --- to a ping or a close, is not cut short: a peer slow to read may hold
  --- a receive past its time, about as long as the socket's `timeout_ns`,
  --- and a cancel within it ends the connection.
  ---
  ---     local message, why = ws:receive(Clock.seconds(5))
  ---     if message == nil and ws.ended == nil then print("nothing yet: " .. tostring(why)) end
  ---
  --- Any other failure closes the connection, and `ended` holds it: a
  --- frame RFC 6455 refuses (`code` 1002), text that is not UTF-8
  --- (1007), a message past `max_message_bytes` (1009) -- each of which
  --- this end closes with that code -- the connection broken (1006) or
  --- closed here, or, on a server's socket, a client gone quiet: one that
  --- sends nothing for the socket's `timeout_ns` is sent a ping, and one
  --- that sends nothing for as long again fails the connection (kind
  --- "timeout"). Only a receive finds that out, and short ones count the
  --- quiet between them too. A client's socket waits on however quiet
  --- its server is. Only one task receives at a time: a second raises.
  function receive(self, timeout_ns?: integer): (Received) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "websocket", "receive's timeout_ns", 2)
    local ended = self.ended
    if ended ~= nil then return nil, ended end
    local until_ns = if timeout_ns ~= nil then Clock.monotonic_ns() + timeout_ns else nil end
    if self.reading and not self.draining then
      error("websocket: another task is receiving from this socket", 2)
    end
    while self.reading do
      -- A close is reading what is left, and ends the socket.
      local ok, why = self:hearing():wait(Clock.left(until_ns))
      if not ok then return nil, why end
      ended = self.ended
      if ended ~= nil then return nil, ended end
    end
    self.reading = true
    self.until_ns, self.late = until_ns, math.min(self.max_bytes, MAX_LATE_BYTES)
    local _done <close> = Defer.new(function()
      self.reading = false
      local heard = self.heard
      if heard ~= nil then heard:notify_all() end
    end)
    while true do
      local ping = self.unanswered
      -- The task writing a frame answers after it: to wait here for the
      -- turn would stop the reading, and with it a peer that writes
      -- before it reads.
      if ping ~= nil and not self.writing then
        self.unanswered = nil
        if not self.sent_close then
          local ok, why = self:write_frame(PONG, ping)
          -- Refused for a close that goes first, there is the peer's
          -- own to read yet.
          if not ok and (self.closed or not self.sent_close) then return self:fail(why) end
        end
        -- A peer that slowly reads the answers to many pings.
        if until_ns ~= nil and Clock.monotonic_ns() - self.timeout_ns >= until_ns then
          return nil, out_of_time()
        end
      end
      local fin, opcode, payload = self:read_frame(self.max_bytes - self.total)
      if fin == nil then
        local why: Failure = opcode
        return nil, why
      end
      if opcode == CLOSE then
        return self:closing(payload)
      elseif opcode == PING then
        self.unanswered = payload
      elseif opcode == PONG then
        -- An answer to a ping, or a heartbeat: nothing to do.
      else
        local kind = self.kind
        if opcode == CONTINUATION then
          if kind == nil then
            return self:fail(failed("a continuation frame begins no message", 1002))
          end
        else
          if kind ~= nil then return self:fail(failed("a message begins inside another", 1002)) end
          self.packed = (opcode & PACKED) ~= 0
          opcode = opcode & 0x0F
          kind = if opcode == TEXT then "text" else "binary" end
          self.kind = kind
        end
        local fragments = self.fragments
        -- Empty fragments hold no bytes, but each costs a list entry.
        if #fragments >= MAX_FRAGMENTS then
          return self:fail(failed("a message is more than " .. String.counted(MAX_FRAGMENTS, "fragment"), 1009))
        end
        fragments[#fragments + 1] = payload
        self.total = self.total + #payload
        if fin then
          local data = table.concat(fragments)
          local was_packed = self.packed
          self.kind, self.fragments, self.total, self.packed = nil, {}, 0, false
          local codec = self.codec
          if was_packed and codec ~= nil then
            local plain, why = codec:unpack(data, self.max_bytes)
            if plain == nil then return self:fail(why) end
            data = plain
          end
          if kind == "text" and utf8.len(data) == nil then
            return self:fail(failed("a text message is not UTF-8", 1007))
          end
          return { kind = kind, data = data, code = nil }
        end
      end
    end
  end

  --- Closes the connection with `code` (1000, a normal close, when nil)
  --- and `reason` (UTF-8, at most 123 bytes). Sends that wait their turn
  --- go first, then the close frame. Then it waits as long as the socket's
  --- `timeout_ns` for the peer's close, dropping what comes before it (or
  --- for the task receiving to read it), and closes the connection. True
  --- where it was already closed. Where another task is closing the
  --- connection, it returns once that is over; cancelled first, it gives
  --- nil and a [`Failure`] of kind "cancelled", and the other task goes on.
  --- In a `<close>` handler of a task being killed it returns true at once
  --- there, for nothing can wait.
  --- Nil and a [`Failure`] where the close frame could not be sent or the
  --- peer did not answer in time; the connection is closed all the same. A
  --- code no close frame may carry, and a bad reason, raise.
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
    if self.closed then return self:shut_whole() end
    while not self.closed do
      -- Asked each time: the task whose close went first may be killed.
      if not self.sent_close then
        local ok, why = self:write_close(string.pack(">I2", code) .. reason)
        if not ok then
          local _, _ = self:shut_whole()
          return nil, why
        end
      end
      -- Nil while another's close waits its turn. Reading goes on then: a
      -- peer that writes before it reads would hold up that turn. It goes
      -- on in slices, for that task may be killed, and this close goes then.
      local deadline = self.deadline
      local left = if deadline ~= nil then deadline - Clock.monotonic_ns() else CLOSER_SLICE_NS end
      if left <= 0 then break end
      if self.reading then
        -- The task receiving reads the peer's close, and closes.
        local _, why = self:hearing():wait(left)
        if why ~= nil and why.kind == "cancelled" then
          self:shut()
          return nil, why
        end
      else
        self.draining = true
        local _drained <close> = Defer.new(function()
          self.draining = false
        end)
        local message, why = self:receive(left)
        if message == nil and (self.ended ~= nil or why.kind ~= "timeout") then
          local over, cut = self:shut_whole()
          if not self.close_sent or why.kind == "timeout" or why.kind == "cancelled" then
            return nil, why
          end
          if not over then return nil, cut end
          return true
        end
      end
    end
    local answered = self.closed
    local over, cut = self:shut_whole()
    if not answered then
      return nil, Failure.timeout("websocket: the peer did not close in time")
    end
    if not self.close_sent then
      return nil, self.ended or failed("the connection is closed", 1006)
    end
    if not over then return nil, cut end
    return true
  end
end

--- How messages are compressed ([`SocketOptions.compress`]).
local enum Compression
  "alone"
  "shared"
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
  --- Compresses messages (permessage-deflate) where the peer agrees to it;
  --- nil never does. "alone" compresses each by itself, and holds no
  --- memory between them. "shared" lets each refer to the last 32 KiB of
  --- those before it, which makes small messages that are alike far
  --- shorter, and holds about 360 KB for each socket; a peer may still
  --- have either direction compressed "alone". `max_message_bytes` holds
  --- for a message as it is received, inflated.
  --- A server refers no further back than the window a client asks for; one
  --- that asks for 256 bytes, the least, and offers nothing else, gets
  --- messages that are not compressed.
  ---
  --- How short a message gets tells who watches the network what repeats
  --- in it. Leave this nil where a message holds a secret beside text
  --- that another party chooses; "shared" extends that to every message
  --- of the socket.
  compress?: Compression
end

--- What [`WebSocket.accept`] takes, besides [`SocketOptions`]' fields.
local record AcceptOptions
  --- As [`SocketOptions.max_message_bytes`].
  max_message_bytes?: integer
  --- As [`SocketOptions.timeout_ns`].
  timeout_ns?: integer
  --- As [`SocketOptions.compress`].
  compress?: Compression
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
  --- As [`SocketOptions.timeout_ns`]; for [`WebSocket.connect`], the
  --- lookup and the connecting together too.
  timeout_ns?: integer
  --- As [`SocketOptions.compress`].
  compress?: Compression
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
  --- Whether [`WebSocket.connect`] is to reach a public address alone,
  --- for a URL that is not trusted, as [`Net.DialOptions.public_only`] says. A redirect is
  --- never followed, so the one connection is all there is to check.
  public_only?: boolean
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
  --- What the handshake agreed on, for both directions; the peer must do
  --- the same. See [`SocketOptions.compress`].
  compress?: Compression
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
  type Compression = Compression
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

--- A socket over `conn`, reading `buffered` first, its messages
--- compressed as `agreed`.
local function socket_over(conn: Stream.Duplex, buffered: string, client: boolean, protocol: string,
                           opts: SocketOptions, agreed?: MessageDeflate.Agreed): Socket
  local timeout_ns = opts.timeout_ns or Clock.seconds(30)
  conn:set_timeout(timeout_ns)
  local ws: Socket = {
    protocol = protocol, conn = conn, client = client, buf = buffered, at = 1,
    more = {}, have = #buffered, kind = nil, fragments = {}, total = 0, packed = false,
    codec = if agreed ~= nil then MessageDeflate.codec(agreed) else nil end, unanswered = nil,
    heard_at = Clock.monotonic_ns(), asked = false, until_ns = nil, late = 0, draining = false,
    -- Far past any string, and room for a frame's head above it.
    max_bytes = math.min(opts.max_message_bytes or DEFAULT_MESSAGE_BYTES, 1 << 62), timeout_ns = timeout_ns, deadline = nil,
    writing = false, turn = nil, reading = false, heard = nil, sent_close = false, closers = 0, hung_up = false, close_written = false, close_sent = false,
    closed = false, close_over = false, ended = nil,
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
  local kept = opts.compress == "shared"
  return socket_over(conn, opts.buffered or "", side == "client", opts.protocol or "",
    { max_message_bytes = opts.max_message_bytes, timeout_ns = opts.timeout_ns },
    if opts.compress ~= nil then { send_kept = kept, receive_kept = kept, send_bits = 15, answer = "" } else nil end)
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
  if req.version ~= "HTTP/1.1" or not Fields.lists(headers["upgrade"], "websocket") or
      not Fields.lists(headers["connection"], "upgrade") then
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
  local offered = Fields.members(headers["sec-websocket-protocol"] or "")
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
  local agreed: MessageDeflate.Agreed? = nil
  if opts.compress ~= nil then
    agreed = MessageDeflate.agree(headers["sec-websocket-extensions"], opts.compress == "shared")
    if agreed ~= nil then out["Sec-WebSocket-Extensions"] = agreed.answer end
  end
  local options: SocketOptions = { max_message_bytes = opts.max_message_bytes, timeout_ns = opts.timeout_ns }
  return {
    status = 101,
    headers = out,
    upgrade = function(handed: Server.Upgraded)
      local ws = socket_over(handed.conn, handed.buffered, false, protocol, options, agreed)
      -- The server stopping: a close 1001 after the write under way, and
      -- the connection closed once the peer answers or `timeout_ns` passes.
      local going = function()
        if ws.closed then return end
        -- Only the write under way goes before the close: a queue of slow
        -- sends would hold the stop.
        ws.hung_up = true
        local _, _ = ws:write_close(string.pack(">I2", 1001))
        local waited = Poll.notifier()
        while not ws.closed do
          local left = (ws.deadline or 0) - Clock.monotonic_ns()
          if left <= 0 then break end
          local _, why = waited:wait(math.min(left, Clock.ms(50)))
          if why ~= nil and why.kind == "cancelled" then break end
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

--- The bytes of a client's handshake for `target` of `host`, and its key.
--- Nil and why where the system gives no random bytes. Raises, at the
--- caller of the function that calls this, for a `host`, `target` or `opts` no
--- handshake sends.
local function asking(host: string, target: string, opts: DialOptions): (string, string) | (nil, Failure)
  local headers: mut {string: string | {string}} = {}
  for name, value in pairs(opts.headers or {}) do
    if OWN_HEADERS[name:lower()] == true then
      error("websocket: the handshake writes the " .. name .. " header itself", 3)
    end
    headers[name] = value
  end
  local nonce, nonce_why = Rand.entropy(16)
  if nonce == nil then return nil, Failure.within(nonce_why, "websocket") end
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
        error("websocket: the protocol " .. protocol .. " is no token", 3)
      end
    end
    headers["Sec-WebSocket-Protocol"] = table.concat(offered, ", ")
  end
  local compress = opts.compress
  if compress ~= nil then
    headers["Sec-WebSocket-Extensions"] = MessageDeflate.offer(compress == "shared")
  end
  if opts.origin ~= nil then headers["Origin"] = opts.origin end
  local request, format_why = Message.format_request({ method = "GET", target = target, headers = headers })
  if request == nil then error("websocket: " .. tostring(format_why), 3) end
  return request, key
end

--- Sends `request`, the handshake [`asking`] made with `key`, over `conn`
--- and reads the answer, as [`WebSocket.client`] says.
local function agreed_over(conn: Stream.Duplex, request: string, key: string, opts: DialOptions): (Socket) | (nil, Failure)
  local offered, compress = opts.protocols or {}, opts.compress
  local fail = function(why: Failure): (nil, Failure)
    local _, _ = conn:close()
    return nil, why
  end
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
  if not Fields.lists(got["upgrade"], "websocket") or not Fields.lists(got["connection"], "upgrade") then
    return fail(Failure.new("websocket: the server's 101 does not upgrade to websocket"))
  end
  if got["sec-websocket-accept"] ~= accept_value(key) then
    return fail(Failure.new("websocket: the server's Sec-WebSocket-Accept is not the one the key asks for"))
  end
  local extensions = got["sec-websocket-extensions"]
  local agreed: MessageDeflate.Agreed? = nil
  if extensions ~= nil then
    if compress == nil then
      return fail(Failure.new("websocket: the server took an extension, and none was offered"))
    end
    local answer, why = MessageDeflate.answered(extensions, compress == "shared")
    if answer == nil then return fail(Failure.new("websocket: " .. why)) end
    agreed = answer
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
    { max_message_bytes = opts.max_message_bytes, timeout_ns = opts.timeout_ns }, agreed)
end

--- Does a client's handshake over `conn`, an open connection to the
--- server (TLS done, where it is `wss`): asks for `target` (`/chat?room=1`)
--- of `host` (the Host header: a name, with `:port` where it is not the
--- scheme's default), and reads the 101. A [`Socket`], or nil and a
--- [`Failure`] saying why the server did not agree (the status it
--- answered with, or the header it got wrong); `conn` is closed then.
--- A header of `opts.headers` the handshake writes itself raises.
--- @entry a program that has a connection of its own, as through a proxy
function WebSocket.client(conn: Stream.Duplex, host: string, target: string, opts?: DialOptions): (Socket) | (nil, Failure)
  opts = opts or {}
  check_options(opts.max_message_bytes, opts.timeout_ns, 2)
  local request, key = asking(host, target, opts)
  if request == nil then
    local _, _ = conn:close()
    return nil, key
  end
  return agreed_over(conn, request, key, opts)
end

--- Opens a socket to `url`, `ws://` (or `wss://`, over TLS), as
--- [`WebSocket.client`] does over a connection to its host: looks the
--- host up and races its addresses, as [`Net.dial`] does. A byte past
--- ASCII, one of `"<>\^{|}` and the backtick, and a `%` that begins no
--- escape are sent escaped in the path and query; a space or a control byte
--- fails. Nil and a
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
  if opts.public_only ~= nil and type(opts.public_only) ~= "boolean" then
    error("websocket: opts.public_only must be a boolean", 2)
  end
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
  local local_only = Url.loopback(parts.host, { browser = true })
  if not local_only then
    local variable = require("cosmic.http.proxy").variable(if parts.scheme == "wss" then "https" else "http" end)
    if variable ~= nil then
      return nil, Failure.new(("websocket: WebSocket.connect goes through no proxy, and %s is set; " ..
        "unset it, or hand WebSocket.client a connection"):format(variable))
    end
  end
  local default_port = DEFAULT_PORTS[parts.scheme]
  local port: integer = parts.port or default_port or 0
  if port == 0 then return nil, Failure.new("websocket: port 0: there is no such port") end
  local name = if parts.host:find(":", 1, true) ~= nil then "[" .. parts.host .. "]" else parts.host end
  local host = if port == default_port then name else name .. ":" .. tostring(port) end
  local query = parts.query
  local target = Fields.escaped((if parts.path == "" then "/" else parts.path end) ..
      (if query ~= nil then "?" .. query else "" end))
  -- Before the dial, so that what it raises leaves no connection open.
  local request, key = asking(host, target, opts)
  if request == nil then return nil, key end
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
  -- A DNS answer for *.localhost must not lead off the machine.
  local addresses = if local_only and Ip.address(parts.host) == nil then { "127.0.0.1", "::1" } else nil end
  local conn, connect_why = Net.dial(parts.host, port, { timeout_ns = timeout_ns, tls = client, addresses = addresses,
    public_only = opts.public_only })
  if conn == nil then return nil, Failure.within(connect_why, "websocket: cannot connect") end
  return agreed_over(conn, request, key, opts)
end

return WebSocket
