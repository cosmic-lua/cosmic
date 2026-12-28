--- Internal: runs one HTTP/1.1 exchange over a [`Net.Conn`], writing the request, reading the response head, and
--- reading the body on demand. [`./cosmic/http/fetch.tl`] opens connections, follows redirects, and pools connections
--- left reusable by an exchange.
---
--- Responses are parsed by [`cosmic.http.wire`], the single HTTP/1.1 grammar. All waiting happens in the caller: no
--- background task runs for a response, except one to write a request body too large to send before reading.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Meter = require("cosmic.http.meter")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Upload = require("cosmic.http.upload")
local wire = require("cosmic.http.wire")
local type Net = require("cosmic.net")

--- The raw process table, for whether a signal waits to be read.
local process = require("internal.cosmic.process")

--- Maximum bytes sent in one body write, and the amount a connection must accept within the stall guard window to
--- count as making progress.
local PIECE <const> = 16 * 1024

--- Largest body written whole before reading the response. A larger body is sent from a task so that a server
--- responding early without reading it (such as 413) is still heard.
local WRITTEN_FIRST <const> = 64 * 1024

--- Maximum bytes, header lines, and interim (1xx) responses read before the final response body, matching curl's
--- limits.
local HEAD_BYTES <const> = 300 * 1024
local MOST_HEADERS <const> = 5000
local MOST_INTERIM <const> = 100

--- Returns the response grammar; set `bare` for a HEAD request.
local function grammar(bare: boolean): wire.Grammar
  return {
    accepted = { ["HTTP/1.1"] = true, ["HTTP/1.0"] = true }, head_bytes = HEAD_BYTES, line_bytes = HEAD_BYTES,
    max_headers = MOST_HEADERS, body_bytes = math.maxinteger, head_only = bare, lengthless = nil, kind = "response",
  }
end

local BODIED <const>, BARE <const> = grammar(false), grammar(true)

local record H1
  --- A request to send.
  record Request
    method: string
    --- The path and query.
    target: string
    --- All header lines except Content-Length and Transfer-Encoding for a body, which the exchange writes.
    fields: {wire.Line}
    --- Whether a field asks for the connection to be closed.
    closing: boolean
    --- The body: nil, a complete string, or a Reader of `length` bytes (sent chunked when `length` is nil).
    body?: string | Stream.Reader
    length?: integer
    --- The peer address, used in failure messages.
    host: string
    port: integer
    limits: Meter.Limits
    --- Whether to send the whole body before reading any of the response, as needed when a script waits for the full
    --- request before replying.
    body_first: boolean
    --- Returns the connection and its parser to the pool for reuse once the response has been read to the end.
    give_back: function(conn: Net.Conn, parser: wire.Parser)
  end

  --- A response whose head is read.
  record Answer
    status: integer
    --- Headers keyed by lowercase name. Repeated values are joined with ", ", except Set-Cookie values, which are
    --- joined with "\n".
    headers: {string:string}
    --- The first Location that is not empty.
    location?: string
    --- Remaining body bytes when the connection can be reused after the body ends, or `math.maxinteger` for a chunked
    --- body (unknown size). Nil when the connection will close afterward, so draining is unnecessary.
    left?: integer
    --- The response body reader. Its connection is closed or returned to the pool at EOF or on `close`.
    body: Stream.Reader
    --- Returns the failure from sending a Reader request body, if any. Nil for requests without a Reader body.
    unsent?: function(): Failure?
  end
end

--- State of a request body sent while reading the response: either from its own task, or (outside a task) by writing
--- pieces of `text` between reads.
local record Sending
  mut task?: Poll.Task
  --- The body sent without a task, and the index of the first unwritten byte.
  text?: string
  mut at: integer
  --- The whole body is written.
  mut whole: boolean
  --- No more of it will be written, whole or not.
  mut ended: boolean
  --- The exchange is over, so any error the sending task hits now is ignored.
  mut over: boolean
  --- Why the body failed.
  mut trouble?: Failure
end

--- Returns whether a signal caught by the innermost [`Signal.guard`] is pending. Outside a task, this interrupts the
--- call even when it does not need to wait.
local function interrupted(tasked: boolean): boolean
  return not tasked and process.child_signal_caught()
end

