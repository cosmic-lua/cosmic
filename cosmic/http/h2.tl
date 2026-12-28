--- An HTTP/2 client (RFC 9113) over a byte stream that is already open:
--- a TCP connection, a TLS session that chose `h2`, or a tunnel of the
--- caller's own. It speaks HTTP/2 from the first byte ("prior
--- knowledge"), with no upgrade and no ALPN of its own.
---
---     Poll.run(function()
---       local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", port)))
---       local client <close> = H2.client(conn, conn)
---       local response <close> = assert(client:request({
---         method = "POST", path = "/machine/map", authority = "control.example",
---         headers = { ["content-type"] = "application/json" }, body = "{}",
---       }))
---       print(response.status, response.headers["content-type"])
---       while true do
---         local chunk = response:read()!
---         if chunk == false then break end
---         io.write(chunk)
---       end
---     end)
---
--- A client runs inside [`Poll.run`]. [`H2.client`] starts one task to read the connection and one to write it, and
--- each request with a body starts a task to send the body. Many requests share the connection at once, each in its
--- caller's task, and a long-streaming response does not block other requests. Each response body is read as the
--- caller pulls it, and the server's send window is returned as bytes are read, so an unread body stalls only its own
--- stream. The run does not end while a client is open. Close the client, or `pause` it if a later request may use
--- it.
---
--- When the peer or this client ends a stream or the connection, a request fails with a [`Failure`] whose `code` is
--- the HTTP/2 error code ([`H2.REFUSED_STREAM`], [`H2.CANCEL`], ...). A request refused by the server (RST_STREAM
--- with REFUSED_STREAM, or a GOAWAY that leaves it out) was never processed and can be sent again on a new
--- connection. A connection failure fails every open stream and every later request.
---
--- Server push is turned off. Trailers are read and kept in [`ResponseReader.trailers`]. [`H2.frames`] and
--- [`H2.frame`] are the underlying frame codec for a test peer or a tool.
--- @public

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Hpack = require("cosmic.http.hpack")
local h2_connection = require("cosmic.http.h2_connection")
local h2_rules = require("cosmic.http.h2_rules")
local Meter = require("cosmic.http.meter")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Waits = require("internal.cosmic.waits")
local wire = require("cosmic.http.wire")

-- Set as cosmic.poll loads.
local parks <const> = assert(Waits.parks)

local record H2
  --- One frame: its type, flags, stream and payload as sent, padding
  --- and all.
  type Frame = h2_connection.Frame

  --- The frames of a Reader, one at a time: what [`H2.frames`] returns.
  type Frames = h2_connection.Frames

  --- A request, as [`Connection.request`] sends it.
  record Request
    --- The method: GET, POST and the rest.
    method: string
    --- The path and query, from `/`.
    path: string
    --- The host, and its port where it is not the scheme's own: what
    --- HTTP/1.1 sends as Host.
    authority: string
    --- "https" when nil.
    scheme?: string
    --- More header fields. A name is sent lowercase. The fields that
    --- are HTTP/1.1's alone (Connection, Keep-Alive, Proxy-Connection,
    --- Transfer-Encoding, Upgrade and Host) are refused, and so is a TE
    --- that is not "trailers".
    headers?: Fields.Headers
    --- The request body: bytes, or a Reader that the client reads and then closes. A separate task sends the body as
    --- the server's window allows while waiting for the response. A string body gets a content-length unless
    --- `headers` sets one. Sending waits on the server's window and the Reader while the stream is open: until
    --- `timeout_ns` before the response arrives, and after that until the response or client closes. Closing cancels
    --- any read in progress and closes the Reader.
    body?: string | Stream.Reader
    --- Maximum time in nanoseconds to wait for the response headers, measured from the call, including any wait for
    --- room to open a stream. Nil means no limit. A request past this limit is reset and fails with kind "timeout".
    timeout_ns?: integer
    --- Minimum bytes per second the request must move (counting both request and response bodies) over `low_speed_ns`
    --- straight while waiting for the server. This covers waiting for response headers and any `read` of the response
    --- body. A slower request is reset and fails with kind "timeout", regardless of other frames the server sends.
    --- Time spent by the caller between reads, by a Reader `body` producing a chunk, or waiting for room to open a
    --- stream (bounded by `timeout_ns`) does not count. There is no limit if `low_speed_bytes` or `low_speed_ns` is
    --- nil or 0. A body waiting behind another stream on the connection does not move.
    low_speed_bytes?: integer
    --- See `low_speed_bytes`, in nanoseconds.
    low_speed_ns?: integer
  end

  --- What [`H2.client`] takes.
  record ClientOptions
    --- The window of each stream: the most of a body the server may
    --- send that the caller has not read yet. 1 MiB when nil; at least 1
    --- and at most 2^31-1.
    window?: integer
    --- The largest header list a response may have, each field counted as
    --- its name and value lengths plus 32: 256 KiB when nil. A larger
    --- one fails that request with [`H2.PROTOCOL_ERROR`].
    max_header_list_bytes?: integer
  end

  --- A response: its status and headers, and its body as a
  --- [`Stream.Reader`]. Closing it before the body ends resets its stream.
  type Response = ResponseReader

  --- A client: what [`H2.client`] returns.
  type Client = Connection

  --- Internal: one stream's state, which the reader task, the body's
  --- sender and the response over it share. No caller reads or writes it.
  record Exchange is h2_connection.Exchange
    --- Woken when the stream gets headers, data, its end or a failure.
    notifier: Poll.Notifier
    --- The body that arrived and was not yet read, from `first` to `last`.
    mut chunks: mut {integer: string}
    --- See `chunks`.
    mut first: integer
    --- See `chunks`.
    mut last: integer
    --- DATA pieces under SMALL_CHUNK bytes that arrived after `last`. They are joined into one chunk once they reach
    --- SMALL_CHUNK bytes or are read, avoiding one chunk or one join per tiny frame.
    mut small: mut {string}
    --- The bytes in `small`.
    mut small_bytes: integer
    --- The response's status, once `got_headers`.
    mut status: integer
    --- The response's fields, once `got_headers`.
    mut headers: {string: string}
    --- The trailer fields, once they came.
    mut trailers: {string: string}
    --- Whether the final response's headers came.
    mut got_headers: boolean
    --- The server ended its side: END_STREAM came.
    mut ended: boolean
    --- The request's END_STREAM is in the queue, or went out.
    mut queued_end: boolean
    --- This side ended: the request's END_STREAM went out.
    mut sent_end: boolean
    --- The PING sent to check whether the server read the request body when a complete 2xx response arrived before
    --- the body ended.
    mut asked?: string
    --- Why the request's body failed.
    mut unsent?: Failure
    --- Set once the exchange leaves the connection's open streams.
    mut released: boolean
    --- Why the stream ended early.
    mut failure?: Failure
    --- The response's content-length, held against the body.
    mut content_length?: integer
    --- How many bytes of body came.
    mut received: integer
    --- The header list bytes of the informational responses that came,
    --- each field counted as its name and value lengths plus 32.
    mut informational: integer
    --- The request's method: a HEAD's content-length says nothing of its body.
    method: string
    --- The task sending the request's body, while it runs: cancelled
    --- once the stream ends, so a body's Reader waits on nothing after.
    mut sender?: Poll.Task
    --- What the stream moved, against the request's `low_speed_bytes`.
    meter: Meter.Gauge
  end

  --- Internal: a piece of a body in the queue. No caller reads or
  --- writes it.
  record Load
    --- Its stream.
    exchange: H2.Exchange
    --- Whether it ends the request's body.
    last: boolean
    --- How many of the queue's bytes go before it.
    from: integer
    --- Its size.
    bytes: integer
    --- How much of it the stream's meter was told went.
    mut counted: integer
  end

  --- The 24 bytes a client sends first.
  PREFACE: string

  --- A frame of a body.
  DATA: integer
  --- A frame that opens a header block.
  HEADERS: integer
  --- A frame of priority, which this client ignores.
  PRIORITY: integer
  --- A frame that ends a stream.
  RST_STREAM: integer
  --- A frame of settings, or its ACK.
  SETTINGS: integer
  --- A frame of server push, which this client refuses.
  PUSH_PROMISE: integer
  --- A frame that asks for an echo, or the echo.
  PING: integer
  --- A frame that ends the connection.
  GOAWAY: integer
  --- A frame that grows a window.
  WINDOW_UPDATE: integer
  --- A frame that goes on with a header block.
  CONTINUATION: integer

  --- END_STREAM, of DATA and HEADERS.
  END_STREAM: integer
  --- ACK, of SETTINGS and PING.
  ACK: integer
  --- END_HEADERS, of HEADERS, PUSH_PROMISE and CONTINUATION.
  END_HEADERS: integer
  --- PADDED, of DATA, HEADERS and PUSH_PROMISE.
  PADDED: integer
  --- PRIORITY, of HEADERS.
  PRIORITY_FLAG: integer

  --- An error code: no error.
  NO_ERROR: integer
  --- An error code: the peer broke the protocol.
  PROTOCOL_ERROR: integer
  --- An error code: the peer failed within.
  INTERNAL_ERROR: integer
  --- An error code: a window was broken.
  FLOW_CONTROL_ERROR: integer
  --- An error code: SETTINGS went without ACK.
  SETTINGS_TIMEOUT: integer
  --- An error code: a frame came on a stream that had ended.
  STREAM_CLOSED: integer
  --- An error code: a frame of the wrong size.
  FRAME_SIZE_ERROR: integer
  --- An error code: the stream was refused before it was processed, so it can be sent again.
  REFUSED_STREAM: integer
  --- An error code: the stream is cancelled.
  CANCEL: integer
  --- An error code: a header block broke HPACK.
  COMPRESSION_ERROR: integer
  --- An error code: a CONNECT tunnel failed.
  CONNECT_ERROR: integer
  --- An error code: the peer asks too much.
  ENHANCE_YOUR_CALM: integer
  --- An error code: the transport is not secure enough.
  INADEQUATE_SECURITY: integer
  --- An error code: the peer asks for HTTP/1.1.
  HTTP_1_1_REQUIRED: integer
