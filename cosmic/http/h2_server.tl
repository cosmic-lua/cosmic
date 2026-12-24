--- HTTP/2 for [`Server.serve`] (RFC 9113): one connection's streams, each
--- request handed to the server's handler in a task of its own, its body
--- a Reader read as the client sends it and its reply sent as HEADERS and
--- DATA under the client's windows. The frame codec is
--- [`cosmic.http.h2`]'s and the header compression [`cosmic.http.hpack`];
--- what the client does alike is [`cosmic.http.h2_connection`]'s, and the
--- rules of a header list are [`cosmic.http.h2_rules`]'s.
---
--- What a client may make the server hold is bounded: the streams whose
--- handlers run at once (`max_streams`, and a stream the client resets
--- counts until its handler returns, so resetting streams as fast as
--- they open runs no more handlers: CVE-2023-44487), a header block
--- (CONTINUATION frames counted with their heads: CVE-2024-27316), the
--- body bytes not yet read (the windows), what waits to be written (the
--- reader stops reading while the client does not take it: CVE-2019-9512,
--- CVE-2019-9515), and the frames that make work and no progress -- PING,
--- SETTINGS, PRIORITY, RST_STREAM, a refused stream, an empty DATA or
--- CONTINUATION, a frame of a type RFC 9113 does not name -- which spend
--- from a budget that refills with time, past which the connection ends
--- with ENHANCE_YOUR_CALM (CVE-2019-9518 and kin).

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local H2 = require("cosmic.http.h2")
local Hpack = require("cosmic.http.hpack")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local h2_connection = require("cosmic.http.h2_connection")
local h2_rules = require("cosmic.http.h2_rules")
local Waits = require("internal.cosmic.waits")
local wire = require("cosmic.http.wire")

local record h2_server
  --- A request's head, as its HEADERS gave it.
  record Head
    --- The method, as sent.
    method: string
    --- The `:path`, as sent.
    target: string
    --- Its path, still %-escaped, or "*" for OPTIONS.
    path: string
    --- What follows its first "?", "" when none.
    query: string
    --- The fields by name, a repeated name's values joined as HTTP/1's
    --- are; `host` is the `:authority` where one was sent.
    headers: {string: string}
    --- The content-length, 0 for a request whose HEADERS ended it, nil
    --- where neither says.
    length?: integer
    --- The client sent `Expect: 100-continue`.
    continue: boolean
  end

  --- A request's body, as the handler reads it: as [`wire.Body`]
  --- says, its `state` and `failure` telling how it stands.
  interface Body is Stream.Reader
    --- How the body stands.
    mut state: wire.BodyState
    --- Nil until it fails; then why, which each read returns until the
    --- body is closed.
    mut failure?: Failure
    --- Holds the body to `bytes`: false, the body now "over", where its
    --- content-length or what came already is past them.
    limit: function(Body, bytes: integer): boolean
  end

  --- One request handed to [`Options.handle`].
  record Call
    --- Its head.
    head: Head
    --- Its body.
    body: Body
    --- Whether the client has gone: reset the stream, or ended the
    --- connection.
    gone: function(): boolean
    --- Waits until `gone`, at most `timeout_ns` (no limit when nil):
    --- true once it is, false once the time passes or the task is
    --- cancelled.
    wait_gone: function(timeout_ns?: integer): boolean
  end

  --- A reply to send, checked already as [`wire.check`] checks one.
  record Reply
    --- The status.
    status: integer
    --- The fields, by name in any case.
    headers?: {string: string | {string}}
    --- The body.
    body?: string | Stream.Reader
    --- Its size, as [`wire.Reply`]'s `length`.
    length?: integer
    --- A Reader closed, from another task, once the client goes: a
    --- stream that lasts as long as its client.
    watched?: Stream.Reader
  end

  --- How a connection is served.
  record Options
    --- Calls the handler: the reply to send, or nil to send none (the
    --- stream is gone). It raises nothing.
    handle: function(Call): Reply?
    --- Takes a trouble the server's operator should see.
    report: function(trouble: string)
    --- The Date of a reply sent now.
    date: function(): string
    --- Told when the connection has no stream open (true) and when it
    --- has one again (false).
    idle: function(idle: boolean)
    --- Given, once, what ends the connection gracefully: a GOAWAY, the
    --- streams open finishing, and no new one.
    started: function(stop: function())
    --- The most streams whose handlers run at once.
    max_streams: integer
    --- The largest header list, each field its name and value plus 32.
    head_bytes: integer
    --- The most fields of a request's head.
    max_headers: integer
    --- The most bytes of a field, or of the request line, as HTTP/1.1
    --- writes it.
    line_bytes: integer
    --- How long any one wait of a body's read takes, and how long in all
    --- replies wait for the client's window before it has taken another
    --- [`PACE`] bytes of them.
    timeout_ns: integer
    --- How long a connection with no stream open is kept.
    idle_ns: integer
    --- How long a body may take from the handler's first read.
    body_ns: integer
  end
end

local START_WINDOW <const> = h2_rules.START_WINDOW
local START_FRAME_SIZE <const> = h2_rules.START_FRAME_SIZE
local MOST_WINDOW <const> = h2_rules.MOST_WINDOW
local error_name <const> = h2_rules.error_name
local QUEUED_MOST <const> = h2_connection.QUEUED_MOST
local frame_bytes <const> = h2_connection.frame
local enqueue <const> = h2_connection.enqueue
local send_reset <const> = h2_connection.send_reset
local spend <const> = h2_connection.spend

