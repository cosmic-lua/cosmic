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
---         local chunk = assert(response:read())
---         if chunk == false then break end
---         io.write(chunk)
---       end
---     end)
---
--- A client runs in tasks of [`Poll.run`]: [`H2.client`] starts one task
--- that reads the connection and one that writes it, and each request
--- with a body starts one that sends the body. Many requests share the
--- connection at once, each in its caller's task, and a response whose
--- body streams for hours holds up no other: a body is read as the
--- caller pulls it, and the window the server may send in is given back
--- as it is read, so an unread body stops that stream alone. The run
--- does not end while a client is open: close it.
---
--- A request fails with a [`Failure`] whose `code`, where the peer or
--- this client ended the stream or the connection, is the HTTP/2 error
--- code ([`H2.REFUSED_STREAM`], [`H2.CANCEL`], ...): a request the server
--- refused (RST_STREAM with REFUSED_STREAM, or a GOAWAY that leaves it
--- out) was never processed and can be sent again on a new connection.
--- A failure of the connection fails every stream on it, and every
--- request after.
---
--- Server push is turned off. Trailers are read and kept in
--- [`ResponseReader.trailers`]. [`H2.frames`] and [`H2.frame`] are the frame
--- codec beneath, for a peer of a test or a tool.
--- @public

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Hpack = require("cosmic.http.hpack")
local h2_rules = require("cosmic.http.h2_rules")
local Meter = require("cosmic.http.meter")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")

local record H2
  --- One frame: its type, flags, stream and payload as sent, padding
  --- and all.
  record Frame
    --- The frame's type: [`H2.DATA`], [`H2.HEADERS`], ...
    type: integer
    --- Its flags: [`H2.END_STREAM`], [`H2.ACK`], ...
    flags: integer
    --- Its stream, 0 for the connection.
    stream: integer
    --- Its payload.
    payload: string
  end

  --- The frames of a Reader, one at a time: what [`H2.frames`] returns.
  interface Frames
    --- The next frame, `false` where the Reader ended between frames,
    --- or nil and a [`Failure`]: the Reader's own, one with `code`
    --- [`H2.FRAME_SIZE_ERROR`] for a frame past the most, or one for a
    --- Reader that ended inside a frame. A Reader's failure of kind
    --- "timeout" or "cancelled" leaves the frames usable: what was read
    --- of a frame is kept.
    next: function(self: Frames): (H2.Frame | false) | (nil, Failure)
    --- Sets the largest payload a frame may have.
    set_max: function(self: Frames, max_size: integer)
  end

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
    --- The body: bytes, or a Reader the client reads and then closes,
    --- sent as the server's window allows, in a task of its own, while
    --- the response is waited for. A string body gets a content-length
    --- unless `headers` gives one. A body waits on the server's window
    --- and on the Reader as long as the stream is open: until
    --- `timeout_ns` before the response, and after it until the
    --- response or the client is closed, which cancel the read under
    --- way and close the Reader.
    body?: string | Stream.Reader
    --- The longest the request waits for the response's headers, in
    --- nanoseconds, from its call: for room to open a stream too. Nil
    --- for no limit. A request past it is reset and fails with kind
    --- "timeout".
    timeout_ns?: integer
    --- The least bytes a second the request moves, of both bodies, over
    --- `low_speed_ns` straight, while the client waits for the server:
    --- for the response's headers, or in a `read` of its body. One that
    --- moves less is reset and fails with kind "timeout", whatever
    --- other frames the server sends. Time the caller takes to read, or
    --- a Reader `body` to give a chunk, does not count, and nor does
    --- the wait for room to open a stream, which `timeout_ns` bounds. No
    --- such limit where either is nil or 0. A body that waits behind
    --- another stream's on the connection does not move.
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
  record Exchange
    --- The stream's identifier.
    id: integer
    --- Woken when the stream gets headers, data, its end or a failure.
    notifier: Poll.Notifier
    --- What the request's body may still send before the server gives more.
    mut send_window: integer
    --- What the server may still send before it is given more.
    mut receive_window: integer
    --- What was read of the body and not yet given back.
    mut unacked: integer
    --- The body that arrived and was not yet read, from `first` to `last`.
    mut chunks: mut {integer: string}
    --- See `chunks`.
    mut first: integer
    --- See `chunks`.
    mut last: integer
    --- DATA pieces under SMALL_CHUNK bytes that came after `last`, joined
    --- into one chunk once they hold SMALL_CHUNK bytes or are read, so
    --- that a window's worth of tiny frames is neither as many chunks nor
    --- a join per frame.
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
    --- This side ended: the request's END_STREAM went out.
    mut sent_end: boolean
    --- The PING that asks whether the server read the request's body,
    --- where a whole 2xx came before its end went out.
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
  --- An error code: the stream is no longer wanted.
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

H2.PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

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

local SETTINGS_HEADER_TABLE_SIZE <const> = h2_rules.HEADER_TABLE_SIZE
local SETTINGS_ENABLE_PUSH <const> = h2_rules.ENABLE_PUSH
local SETTINGS_MAX_CONCURRENT_STREAMS <const> = h2_rules.MAX_CONCURRENT_STREAMS
local SETTINGS_INITIAL_WINDOW_SIZE <const> = h2_rules.INITIAL_WINDOW_SIZE
local SETTINGS_MAX_FRAME_SIZE <const> = h2_rules.MAX_FRAME_SIZE
local SETTINGS_MAX_HEADER_LIST_SIZE <const> = h2_rules.MAX_HEADER_LIST_SIZE