end

H2.PREFACE = wire.H2_PREFACE

H2.DATA = 0x0
H2.HEADERS = 0x1
H2.PRIORITY = 0x2
H2.RST_STREAM = 0x3
H2.SETTINGS = 0x4
H2.PUSH_PROMISE = 0x5
H2.PING = 0x6
H2.GOAWAY = 0x7
H2.WINDOW_UPDATE = 0x8
H2.CONTINUATION = 0x9

H2.END_STREAM = 0x1
H2.ACK = 0x1
H2.END_HEADERS = 0x4
H2.PADDED = 0x8
H2.PRIORITY_FLAG = 0x20

H2.NO_ERROR = 0x0
H2.PROTOCOL_ERROR = 0x1
H2.INTERNAL_ERROR = 0x2
H2.FLOW_CONTROL_ERROR = 0x3
H2.SETTINGS_TIMEOUT = 0x4
H2.STREAM_CLOSED = 0x5
H2.FRAME_SIZE_ERROR = 0x6
H2.REFUSED_STREAM = 0x7
H2.CANCEL = 0x8
H2.COMPRESSION_ERROR = 0x9
H2.CONNECT_ERROR = 0xa
H2.ENHANCE_YOUR_CALM = 0xb
H2.INADEQUATE_SECURITY = 0xc
H2.HTTP_1_1_REQUIRED = 0xd

local error_name <const> = h2_rules.error_name
local shown <const> = h2_rules.shown

local SETTINGS_ENABLE_PUSH <const> = h2_rules.ENABLE_PUSH
local SETTINGS_INITIAL_WINDOW_SIZE <const> = h2_rules.INITIAL_WINDOW_SIZE
local SETTINGS_MAX_FRAME_SIZE <const> = h2_rules.MAX_FRAME_SIZE
local SETTINGS_MAX_HEADER_LIST_SIZE <const> = h2_rules.MAX_HEADER_LIST_SIZE

local START_WINDOW <const> = h2_rules.START_WINDOW
local START_FRAME_SIZE <const> = h2_rules.START_FRAME_SIZE
--- The largest frame this client accepts (SETTINGS_MAX_FRAME_SIZE). Larger frames reduce per-byte overhead, making
--- bulk reads about twice as fast as with the 16 KiB default.
local READ_FRAME_SIZE <const> = 256 * 1024
local MOST_WINDOW <const> = h2_rules.MOST_WINDOW
local MOST_STREAM <const> = h2_rules.MOST_STREAM
local HEAD_BYTES <const> = h2_rules.HEAD_BYTES