--- One exchange: its connection, and the response as it is read.
local class Exchange is Stream.Reader
  conn: Net.Conn
  request: H1.Request
  meter: Meter.Gauge
  mut steps: wire.Parser
  --- The last chunk read, and the index of the first unread byte in it.
  mut chunk: string
  mut at: integer
  --- The peer ended its side.
  mut ended: boolean
  --- The final response's status, once its head is read; 0 before.
  mut status: integer
  --- Whether any byte of a response has come.
  mut answered: boolean
  --- The response allows another request on its connection.
  mut keep: boolean
  mut sending?: Sending
  mut state: string
  mut failure?: Failure
  skip?: function(Exchange, n: integer): (true) | (nil, Failure)

  --- Writes as much of `text` as the connection accepts immediately and returns the byte count, or nil if the
  --- connection accepts no more.
  function offer(self, sending: Sending, text: string): integer?
    local took, _ = self.conn:offer(text, sending.at, math.min(sending.at + PIECE - 1, #text))
    if took == nil then
      sending.ended = true
      return nil
    end
    sending.at = sending.at + took
    sending.whole = sending.at > #text and not self.conn:unsent()
    sending.ended = sending.whole
    self.meter.moved = self.meter.moved + took
    return took
  end

  --- Waits within the request's limits for the request body to finish sending. A server may respond before reading
  --- the whole body, so an early response does not mean the rest can be skipped.
  function drain(self, sending: Sending): (true) | (nil, Failure)
    local meter = self.meter
    local now = Clock.monotonic_ns()
    meter:enter(now)
    while not sending.ended do
      local held, late = meter:holds(now)
      if not held then return nil, late end
      local text, task = sending.text, sending.task
      local waited, why: (true)?, Failure? = true, nil
      if text ~= nil then
        if self:offer(sending, text) == 0 and not sending.ended then
          waited, why = self.conn:stirred(false, meter:patience(now))
        end
      elseif task ~= nil and Poll.in_task() then
        waited, why = task:join(meter:patience(now))
      else
        -- The run that was sending it raised, and ended the task.
        break
      end
      if self.state ~= "open" then return nil, Failure.new("http: the response is closed") end
      if not waited and why!.kind ~= "timeout" then
        meter:leave()
        return nil, why!
      end
      now = Clock.monotonic_ns()
    end
    meter:leave()
    if sending.trouble ~= nil then return nil, sending.trouble! end
    if not sending.whole then
      return nil, Failure.new("the server answered, and took only part of the request's body")
    end
    return true
  end

  --- Reads the next bytes from the peer, returning `false` at EOF or a "timeout" failure after `patience`, like the
  --- connection's `read`. If a body is being sent without a task, writes pieces of it meanwhile and stops sending if
  --- the connection refuses more.
  function next_bytes(self, patience: integer?): (string | false) | (nil, Failure)
    local conn, sending = self.conn, self.sending
    local text = sending and sending.text
    if sending == nil or text == nil or sending.ended then
      conn:set_timeout(patience)
      return conn:read()
    end
    conn:set_timeout(0)
    local took = self:offer(sending, text)
    local chunk, why = conn:read()
    if chunk ~= nil then return chunk end
    if why.kind ~= "timeout" then return nil, why end
    if took == 0 then
      local stirred, still = conn:stirred(true, patience)
      if not stirred then return nil, still end
    end
    return nil, why
  end

  --- Reads the next bytes from the peer, or `false` at EOF, waiting within the request's limits.
  function fill(self): (string | false) | (nil, Failure)
    local meter = self.meter
    local now = Clock.monotonic_ns()
    meter:enter(now)
    while true do
      local held, late = meter:holds(now)
      if not held then return nil, late end
      local chunk, why = self:next_bytes(meter:patience(now))
      if chunk ~= nil then
        if chunk ~= false then meter.moved = meter.moved + #chunk end
        meter:leave()
        return chunk
      end
      if why.kind ~= "timeout" then
        meter:leave()
        return nil, why
      end
      now = Clock.monotonic_ns()
    end
  end

  --- Returns whether a read failure `why` may be the end of a refusal. A server that responds to a request without
  --- reading its body and closes the connection resets it once the response is read. Because the client cannot tell
  --- how much the server read, any request with a body qualifies, except over TLS, which marks the end of the
  --- response.
  function refused(self, why: Failure): boolean
    local body, sending = self.request.body, self.sending
    return self.status >= 400 and body ~= nil and body ~= "" and why.kind ~= "timeout" and why.kind ~= "cancelled" and
      (sending == nil or sending.trouble == nil) and self.conn:tls() == nil
  end

  --- Returns the next parser event other than `more`, capping body pieces at `most` bytes when given.
  function step(self, most?: integer): (wire.Event) | (nil, Failure)
    while true do
      local step = self.steps:feed(self.chunk, self.at, most)
      self.at = step.next
      if step.step ~= "more" then return step end
      local chunk, why = self:fill()
      if chunk == nil then
        if self:refused(why) then
          self.ended = true
          local last = self.steps:finish()
          if last.step == "done" then return last end
        end
        return nil, why
      end
      if chunk == false then
        self.ended = true
        return self.steps:finish()
      end
      self.answered = true
      self.chunk, self.at = chunk, 1
    end
  end

  --- Stops the task that writes the body, if one still does.
  function hush(self)
    local sending = self.sending
    if sending == nil or sending.whole then return end
    sending.over = true
    sending.ended = true
    local task = sending.task
    if task ~= nil then task:cancel() end
  end

  --- Marks the exchange failed and aborts its connection so every later read returns the same failure. If sending the
  --- request body failed, that failure takes precedence.
  function fail(self, why: Failure): Failure
    local sending = self.sending
    local trouble = why
    if sending ~= nil and sending.trouble ~= nil then
      trouble = sending.trouble!
    elseif why.kind ~= "timeout" and why.kind ~= "cancelled" then
      -- A refusal cut short still says why the request failed.
      local answered = if self.status >= 400 then (", after the server answered %d"):format(self.status) else "" end
      trouble = Failure.within(why,
        ("http: the connection to %s port %d failed%s"):format(self.request.host, self.request.port, answered))
    end
    self.state, self.failure = "failed", trouble
    self:hush()
    local _, _ = self.conn:abort()
    return trouble
  end

  --- Ends the exchange when the response finishes. Returns the connection to the pool if reusable; otherwise closes
  --- it (when the response forbids reuse, unexpected trailing bytes follow, or the server responded before the whole
  --- request was sent).
  function settle(self)
    self.state = "done"
    local sending = self.sending
    local sent = sending == nil or sending.whole
    self:hush()
    if self.keep and sent and not self.ended and self.at > #self.chunk then
      -- Reset here so a pooled connection does not retain the previous head.
      self.steps:again(BODIED)
      self.request.give_back(self.conn, self.steps)
    else
      local _, _ = self.conn:close()
    end
    self.chunk = ""
  end

  --- Returns the next piece of the body, at most `max_bytes` bytes.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes <= 0 then
      error("http: read's max_bytes must be positive", 2)
    end
    if self.state == "closed" then return nil, Failure.new("http: the response is closed") end
    -- The reader may run in a task even when the sender did not.
    local tasked = Poll.in_task()
    if interrupted(tasked) then return nil, Failure.cancelled(Poll.INTERRUPTED) end
    local piece = ""
    while piece == "" do
      if self.state == "failed" then return nil, self.failure! end
      if self.state == "done" then return false end
      -- A request whose body failed has failed even if the server responded.
      local sending = self.sending
      local trouble = sending and sending.trouble
      if trouble ~= nil then return nil, self:fail(trouble) end
      local step, why = self:step(max_bytes)
      -- Closed by another task while this one waited.
      if self.state == "closed" then return nil, Failure.new("http: the response is closed") end
      if step == nil then
        -- A signal interrupts only this call, not the response: outside a task, the caller may keep reading.
        if why.kind == "cancelled" and not tasked then return nil, why end
        return nil, self:fail(why)
      end
      if step.step == "data" then
        piece = step.piece or ""
      elseif step.step == "done" then
        if sending ~= nil and not sending.whole and self.status // 100 == 2 then
          local gone, unsent = self:drain(sending)
          if self.state == "closed" then return nil, Failure.new("http: the response is closed") end
          if not gone then
            if unsent.kind == "cancelled" and not tasked then return nil, unsent end
            return nil, self:fail(unsent)
          end
        end
        self:settle()
      else
        return nil, self:fail(Failure.new("a malformed response: " .. step.reason))
      end
    end
    return piece
  end

  --- Closes the response, and closes its connection if the body was not read to the end.
  function close(self): (true) | (nil, Failure)
    local open = self.state == "open"
    self.state, self.chunk = "closed", ""
    if open then
      self:hush()
      local _, _ = self.conn:abort()
    end
    return true
  end
end

--- Writes `text` a piece at a time from its own task. Returns false if the connection stops accepting data.
local function push(conn: Net.Conn, meter: Meter.Gauge, text: string): boolean
  local at = 1
  while at <= #text do
    local to = math.min(at + PIECE - 1, #text)
    -- Enforce the request deadline here in case the reader is gone. The reader sets its own timeout, since each call
    -- uses the timeout set when it starts.
    local rest = Clock.left(meter.limits.deadline)
    conn:set_timeout(if rest ~= nil then math.min(rest, Poll.MOST_NS) else nil end)
    local wrote, _ = conn:write_span(text, at, to)
    if not wrote then return false end
    meter.moved = meter.moved + (to - at + 1)
    at = to + 1
  end
  return true
end

--- Writes `body` and records the outcome in `sending`. A write error does not fail the request on its own: the server
--- may have responded and closed, and otherwise the read waiting for a response fails.
local function send_body(conn: Net.Conn, meter: Meter.Gauge, body: string | Stream.Reader, length: integer?, sending: Sending)
  if body is string then
    sending.whole = push(conn, meter, body)
    sending.ended = true
    return
  end
  local upload = Upload.body(body, length)
  local whole: boolean? = nil
  while whole == nil and upload.trouble == nil do
    meter:ask()
    local chunk, _ = upload:read()
    meter:given()
    if chunk == false then
      whole = true
    elseif chunk ~= nil then
      if length == nil then chunk = ("%x\r\n"):format(#chunk) .. chunk .. "\r\n" end
      if not push(conn, meter, chunk) then whole = false end
    end
  end
  if whole == true and length == nil then whole = push(conn, meter, "0\r\n\r\n") end
  if whole ~= nil then
    sending.whole = whole
  elseif not sending.over then
    sending.trouble = upload.trouble
    -- Abort before the body ends so the server does not treat it as complete and the exchange's read ends.
    local _, _ = conn:abort()
  end
  sending.ended = true
end

--- Returns the response headers as described in [`H1.Answer.headers`], and the first non-empty Location value.
local function headers_of(response: wire.Parsed): {string:string}, string?
  -- The parser is done with them.
  local headers, repeated = response.headers, response.repeated
  Fields.part_cookies(headers, repeated)
  for _, value in ipairs(repeated["location"] or {}) do
    if value ~= "" then return headers, value end
  end
  local location = headers["location"]
  return headers, if location ~= "" and repeated["location"] == nil then location else nil end
end

--- Returns a response parser for `method`. Reuses `fresh` (assumed to be reset to `BODIED`) when given.
local function steps_for(method: string, fresh: wire.Parser?): wire.Parser
  if fresh == nil then return wire.parser(if method == "HEAD" then BARE else BODIED end) end
  if method == "HEAD" then fresh:again(BARE) end
  return fresh
end

--- Returns [`H1.Answer.left`] for `response`, whose head `e` has read.
local function left_of(e: Exchange, response: wire.Parsed): integer?
  if not e.keep then return nil end
  local status = e.status
  if e.request.method == "HEAD" or status == 204 or status == 304 then return 0 end
  if response.headers["transfer-encoding"] ~= nil then return math.maxinteger end
  return Fields.length(response.headers["content-length"] or "")
end

--- Reads `e` past any interim responses to the final response head and returns it. Returns nil and a failure if the
--- exchange fails.
local function heard(e: Exchange, wrote: boolean, tasked: boolean): (H1.Answer) | (nil, Failure)
  for _ = 0, MOST_INTERIM do
    if interrupted(tasked) then return nil, e:fail(Failure.cancelled(Poll.INTERRUPTED)) end
    local step, why = e:step()
    if step == nil then return nil, e:fail(why) end
    local response = if step.step == "head" then e.steps:message() else nil end
    if response == nil then
      if step.step == "empty" then
        return nil, e:fail(Failure.new("the server closed it with no response"))
      end
      return nil, e:fail(Failure.new("a malformed response: " .. step.reason))
    end
    -- The parser refuses a status that is not three digits.
    local status = assert(math.tointeger(tonumber(response.second)), "a status the parser took is a number")
    if status == 101 then
      return nil, e:fail(Failure.new("the server switched to a protocol no one asked for"))
    end
    if status >= 200 then
      e.status = status
      local connection = response.headers["connection"]
      -- Nothing more can go over a connection that refused a write.
      e.keep = wrote and response.protocol == "HTTP/1.1" and not e.request.closing and
        not Fields.lists(connection, "close")
      local headers, location = headers_of(response)
      local sending = e.sending
      local unsent: (function(): Failure?)? = nil
      if sending ~= nil then unsent = function(): Failure? return sending.trouble end end
      return { status = status, headers = headers, location = location, left = left_of(e, response), body = e, unsent = unsent }
    end
    -- An interim response is its head alone.
    local over, unread = e:step()
    if over == nil then return nil, e:fail(unread) end
    e.steps:again(if e.request.method == "HEAD" then BARE else BODIED end)
  end
  return nil, e:fail(Failure.new("the server sent interim responses without end"))
end

--- Closes an exchange's connection and body-writing task if the task is killed or raises before the response head
--- arrives.
local class Opening
  mut exchange?: Exchange

  function __close(self)
    local e = self.exchange
    if e ~= nil and e.state == "open" then local _, _ = e:close() end
  end
end

--- Sends `request` over `conn` and reads the final response head. On failure, closes `conn` and returns nil, a
--- failure, and whether the connection ended before any response byte arrived. This catches a kept connection the
--- server closed as the request went out. Outside a task, the call blocks its thread and ends if its guard catches a
--- signal. `parser` is the value [`give_back`] received with `conn`, or nil for a new connection.
function H1.send(conn: Net.Conn, request: H1.Request, parser?: wire.Parser): (H1.Answer) | (nil, Failure, boolean)
  local body = request.body
  local fields = request.fields
  local tasked = Poll.in_task()
  -- Also where there is no way to write and read in turns.
  local body_first = request.body_first or not (tasked or conn:turns())
  local first: string? = nil
  if body ~= nil then
    local length = if body is string then #body else request.length end
    local framed: mut {wire.Line} = { table.unpack(fields) }
    framed[#framed + 1] = if length ~= nil then { name = "Content-Length", value = tostring(length) }
      else { name = "Transfer-Encoding", value = "chunked" } end
    fields = framed
    if body is string and (#body <= WRITTEN_FIRST or body_first) then first = body end
  end
  local head, unwritable = wire.request_head(request.method, request.target, fields)
  if head == nil then
    local _, _ = conn:close()
    return nil, Failure.within(unwritable, "http: cannot send the request"), false
  end
  local now = Clock.monotonic_ns()
  local limits = request.limits
  local meter = Meter.new(limits, now)
  local e: Exchange = {
    conn = conn, request = request, meter = meter,
    steps = steps_for(request.method, parser), chunk = "", at = 1, ended = false, status = 0, answered = false, keep = false,
    sending = nil, state = "open", failure = nil, skip = nil,
  }
  local opening <close>: Opening = { exchange = e }
  -- Before anything goes: a request refused for a signal is not sent.
  if interrupted(tasked) then return nil, e:fail(Failure.cancelled(Poll.INTERRUPTED)), false end
  -- One write, which the peer must take within a stall's time.
  local most: integer? = if meter.window ~= nil then limits.low_speed_ns else nil end
  local rest = Clock.left(limits.deadline)
  if rest ~= nil and (most == nil or rest < most) then most = rest end
  conn:set_timeout(if most ~= nil then math.min(most, Poll.MOST_NS) else nil end)
  local wrote, unsent = conn:write(head .. (first or ""))
  -- The body's bytes, not the head's: a server that never answers a GET
  -- has moved nothing from the start.
  if wrote then meter.moved = #(first or "") end
  meter:leave()
  if not wrote then
    -- The server may have responded before closing; that response says more than the write failure. A write cut by a
    -- limit returns immediately.
    if unsent.kind == "timeout" then
      local _, late = meter:holds(Clock.monotonic_ns())
      unsent = late or Failure.timeout(Meter.TOO_LONG)
    end
    if unsent.kind == "timeout" or unsent.kind == "cancelled" then
      return nil, e:fail(unsent), false
    end
    if body ~= nil and body ~= "" then
      e.sending = { text = nil, at = 1, whole = false, ended = true, over = false }
    end
  elseif body ~= nil and first == nil then
    local by_turns: string? = if body is string and not tasked then body else nil end
    local sending: Sending = { text = by_turns, at = 1, whole = false, ended = false, over = false }
    e.sending = sending
    if body_first then
      send_body(conn, meter, body, request.length, sending)
    elseif by_turns == nil then
      sending.task = Poll.spawn(function() send_body(conn, meter, body, request.length, sending) end)
    end
  end
  local answer, why = heard(e, wrote == true, tasked)
  if answer == nil then
    return nil, why, not e.answered and why.kind ~= "timeout" and why.kind ~= "cancelled"
  end
  opening.exchange = nil
  return answer
end

return H1