local START_WINDOW <const> = h2_rules.START_WINDOW
local START_FRAME_SIZE <const> = h2_rules.START_FRAME_SIZE
--- The largest frame this client takes (SETTINGS_MAX_FRAME_SIZE): a
--- server sends a body in fewer frames, so with less work per byte, and
--- a bulk read runs about twice as fast as at the 16 KiB every peer
--- starts with.
local READ_FRAME_SIZE <const> = 256 * 1024
local MOST_FRAME_SIZE <const> = h2_rules.MOST_FRAME_SIZE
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
--- How many bytes may wait to be written before a body's sender waits
--- for them to go: the window alone could let a body queue a gigabyte.
local QUEUED_MOST <const> = 256 * 1024
--- The least and the most one write sends of a queue that holds some of
--- a body: less while the server takes it slowly, since what a write
--- sends counts for [`Request.low_speed_bytes`] once all of it went, and
--- more once it does not, since small writes make a fast upload slower.
local PIECE <const> = 16 * 1024
local MOST_PIECE <const> = 64 * 1024
--- A write that takes this long is a slow one.
local SLOW_WRITE_NS <const> = Clock.ms(10)
--- How many before the reader task stops reading until they go: what it
--- answers (PING and SETTINGS ACKs, WINDOW_UPDATE, RST_STREAM) would
--- otherwise pile up without end from a server that sends and does not
--- read (CVE-2019-9512, CVE-2019-9515). Above QUEUED_MOST, so a body
--- queued to its most does not stop the reader.
local REPLIES_MOST <const> = 2 * QUEUED_MOST
--- How long [`Connection.close`] waits for what was queued to be written.
local CLOSE_WAIT_NS <const> = Clock.seconds(1)