local DEFAULT_WINDOW <const> = 1024 * 1024
--- The window of the connection, all streams together: given back as
--- frames arrive, so a stream that is not read does not hold it up.
local CONNECTION_WINDOW <const> = 16 * 1024 * 1024
local DEFAULT_LIST_BYTES <const> = 256 * 1024
--- Below this many bytes, a DATA frame's piece is held in `small`.
local SMALL_CHUNK <const> = 4096
--- The lower and upper limits on how much one write sends from a queue with body data. The writer uses the lower
--- limit while the server reads slowly, because bytes count toward [`Request.low_speed_bytes`] only after the whole
--- write finishes. It uses the upper limit when writes are fast, because small writes slow down fast uploads. A write
--- takes whole strings from the queue unless one is longer than the limit, so it may send less.
local PIECE <const> = START_FRAME_SIZE + HEAD_BYTES
local MOST_PIECE <const> = 4 * PIECE
--- A write that takes this long is a slow one.
local SLOW_WRITE_NS <const> = Clock.ms(10)
--- How long [`Connection.close`] waits for what was queued to be written.
local CLOSE_WAIT_NS <const> = Clock.seconds(1)

local QUEUED_MOST <const> = h2_connection.QUEUED_MOST
local frame_bytes <const> = h2_connection.frame
local enqueue <const> = h2_connection.enqueue
local give_back <const> = h2_connection.give_back

--- Returns the bytes of `frame`.
function H2.frame(frame: H2.Frame): string
  return frame_bytes(frame.type, frame.flags, frame.stream & MOST_STREAM, frame.payload)
end