--- The window of each stream's body: what a client may send that the
--- handler has not read.
local STREAM_WINDOW <const> = 256 * 1024
--- The window of the connection, all its streams' bodies together: given
--- back as a handler reads, so it bounds the bytes a connection holds.
local CONNECTION_WINDOW <const> = 1024 * 1024
--- How many of the largest header lists the streams of a connection
--- may hold at once: past them a stream is refused, so a client cannot
--- make each of `max_streams` streams hold one (HPACK makes a large one
--- a few bytes on the wire).
local HEADS_HELD <const> = 8
--- How many bytes of its replies a client must take for each `timeout_ns`
--- they wait for its window: as many as one write of an HTTP/1.1 reply.
local PACE <const> = 64 * 1024
--- The most one write sends, but for a head in one larger frame.
local WRITE_MOST <const> = 64 * 1024
--- The largest frame of a reply's body, and what one read of its Reader
--- asks for: one write takes it whole.
local FRAME_MOST <const> = WRITE_MOST - h2_rules.HEAD_BYTES
--- How long the writer has to send what is queued once the connection ends.
local FLUSH_NS <const> = Clock.seconds(1)
--- How long a connection that has opened no stream is not yet idle: a
--- client sends its first request as it connects, and a full server that
--- closed the connection before it was read would serve none.
local FRESH_NS <const> = Clock.ms(250)