local function frame_bytes(kind: integer, flags: integer, stream: integer, payload: string): string
  return string.pack(">I3BBI4", #payload, kind, flags, stream) .. payload
end

--- The bytes of `frame`.
function H2.frame(frame: H2.Frame): string
  return frame_bytes(frame.type, frame.flags, frame.stream & MOST_STREAM, frame.payload)
end

local class FrameReader is H2.Frames
  reader: Stream.Reader
  --- The bytes from `at` on are not yet read as frames.
  mut buffer: string
  mut at: integer
  --- What came after `buffer`, not yet joined onto it: joined once enough
  --- is held for a frame's head and again for its payload, so a server
  --- that sends a byte at a time costs two joins per frame, not one per
  --- byte.
  mut pending: mut {string}
  mut pending_bytes: integer
  mut max: integer

  --- Joins what is pending onto what is left of `buffer`.
  function join(self)
    if #self.pending == 0 then return end
    self.buffer = self.buffer:sub(self.at) .. table.concat(self.pending)
    self.at = 1
    self.pending, self.pending_bytes = {}, 0
  end

  function next(self): (H2.Frame | false) | (nil, Failure)
    local need = HEAD_BYTES
    local length = -1
    while true do
      local held = #self.buffer - self.at + 1 + self.pending_bytes
      if length < 0 and held >= HEAD_BYTES then
        self:join()
        length = string.unpack(">I3", self.buffer, self.at)
        if length > self.max then
          return nil, Failure.coded("h2: a frame of " .. String.counted(length, "byte") .. " is past the most, " .. tostring(self.max),
            H2.FRAME_SIZE_ERROR)
        end
        need = HEAD_BYTES + length
      end
      if held >= need and length >= 0 then
        self:join()
        local at = self.at
        local kind, flags, stream = string.unpack(">BBI4", self.buffer, at + 3)
        local payload = self.buffer:sub(at + HEAD_BYTES, at + HEAD_BYTES + length - 1)
        self.at = at + need
        return { type = kind, flags = flags, stream = stream & MOST_STREAM, payload = payload }
      end
      local chunk, why = self.reader:read()
      if chunk == nil then return nil, why end
      if chunk == false then
        if held == 0 then return false end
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

--- The frames `reader` gives, each with a payload of at most `max_size`
--- bytes (16384 when nil, the size every peer starts with).
function H2.frames(reader: Stream.Reader, max_size?: integer): H2.Frames
  local f: FrameReader = { reader = reader, buffer = "", at = 1, pending = {}, pending_bytes = 0, max = max_size or START_FRAME_SIZE }
  return f
end

local function goaway_bytes(last: integer, code: integer, debug: string): string
  return frame_bytes(H2.GOAWAY, 0, 0, string.pack(">I4I4", last, code) .. debug)
end

--- The client's steps, defined after the classes whose methods call them.
local record Steps end

local class Connection
  --- Internal: what the server sends. No caller reads or writes this or
  --- any field below.
  reader: Stream.Reader
  --- Internal: what the server is sent.
  writer: Stream.Writer
  --- Internal: each stream's receive window, as given.
  window: integer
  --- Internal: the HPACK state of what the client sends.
  encoder: Hpack.Encoder
  --- Internal: the HPACK state of what the server sends.
  decoder: Hpack.Decoder
  --- Internal: the open streams by identifier.
  streams: mut {integer: H2.Exchange}
  --- Internal: how many streams are open.
  mut active: integer
  --- Internal: the identifier the next stream takes.
  mut next_id: integer
  --- Internal: the server's SETTINGS_INITIAL_WINDOW_SIZE.
  mut peer_window: integer
  --- Internal: the server's SETTINGS_MAX_FRAME_SIZE.
  mut peer_frame_size: integer
  --- Internal: the server's SETTINGS_MAX_CONCURRENT_STREAMS.
  mut peer_streams: integer
  --- Internal: what the client may still send on the connection.
  mut send_window: integer
  --- Internal: what the server may still send on the connection.
  mut receive_window: integer
  --- Internal: what arrived on the connection and was not yet given back.
  mut unacked: integer
  --- Internal: frames to write, which the writer task joins.
  mut queue: mut {string}
  --- Internal: the size of `queue`.
  mut queued: integer
  --- Internal: the pieces of bodies in `queue`, in order.
  mut loaded: mut {H2.Load}
  --- Internal: wakes the writer task.
  wake_writer: Poll.Notifier
  --- Internal: woken when a window grows, the queue drains, a stream
  --- ends or the connection fails: whatever a body's sender or a new
  --- request waits for.
  room: Poll.Notifier
  --- Internal: woken by each PING ACK.
  pongs: Poll.Notifier
  --- Internal: the payload of each PING waited on, true once echoed.
  mut answered: mut {string: boolean}
  --- Internal: how many PINGs `ping` sent, its next payload.
  mut pings_sent: integer
  --- Internal: why the connection ended.
  mut failed?: Failure
  --- Internal: whether the server sent GOAWAY.
  mut goaway: boolean
  --- Internal: whether the writer task is to finish.
  mut finishing: boolean
  --- Internal: the task that reads the connection.
  mut reader_task?: Poll.Task
  --- Internal: the task that writes the connection.
  mut writer_task?: Poll.Task
  --- Internal: the largest header list a response may have.
  max_list: integer
  --- Internal: the stream of the header block being read, 0 for none.
  mut block_stream: integer
  --- Internal: the parts of the header block so far.
  mut block_parts: mut {string}
  --- Internal: their size.
  mut block_size: integer
  --- Internal: whether the block's HEADERS ended the stream.
  mut block_ends: boolean

  --- Sends `request` on a new stream and waits for the response's
  --- headers: an informational (1xx) response is skipped. Nil and a
  --- [`Failure`] where the request cannot be sent, the stream or the
  --- connection ended first, or `timeout_ns` passed (kind "timeout").
  --- A cancelled task's request is reset and fails "cancelled".
  function request(self, request: H2.Request): (ResponseReader) | (nil, Failure)
    return Steps.send_request(self, request)
  end

  --- Sends a PING and waits for its answer, at most `timeout_ns`
  --- (no limit when nil): true, or nil and a [`Failure`].
  function ping(self, timeout_ns?: integer): (true) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    self.pings_sent = self.pings_sent + 1
    local payload = string.pack(">I8", self.pings_sent)
    self.answered[payload] = false
    Steps.enqueue(self, frame_bytes(H2.PING, 0, 0, payload))
    local deadline = if timeout_ns ~= nil then Clock.monotonic_ns() + timeout_ns else nil end
    while self.answered[payload] ~= true do
      local gone = self.failed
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
    if self.failed == nil then Steps.enqueue(self, goaway_bytes(0, H2.NO_ERROR, "")) end
    Steps.fail_connection(self, Failure.new("h2: the client is closed"))
    -- Joined though the connection had failed: a writer still in a write
    -- to a stalled transport is cancelled here, not left to the run.
    local writer = self.writer_task
    if writer ~= nil and Poll.in_task() then
      local done, _ = writer:join(CLOSE_WAIT_NS)
      if not done then writer:cancel() end
    end
  end

  --- Why the connection ended, nil while it is open.
  function failure(self): Failure?
    return self.failed
  end

  --- Whether a new request can be sent: the connection is open and the
  --- server has sent no GOAWAY.
  function usable(self): boolean
    return self.failed == nil and not self.goaway
  end

  function __close(self)
    self:close()
  end
end

--- Moves `x.small` into one chunk after `x.last`.
local function settle_small(x: H2.Exchange)
  if #x.small == 0 then return end
  x.last = x.last + 1
  x.chunks[x.last] = table.concat(x.small)
  x.small, x.small_bytes = {}, 0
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
  --- has its values joined with ", " ("; " for cookie).
  headers: {string: string}
  --- The stream's identifier on the connection.
  stream: integer
  --- Never present: [`Stream.skip`] reads and discards a body.
  skip?: function(ResponseReader, n: integer): (true) | (nil, Failure)

  --- The next chunk of the body, as [`Stream.Reader`] reads it,
  --- waiting for the server to send it; `false` at the body's end. The
  --- end of a 2xx waits for the server to have read the request's body
  --- too (its answer to a PING sent after it), unless
  --- the server resets the stream with NO_ERROR, which asks for no more
  --- of it; a server that takes no more and does not say so holds the
  --- read as long as [`Request.low_speed_bytes`] allows. A
  --- cancelled wait leaves the response usable; one that fails by
  --- [`Request.low_speed_bytes`] ends it.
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
        Steps.give_back(self.client, x, #chunk)
        return chunk
      end
      if x.ended and x.status // 100 ~= 2 then return false end
      local failure = x.failure
      if failure ~= nil then return nil, failure end
      if x.ended and x.released then return false end
      local ok, why = Steps.await(self.client, x)
      if not ok then return nil, why end
    end
  end

  --- Why the request's body could not be read to its end, nil where it
  --- was, or while it goes.
  function unsent(self): Failure?
    return self.exchange.unsent
  end

  --- Releases the body: a stream the server has not ended is reset
  --- with CANCEL.
  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    local x = self.exchange
    if not x.released then
      Steps.reset(self.client, x, H2.CANCEL, Failure.coded("h2: the response is closed", H2.CANCEL))
    end
    x.chunks, x.first, x.last = {}, 1, 0
    x.small, x.small_bytes = {}, 0
    return true
  end

  --- The trailer fields, as `headers` holds them, once `read` has
  --- returned `false`; empty before then and where the server sent none.
  function trailers(self): {string: string}
    local x = self.exchange
    if x.ended and x.first > x.last and #x.small == 0 then return x.trailers end
    return {}
  end

  function __close(self)
    local _, _ = self:close()
  end
end

function Steps.enqueue(c: Connection, bytes: string)
  local queue = c.queue
  queue[#queue + 1] = bytes
  c.queued = c.queued + #bytes
  c.wake_writer:notify_one()
end

--- Takes `x` off the connection's open streams, once. A connection the
--- server sent GOAWAY on ends with its last stream.
local function release(c: Connection, x: H2.Exchange)
  if x.released then return end
  x.released = true
  c.streams[x.id] = nil
  c.active = c.active - 1
  local sender = x.sender
  if sender ~= nil and not x.sent_end then sender:cancel() end
  x.notifier:notify_all()
  c.room:notify_all()
  if c.goaway and c.active == 0 and c.failed == nil then
    Steps.fail_connection(c, Failure.coded("h2: the server ended the connection with GOAWAY", H2.NO_ERROR))
  end
end

--- Ends `x` with `why`, unless the server had already sent all of it,
--- whose body is still read. A 2xx fails all the same: it says that the
--- server took the request's body, which it had not read whole.
local function fail_exchange(c: Connection, x: H2.Exchange, why: Failure)
  if x.released then return end
  if x.failure == nil and not (x.ended and x.status // 100 ~= 2) then x.failure = why end
  release(c, x)
end

function Steps.fail_connection(c: Connection, why: Failure)
  if c.failed == nil then c.failed = why end
  c.finishing = true
  for _, x in pairs(c.streams) do
    fail_exchange(c, x, why)
  end
  c.room:notify_all()
  c.pongs:notify_all()
  c.wake_writer:notify_all()
  local reader = c.reader_task
  if reader ~= nil then reader:cancel() end
end

--- Sends GOAWAY with `code` and ends the connection.
local function connection_error(c: Connection, code: integer, message: string)
  if c.failed == nil then Steps.enqueue(c, goaway_bytes(0, code, message)) end
  Steps.fail_connection(c, Failure.coded("h2: " .. message .. " (" .. error_name(code) .. ")", code))
end

function Steps.reset(c: Connection, x: H2.Exchange, code: integer, why: Failure)
  if x.released then return end
  if c.failed == nil then
    Steps.enqueue(c, frame_bytes(H2.RST_STREAM, 0, x.id, string.pack(">I4", code)))
  end
  fail_exchange(c, x, why)
end

--- Resets `x` for what the server sent on it.
local function stream_error(c: Connection, x: H2.Exchange, code: integer, message: string)
  Steps.reset(c, x, code, Failure.coded(("h2: stream %d: %s (%s)"):format(x.id, message, error_name(code)), code))
end

--- Waits until something happens on `x`, or `deadline`, or it is time to
--- measure the stream again: a caller looks at `x` and waits once more. A
--- stream too slow for its request is reset, and stays failed.
function Steps.await(c: Connection, x: H2.Exchange, deadline?: integer): (true) | (nil, Failure)
  local meter = x.meter
  local now = Clock.monotonic_ns()
  meter:enter(now)
  local held, late = meter:holds(now)
  if not held then
    if x.failure == nil then x.failure = late end
    Steps.reset(c, x, H2.CANCEL, late)
    return nil, late
  end
  local rest, patience = Clock.left(deadline), meter:patience(now)
  local measured = patience ~= nil and (rest == nil or patience < rest)
  local ok, why = x.notifier:wait(if measured then patience else rest end)
  meter:leave()
  if ok or (measured and why.kind == "timeout") then return true end
  return nil, why
end

function Steps.give_back(c: Connection, x: H2.Exchange, n: integer)
  if x.released or x.ended then return end
  x.unacked = x.unacked + n
  -- At least 1: a window of 1 halves to 0, and a WINDOW_UPDATE of 0 is a
  -- PROTOCOL_ERROR to the peer.
  if x.unacked > 0 and x.unacked >= math.max(c.window // 2, 1) then
    Steps.enqueue(c, frame_bytes(H2.WINDOW_UPDATE, 0, x.id, string.pack(">I4", x.unacked)))
    x.receive_window = x.receive_window + x.unacked
    x.unacked = 0
  end
end

--- A connection error: its code and words.
local record Fault
  code: integer
  words: string
end

local function fault(code: integer, words: string): Fault
  return { code = code, words = words }
end

local CONNECTION_FIELDS <const> = h2_rules.CONNECTION_FIELDS

--- The fields of a response's header list from `from` on, as
--- [`h2_rules.field_map`] reads them.
local function field_map(fields: {Hpack.Field}, from: integer): ({string: string}) | (nil, string)
  return h2_rules.field_map(fields, from, "a response", "a pseudo-header follows a field, or is not :status")
end

--- The server's side of `x` is over: its body is all there.
local function remote_end(c: Connection, x: H2.Exchange)
  local length = x.content_length
  if length ~= nil and x.received ~= length then
    stream_error(c, x, H2.PROTOCOL_ERROR, "the body is " .. String.counted(x.received, "byte") .. ", not its content-length, " .. tostring(length))
    return
  end
  x.ended = true
  x.notifier:notify_all()
  if x.sent_end then release(c, x) end
end

local function on_headers(c: Connection, x: H2.Exchange, fields: {Hpack.Field}, end_stream: boolean)
  if x.ended then
    stream_error(c, x, H2.STREAM_CLOSED, "HEADERS after the stream ended")
    return
  end
  if not x.got_headers then
    local first = fields[1]
    if first == nil or first.name ~= ":status" then
      stream_error(c, x, H2.PROTOCOL_ERROR, "a response does not start with :status")
      return
    end
    local status = first.value:match("^[1-5]%d%d$") and math.tointeger(tonumber(first.value))
    if status == nil or status == 101 then
      stream_error(c, x, H2.PROTOCOL_ERROR, "a response's :status is " .. shown(first.value))
      return
    end
    local map, why = field_map(fields, 2)
    if map == nil then
      stream_error(c, x, H2.PROTOCOL_ERROR, why)
      return
    end
    if status < 200 then
      if end_stream then
        stream_error(c, x, H2.PROTOCOL_ERROR, "an informational response ends the stream")
        return
      end
      -- Their sum is held to max_list as each one is: a server could
      -- otherwise send them without end.
      for _, field in ipairs(fields) do
        x.informational = x.informational + #field.name + #field.value + 32
      end
      if x.informational > c.max_list then
        stream_error(c, x, H2.PROTOCOL_ERROR,
          "informational responses past " .. String.counted(c.max_list, "byte"))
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
        stream_error(c, x, H2.PROTOCOL_ERROR, "a content-length is " .. shown(length))
        return
      end
      x.content_length = n
    end
  else
    if not end_stream then
      stream_error(c, x, H2.PROTOCOL_ERROR, "trailers that do not end the stream")
      return
    end
    local map, why = field_map(fields, 1)
    if map == nil then
      stream_error(c, x, H2.PROTOCOL_ERROR, why)
      return
    end
    x.trailers = map
  end
  x.notifier:notify_all()
  if end_stream then remote_end(c, x) end
end

--- Decodes the header block now whole and hands it to its stream: nil,
--- or the connection error it makes.
local function end_block(c: Connection): Fault?
  local id, ends = c.block_stream, c.block_ends
  local block = table.concat(c.block_parts)
  c.block_stream, c.block_parts, c.block_size = 0, {}, 0
  local fields, why = c.decoder:decode(block)
  if fields == nil and why.code == Hpack.MALFORMED then
    return fault(H2.COMPRESSION_ERROR, why.message)
  end
  local x = c.streams[id]
  if x == nil then return nil end
  if fields == nil then
    stream_error(c, x, H2.PROTOCOL_ERROR, why.message)
    return nil
  end
  on_headers(c, x, fields, ends)
  return nil
end

--- Whether `id` names a stream this client has opened.
local function opened(c: Connection, id: integer): boolean
  return id % 2 == 1 and id < c.next_id
end

local function on_data(c: Connection, f: H2.Frame): Fault?
  if f.stream == 0 then return fault(H2.PROTOCOL_ERROR, "DATA on stream 0") end
  if not opened(c, f.stream) then return fault(H2.PROTOCOL_ERROR, "DATA on an idle stream") end
  local length = #f.payload
  if length > c.receive_window then
    return fault(H2.FLOW_CONTROL_ERROR, "DATA past the connection's window")
  end
  c.receive_window = c.receive_window - length
  -- Given back as it arrives: each stream's own window bounds what is held.
  c.unacked = c.unacked + length
  if c.unacked >= CONNECTION_WINDOW // 2 then
    Steps.enqueue(c, frame_bytes(H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", c.unacked)))
    c.receive_window = c.receive_window + c.unacked
    c.unacked = 0
  end
  local data = f.payload
  if f.flags & H2.PADDED ~= 0 then
    local pad = f.payload:byte(1)
    if pad == nil or pad >= length then
      return fault(H2.PROTOCOL_ERROR, "DATA's padding is past its payload")
    end
    data = f.payload:sub(2, length - pad)
  end
  local x = c.streams[f.stream]
  if x == nil then return nil end
  if x.ended then
    stream_error(c, x, H2.STREAM_CLOSED, "DATA after the stream ended")
    return nil
  end
  if not x.got_headers then
    stream_error(c, x, H2.PROTOCOL_ERROR, "DATA before the response's headers")
    return nil
  end
  if length > x.receive_window then
    stream_error(c, x, H2.FLOW_CONTROL_ERROR, "DATA past the stream's window")
    return nil
  end
  x.receive_window = x.receive_window - length
  x.received = x.received + #data
  x.meter.moved = x.meter.moved + #data
  local limit = x.content_length
  if limit ~= nil and x.received > limit then
    stream_error(c, x, H2.PROTOCOL_ERROR, ("the body is longer than its content-length, %d"):format(limit))
    return nil
  end
  if #data > 0 and (x.method == "HEAD" or x.status == 204 or x.status == 304) then
    stream_error(c, x, H2.PROTOCOL_ERROR, "a body on a response that has none, to " .. x.method .. " with status " .. tostring(x.status))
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
  Steps.give_back(c, x, length - #data)
  x.notifier:notify_all()
  if f.flags & H2.END_STREAM ~= 0 then remote_end(c, x) end
  return nil
end

local function on_settings(c: Connection, f: H2.Frame): Fault?
  if f.stream ~= 0 then return fault(H2.PROTOCOL_ERROR, "SETTINGS on a stream") end
  if f.flags & H2.ACK ~= 0 then
    if #f.payload ~= 0 then return fault(H2.FRAME_SIZE_ERROR, "a SETTINGS ACK with a payload") end
    -- TODO: end the connection with SETTINGS_TIMEOUT when the server does
    -- not ACK the client's SETTINGS in time (RFC 9113 6.5.3); a server
    -- that never does is now found only by the PING a quiet read sends,
    -- where the connection has a read limit.
    return nil
  end
  if #f.payload % 6 ~= 0 then
    return fault(H2.FRAME_SIZE_ERROR, "SETTINGS of a length not a multiple of 6")
  end
  -- TODO: keep SETTINGS_MAX_HEADER_LIST_SIZE and refuse a request whose
  -- header list passes it, as Go's transport does, rather than send it
  -- for the server to refuse.
  for at = 1, #f.payload, 6 do
    local id, value = string.unpack(">I2I4", f.payload, at)
    if id == SETTINGS_HEADER_TABLE_SIZE then
      c.encoder:limit(value)
    elseif id == SETTINGS_ENABLE_PUSH then
      if value > 1 then
        return fault(H2.PROTOCOL_ERROR, "SETTINGS_ENABLE_PUSH is " .. tostring(value))
      end
    elseif id == SETTINGS_MAX_CONCURRENT_STREAMS then
      c.peer_streams = value
    elseif id == SETTINGS_INITIAL_WINDOW_SIZE then
      if value > MOST_WINDOW then
        return fault(H2.FLOW_CONTROL_ERROR, "SETTINGS_INITIAL_WINDOW_SIZE is past 2^31-1")
      end
      local delta = value - c.peer_window
      c.peer_window = value
      for _, x in pairs(c.streams) do
        x.send_window = x.send_window + delta
        if x.send_window > MOST_WINDOW then
          return fault(H2.FLOW_CONTROL_ERROR, "a stream's window is past 2^31-1")
        end
      end
    elseif id == SETTINGS_MAX_FRAME_SIZE then
      if value < START_FRAME_SIZE or value > MOST_FRAME_SIZE then
        return fault(H2.PROTOCOL_ERROR, "SETTINGS_MAX_FRAME_SIZE is " .. tostring(value))
      end
      c.peer_frame_size = value
    end
  end
  Steps.enqueue(c, frame_bytes(H2.SETTINGS, H2.ACK, 0, ""))
  c.room:notify_all()
  return nil
end

local function on_goaway(c: Connection, f: H2.Frame): Fault?
  if f.stream ~= 0 then return fault(H2.PROTOCOL_ERROR, "GOAWAY on a stream") end
  if #f.payload < 8 then return fault(H2.FRAME_SIZE_ERROR, "a GOAWAY shorter than 8 bytes") end
  local last, code = string.unpack(">I4I4", f.payload)
  last = last & MOST_STREAM
  local debug = f.payload:sub(9)
  c.goaway = true
  local words = "h2: the server sent GOAWAY (" .. error_name(code) .. ")"
  if debug ~= "" then words = words .. ": " .. shown(debug) end
  local refused = Failure.coded(words .. "; the stream was not processed", H2.REFUSED_STREAM)
  for id, x in pairs(c.streams) do
    if id > last then fail_exchange(c, x, refused) end
  end
  if c.active == 0 and c.failed == nil then Steps.fail_connection(c, Failure.coded(words, code)) end
  return nil
end

local function on_window_update(c: Connection, f: H2.Frame): Fault?
  if #f.payload ~= 4 then return fault(H2.FRAME_SIZE_ERROR, "a WINDOW_UPDATE not 4 bytes long") end
  local increment = string.unpack(">I4", f.payload) & MOST_WINDOW
  if f.stream == 0 then
    if increment == 0 then return fault(H2.PROTOCOL_ERROR, "a WINDOW_UPDATE of 0") end
    c.send_window = c.send_window + increment
    if c.send_window > MOST_WINDOW then
      return fault(H2.FLOW_CONTROL_ERROR, "the connection's window is past 2^31-1")
    end
  else
    if not opened(c, f.stream) then
      return fault(H2.PROTOCOL_ERROR, "WINDOW_UPDATE on an idle stream")
    end
    local x = c.streams[f.stream]
    if x == nil then return nil end
    if increment == 0 then
      stream_error(c, x, H2.PROTOCOL_ERROR, "a WINDOW_UPDATE of 0")
      return nil
    end
    x.send_window = x.send_window + increment
    if x.send_window > MOST_WINDOW then
      stream_error(c, x, H2.FLOW_CONTROL_ERROR, "the stream's window is past 2^31-1")
      return nil
    end
  end
  c.room:notify_all()
  return nil
end

local function on_rst_stream(c: Connection, f: H2.Frame): Fault?
  if #f.payload ~= 4 then return fault(H2.FRAME_SIZE_ERROR, "a RST_STREAM not 4 bytes long") end
  if f.stream == 0 or not opened(c, f.stream) then
    return fault(H2.PROTOCOL_ERROR, "RST_STREAM on an idle stream")
  end
  local x = c.streams[f.stream]
  if x == nil then return nil end
  local code = string.unpack(">I4", f.payload)
  -- After the whole response it asks only that the request's body stop
  -- (RFC 9113 8.1).
  if code == H2.NO_ERROR and x.ended then
    release(c, x)
    return nil
  end
  fail_exchange(c, x, Failure.coded(("h2: the server reset stream %d (%s)"):format(x.id, error_name(code)), code))
  return nil
end

local function on_ping(c: Connection, f: H2.Frame): Fault?
  if f.stream ~= 0 then return fault(H2.PROTOCOL_ERROR, "PING on a stream") end
  if #f.payload ~= 8 then return fault(H2.FRAME_SIZE_ERROR, "a PING not 8 bytes long") end
  if f.flags & H2.ACK ~= 0 then
    if c.answered[f.payload] == false then
      c.answered[f.payload] = true
      c.pongs:notify_all()
    end
    for _, x in pairs(c.streams) do
      if x.asked == f.payload then
        release(c, x)
        break
      end
    end
  else
    Steps.enqueue(c, frame_bytes(H2.PING, H2.ACK, 0, f.payload))
  end
  return nil
end

--- The fault of a header block past its bound, nil within it. A block
--- this large decodes to more than the list allows, or is a peer making
--- the client hold it: either way it is not read.
local function block_over(c: Connection): Fault?
  local most = 2 * c.max_list + START_FRAME_SIZE
  if c.block_size > most then
    return fault(H2.ENHANCE_YOUR_CALM, "a header block is past " .. String.counted(most, "byte"))
  end
  return nil
end

local function on_headers_frame(c: Connection, f: H2.Frame): Fault?
  if f.stream == 0 then return fault(H2.PROTOCOL_ERROR, "HEADERS on stream 0") end
  if not opened(c, f.stream) then
    return fault(H2.PROTOCOL_ERROR, "HEADERS on a stream the client did not open")
  end
  local payload = f.payload
  local from, pad = 1, 0
  if f.flags & H2.PADDED ~= 0 then
    if #payload < 1 then return fault(H2.FRAME_SIZE_ERROR, "a padded HEADERS with no payload") end
    pad = payload:byte(1)!
    from = 2
  end
  if f.flags & H2.PRIORITY_FLAG ~= 0 then from = from + 5 end
  if from - 1 + pad > #payload then
    return fault(H2.PROTOCOL_ERROR, "HEADERS's padding is past its payload")
  end
  c.block_stream = f.stream
  c.block_parts = { payload:sub(from, #payload - pad) }
  c.block_size = HEAD_BYTES + #payload
  c.block_ends = f.flags & H2.END_STREAM ~= 0
  -- One HEADERS frame may be as large as READ_FRAME_SIZE, past what a
  -- small header list allows.
  local over = block_over(c)
  if over ~= nil then return over end
  if f.flags & H2.END_HEADERS ~= 0 then return end_block(c) end
  return nil
end

local function on_continuation(c: Connection, f: H2.Frame): Fault?
  if c.block_stream == 0 or f.stream ~= c.block_stream then
    return fault(H2.PROTOCOL_ERROR, "CONTINUATION outside a header block")
  end
  -- Each frame counts its head too, so a flood of empty CONTINUATIONs
  -- meets the limit as surely as a long block (CVE-2023-45288).
  c.block_size = c.block_size + HEAD_BYTES + #f.payload
  local over = block_over(c)
  if over ~= nil then return over end
  if #f.payload > 0 then
    local parts = c.block_parts
    parts[#parts + 1] = f.payload
  end
  if f.flags & H2.END_HEADERS ~= 0 then return end_block(c) end
  return nil
end

--- Acts on one frame: nil, or the connection error it makes.
local function on_frame(c: Connection, f: H2.Frame): Fault?
  local kind = f.type
  if c.block_stream ~= 0 and kind ~= H2.CONTINUATION then
    return fault(H2.PROTOCOL_ERROR, "a header block is cut by another frame")
  end
  if kind == H2.DATA then return on_data(c, f) end
  if kind == H2.HEADERS then return on_headers_frame(c, f) end
  if kind == H2.CONTINUATION then return on_continuation(c, f) end
  if kind == H2.SETTINGS then return on_settings(c, f) end
  if kind == H2.WINDOW_UPDATE then return on_window_update(c, f) end
  if kind == H2.PING then return on_ping(c, f) end
  if kind == H2.RST_STREAM then return on_rst_stream(c, f) end
  if kind == H2.GOAWAY then return on_goaway(c, f) end
  if kind == H2.PUSH_PROMISE then
    return fault(H2.PROTOCOL_ERROR, "PUSH_PROMISE with push turned off")
  end
  -- PRIORITY and types RFC 9113 does not name are ignored.
  return nil
end

--- The reader task: reads frames until the connection ends. A read that
--- times out (the Reader's own limit) sends a PING, and a second in a
--- row with nothing read ends the connection.
local function run_reader(c: Connection)
  local frames = H2.frames(c.reader, READ_FRAME_SIZE)
  local first, idle = true, false
  while c.failed == nil do
    -- The writer notifies `room` as each write ends; cancelled with the
    -- reader task when the connection ends.
    while c.queued >= REPLIES_MOST and c.failed == nil do
      local ok, _ = c.room:wait()
      if not ok then return end
    end
    if c.failed ~= nil then break end
    local f, why = frames:next()
    if f == nil then
      if c.failed ~= nil then break end
      if why.kind == "timeout" and not idle then
        idle = true
        Steps.enqueue(c, frame_bytes(H2.PING, 0, 0, "keepidle"))
      elseif why.kind == "timeout" then
        Steps.fail_connection(c, Failure.timeout("h2: the server sent nothing, not even a PING's echo, " ..
            "in two of the connection's timeouts"))
      elseif why.kind == "library" and why.code == H2.FRAME_SIZE_ERROR then
        connection_error(c, H2.FRAME_SIZE_ERROR, (why.message:gsub("^h2: ", "")))
      else
        Steps.fail_connection(c, why)
      end
    elseif f == false then
      -- One that had bytes left to read would have reset the connection.
      for _, x in pairs(c.streams) do
        if x.asked ~= nil then release(c, x) end
      end
      Steps.fail_connection(c, Failure.new("h2: the server closed the connection"))
    else
      idle = false
      if first and (f.type ~= H2.SETTINGS or f.flags & H2.ACK ~= 0) then
        connection_error(c, H2.PROTOCOL_ERROR, "the server's first frame is not its SETTINGS")
      else
        first = false
        local trouble = on_frame(c, f)
        if trouble ~= nil then connection_error(c, trouble.code, trouble.words) end
      end
    end
  end
end

--- Counts, to the meters of `loaded` from the one numbered `first`, what
--- the server took of a queue once its first `to` bytes are written,
--- and ends this side of a stream whose last bytes they hold; the first
--- one not whole yet.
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
      if x.ended and x.status // 100 == 2 then
        -- What the server has yet to read would be lost with the
        -- connection, which may close once the response has ended.
        c.pings_sent = c.pings_sent + 1
        local payload = string.pack(">I8", c.pings_sent)
        x.asked = payload
        Steps.enqueue(c, frame_bytes(H2.PING, 0, 0, payload))
      elseif x.ended then
        release(c, x)
      end
    end
    i = i + 1
  end
  return i
end

--- The writer task: writes what is queued, joined, each time it
--- wakes, until the connection is finished and the queue empty; then
--- closes the stream.
local function run_writer(c: Connection)
  local most = PIECE
  while true do
    if #c.queue == 0 then
      if c.finishing then break end
      local ok, _ = c.wake_writer:wait()
      if not ok then break end
    else
      local data, loaded = table.concat(c.queue), c.loaded
      c.queue, c.queued, c.loaded = {}, 0, {}
      local ok, why: (true)?, Failure? = true, nil
      local at, n = 1, 1
      while ok and at <= #data do
        local whole = #loaded == 0 or #data <= most
        local piece = if whole then data else data:sub(at, at + most - 1) end
        local began = Clock.monotonic_ns()
        ok, why = c.writer:write(piece)
        if #loaded > 0 and #piece >= PIECE then
          most = if Clock.monotonic_ns() - began < SLOW_WRITE_NS then MOST_PIECE else PIECE end
        end
        if ok then
          n = credit(c, loaded, n, at + #piece - 1)
        end
        at = at + #piece
      end
      c.room:notify_all()
      if not ok then
        Steps.fail_connection(c, why!)
        break
      end
    end
  end
  local _, _ = c.writer:close()
  local _, _ = c.reader:close()
end

--- The header list of `request`, or nil and why it cannot be sent.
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
    if not ok then return refuse(why!) end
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

--- Sends a body on `x` as the windows allow, ending the stream after
--- it: `text` where `source` is nil, else what `source` reads.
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
        -- One that failed as the stream's end cancelled it is no failure.
        if not x.released then
          x.unsent = why
          if x.failure == nil then x.failure = why end
          Steps.reset(c, x, H2.CANCEL, why)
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
          Steps.enqueue(c, frame_bytes(H2.DATA, H2.END_STREAM, x.id, ""))
          c.loaded[#c.loaded + 1] = { exchange = x, last = true, from = c.queued, bytes = 0, counted = 0 }
        end
        break
      end
    else
      local room = 0
      while true do
        if x.released or c.failed ~= nil then
          stop()
          return
        end
        room = math.min(c.send_window, x.send_window, c.peer_frame_size)
        if room > 0 and c.queued < QUEUED_MOST then break end
        local ok, why = c.room:wait()
        if not ok then
          x.sender = nil
          Steps.reset(c, x, H2.CANCEL, why)
          stop()
          return
        end
      end
      local n = math.min(#pending - at + 1, room)
      local piece = pending:sub(at, at + n - 1)
      at = at + n
      c.send_window = c.send_window - n
      x.send_window = x.send_window - n
      local last = at > #pending and drained
      Steps.enqueue(c, frame_bytes(H2.DATA, if last then H2.END_STREAM else 0 end, x.id, piece))
      x.meter:queue(n)
      c.loaded[#c.loaded + 1] = { exchange = x, last = last, from = c.queued - n, bytes = n, counted = 0 }
      if last then break end
    end
  end
  stop()
end

function Steps.send_request(c: Connection, request: H2.Request): (ResponseReader) | (nil, Failure)
  local fields, why = request_fields(request)
  if fields == nil then return nil, why end
  local deadline = if request.timeout_ns ~= nil then Clock.monotonic_ns() + request.timeout_ns else nil end
  while true do
    -- Before the connection's failure: a request after GOAWAY was not
    -- sent, and can go on a new connection.
    if c.goaway then
      return nil, Failure.coded("h2: the server sent GOAWAY; the request was not sent", H2.REFUSED_STREAM)
    end
    local failed = c.failed
    if failed ~= nil then return nil, failed end
    if c.active < c.peer_streams then break end
    local ok, waited = c.room:wait(Clock.left(deadline))
    if not ok then return nil, waited end
  end
  if c.next_id > MOST_STREAM then
    return nil, Failure.coded("h2: the connection has used every stream identifier", H2.REFUSED_STREAM)
  end
  local id = c.next_id
  c.next_id = id + 2
  local body = request.body
  local no_body = body == nil or body == ""
  local block = c.encoder:encode(fields)
  local size = c.peer_frame_size
  local first_end = if #block <= size then H2.END_HEADERS else 0 end
  Steps.enqueue(c, frame_bytes(H2.HEADERS, first_end | (if no_body then H2.END_STREAM else 0 end), id,
    block:sub(1, size)))
  local at = size + 1
  while at <= #block do
    local stop = at + size - 1
    Steps.enqueue(c, frame_bytes(H2.CONTINUATION, if stop >= #block then H2.END_HEADERS else 0 end, id,
      block:sub(at, stop)))
    at = stop + 1
  end
  local x: H2.Exchange = {
    id = id, notifier = Poll.notifier(), send_window = c.peer_window, receive_window = c.window, unacked = 0,
    chunks = {}, first = 1, last = 0, small = {}, small_bytes = 0, status = 0, headers = {}, trailers = {}, got_headers = false, ended = false,
    sent_end = no_body, asked = nil, unsent = nil, released = false, received = 0, informational = 0, method = request.method,
    meter = Meter.new({ low_speed_bytes = request.low_speed_bytes or 0, low_speed_ns = request.low_speed_ns or 0 },
      Clock.monotonic_ns()),
  }
  c.streams[id] = x
  c.active = c.active + 1
  if body is string then
    if body ~= "" then x.sender = Poll.spawn(function() send_body(c, x, nil, body) end) end
  elseif body ~= nil then
    x.sender = Poll.spawn(function() send_body(c, x, body, "") end)
  end
  while not x.got_headers do
    local failure = x.failure
    if failure ~= nil then return nil, failure end
    local ok, waited = Steps.await(c, x, deadline)
    if not ok then
      Steps.reset(c, x, H2.CANCEL, waited)
      return nil, waited
    end
  end
  local r: ResponseReader = {
    exchange = x, client = c, status = x.status, headers = x.headers, stream = id, closed = false, skip = nil,
  }
  return r
end

--- A client over a connection already open, `reader` what the server
--- sends and `writer` what it is sent (for a [`Net.Conn`], the
--- connection both times). It sends the preface and its SETTINGS at
--- once and starts the reader and writer tasks; it does not wait for the
--- server. The client owns both: they are closed when it ends. Raises
--- outside a task of [`Poll.run`], and on an option out of range.
function H2.client(reader: Stream.Reader, writer: Stream.Writer, opts?: H2.ClientOptions): H2.Client
  if not Poll.in_task() then error("h2: a client runs in a task of Poll.run", 2) end
  local o = opts or {}
  local window = o.window or DEFAULT_WINDOW
  if window < 1 or window > MOST_WINDOW then error("h2: window must be 1 to 2^31-1", 2) end
  local max_list = o.max_header_list_bytes or DEFAULT_LIST_BYTES
  if max_list < 1 then error("h2: max_header_list_bytes must be positive", 2) end
  local c: Connection = {
    reader = reader, writer = writer, window = window,
    encoder = Hpack.encoder(),
    decoder = Hpack.decoder({ max_list_bytes = max_list }),
    streams = {}, active = 0, next_id = 1, peer_window = START_WINDOW, peer_frame_size = START_FRAME_SIZE,
    peer_streams = math.maxinteger, send_window = START_WINDOW, receive_window = CONNECTION_WINDOW, unacked = 0,
    queue = {}, queued = 0, loaded = {}, wake_writer = Poll.notifier(), room = Poll.notifier(), pongs = Poll.notifier(),
    answered = {}, pings_sent = 0, goaway = false, finishing = false, max_list = max_list, block_stream = 0,
    block_parts = {}, block_size = 0, block_ends = false, failed = nil, reader_task = nil, writer_task = nil,
  }
  local settings = string.pack(">I2I4I2I4I2I4I2I4", SETTINGS_ENABLE_PUSH, 0, SETTINGS_INITIAL_WINDOW_SIZE, window,
    SETTINGS_MAX_HEADER_LIST_SIZE, max_list, SETTINGS_MAX_FRAME_SIZE, READ_FRAME_SIZE)
  Steps.enqueue(c, H2.PREFACE .. frame_bytes(H2.SETTINGS, 0, 0, settings))
  Steps.enqueue(c, frame_bytes(H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", CONNECTION_WINDOW - START_WINDOW)))
  c.writer_task = Poll.spawn(function() run_writer(c) end)
  c.reader_task = Poll.spawn(function() run_reader(c) end)
  return c
end

return H2