local class FrameReader is H2.Frames
  reader: Stream.Reader
  --- The bytes from `at` on are not yet read as frames.
  mut buffer: string
  mut at: integer
  --- Chunks read after `buffer`, not yet joined onto it. They are joined once enough bytes arrive for a frame's head
  --- and again for its payload. A server sending one byte at a time thus costs two joins per frame, not one per byte.
  mut pending: mut {string}
  mut pending_bytes: integer
  mut max: integer
  --- The head of the frame whose payload is not yet whole. `length` is -1 when no head is read.
  mut length: integer
  mut kind: integer
  mut flags: integer
  mut stream: integer

  --- Joins what is pending onto what is left of `buffer`.
  function join(self)
    local pending = self.pending
    if #pending == 0 then return end
    self.buffer = if #pending == 1 and self.at > #self.buffer then pending[1]! else self.buffer:sub(self.at) .. table.concat(pending) end
    self.at = 1
    self.pending, self.pending_bytes = {}, 0
  end

  --- Returns the next `n` buffered bytes, which must already be held. Joins `pending` once and leaves any leftover
  --- bytes from its last chunk in `buffer`.
  function take(self, n: integer): string
    local buffer, at, pending = self.buffer, self.at, self.pending
    if #pending == 0 then
      self.at = at + n
      return buffer:sub(at, at + n - 1)
    end
    -- A frame is taken as soon as it is whole, so it ends in the last of `pending`.
    local last = pending[#pending]!
    local past = #buffer - at + 1 + self.pending_bytes - n
    pending[#pending] = if past == 0 then last else last:sub(1, #last - past) end
    self.buffer, self.at = last, #last - past + 1
    self.pending, self.pending_bytes = {}, 0
    return buffer:sub(at) .. table.concat(pending)
  end

  function next(self): (H2.Frame | false) | (nil, Failure)
    while true do
      local held = #self.buffer - self.at + 1 + self.pending_bytes
      if self.length < 0 and held >= HEAD_BYTES then
        self:join()
        local length, kind, flags, stream = string.unpack(">I3BBI4", self.buffer, self.at)
        if length > self.max then
          return nil, Failure.coded("h2: a frame of " .. String.counted(length, "byte") .. " exceeds the maximum of " .. tostring(self.max),
            H2.FRAME_SIZE_ERROR)
        end
        self.kind, self.flags, self.stream, self.length = kind, flags, stream & MOST_STREAM, length
        self.at = self.at + HEAD_BYTES
        held = held - HEAD_BYTES
      end
      if self.length >= 0 and held >= self.length then
        local payload = self:take(self.length)
        self.length = -1
        return { type = self.kind, flags = self.flags, stream = self.stream, payload = payload }
      end
      local chunk, why = self.reader:read()
      if chunk == nil then return nil, why end
      if chunk == false then
        if held == 0 and self.length < 0 then return false end
        return nil, Failure.new("h2: the connection ended inside a frame")
      end
      self.pending[#self.pending + 1] = chunk
      self.pending_bytes = self.pending_bytes + #chunk
    end
  end

  function set_max(self, max_size: integer)
    self.max = max_size
  end
end

--- Returns the frames from `reader`, each with a payload of at most `max_size` bytes (16384 when nil, the size every
--- peer starts with).
function H2.frames(reader: Stream.Reader, max_size?: integer): H2.Frames
  local f: FrameReader = { reader = reader, buffer = "", at = 1, pending = {}, pending_bytes = 0, max = max_size or START_FRAME_SIZE,
    length = -1, kind = 0, flags = 0, stream = 0 }
  return f
end

local function goaway_bytes(last: integer, code: integer, debug: string): string
  return frame_bytes(H2.GOAWAY, 0, 0, string.pack(">I4I4", last, code) .. debug)
end

--- Moves `x.small` into one chunk after `x.last`.
local function settle_small(x: H2.Exchange)
  if #x.small == 0 then return end
  x.last = x.last + 1
  x.chunks[x.last] = table.concat(x.small)
  x.small, x.small_bytes = {}, 0
end

--- Takes `x` off the connection's open streams, once. A connection the
--- server sent GOAWAY on ends with its last stream.
local function release(c: Connection, x: H2.Exchange)
  if x.released then return end
  x.released = true
  c.core.streams[x.id] = nil
  c.active = c.active - 1
  local sender = x.sender
  if sender ~= nil and not x.sent_end then sender:cancel() end
  x.notifier:notify_all()
  c.core.room:notify_all()
  if c.goaway and c.active == 0 and c.core.failed == nil then
    c:fail(Failure.coded("h2: the server ended the connection with GOAWAY", H2.NO_ERROR))
  end
end

--- Ends `x` with `why`, unless the server already sent the whole response so its body can still be read. A 2xx
--- response fails anyway, because it means the server accepted the request body even though it did not read all of
--- it.
local function fail_exchange(c: Connection, x: H2.Exchange, why: Failure)
  if x.released then return end
  if x.failure == nil and not (x.ended and x.status // 100 ~= 2) then x.failure = why end
  release(c, x)
end

--- Resets `x` with `code`, failing it with `why`.
local function reset(c: Connection, x: H2.Exchange, code: integer, why: Failure)
  if x.released then return end
  if c.core.failed == nil then
    h2_connection.send_reset(c.core, x.id, code)
  end
  fail_exchange(c, x, why)
end

--- Waits until something happens on `x`, `deadline` passes, or it is time to measure the stream again. The caller
--- then checks `x` and waits again. A stream too slow for its request is reset and stays failed.
local function await(c: Connection, x: H2.Exchange, deadline?: integer): (true) | (nil, Failure)
  local meter = x.meter
  local now = Clock.monotonic_ns()
  meter:enter(now)
  local held, late = meter:holds(now)
  if not held then
    if x.failure == nil then x.failure = late end
    reset(c, x, H2.CANCEL, late)
    return nil, late
  end
  local rest, patience = Clock.left(deadline), meter:patience(now)
  local measured = patience ~= nil and (rest == nil or patience < rest)
  local ok, why = x.notifier:wait(if measured then patience else rest end)
  meter:leave()
  if ok or (measured and why.kind == "timeout") then return true end
  return nil, why
end

--- Gives the server `n` more bytes of `x`'s window if the server has more to send.
local function give_back_stream(c: Connection, x: H2.Exchange, n: integer)
  if not x.released and not x.ended then give_back(c.core, x.flow, x.id, n) end
end

local CONNECTION_FIELDS <const> = h2_rules.CONNECTION_FIELDS

--- Returns the fields of a response's header list from `from` on, as [`h2_rules.field_map`] reads them, with each
--- Set-Cookie on its own line.
local function field_map(fields: {Hpack.Field}, from: integer): ({string: string}) | (nil, string)
  local map, repeated = h2_rules.field_map(fields, from, "a response", "a pseudo-header follows a field, or is not :status")
  if map == nil then return nil, repeated end
  Fields.part_cookies(map, repeated)
  return map
end

--- The server's side of `x` is over: its body is all there.
local function remote_end(c: Connection, x: H2.Exchange)
  local length = x.content_length
  if length ~= nil and x.received ~= length then
    c:abort(x, H2.PROTOCOL_ERROR, "the body is " .. String.counted(x.received, "byte") .. ", not its content-length, " .. tostring(length))
    return
  end
  x.ended = true
  x.notifier:notify_all()
  if x.sent_end then release(c, x) end
end

local function on_headers(c: Connection, x: H2.Exchange, fields: {Hpack.Field}, end_stream: boolean)
  if x.ended then
    c:abort(x, H2.STREAM_CLOSED, "HEADERS after the stream ended")
    return
  end
  if not x.got_headers then
    local first = fields[1]
    if first == nil or first.name ~= ":status" then
      c:abort(x, H2.PROTOCOL_ERROR, "a response does not start with :status")
      return
    end
    local status = first.value:match("^[1-5]%d%d$") and math.tointeger(tonumber(first.value))
    if status == nil or status == 101 then
      c:abort(x, H2.PROTOCOL_ERROR, "a response's :status is " .. shown(first.value))
      return
    end
    local map, why = field_map(fields, 2)
    if map == nil then
      c:abort(x, H2.PROTOCOL_ERROR, why)
      return
    end
    if status < 200 then
      if end_stream then
        c:abort(x, H2.PROTOCOL_ERROR, "an informational response ends the stream")
        return
      end
      -- Their sum is held to max_list as each one is: a server could
      -- otherwise send them without end.
      for _, field in ipairs(fields) do
        x.informational = x.informational + #field.name + #field.value + 32
      end
      if x.informational > c.core.max_list then
        c:abort(x, H2.PROTOCOL_ERROR,
          "informational responses past " .. String.counted(c.core.max_list, "byte"))
      end
      return
    end
    -- Not an informational response's, which could come without end.
    for _, field in ipairs(fields) do
      x.meter.moved = x.meter.moved + #field.name + #field.value
    end
    x.status = status
    x.headers = map
    x.got_headers = true
    local length = map["content-length"]
    if length ~= nil and x.method ~= "HEAD" and status ~= 204 and status ~= 304 then
      local n = Fields.length(length)
      if n == nil then
        c:abort(x, H2.PROTOCOL_ERROR, "a content-length is " .. shown(length))
        return
      end
      x.content_length = n
    end
  else
    if not end_stream then
      c:abort(x, H2.PROTOCOL_ERROR, "trailers that do not end the stream")
      return
    end
    local map, why = field_map(fields, 1)
    if map == nil then
      c:abort(x, H2.PROTOCOL_ERROR, why)
      return
    end
    x.trailers = map
  end
  x.notifier:notify_all()
  if end_stream then remote_end(c, x) end
end

--- Credits the meters in `loaded`, starting at `first`, for the first `to` bytes written from the queue. Ends this
--- side of any stream whose last bytes were written, and returns the index of the first entry not yet complete.
local function credit(c: Connection, loaded: {H2.Load}, first: integer, to: integer): integer
  local i = first
  while i <= #loaded do
    local part = loaded[i]!
    local gone = math.max(0, math.min(to - part.from, part.bytes))
    part.exchange.meter:took(gone - part.counted)
    part.counted = gone
    if to < part.from + part.bytes then break end
    if part.last then
      local x = part.exchange
      x.sent_end = true
      if x.ended and x.status // 100 == 2 and not x.released then
        -- What the server has yet to read would be lost with the
        -- connection, which may close once the response has ended.
        c.pings_sent = c.pings_sent + 1
        local payload = string.pack(">I8", c.pings_sent)
        x.asked = payload
        enqueue(c.core, frame_bytes(H2.PING, 0, 0, payload))
      elseif x.ended then
        release(c, x)
      end
    end
    i = i + 1
  end
  return i
end

--- Runs the writer task. Each time it wakes, it joins and writes the queued data until the connection is finished and
--- the queue is empty, then closes the stream. When the client pauses, it returns with the stream open.
local function run_writer(c: Connection)
  local most = PIECE
  while true do
    if #c.core.queue == 0 then
      if c.finishing then break end
      if c.core.stopping and c.reader_task == nil then return end
      local ok, _ = c.core.wake_writer:wait()
      if not ok then break end
    else
      local queue, loaded = c.core.queue, c.loaded
      c.core.queue, c.core.queued, c.loaded = {}, 0, {}
      local ok, why: (true)?, Failure? = true, nil
      -- `first` is the first string of `queue` not yet written whole, from its byte `from` on.
      local first, from, sent, n = 1, 1, 0, 1
      while ok and first <= #queue do
        local text = queue[first]!
        local piece: string
        if #loaded > 0 and #text - from >= most then
          piece = text:sub(from, from + most - 1)
          from = from + most
        else
          local last, size = first, #text - from + 1
          while last < #queue and (#loaded == 0 or size + #queue[last + 1]! <= most) do
            last = last + 1
            size = size + #queue[last]!
          end
          if from > 1 then queue[first] = text:sub(from) end
          piece = if last == first then queue[first]! else table.concat(queue, "", first, last) end
          first, from = last + 1, 1
        end
        local began = Clock.monotonic_ns()
        ok, why = c.writer:write(piece)
        if #loaded > 0 then
          if Clock.monotonic_ns() - began >= SLOW_WRITE_NS then
            most = PIECE
          elseif #piece >= PIECE // 2 then
            -- A smaller write says little by being fast. Of two pieces of whole strings, one is at least this long.
            most = MOST_PIECE
          end
        end
        sent = sent + #piece
        if ok then
          n = credit(c, loaded, n, sent)
        end
      end
      c.core.room:notify_all()
      if not ok then
        c:fail(why!)
        break
      end
    end
  end
  local _, _ = c.writer:close()
  local _, _ = c.reader:close()
end

--- Returns the header list of `request`, or nil and why it cannot be sent.
local function request_fields(request: H2.Request): ({Hpack.Field}) | (nil, Failure)
  local function refuse(why: string): (nil, Failure)
    return nil, Failure.new("h2: " .. why)
  end
  if not Fields.token(request.method) then return refuse("the method is not a token") end
  if request.path == "" or Fields.controls(request.path) or request.path:find(" ", 1, true) ~= nil then
    return refuse("the path is empty or holds a space or a control byte")
  end
  if request.authority == "" or Fields.controls(request.authority) then
    return refuse("the authority is empty or holds a control byte")
  end
  local scheme = request.scheme
  if scheme ~= nil and not scheme:find("^%a[%w+.-]*$") then
    return refuse("the scheme is not a URI scheme")
  end
  local fields: mut {Hpack.Field} = {
    { name = ":method", value = request.method },
    { name = ":scheme", value = request.scheme or "https" },
    { name = ":authority", value = request.authority },
    { name = ":path", value = request.path },
  }
  local headers = request.headers or {}
  local names: mut {string} = {}
  for name in pairs(headers) do
    names[#names + 1] = name
  end
  table.sort(names)
  local has_length = false
  for _, name in ipairs(names) do
    local value = headers[name]!
    local ok, why = Fields.sendable(name, value)
    if not ok then return refuse(tostring(why)) end
    local lower = name:lower()
    if CONNECTION_FIELDS[lower] == true or lower == "host" then
      return refuse("a request holds " .. lower .. ", which HTTP/2 does not send")
    end
    local values: {string} = if value is string then { value } else value end
    for _, v in ipairs(values) do
      if lower == "te" and v:lower() ~= "trailers" then return refuse("te is not \"trailers\"") end
      fields[#fields + 1] = { name = lower, value = v, sensitive = if lower == "authorization" then true else nil end }
    end
    if lower == "content-length" then has_length = true end
  end
  local body = request.body
  if body is string and not has_length and (#body > 0 or request.method == "POST" or request.method == "PUT") then
    fields[#fields + 1] = { name = "content-length", value = tostring(#body) }
  end
  return fields
end

--- Sends a body on `x` as the windows allow, then ends the stream. Sends `text` when `source` is nil, or what
--- `source` reads.
local function send_body(c: Connection, x: H2.Exchange, source: Stream.Reader?, text: string)
  local pending = text
  local at = 1
  local drained = source == nil
  local function stop()
    if source ~= nil then local _, _ = source:close() end
  end
  while true do
    if at > #pending and source ~= nil and not drained then
      x.meter:ask()
      local chunk, why = source:read()
      x.meter:given()
      if chunk == nil then
        x.sender = nil
        -- A read that failed because the stream ended and cancelled it is not a failure.
        if not x.released then
          x.unsent = why
          if x.failure == nil then x.failure = why end
          reset(c, x, H2.CANCEL, why)
        end
        stop()
        return
      end
      if chunk == false then
        drained = true
      else
        pending, at = chunk, 1
      end
    end
    if at > #pending then
      if drained then
        if not x.released then
          enqueue(c.core, frame_bytes(H2.DATA, H2.END_STREAM, x.id, ""))
          x.queued_end = true
          c.core.owed = c.core.owed + 1
          c.loaded[#c.loaded + 1] = { exchange = x, last = true, from = c.core.queued, bytes = 0, counted = 0 }
        end
        break
      end
    else
      local room = 0
      while true do
        if x.released or c.core.failed ~= nil then
          stop()
          return
        end
        room = math.min(c.core.flow.send_window, x.flow.send_window, c.core.peer_frame_size)
        if room > 0 and c.core.queued < QUEUED_MOST then break end
        local ok, why = c.core.room:wait()
        if not ok then
          x.sender = nil
          reset(c, x, H2.CANCEL, why)
          stop()
          return
        end
      end
      local n = math.min(#pending - at + 1, room)
      local from = at
      at = at + n
      c.core.flow.send_window = c.core.flow.send_window - n
      x.flow.send_window = x.flow.send_window - n
      local last = at > #pending and drained
      h2_connection.send_data_frame(c.core, x.id, pending, from, at - 1, last)
      c.core.owed = c.core.owed + 1
      x.meter:queue(n)
      c.loaded[#c.loaded + 1] = { exchange = x, last = last, from = c.core.queued - n, bytes = n, counted = 0 }
      if last then
        x.queued_end = true
        break
      end
    end
  end
  stop()
end

local class ResponseReader is Stream.Reader
  --- Internal: the stream's state. No caller reads or writes it.
  exchange: H2.Exchange
  --- Internal: the client the stream is on. No caller reads or writes it.
  client: Connection
  --- Internal: set by `close`. No caller reads or writes it.
  mut closed: boolean
  --- The status code.
  status: integer
  --- The header fields, by lowercase name. A field given more than once
  --- has its values joined with ", " ("; " for cookie, "\n" for
  --- set-cookie).
  headers: {string: string}
  --- The stream's identifier on the connection.
  stream: integer
  --- Never present: [`Stream.skip`] reads and discards a body.
  skip?: function(ResponseReader, n: integer): (true) | (nil, Failure)

  --- Returns the next chunk of the body, as [`Stream.Reader`] reads it, waiting for the server to send it, or `false`
  --- at the body's end. At the end of a 2xx response, waits for the server to finish reading the request's body
  --- (confirmed by a PING sent after it), unless the server resets the stream with NO_ERROR to ask for no more of it.
  --- If the connection ends before that reply, the read fails. If the server stops reading without saying so, the
  --- read waits as long as [`Request.low_speed_bytes`] allows. A cancelled wait leaves the response usable. A wait
  --- that fails because of [`Request.low_speed_bytes`] ends the response.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes < 1 then
      error("h2: read's max_bytes must be at least 1, got " .. tostring(max_bytes), 2)
    end
    if self.closed then return nil, Failure.new("h2: the response is closed") end
    local x = self.exchange
    while true do
      if x.first > x.last then settle_small(x) end
      local chunk = x.chunks[x.first]
      if chunk ~= nil then
        if max_bytes ~= nil and #chunk > max_bytes then
          x.chunks[x.first] = chunk:sub(max_bytes + 1)
          chunk = chunk:sub(1, max_bytes)
        else
          x.chunks[x.first] = nil
          x.first = x.first + 1
        end
        give_back_stream(self.client, x, #chunk)
        return chunk
      end
      if x.ended and x.status // 100 ~= 2 then return false end
      local failure = x.failure
      if failure ~= nil then return nil, failure end
      if x.ended and x.released then return false end
      local ok, why = await(self.client, x)
      if not ok then return nil, why end
    end
  end

  --- Returns why the request's body could not be read to its end, or nil if it finished or is still being sent.
  function unsent(self): Failure?
    return self.exchange.unsent
  end

  --- Returns whether the stream ended normally: the whole response arrived, and the server took the whole request or
  --- asked for no more of it.
  function complete(self): boolean
    local x = self.exchange
    return x.released and x.ended and x.failure == nil
  end

  --- Resets the stream with CANCEL if it has not ended. Any body bytes that already arrived can still be read,
  --- followed by `why`.
  function stop(self, why: Failure)
    reset(self.client, self.exchange, H2.CANCEL, why)
  end

  --- Releases the body. Resets the stream with CANCEL if the server has not ended it or the request's body is not all
  --- queued.
  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    local x = self.exchange
    -- Nothing is left to cancel once the server sent all of it and the
    -- request is all queued.
    if x.ended and x.queued_end then
      release(self.client, x)
    else
      reset(self.client, x, H2.CANCEL, Failure.coded("h2: the response is closed", H2.CANCEL))
    end
    x.chunks, x.first, x.last = {}, 1, 0
    x.small, x.small_bytes = {}, 0
    return true
  end

  --- Returns the trailer fields, in the same format as `headers`, once `read` has returned `false`. Returns an empty
  --- table before then or if the server sent none.
  function trailers(self): {string: string}
    local x = self.exchange
    if x.ended and x.first > x.last and #x.small == 0 then return x.trailers end
    return {}
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- Resets the stream of a request whose task is killed as it waits for
--- the response.
local class Asking
  client: Connection
  mut exchange?: H2.Exchange

  function __close(self)
    local x = self.exchange
    if x ~= nil then reset(self.client, x, H2.CANCEL, Failure.of_words(Poll.CANCELLED)) end
  end
end

--- Starts the tasks that write and read the connection.
local function start(c: Connection)
  c.writer_task = Poll.spawn(function() run_writer(c) end)
  c.reader_task = Poll.spawn(function() h2_connection.read(c.core, c, c.frames) end)
end

local class Connection is h2_connection.Role<H2.Exchange>
  --- Internal: what the server sends. No caller reads or writes this or
  --- any field below.
  reader: Stream.Reader
  --- Internal: what the server is sent.
  writer: Stream.Writer
  --- Internal: what the client shares with the server.
  core: h2_connection.Core<H2.Exchange>
  --- Internal: the frames of `reader`.
  frames: H2.Frames
  --- Internal: how many streams are open.
  mut active: integer
  --- Internal: the identifier the next stream takes.
  mut next_id: integer
  --- Internal: the pieces of bodies in `queue`, in order.
  mut loaded: mut {H2.Load}
  --- Internal: woken by each PING ACK.
  mut pongs: Poll.Notifier
  --- Internal: the payload of each PING waited on, true once echoed.
  mut answered: mut {string: boolean}
  --- Internal: how many PINGs `ping` sent, its next payload.
  mut pings_sent: integer
  --- Internal: whether the server sent GOAWAY.
  mut goaway: boolean
  --- Internal: whether the writer task is to finish.
  mut finishing: boolean
  --- Internal: the task that reads the connection.
  mut reader_task?: Poll.Task
  --- Internal: the task that writes the connection.
  mut writer_task?: Poll.Task
  --- Sends `request` on a new stream and waits for the response headers, skipping informational (1xx) responses.
  --- Returns nil and a [`Failure`] if the request cannot be sent, the stream or connection ends first, or
  --- `timeout_ns` passes (kind "timeout"). If the calling task is cancelled, the request is reset and fails with
  --- "cancelled".
  function request(self, request: H2.Request): (ResponseReader) | (nil, Failure)
    local fields, why = request_fields(request)
    if fields == nil then return nil, why end
    local deadline = Clock.deadline(request.timeout_ns)
    while true do
      -- Before the connection's failure: a request after GOAWAY was not
      -- sent, and can go on a new connection.
      if self.goaway then
        return nil, Failure.coded("h2: the server sent GOAWAY; the request was not sent", H2.REFUSED_STREAM)
      end
      local failed = self.core.failed
      if failed ~= nil then return nil, failed end
      if self.active < self.core.peer_streams then break end
      local ok, waited = self.core.room:wait(Clock.left(deadline))
      if not ok then return nil, waited end
    end
    if self.next_id > MOST_STREAM then
      return nil, Failure.coded("h2: the connection has used every stream identifier", H2.REFUSED_STREAM)
    end
    local id = self.next_id
    self.next_id = id + 2
    local body = request.body
    local no_body = body == nil or body == ""
    h2_connection.send_block(self.core, id, fields, no_body)
    local x: H2.Exchange = {
      id = id, notifier = Poll.notifier(), flow = { send_window = self.core.peer_window, receive_window = self.core.stream_window, unacked = 0 },
      chunks = {}, first = 1, last = 0, small = {}, small_bytes = 0, status = 0, headers = {}, trailers = {}, got_headers = false, ended = false,
      queued_end = no_body, sent_end = no_body, asked = nil, unsent = nil, released = false, received = 0, informational = 0, method = request.method,
      meter = Meter.new({ low_speed_bytes = request.low_speed_bytes or 0, low_speed_ns = request.low_speed_ns or 0 },
        Clock.monotonic_ns()),
    }
    self.core.streams[id] = x
    self.active = self.active + 1
    if body is string then
      if body ~= "" then x.sender = Poll.spawn(function() send_body(self, x, nil, body) end) end
    elseif body ~= nil then
      x.sender = Poll.spawn(function() send_body(self, x, body, "") end)
    end
    local asking <close>: Asking = { client = self, exchange = x }
    while not x.got_headers do
      local failure = x.failure
      if failure ~= nil then return nil, failure end
      local ok, waited = await(self, x, deadline)
      if not ok then
        reset(self, x, H2.CANCEL, waited)
        return nil, waited
      end
    end
    asking.exchange = nil
    local r: ResponseReader = {
      exchange = x, client = self, status = x.status, headers = x.headers, stream = id, closed = false, skip = nil,
    }
    return r
  end

  --- Sends a PING and waits for its reply for at most `timeout_ns` (no limit when nil). Returns true, or nil and a
  --- [`Failure`].
  function ping(self, timeout_ns?: integer): (true) | (nil, Failure)
    local failed = self.core.failed
    if failed ~= nil then return nil, failed end
    self.pings_sent = self.pings_sent + 1
    local payload = string.pack(">I8", self.pings_sent)
    self.answered[payload] = false
    enqueue(self.core, frame_bytes(H2.PING, 0, 0, payload))
    local deadline = Clock.deadline(timeout_ns)
    while self.answered[payload] ~= true do
      local gone = self.core.failed
      if gone ~= nil then
        self.answered[payload] = nil
        return nil, gone
      end
      local ok, why = self.pongs:wait(Clock.left(deadline))
      if not ok then
        self.answered[payload] = nil
        return nil, why
      end
    end
    self.answered[payload] = nil
    return true
  end

  --- Ends the connection: sends GOAWAY, fails every open stream, and
  --- closes the Reader and the Writer once what was queued is written,
  --- waiting at most a second for that. Safe to call more than once.
  function close(self)
    if self.core.failed == nil then enqueue(self.core, goaway_bytes(0, H2.NO_ERROR, "")) end
    self:fail(Failure.new("h2: the client is closed"))
    -- Join even when the connection has failed, so a writer stuck writing to a stalled transport is cancelled here
    -- instead of left to the run.
    local writer = self.writer_task
    if writer ~= nil then
      -- A killed task's handler and a coroutine outside a task cannot join.
      local done = false
      if parks() then
        local joined, _ = writer:join(CLOSE_WAIT_NS)
        done = joined == true
      end
      if not done then writer:cancel() end
    end
    -- A paused client has no writer task to close them.
    if self.core.stopping then
      local _, _ = self.writer:close()
      local _, _ = self.reader:close()
    end
  end

  --- Ends the client at once without sending GOAWAY or waiting. Use this in a `<close>` handler of a killed task,
  --- which cannot wait. The caller must close the transport, since its `close` may wait.
  function abort_connection(self)
    self:fail(Failure.new("h2: the client is closed"))
    local writer = self.writer_task
    if writer ~= nil then writer:cancel() end
  end

  --- Ends the client's tasks while keeping the connection open so the run can end. Returns true once paused. While
  --- paused, no request can be sent until `resume`, and data from the server is not read. Returns false when the
  --- client must be closed instead: a stream is open, the connection has ended or is ending, queued data was not
  --- written within a second, or the caller is not a task or is cancelled.
  function pause(self): boolean
    local core, reader, writer = self.core, self.reader_task, self.writer_task
    if self.active > 0 or not self:usable() or reader == nil or writer == nil or not Poll.in_task() then
      return false
    end
    core.stopping = true
    core.room:notify_all()
    reader:cancel()
    local read, _ = reader:join(CLOSE_WAIT_NS)
    if not read then return false end
    -- The writer ends after the reader, whose last frame may be answered.
    self.reader_task = nil
    core.wake_writer:notify_all()
    local written, _ = writer:join(CLOSE_WAIT_NS)
    if not written then return false end
    self.writer_task = nil
    return core.failed == nil and not self.goaway
  end

  --- Starts the tasks of a paused client again, in the run of the
  --- calling task.
  function resume(self)
    local core = self.core
    core.wake_writer, core.room, self.pongs = Poll.notifier(), Poll.notifier(), Poll.notifier()
    core.stopping = false
    start(self)
  end

  --- Internal: this and each `on_` function is of [`h2_connection.Role`].
  function idle(self, id: integer): boolean
    return id % 2 == 0 or id >= self.next_id
  end

  --- Internal.
  function on_block(self, id: integer, fields: {Hpack.Field}?, why: Failure?, ends: boolean): h2_connection.Fault?
    local x = self.core.streams[id]
    if x == nil then return nil end
    if fields == nil then
      self:abort(x, H2.PROTOCOL_ERROR, if why ~= nil then why.message else "" end)
    else
      on_headers(self, x, fields, ends)
    end
    return nil
  end

  --- Internal.
  function on_body(self, id: integer, data: string, length: integer, ends: boolean): h2_connection.Fault?
    -- Given back as it arrives: each stream's own window bounds what is held.
    give_back(self.core, self.core.flow, 0, length)
    local x = self.core.streams[id]
    if x == nil then return nil end
    if x.ended then
      self:abort(x, H2.STREAM_CLOSED, "DATA after the stream ended")
      return nil
    end
    if not x.got_headers then
      self:abort(x, H2.PROTOCOL_ERROR, "DATA before the response's headers")
      return nil
    end
    if length > x.flow.receive_window then
      self:abort(x, H2.FLOW_CONTROL_ERROR, "DATA past the stream's window")
      return nil
    end
    x.flow.receive_window = x.flow.receive_window - length
    x.received = x.received + #data
    x.meter.moved = x.meter.moved + #data
    local limit = x.content_length
    if limit ~= nil and x.received > limit then
      self:abort(x, H2.PROTOCOL_ERROR, ("the body is longer than its content-length, %d"):format(limit))
      return nil
    end
    if #data > 0 and (x.method == "HEAD" or x.status == 204 or x.status == 304) then
      self:abort(x, H2.PROTOCOL_ERROR, "a body on a response that has none, to " .. x.method .. " with status " .. tostring(x.status))
      return nil
    end
    if #data > 0 and #data < SMALL_CHUNK then
      x.small[#x.small + 1] = data
      x.small_bytes = x.small_bytes + #data
      if x.small_bytes >= SMALL_CHUNK then settle_small(x) end
    elseif #data > 0 then
      settle_small(x)
      x.last = x.last + 1
      x.chunks[x.last] = data
    end
    -- Padding is not read by anyone: given back now.
    give_back_stream(self, x, length - #data)
    x.notifier:notify_all()
    if ends then remote_end(self, x) end
    return nil
  end

  --- Internal.
  function on_reset(self, x: H2.Exchange, code: integer)
    -- After the whole response it asks only that the request's body stop
    -- (RFC 9113 8.1).
    if code == H2.NO_ERROR and x.ended then
      release(self, x)
    else
      fail_exchange(self, x, Failure.coded(("h2: the server reset stream %d (%s)"):format(x.id, error_name(code)), code))
    end
  end

  --- Internal.
  function on_pong(self, payload: string): boolean
    local waited = self.answered[payload] == false
    if waited then
      self.answered[payload] = true
      self.pongs:notify_all()
    end
    for _, x in pairs(self.core.streams) do
      if x.asked == payload then
        release(self, x)
        return true
      end
    end
    return waited
  end

  --- Internal.
  function on_goaway(self, last: integer, code: integer, debug: string)
    self.goaway = true
    local words = "h2: the server sent GOAWAY (" .. error_name(code) .. ")"
    if debug ~= "" then words = words .. ": " .. shown(debug) end
    local refused = Failure.coded(words .. "; the stream was not processed", H2.REFUSED_STREAM)
    for id, x in pairs(self.core.streams) do
      if id > last then fail_exchange(self, x, refused) end
    end
    if self.active == 0 and self.core.failed == nil then
      self:fail(Failure.coded(words, code))
    end
  end

  --- Internal.
  function on_room(self)
    self.core.room:notify_all()
  end

  --- Internal: sends a PING to a quiet server, and ends the connection if it stays quiet.
  function on_quiet(self, again: boolean)
    if again then
      self:fail(Failure.timeout("h2: the server sent nothing, not even a PING's echo, " ..
          "in two of the connection's timeouts"))
    else
      enqueue(self.core, frame_bytes(H2.PING, 0, 0, "keepidle"))
    end
  end

  --- Internal.
  function on_end(self)
    self:fail(Failure.new("h2: the server closed the connection"))
  end

  --- Internal: resets `x` for what the server sent on it.
  function abort(self, x: H2.Exchange, code: integer, words: string)
    reset(self, x, code, Failure.coded(("h2: stream %d: %s (%s)"):format(x.id, words, error_name(code)), code))
  end

  --- Internal.
  function break_off(self, code: integer, words: string)
    if self.core.failed == nil then enqueue(self.core, goaway_bytes(0, code, words)) end
    self:fail(Failure.coded("h2: " .. words .. " (" .. error_name(code) .. ")", code))
  end

  --- Internal.
  function fail(self, why: Failure)
    if self.core.failed == nil then self.core.failed = why end
    self.finishing = true
    for _, x in pairs(self.core.streams) do
      fail_exchange(self, x, why)
    end
    self.core.room:notify_all()
    self.pongs:notify_all()
    self.core.wake_writer:notify_all()
    local reader = self.reader_task
    if reader ~= nil then reader:cancel() end
  end

  --- Returns why the connection ended, or nil while it is open.
  function failure(self): Failure?
    return self.core.failed
  end

  --- Returns whether a new request can be sent: the connection is open and not paused, the server has sent no GOAWAY,
  --- and a stream identifier is left.
  function usable(self): boolean
    return self.core.failed == nil and not self.core.stopping and not self.goaway and self.next_id <= MOST_STREAM
  end

  --- Returns whether a new request would be sent at once: the client is usable and has fewer open streams than the
  --- server allows. Before the server announces a limit, the limit is 100 (the least RFC 9113 asks a server to
  --- allow).
  function free(self): boolean
    local core = self.core
    return self:usable() and self.active < (if core.greeted then core.peer_streams else 100 end)
  end

  --- Returns when the server's last frame was read, or when the client was created, on the clock of
  --- [`Clock.monotonic_ns`].
  function heard_ns(self): integer
    return self.core.heard_ns
  end

  function __close(self)
    self:close()
  end
end

--- Returns a client over an open connection. `reader` carries what the server sends and `writer` carries what is sent
--- to the server (pass a [`Net.Conn`] for both). The client sends the preface and its SETTINGS at once and starts the
--- reader and writer tasks without waiting for the server. It owns both `reader` and `writer` and closes them when it
--- ends. Raises outside a task of [`Poll.run`] or when an option is out of range.
function H2.client(reader: Stream.Reader, writer: Stream.Writer, opts?: H2.ClientOptions): H2.Client
  if not Poll.in_task() then error("h2: a client runs in a task of Poll.run", 2) end
  local o = opts or {}
  local window = o.window or DEFAULT_WINDOW
  if window < 1 or window > MOST_WINDOW then error("h2: window must be 1 to 2^31-1", 2) end
  local max_list = o.max_header_list_bytes or DEFAULT_LIST_BYTES
  if max_list < 1 then error("h2: max_header_list_bytes must be positive", 2) end
  local c: Connection = {
    reader = reader, writer = writer, core = h2_connection.new(false, max_list, CONNECTION_WINDOW, window),
    frames = H2.frames(reader, READ_FRAME_SIZE), active = 0, next_id = 1, loaded = {}, pongs = Poll.notifier(), answered = {}, pings_sent = 0, goaway = false,
    finishing = false, reader_task = nil, writer_task = nil,
  }
  local settings = string.pack(">I2I4I2I4I2I4I2I4", SETTINGS_ENABLE_PUSH, 0, SETTINGS_INITIAL_WINDOW_SIZE, window,
    SETTINGS_MAX_HEADER_LIST_SIZE, max_list, SETTINGS_MAX_FRAME_SIZE, READ_FRAME_SIZE)
  enqueue(c.core, H2.PREFACE .. frame_bytes(H2.SETTINGS, 0, 0, settings))
  enqueue(c.core, frame_bytes(H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", CONNECTION_WINDOW - START_WINDOW)))
  start(c)
  return c
end

return H2