--- A Reader of `first`, then of `rest`: the bytes read past the preface
--- of a connection in the clear, before its own.
local class Prefixed is Stream.Reader
  mut first: string
  rest: Stream.Reader
  skip?: function(Prefixed, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local first = self.first
    if first == "" then return self.rest:read(max_bytes) end
    if max_bytes ~= nil and #first > max_bytes then
      self.first = first:sub(max_bytes + 1)
      return first:sub(1, max_bytes)
    end
    self.first = ""
    return first
  end

  --- The connection is the server's to close.
  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A stream's state, which the reader, its handler's task and its
--- body's Reader share.
local record Exchange is h2_connection.Exchange
  --- Woken when the stream gets data, its end, its turn to send, or is
  --- reset.
  notifier: Poll.Notifier
  --- The body that arrived and was not read, from `first` to `last`.
  mut chunks: mut {integer: string}
  mut first: integer
  mut last: integer
  --- The bytes in `chunks`.
  mut held: integer
  --- How many bytes of body came.
  mut received: integer
  --- The request's content-length.
  content_length?: integer
  --- Its header list bytes, counted in the connection's `head_bytes`.
  head_size: integer
  --- The client waits for `100 Continue` before it sends the body.
  continue: boolean
  --- The final reply's HEADERS went: no `100 Continue` after.
  mut replied: boolean
  --- The handler closed the body: what comes of it is dropped.
  mut discard: boolean
  --- The most bytes of body, once the handler's limit is known.
  mut limit?: integer
  --- The client ended its side.
  mut remote_ended: boolean
  --- The stream was reset, by either side, or the connection ended.
  mut reset: boolean
  --- The reply was sent whole.
  mut done: boolean
  --- How many bytes its reply waits to queue, 0 for a head; whether it is
  --- the reply's turn to; and whether the wait is counted in `short`.
  mut want: integer
  mut turn: boolean
  mut short: boolean
  --- When that last changed, what its own waits then came to, reckoned as
  --- the connection's are, and the connection's `fresh_at` at the time.
  mut short_at: integer
  mut short_ns: integer
  mut fresh: integer
  --- Out of the connection's streams: frames on it are dropped.
  mut released: boolean
  --- The body's Reader.
  mut body?: h2_server.Body
end

--- The connection's steps, defined after [`Link`], whose methods call them.
local record Steps end

--- One connection's state.
local class Link is h2_connection.Role<Exchange>
  --- What the server shares with the client.
  core: h2_connection.Core<Exchange>
  --- What the client is sent.
  writer: Stream.Writer
  o: h2_server.Options
  --- The handlers running: what `max_streams` bounds.
  mut active: integer
  --- The largest stream identifier the client opened.
  mut last_id: integer
  --- How many bytes of replies the client's windows have taken.
  mut sent: integer
  --- What `sent` was when the client last made its [`PACE`].
  mut paced: integer
  --- How many replies wait for the client's window; what their waits come
  --- to against `timeout_ns` (see [`set_short`]), up to `short_at`; and
  --- when that was last counted from 0.
  mut short: integer
  mut short_ns: integer
  mut short_at: integer
  mut fresh_at: integer
  --- The replies waiting to queue what they send, longest first.
  waiting: mut {Exchange}
  --- Woken when a stream opens or ends, or the connection ends or drains.
  busy: Poll.Notifier
  --- GOAWAY went: no stream opens.
  mut draining: boolean
  --- The handlers' tasks.
  tasks: mut {Poll.Task: boolean}
  --- The header list bytes of the streams whose handlers run, each
  --- field its name and value plus 32: held to HEADS_HELD header lists.
  mut head_bytes: integer

  function idle(self, id: integer): boolean
    return id % 2 == 0 or id > self.last_id
  end

  function on_block(self, id: integer, fields: {Hpack.Field}?, why: Failure?, ends: boolean): h2_connection.Fault?
    return Steps.on_block(self, id, fields, why, ends)
  end

  function on_body(self, id: integer, data: string, length: integer, ends: boolean): h2_connection.Fault?
    Steps.on_body(self, id, data, length, ends)
    return nil
  end

  function on_reset(self, x: Exchange, _: integer)
    Steps.gone(self, x)
  end

  --- The server sends no PING.
  function on_pong(self, _: string): boolean
    return false
  end

  --- The client opens no stream after it: the connection ends with its
  --- last stream.
  function on_goaway(self, _: integer, _: integer, _: string)
    Steps.goaway(self, H2.NO_ERROR, "")
  end

  function on_room(self)
    Steps.pass_turn(self)
  end

  --- The connection's own task ends one idle too long.
  function on_quiet(self, _: boolean) end

  function on_end(self)
    Steps.finish(self, Failure.new("h2: the client closed the connection"))
  end

  function abort(self, x: Exchange, code: integer, _: string)
    Steps.reset(self, x, code)
  end

  function break_off(self, code: integer, words: string)
    Steps.goaway(self, code, words)
    Steps.finish(self, Failure.coded("h2: " .. words .. " (" .. error_name(code) .. ")", code))
  end

  function fail(self, why: Failure)
    Steps.finish(self, why)
  end
end

--- Sends GOAWAY once: no stream above the last opened opens after it.
function Steps.goaway(c: Link, code: integer, words: string)
  if c.draining then return end
  c.draining = true
  enqueue(c.core, frame_bytes(H2.GOAWAY, 0, 0, string.pack(">I4I4", c.last_id, code) .. words))
  c.busy:notify_all()
end

local function give_back_connection(c: Link, n: integer)
  h2_connection.give_back(c.core, c.core.flow, 0, n)
end

local function give_back_stream(c: Link, x: Exchange, n: integer)
  if not x.released and not x.remote_ended then h2_connection.give_back(c.core, x.flow, x.id, n) end
end

--- Takes `x` off the streams frames go to, giving back what it held.
local function release(c: Link, x: Exchange)
  if x.released then return end
  x.released = true
  c.core.streams[x.id] = nil
  give_back_connection(c, x.held)
  x.chunks, x.first, x.last, x.held = {}, 1, 0, 0
  x.notifier:notify_all()
end

--- Marks `x` gone: its body fails, its reply stops, its handler sees it.
function Steps.gone(c: Link, x: Exchange)
  x.reset = true
  local body = x.body
  if body ~= nil and body.state == "open" then
    body.state, body.failure = "failed", Failure.new("h2: the stream was reset")
  end
  release(c, x)
end

--- Resets `x` with `code`, once.
function Steps.reset(c: Link, x: Exchange, code: integer)
  if x.reset then return end
  if c.core.failed == nil then
    send_reset(c.core, x.id, code)
  end
  Steps.gone(c, x)
end

--- Ends the connection: every stream gone, the writer finishing.
function Steps.finish(c: Link, why: Failure)
  if c.core.failed ~= nil then return end
  c.core.failed = why
  local open: mut {Exchange} = {}
  for _, x in pairs(c.core.streams) do
    open[#open + 1] = x
  end
  for _, x in ipairs(open) do
    Steps.gone(c, x)
  end
  c.core.room:notify_all()
  c.busy:notify_all()
  c.core.wake_writer:notify_all()
end

--- The client's side of `x` is over: its body is all there.
local function remote_end(c: Link, x: Exchange)
  local length = x.content_length
  if length ~= nil and x.received ~= length then
    local body = x.body
    if body ~= nil and body.state == "open" then
      body.state = "bad"
      body.failure = Failure.coded("http: the body is " .. String.counted(x.received, "byte") ..
          ", not its content-length, " .. tostring(length), 400)
    end
    Steps.reset(c, x, H2.PROTOCOL_ERROR)
    return
  end
  x.remote_ended = true
  x.notifier:notify_all()
  if x.done then release(c, x) end
end

--- Why a body past its limit of `bytes` fails.
local function past(bytes: integer): Failure
  return Failure.coded("http: the body is past " .. String.counted(bytes, "byte"), 413)
end

local class RequestBody is h2_server.Body
  c: Link
  x: Exchange
  mut deadline?: integer
  mut closed: boolean
  skip?: function(RequestBody, n: integer): (true) | (nil, Failure)

  function fail(self, state: wire.BodyState, why: Failure): (nil, Failure)
    self.state, self.failure = state, why
    return nil, why
  end

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes < 1 then
      error("http: read's max_bytes must be positive", 2)
    end
    if self.closed then return nil, Failure.new("http: the request body is closed") end
    local state = self.state
    if state == "done" then return false end
    local failure = self.failure
    if failure ~= nil then return nil, failure end
    local c, x = self.c, self.x
    local o = c.o
    if self.deadline == nil then
      self.deadline = Clock.monotonic_ns() + o.body_ns
      -- A client waiting for `100 Continue` sends its body once the
      -- handler first reads it, as over HTTP/1.1.
      if x.continue and not x.replied and not x.remote_ended and not x.reset and c.core.failed == nil then
        x.replied = true
        h2_connection.send_block(c.core, x.id, { { name = ":status", value = "100" } }, false)
      end
    end
    while true do
      local chunk = x.chunks[x.first]
      if chunk ~= nil then
        if max_bytes ~= nil and #chunk > max_bytes then
          x.chunks[x.first] = chunk:sub(max_bytes + 1)
          chunk = chunk:sub(1, max_bytes)
        else
          x.chunks[x.first] = nil
          x.first = x.first + 1
        end
        x.held = x.held - #chunk
        give_back_connection(c, #chunk)
        give_back_stream(c, x, #chunk)
        return chunk
      end
      if self.state ~= "open" then return self:read(max_bytes) end
      if x.remote_ended then
        self.state = "done"
        return false
      end
      if x.reset or c.core.failed ~= nil then
        return self:fail("failed", Failure.new("http: the stream ended before its body"))
      end
      local left = (self.deadline or 0) - Clock.monotonic_ns()
      if left <= 0 then return self:fail("failed", Failure.of_words(Poll.TIMEOUT)) end
      local ok, why = x.notifier:wait(math.min(left, o.timeout_ns))
      if not ok then
        if why.kind == "timeout" then return self:fail("failed", Failure.of_words(Poll.TIMEOUT)) end
        return nil, why
      end
    end
  end

  --- Ends the handler's reads: what of the body is held, or comes
  --- after, is dropped.
  function close(self): (true) | (nil, Failure)
    self.closed = true
    local x = self.x
    x.discard = true
    give_back_connection(self.c, x.held)
    x.chunks, x.first, x.last, x.held = {}, 1, 0, 0
    return true
  end

  function limit(self, bytes: integer): boolean
    local x = self.x
    x.limit = bytes
    local size = math.max(x.content_length or 0, x.received)
    if size > bytes and self.state == "open" then
      self.state = "over"
      self.failure = past(bytes)
      return false
    end
    return true
  end
end

--- Why `fields` is no request's header list (a malformed request: a
--- stream error), or the status the server answers it with, or its head.
local function request_head(o: h2_server.Options, fields: {Hpack.Field}, ends: boolean):
    (h2_server.Head) | (nil, string, integer)
  local pseudo: mut {string: string} = {}
  local i = 1
  while true do
    local field = fields[i]
    if field == nil or field.name:sub(1, 1) ~= ":" then break end
    local name = field.name
    if name ~= ":method" and name ~= ":scheme" and name ~= ":authority" and name ~= ":path" then
      return nil, "a request holds the pseudo-header " .. h2_rules.shown(name), 0
    end
    if pseudo[name] ~= nil then return nil, "a request holds " .. name .. " twice", 0 end
    pseudo[name] = field.value
    i = i + 1
  end
  if #fields - i + 1 > o.max_headers then
    return nil, "more than " .. String.counted(o.max_headers, "header field"), 431
  end
  local map, why = h2_rules.field_map(fields, i, "a request", "a pseudo-header follows a field")
  if map == nil then return nil, why, 0 end
  for j = i, #fields do
    local field = fields[j]!
    if field.value:find("^[ \t]") or field.value:find("[ \t]$") then
      return nil, "field " .. field.name .. "'s value starts or ends with a space", 0
    end
  end
  -- A line of HTTP/1.1 holds `: ` and a CRLF beside a field. A name
  -- given more than once is held to it as one line, its values joined,
  -- which is stricter than HTTP/1.1 here.
  for name, value in pairs(map) do
    if #name + #value + 4 > o.line_bytes then
      return nil, "a field is longer than " .. String.counted(o.line_bytes, "byte"), 431
    end
  end
  local method = pseudo[":method"]
  if method == nil or not Fields.token(method) then
    return nil, "a request's :method is missing or no token", 0
  end
  if method == "CONNECT" then return nil, "CONNECT is not served", 501 end
  local target, scheme = pseudo[":path"], pseudo[":scheme"]
  if target == nil or target == "" or scheme == nil then
    return nil, "a request lacks :scheme or :path", 0
  end
  if #method + #target + #"  HTTP/1.1\r\n" > o.line_bytes then
    return nil, "the request line is longer than " .. String.counted(o.line_bytes, "byte"), 431
  end
  local te = map["te"]
  if te ~= nil and te:lower() ~= "trailers" then
    return nil, "a request's te is not \"trailers\"", 0
  end
  local path, query = wire.origin_target(method, target)
  if path == nil then return nil, tostring(query), 400 end
  local headers: mut {string: string} = map
  local authority = pseudo[":authority"]
  if authority ~= nil then
    local host = headers["host"]
    if host ~= nil and host ~= authority then return nil, "host is not the :authority", 400 end
    headers["host"] = authority
  end
  local host = headers["host"]
  -- As HTTP/1.1 asks a Host of every request (RFC 9113 8.3.1).
  if host == nil then return nil, "a request names no :authority or host", 400 end
  local expect = headers["expect"]
  local continued = false
  if expect ~= nil then
    if expect:lower() ~= "100-continue" then
      return nil, "the expectation is not 100-continue", 417
    end
    continued = true
  end
  if #"Host: \r\n" + #host > o.line_bytes then
    return nil, "a field is longer than " .. String.counted(o.line_bytes, "byte"), 431
  end
  if not wire.host(host) then return nil, "the host is no host and port", 400 end
  local length: integer? = nil
  local given = headers["content-length"]
  if given ~= nil then
    length = Fields.length(given)
    if length == nil then
      return nil, "a request's content-length is " .. h2_rules.shown(given), 0
    end
  end
  if ends then
    if length ~= nil and length ~= 0 then
      return nil, "a request with no body gives a content-length", 0
    end
    length = 0
  end
  return { method = method, target = target, path = path, query = query, headers = headers, length = length,
    continue = continued }
end

--- What the client's windows let `x`'s reply send now of what it waits to:
--- 1 for a head, which no window bounds.
local function window_of(c: Link, x: Exchange): integer
  if x.want == 0 then return 1 end
  return math.min(x.want, c.core.flow.send_window, x.flow.send_window, c.core.peer_frame_size, FRAME_MOST)
end

--- What the waits of `x`'s reply for the client's window come to since the
--- connection last counted from 0, the time it did not wait taken off.
local function short_for(c: Link, x: Exchange, now: integer): integer
  local before = if x.fresh == c.fresh_at then x.short_ns else 0 end
  local since = now - math.max(x.short_at, c.fresh_at)
  return if x.short then before + since else math.max(0, before - since) end
end

--- Counts `x` among the replies that wait for the client's window, or no
--- more. The time during which any of them does counts against the
--- connection, and the time during which none does counts back. A bound for
--- each reply would leave the connection up for as long as the client gave
--- one a byte of window before its time, or opened another.
local function set_short(c: Link, x: Exchange, short: boolean)
  if x.short == short then return end
  local now = Clock.monotonic_ns()
  x.short_ns, x.fresh = short_for(c, x, now), c.fresh_at
  x.short, x.short_at = short, now
  if short then
    if c.short == 0 then
      c.short_ns, c.short_at = math.max(0, c.short_ns - (now - c.short_at)), now
    end
    c.short = c.short + 1
  else
    c.short = c.short - 1
    if c.short == 0 then c.short_ns, c.short_at = c.short_ns + now - c.short_at, now end
  end
end

--- Counts afresh what replies wait for the client's window.
local function short_afresh(c: Link)
  local now = Clock.monotonic_ns()
  c.short_ns, c.short_at, c.fresh_at = 0, now, now
end

--- Ends what a client that took too little holds: no stream opens after
--- this, and the replies that waited for most of the time are reset, one
--- whose body is being read now too. One that only began to wait goes on,
--- as the other requests in flight do.
local function end_short(c: Link)
  local now = Clock.monotonic_ns()
  local short: mut {Exchange} = {}
  for _, x in pairs(c.core.streams) do
    if short_for(c, x, now) >= c.o.timeout_ns // 2 then short[#short + 1] = x end
  end
  for _, x in ipairs(short) do
    Steps.reset(c, x, H2.CANCEL)
  end
  short_afresh(c)
  Steps.goaway(c, H2.NO_ERROR, "replies waited too long for the client's window")
end

--- Gives the turn to the reply that has waited longest of those the
--- client's windows let go on, where the queue has room.
function Steps.pass_turn(c: Link)
  local next_up: Exchange? = nil
  for _, x in ipairs(c.waiting) do
    if window_of(c, x) > 0 then
      set_short(c, x, false)
      if next_up == nil then next_up = x end
    elseif not x.short then
      -- Its window closed as it waited for the queue: it wakes to bound
      -- its wait.
      set_short(c, x, true)
      x.notifier:notify_all()
    end
  end
  if next_up ~= nil and c.core.queued < QUEUED_MOST then
    next_up.turn = true
    next_up.notifier:notify_all()
  end
end

--- Waits for `x`'s turn to queue `want` bytes of its reply (0 for a
--- head): how many it may, or 0 where the stream or the connection ended.
--- The caller queues them without waiting. A wait for the queue alone has
--- no bound here: the write that empties it, which then passes the turn on,
--- has its own, and ends the connection.
local function room_for(c: Link, x: Exchange, want: integer): integer
  if x.reset or c.core.failed ~= nil then return 0 end
  x.want = want
  local waiting = c.waiting
  local room = window_of(c, x)
  if room > 0 and c.core.queued < QUEUED_MOST and #waiting == 0 then return room end
  room = 0
  x.turn = false
  waiting[#waiting + 1] = x
  -- Those ahead may all wait for their windows.
  Steps.pass_turn(c)
  while not x.reset and c.core.failed == nil do
    local window = window_of(c, x)
    if x.turn and window > 0 and c.core.queued < QUEUED_MOST then
      room = window
      break
    end
    x.turn = false
    local left: integer? = nil
    if window <= 0 then
      set_short(c, x, true)
      left = c.o.timeout_ns - c.short_ns - (Clock.monotonic_ns() - c.short_at)
    end
    if left ~= nil and left <= 0 then
      end_short(c)
    else
      local _, _ = x.notifier:wait(left)
    end
  end
  set_short(c, x, false)
  for i, y in ipairs(waiting) do
    if y == x then
      table.remove(waiting, i)
      break
    end
  end
  if room == 0 then Steps.pass_turn(c) end
  return room
end

--- Queues `text` as DATA of `x`, ending the stream after it where
--- `last`: false where the stream or the connection ended first.
local function send_data(c: Link, x: Exchange, text: string, last: boolean): boolean
  local at = 1
  repeat
    local room = 0
    if at <= #text then
      room = room_for(c, x, #text - at + 1)
      if room == 0 then return false end
    elseif x.reset or c.core.failed ~= nil then
      return false
    end
    local piece = text:sub(at, at + room - 1)
    at = at + room
    c.core.flow.send_window = c.core.flow.send_window - room
    x.flow.send_window = x.flow.send_window - room
    c.sent = c.sent + room
    if c.sent - c.paced >= PACE then
      c.paced = c.sent
      short_afresh(c)
    end
    local ending = last and at > #text
    enqueue(c.core, frame_bytes(H2.DATA, if ending then H2.END_STREAM else 0 end, x.id, piece))
  until at > #text
  return true
end

local function close_reader(r: Stream.Reader)
  local _, _ = pcall(function() local _, _ = r:close() end)
end

--- Sends `reply` on `x`, for a request of `method`.
local function send_reply(c: Link, x: Exchange, method: string, reply: h2_server.Reply, where: string)
  local body = reply.body
  if body == "" then body = nil end
  local reader: Stream.Reader? = if body ~= nil and not body is string then body else nil end
  local _closing <close> = Defer.new(function()
    if reader ~= nil then close_reader(reader) end
  end)
  if x.reset or c.core.failed ~= nil then return end
  local status = reply.status
  local fields: mut {Hpack.Field} = {
    { name = ":status", value = ("%d"):format(status) }, { name = "date", value = c.o.date() },
  }
  for _, line in ipairs(wire.lines(reply.headers, "content-length")) do
    local name = line.name:lower()
    -- What only HTTP/1.1 carries a handler may still give: it is left out.
    if h2_rules.CONNECTION_FIELDS[name] ~= true then
      local value = line.value
      if value is string then
        fields[#fields + 1] = { name = name, value = value }
      else
        for _, v in ipairs(value) do
          fields[#fields + 1] = { name = name, value = v }
        end
      end
    end
  end
  local length = wire.sent_length({ status = status, headers = reply.headers, body = body, length = reply.length,
    method = method, version = "HTTP/2", date = "" })
  if length ~= nil then
    fields[#fields + 1] = { name = "content-length", value = tostring(length) }
  end
  local bodiless = method == "HEAD" or status == 204 or status == 304
  local ends = bodiless or body == nil
  if room_for(c, x, 0) == 0 then return end
  x.replied = true
  h2_connection.send_block(c.core, x.id, fields, ends)
  if ends then return end
  if body is string then
    local _ = send_data(c, x, body, true)
    return
  end
  local r = assert(reader)
  -- A stream that lasts as long as its client ends with it.
  local watcher: Poll.Task? = nil
  local watched = reply.watched
  if watched ~= nil then
    watcher = Poll.spawn(function()
      while not x.reset and c.core.failed == nil and not x.done do
        local ok, _ = x.notifier:wait()
        if not ok then return end
      end
      if not x.done then close_reader(watched) end
    end)
  end
  local _watching <close> = Defer.new(function()
    if watcher ~= nil then watcher:cancel() end
  end)
  local left = length
  while true do
    local piece, why = r:read(if left ~= nil then math.min(left, FRAME_MOST) else FRAME_MOST end)
    if piece == nil then
      if not x.reset and c.core.failed == nil then
        c.o.report("http: " .. where .. ": the reply's body: " .. tostring(why))
        Steps.reset(c, x, H2.INTERNAL_ERROR)
      end
      return
    end
    if piece == false then
      if left ~= nil and left > 0 then
        c.o.report("http: " .. where .. ": the reply's body: the reply body ended " ..
            String.counted(left, "byte") .. " short of its length")
        Steps.reset(c, x, H2.INTERNAL_ERROR)
        return
      end
      local _ = send_data(c, x, "", true)
      return
    end
    if left ~= nil and #piece > left then
      c.o.report("http: " .. where .. ": the reply's body: the reply body's Reader gave more bytes than asked for")
      Steps.reset(c, x, H2.INTERNAL_ERROR)
      return
    end
    if left ~= nil then left = left - #piece end
    if piece ~= "" then
      local last = left == 0
      if not send_data(c, x, piece, last) then return end
      if last then return end
    end
  end
end

--- The server's own reply of `status`, saying `why` in its body.
function h2_server.own(status: integer, why: string): h2_server.Reply
  local text = ("%d %s"):format(status, wire.reason(status))
  if why ~= "" then text = text .. ": " .. why end
  return { status = status, headers = { ["Content-Type"] = "text/plain; charset=utf-8" }, body = text .. "\n" }
end

--- Serves stream `x` in its own task: its handler's reply, or the
--- server's own of `status` where it has one.
local function run_stream(c: Link, x: Exchange, head?: h2_server.Head, status?: integer, why?: string)
  local method = if head ~= nil then head.method else "GET" end
  local _ending <close> = Defer.new(function()
    x.done = true
    if not x.released then
      -- The client may still be sending a body no one reads: it stops.
      if x.remote_ended then release(c, x) else Steps.reset(c, x, H2.NO_ERROR) end
    end
    c.active = c.active - 1
    c.head_bytes = c.head_bytes - x.head_size
    c.busy:notify_all()
  end)
  local reply: h2_server.Reply? = nil
  if status ~= nil or head == nil then
    reply = h2_server.own(status or 400, why or "")
  else
    local call: h2_server.Call = {
      head = head, body = assert(x.body),
      gone = function(): boolean return x.reset or c.core.failed ~= nil end,
      wait_gone = function(timeout_ns?: integer): boolean
        local deadline = if timeout_ns ~= nil then Clock.monotonic_ns() + timeout_ns else nil end
        while not (x.reset or c.core.failed ~= nil) do
          local wait: integer? = nil
          if deadline ~= nil then
            wait = deadline - Clock.monotonic_ns()
            if wait <= 0 then return false end
          end
          local ok, _ = x.notifier:wait(wait)
          if not ok then return false end
        end
        return true
      end,
    }
    local ok, got = pcall(c.o.handle, call)
    if not ok then
      c.o.report("http: " .. method .. " " .. head.target .. ": " .. tostring(got))
      reply = h2_server.own(500, "")
    else
      reply = got
    end
  end
  if reply == nil then
    Steps.reset(c, x, H2.CANCEL)
    return
  end
  local where = method .. " " .. (if head ~= nil then head.target else "" end)
  local ok, trouble = pcall(send_reply, c, x, method, reply, where)
  if not ok then
    c.o.report("http: " .. where .. ": the reply's body: " .. tostring(trouble))
    Steps.reset(c, x, H2.INTERNAL_ERROR)
  end
end

--- Opens stream `id` for the header list `fields` (nil and `why` for
--- one past the most).
local function open_stream(c: Link, id: integer, fields: {Hpack.Field}?, why: Failure?, ends: boolean): h2_connection.Fault?
  c.last_id = id
  if c.draining then return spend(c.core) end
  local o = c.o
  local head_size = 0
  for _, field in ipairs(fields or {}) do
    head_size = head_size + #field.name + #field.value + 32
  end
  if c.active >= o.max_streams or c.head_bytes + head_size > HEADS_HELD * o.head_bytes then
    send_reset(c.core, id, H2.REFUSED_STREAM)
    return spend(c.core)
  end
  local head: h2_server.Head? = nil
  local problem = ""
  local status: integer? = nil
  if fields == nil then
    problem, status = if why ~= nil then why.message else "" end, 431
  else
    local got, words, code = request_head(o, fields, ends)
    if got == nil then
      if code == 0 then
        send_reset(c.core, id, H2.PROTOCOL_ERROR)
        return spend(c.core)
      end
      problem, status = words, code
    end
    head = got
  end
  local x: Exchange = {
    id = id, notifier = Poll.notifier(), chunks = {}, first = 1, last = 0, held = 0,
    flow = { send_window = c.core.peer_window, receive_window = STREAM_WINDOW, unacked = 0 }, received = 0,
    content_length = if head ~= nil then head.length else nil end, limit = nil, remote_ended = false,
    head_size = head_size, continue = head ~= nil and head.continue, replied = false, discard = false,
    reset = false, done = false, want = 0, turn = false, short = false,
    short_at = 0, short_ns = 0, fresh = 0, released = false, body = nil,
  }
  local body: RequestBody = { c = c, x = x, state = if ends then "done" else "open" end, failure = nil,
    deadline = nil, closed = false, skip = nil }
  x.body = body
  c.core.streams[id] = x
  c.active = c.active + 1
  c.head_bytes = c.head_bytes + head_size
  c.busy:notify_all()
  if ends then x.remote_ended = true end
  local task: Poll.Task? = nil
  task = Poll.spawn(function()
    run_stream(c, x, head, status, problem)
    local mine = task
    if mine ~= nil then c.tasks[mine] = nil end
  end)
  c.tasks[task!] = true
  return nil
end

function Steps.on_block(c: Link, id: integer, fields: {Hpack.Field}?, why: Failure?, ends: boolean): h2_connection.Fault?
  if id > c.last_id then return open_stream(c, id, fields, why, ends) end
  -- Trailers, or a block on a stream already closed: dropped, as frames
  -- that cross a reset are (RFC 9113 5.1), at a cost to the budget.
  local x = c.core.streams[id]
  if x == nil then return spend(c.core) end
  if x.remote_ended then
    Steps.reset(c, x, H2.STREAM_CLOSED)
    return nil
  end
  if not ends or fields == nil then
    Steps.reset(c, x, H2.PROTOCOL_ERROR)
    return nil
  end
  local map, _ = h2_rules.field_map(fields, 1, "trailers", "a pseudo-header in trailers")
  if map == nil then
    Steps.reset(c, x, H2.PROTOCOL_ERROR)
    return nil
  end
  remote_end(c, x)
  return nil
end

function Steps.on_body(c: Link, id: integer, data: string, length: integer, ending: boolean)
  local x = c.core.streams[id]
  if x == nil then
    give_back_connection(c, length)
    return
  end
  if x.remote_ended then
    give_back_connection(c, length)
    Steps.reset(c, x, H2.STREAM_CLOSED)
    return
  end
  if length > x.flow.receive_window then
    give_back_connection(c, length)
    Steps.reset(c, x, H2.FLOW_CONTROL_ERROR)
    return
  end
  x.flow.receive_window = x.flow.receive_window - length
  -- Padding is read by no one: given back now.
  give_back_connection(c, length - #data)
  give_back_stream(c, x, length - #data)
  x.received = x.received + #data
  local body = assert(x.body)
  local declared = x.content_length
  if declared ~= nil and x.received > declared then
    give_back_connection(c, #data)
    if body.state == "open" then
      body.state = "bad"
      body.failure = Failure.coded(("http: the body is longer than its content-length, %d"):format(declared), 400)
    end
    Steps.reset(c, x, H2.PROTOCOL_ERROR)
    return
  end
  local limit = x.limit
  if limit ~= nil and x.received > limit then
    -- Past the handler's limit: the body is over, and what comes is dropped.
    give_back_connection(c, #data)
    if body.state == "open" then
      body.state = "over"
      body.failure = past(limit)
    end
  elseif #data > 0 and body.state == "open" and not x.discard then
    x.last = x.last + 1
    x.chunks[x.last] = data
    x.held = x.held + #data
  else
    give_back_connection(c, #data)
  end
  x.notifier:notify_all()
  if ending then remote_end(c, x) end
end

--- Writes what is queued each time it wakes, until the connection has
--- ended and the queue is empty: at most [`WRITE_MOST`] bytes at once, so
--- that each has the connection's time limit, as over HTTP/1.1.
local function run_writer(c: Link)
  while true do
    local queue = c.core.queue
    if #queue == 0 then
      if c.core.failed ~= nil then return end
      local ok, _ = c.core.wake_writer:wait()
      if not ok then return end
    else
      c.core.queue, c.core.queued = {}, 0
      local ok, why: (true)?, Failure? = true, nil
      local first = 1
      while ok and first <= #queue do
        local last, size = first, #queue[first]!
        while last < #queue and size + #queue[last + 1]! <= WRITE_MOST do
          last = last + 1
          size = size + #queue[last]!
        end
        ok, why = c.writer:write(table.concat(queue, "", first, last))
        first = last + 1
      end
      c.core.room:notify_all()
      Steps.pass_turn(c)
      if not ok then
        Steps.finish(c, why!)
        return
      end
    end
  end
end

--- Reads the client's preface from `reader`: the bytes read past it,
--- or nil where the client sent another.
local function preface(reader: Stream.Reader): string?
  local got = ""
  local want = #H2.PREFACE
  while #got < want do
    local chunk, why = reader:read()
    -- A quiet client: the connection's own task ends one idle too long.
    if chunk == nil and why.kind == "timeout" then chunk = "" end
    if chunk == nil or chunk == false then return nil end
    got = got .. chunk
    if got:sub(1, want) ~= H2.PREFACE:sub(1, #got) then return nil end
  end
  return got:sub(want + 1)
end

--- Serves HTTP/2 over a connection (a TLS session that chose `h2`, or a
--- connection in the clear that began with the preface) whose bytes
--- `source` reads, `first` the bytes of it read already, and `writer`
--- writes, until the client or the server ends it. Both are the
--- caller's to close.
function h2_server.serve(source: Stream.Reader, writer: Stream.Writer, first: string, o: h2_server.Options)
  local reader: Prefixed = { first = first, rest = source, skip = nil }
  local c: Link = {
    writer = writer, o = o, core = h2_connection.new(true, o.head_bytes, CONNECTION_WINDOW, STREAM_WINDOW),
    active = 0, last_id = 0, sent = 0, paced = 0, short = 0, short_ns = 0, short_at = 0, fresh_at = 0, waiting = {},
    busy = Poll.notifier(), draining = false, tasks = {}, head_bytes = 0,
  }
  local settings = string.pack(">I2I4I2I4I2I4", h2_rules.MAX_CONCURRENT_STREAMS, math.min(o.max_streams, MOST_WINDOW),
    h2_rules.INITIAL_WINDOW_SIZE, STREAM_WINDOW, h2_rules.MAX_HEADER_LIST_SIZE,
    math.min(o.head_bytes, MOST_WINDOW))
  enqueue(c.core, frame_bytes(H2.SETTINGS, 0, 0, settings))
  enqueue(c.core, frame_bytes(H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", CONNECTION_WINDOW - START_WINDOW)))
  local writing = Poll.spawn(function() run_writer(c) end)
  -- The preface is read in the reader's task, so a client that sends it
  -- slowly is idle, as one sending nothing is: closed after `idle_ns`,
  -- and first to make room.
  local reader_task = Poll.spawn(function()
    local rest = preface(reader)
    if rest == nil then
      c:break_off(H2.PROTOCOL_ERROR, "the client's preface is not HTTP/2's")
      return
    end
    reader.first = rest .. reader.first
    h2_connection.read(c.core, c, H2.frames(reader, START_FRAME_SIZE), o.timeout_ns)
  end)
  -- The connection takes its handlers and tasks with it.
  local function end_all()
    local running: mut {Poll.Task} = {}
    for task in pairs(c.tasks) do
      running[#running + 1] = task
    end
    running[#running + 1] = reader_task
    running[#running + 1] = writing
    for _, task in ipairs(running) do
      local ok, trouble = pcall(function() task:kill() end)
      if not ok then
        o.report("http: a handler ended with its connection: " .. tostring(trouble))
      end
    end
  end
  -- Nothing is killed from a task that is itself being killed, as the
  -- connection's is where the server stops past its grace: this one
  -- does it then.
  local over = Poll.notifier()
  local ender = Poll.spawn(function()
    local _, _ = over:wait()
    end_all()
  end)
  local _ending <close> = Defer.new(function()
    Steps.finish(c, Failure.new("h2: the connection is closed"))
    local parks = Waits.parks
    if parks ~= nil and not parks() then
      over:notify_all()
    else
      ender:kill()
      end_all()
    end
  end)
  local began = Clock.monotonic_ns()
  local settled_at = began + math.min(FRESH_NS, o.idle_ns)
  --- How long the connection is still fresh, 0 once it is not.
  local function fresh(): integer
    return if c.last_id == 0 and not c.draining then math.max(0, settled_at - Clock.monotonic_ns()) else 0 end
  end
  local leaving = false
  o.started(function()
    leaving = true
    if fresh() == 0 then Steps.goaway(c, H2.NO_ERROR, "") end
  end)
  -- The connection's own task: ends one idle past `idle_ns`, and one
  -- draining once its last stream is done.
  while c.core.failed == nil do
    local unsettled = fresh()
    if leaving and unsettled == 0 then Steps.goaway(c, H2.NO_ERROR, "") end
    if c.active == 0 and unsettled > 0 then
      local ok, why = c.busy:wait(unsettled)
      if not ok and why.kind ~= "timeout" then break end
    elseif c.active == 0 then
      if c.draining then
        Steps.finish(c, Failure.coded("h2: the connection ended with GOAWAY", H2.NO_ERROR))
        break
      end
      o.idle(true)
      -- A full server ends it at once, before there is a wait to wake.
      if not c.draining then
        -- The time it was fresh is idle time too.
        local waited = if c.last_id == 0 then Clock.monotonic_ns() - began else 0 end
        local ok, why = c.busy:wait(math.max(0, o.idle_ns - waited))
        if not ok then
          if why.kind ~= "timeout" then
            o.idle(false)
            break
          end
          if c.active == 0 and c.core.failed == nil then Steps.goaway(c, H2.NO_ERROR, "") end
        end
      end
      o.idle(false)
    else
      local ok, _ = c.busy:wait()
      if not ok then break end
    end
  end
  Steps.finish(c, Failure.new("h2: the connection ended"))
  -- Handlers see the stream gone, and return.
  local running: mut {Poll.Task} = {}
  for task in pairs(c.tasks) do
    running[#running + 1] = task
  end
  for _, task in ipairs(running) do
    local _, _ = task:join()
  end
  local _, _ = writing:join(FLUSH_NS)
  reader_task:cancel()
end

return h2_server
