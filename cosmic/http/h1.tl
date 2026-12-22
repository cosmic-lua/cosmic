--- Internal: one HTTP/1.1 exchange over a [`Net.Conn`]: a request
--- written, its response's head read, and the body read as the caller
--- asks. [`cosmic.http.fetch`] opens the connections, follows the
--- redirects and keeps the connections an exchange leaves whole.
---
--- The response is read by [`cosmic.http.wire`], the one HTTP/1.1
--- grammar. Every wait is the caller's own: no task runs for a response,
--- but one that writes a body too large to write before reading.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Upload = require("cosmic.http.upload")
local wire = require("cosmic.http.wire")
local type Net = require("cosmic.net")

--- The raw process table, for whether a signal waits to be read.
local process = require("internal.cosmic.process")

--- The longest stretch the transfer rate is averaged over, as curl's:
--- a body that comes in bursts is not slow between two of them.
local WINDOW_NS <const> = Clock.seconds(5)

--- The most one write of a body sends, and so what a connection must
--- take within the stall guard's time to count as moving.
local PIECE <const> = 16 * 1024

--- The largest body written whole before the response is read. A larger
--- one goes from a task, so that a server which answers without reading
--- it (a 413) is heard.
local WRITTEN_FIRST <const> = 64 * 1024

--- The most bytes, header lines and interim (1xx) responses read before
--- the final response's body, as curl bounds them.
local HEAD_BYTES <const> = 300 * 1024
local MOST_HEADERS <const> = 5000
local MOST_INTERIM <const> = 100

--- What a response may be: `bare` is one to a HEAD.
local function grammar(bare: boolean): wire.Grammar
  return {
    accepted = { ["HTTP/1.1"] = true, ["HTTP/1.0"] = true }, head_bytes = HEAD_BYTES, line_bytes = HEAD_BYTES,
    max_headers = MOST_HEADERS, body_bytes = math.maxinteger, head_only = bare, lengthless = nil, kind = "response",
  }
end

local BODIED <const>, BARE <const> = grammar(false), grammar(true)

local record H1
  --- What an exchange may take.
  record Limits
    --- The [`Clock.monotonic_ns`] the whole request ends at; nil for none.
    deadline?: integer
    --- The least bytes a second a transfer moves, over `low_speed_ns`
    --- straight; either 0 for no such limit.
    low_speed_bytes: integer
    low_speed_ns: integer
  end

  --- A request to send.
  record Request
    method: string
    --- The path and query.
    target: string
    --- Every header line, but a body's Content-Length or
    --- Transfer-Encoding, which the exchange writes.
    fields: {wire.Line}
    --- Whether a field asks for the connection to be closed.
    closing: boolean
    --- The body: none, all of it, or a Reader of `length` bytes, sent
    --- chunked where that is nil.
    body?: string | Stream.Reader
    length?: integer
    --- The peer, for a failure.
    host: string
    port: integer
    limits: H1.Limits
    --- Whether the whole body goes before any of the response is read: a
    --- script's reply waits for the request it answers.
    body_first: boolean
    --- Takes the connection back once the response is read to its end
    --- and another request may go over it, with the parser that read it,
    --- for the next one's.
    give_back: function(conn: Net.Conn, parser: wire.Parser)
  end

  --- A response whose head is read.
  record Answer
    status: integer
    --- By lowercased name, a repeated one's values joined with ", ",
    --- Set-Cookie's with "\n".
    headers: {string:string}
    --- The first Location that is not empty.
    location?: string
    --- How many bytes the body has still to come, where its end leaves
    --- the connection to another request: `math.maxinteger` for a chunked
    --- one, which says no size. Nil where the connection is closed after
    --- it, so there is nothing to read it for.
    left?: integer
    --- The body, and the connection it comes over: closed, or given
    --- back, at its end or at `close`.
    body: Stream.Reader
    --- Why the request's body, a Reader, has failed so far, if it has; nil
    --- for a request with none.
    unsent?: function(): Failure?
  end
end

--- Why a request took longer than its limits allow.
local TOO_LONG <const> = "http: the request took longer than opts.timeout_ns"

--- How much a transfer moved, against its [`H1.Limits`]. Time counts
--- only while the exchange waits for the peer: a caller that reads
--- slowly, or a body that is slow to come from it, is no stall.
local class Meter
  limits: H1.Limits
  --- The stretch one average covers; nil with no stall guard.
  window?: integer
  --- The bytes moved, both ways.
  mut moved: integer
  --- When the stretch being averaged began, and `moved` then.
  mut since: integer
  mut before: integer
  --- How long, straight, the stretches before it were too slow.
  mut slow_ns: integer
  --- When the last wait ended.
  mut left: integer

  --- A wait begins, at `now`.
  function enter(self, now: integer)
    self.since = self.since + (now - self.left)
  end

  --- A wait ends.
  function leave(self)
    self.left = Clock.monotonic_ns()
  end

  --- Forgets the time so far, which was not the peer's.
  function excuse(self, now: integer)
    self.since, self.before, self.slow_ns = now, self.moved, 0
  end

  --- The failure of a transfer past a limit at `now`, or nil.
  function late(self, now: integer): Failure?
    local limits = self.limits
    local deadline = limits.deadline
    if deadline ~= nil and now >= deadline then return Failure.timeout(TOO_LONG) end
    local window = self.window
    if window == nil or now - self.since < window then return nil end
    local seconds = (now - self.since) / 1e9
    if (self.moved - self.before) / seconds < limits.low_speed_bytes then
      self.slow_ns = self.slow_ns + (now - self.since)
    else
      self.slow_ns = 0
    end
    self.since, self.before = now, self.moved
    if self.slow_ns < limits.low_speed_ns then return nil end
    return Failure.timeout(("http: the transfer moved under opts.low_speed_bytes, %d a second, for %g s")
        :format(limits.low_speed_bytes, limits.low_speed_ns / 1e9))
  end

  --- How long, from `now`, a wait may last before [`late`] has anything
  --- new to say; nil for ever.
  function patience(self, now: integer): integer?
    local rest: integer? = nil
    local window = self.window
    if window ~= nil then rest = self.since + window - now end
    local deadline = self.limits.deadline
    if deadline ~= nil and (rest == nil or deadline - now < rest) then rest = deadline - now end
    if rest == nil then return nil end
    return math.max(1, math.min(rest, Poll.MOST_NS))
  end
end

--- A body on its way while the response is read: from a task of its
--- own, or, where the caller is no task, a piece of `text` at a time
--- between two reads.
local record Sending
  mut task?: Poll.Task
  --- The body sent with no task, and where in it the bytes not yet
  --- written begin.
  text?: string
  mut at: integer
  --- The whole body is written.
  mut whole: boolean
  --- No more of it will be written, whole or not.
  mut ended: boolean
  --- The exchange is over: what the task meets now is no failure.
  mut over: boolean
  --- The task waits for the caller's Reader, not for the peer.
  mut asking: boolean
  --- Why the body failed.
  mut trouble?: Failure
end

--- Whether a signal waits that the innermost [`Signal.guard`] caught and
--- has not read, which ends a call of a caller that is no task even where
--- it has nothing to wait for.
local function interrupted(tasked: boolean): boolean
  return not tasked and process.child_signal_caught()
end

--- One exchange: its connection, and the response as it is read.
local class Exchange is Stream.Reader
  conn: Net.Conn
  request: H1.Request
  meter: Meter
  mut steps: wire.Parser
  --- The chunk last read, and where in it the bytes not yet taken begin.
  mut chunk: string
  mut at: integer
  --- What a read's `max_bytes` left of a piece of the body.
  mut spare: string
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

  --- Writes what the connection takes at once of `text`, and returns
  --- how much; nil where it takes no more at all.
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

  --- Waits, within the request's limits, for the body to have gone: a
  --- server may take a request before it has read all of it, and its
  --- answer is no sign that the rest did not matter.
  function drain(self, sending: Sending): (true) | (nil, Failure)
    local meter = self.meter
    local now = Clock.monotonic_ns()
    meter:enter(now)
    while not sending.ended do
      if sending.asking then meter:excuse(now) end
      local late = meter:late(now)
      if late ~= nil then return nil, late end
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

  --- What the peer sent, `false` at its end, or a "timeout" after
  --- `patience`, as the connection's `read`; a body with no task to write
  --- it goes meanwhile, and one the connection takes no more of is left.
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

  --- The next bytes from the peer, `false` at its end, waiting within
  --- the request's limits.
  function fill(self): (string | false) | (nil, Failure)
    local meter = self.meter
    local now = Clock.monotonic_ns()
    meter:enter(now)
    while true do
      local sending = self.sending
      if sending ~= nil and sending.asking then meter:excuse(now) end
      local late = meter:late(now)
      if late ~= nil then return nil, late end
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

  --- Whether a read that failed for `why` may be the end of a refusal: a
  --- server that answers a request without reading its body, and closes,
  --- resets the connection once its answer is read. What the server read is
  --- not known here, so any request with a body is taken so. Not over TLS,
  --- which says where the answer ends.
  function refused(self, why: Failure): boolean
    local body, sending = self.request.body, self.sending
    return self.status >= 400 and body ~= nil and body ~= "" and why.kind ~= "timeout" and why.kind ~= "cancelled" and
      (sending == nil or sending.trouble == nil) and self.conn:tls() == nil
  end

  --- The next step of the response but `more`.
  function step(self): (wire.Event) | (nil, Failure)
    while true do
      local step = self.steps:feed(self.chunk, self.at)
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

  --- Ends the exchange as failed, and its connection with it: every
  --- read after gives the same failure. A body that failed is why the
  --- rest did.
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

  --- Ends the exchange at its response's end: the connection goes back
  --- where another request may use it, and is closed where the response
  --- says not, where bytes no request asked for follow it, and where the
  --- request was answered before all of it was sent.
  function settle(self)
    self.state = "done"
    local sending = self.sending
    local sent = sending == nil or sending.whole
    self:hush()
    if self.keep and sent and not self.ended and self.at > #self.chunk then
      -- Begun again here, so that a connection kept holds no head.
      self.steps:again(BODIED)
      self.request.give_back(self.conn, self.steps)
    else
      local _, _ = self.conn:close()
    end
    self.chunk = ""
  end

  --- The next piece of the body, at most `max_bytes`.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes <= 0 then
      error("http: read's max_bytes must be positive", 2)
    end
    if self.state == "closed" then return nil, Failure.new("http: the response is closed") end
    -- The reader may be a task where the caller that sent was none.
    local tasked = Poll.in_task()
    if interrupted(tasked) then return nil, Failure.cancelled(Poll.INTERRUPTED) end
    local piece = self.spare
    while piece == "" do
      if self.state == "failed" then return nil, self.failure! end
      if self.state == "done" then return false end
      -- A request whose body failed has failed, though it was answered.
      local sending = self.sending
      local trouble = sending and sending.trouble
      if trouble ~= nil then return nil, self:fail(trouble) end
      local step, why = self:step()
      -- Closed by another task while this one waited.
      if self.state == "closed" then return nil, Failure.new("http: the response is closed") end
      if step == nil then
        -- A signal ends the call, not the response: the caller is no task,
        -- and may read on.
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
    if max_bytes ~= nil and #piece > max_bytes then
      self.spare = piece:sub(max_bytes + 1)
      return piece:sub(1, max_bytes)
    end
    self.spare = ""
    return piece
  end

  --- Closes the response, and its connection where the body was not
  --- read to its end.
  function close(self): (true) | (nil, Failure)
    local open = self.state == "open"
    self.state, self.spare, self.chunk = "closed", "", ""
    if open then
      self:hush()
      local _, _ = self.conn:abort()
    end
    return true
  end
end

--- Writes `text` a piece at a time from a task of its own.
--- False once the connection takes no more.
local function push(conn: Net.Conn, meter: Meter, text: string): boolean
  local at = 1
  while at <= #text do
    local to = math.min(at + PIECE - 1, #text)
    -- The request's end alone, which nothing else may be left to keep
    -- where the reader is gone. The reader sets the same limit for
    -- itself: a call takes the one set as it begins.
    local rest = Clock.left(meter.limits.deadline)
    conn:set_timeout(if rest ~= nil then math.min(rest, Poll.MOST_NS) else nil end)
    local wrote, _ = conn:write_span(text, at, to)
    if not wrote then return false end
    meter.moved = meter.moved + (to - at + 1)
    at = to + 1
  end
  return true
end

--- Writes `body`, and says in `sending` how it ended. A write that fails is no failure
--- of the request's: the server may have answered and closed, which the
--- response says, and else the read that waits for one fails.
local function send_body(conn: Net.Conn, meter: Meter, body: string | Stream.Reader, length: integer?, sending: Sending)
  if body is string then
    sending.whole = push(conn, meter, body)
    sending.ended = true
    return
  end
  sending.asking = true
  local whole, trouble = Upload.pour(body, length, function(chunk: string): boolean
    if chunk == "" then return true end
    if length == nil then chunk = ("%x\r\n"):format(#chunk) .. chunk .. "\r\n" end
    sending.asking = false
    local wrote = push(conn, meter, chunk)
    sending.asking = true
    return wrote
  end)
  sending.asking = false
  if whole == true and length == nil then whole = push(conn, meter, "0\r\n\r\n") end
  if whole ~= nil then
    sending.whole = whole
  elseif not sending.over then
    sending.trouble = trouble
    -- Before the body's end, so the server never takes it as whole,
    -- and the exchange's read ends.
    local _, _ = conn:abort()
  end
  sending.ended = true
end

--- Whether `value`, a Connection header's, asks for the connection to be
--- closed.
function H1.closes(value: string): boolean
  for item in value:gmatch("[^,]+") do
    if Fields.trim(item):lower() == "close" then return true end
  end
  return false
end

--- The response's headers as [`H1.Answer.headers`] says, and its first
--- Location that is not empty.
local function headers_of(response: wire.Parsed): {string:string}, string?
  -- The parser is done with them.
  local headers, repeated = response.headers, response.repeated
  local cookies = repeated["set-cookie"]
  if cookies ~= nil then headers["set-cookie"] = table.concat(cookies, "\n") end
  for _, value in ipairs(repeated["location"] or {}) do
    if value ~= "" then return headers, value end
  end
  local location = headers["location"]
  return headers, if location ~= "" and repeated["location"] == nil then location else nil end
end

--- A reader of one response to `method`: `fresh`, one that begins with
--- `BODIED`, where there is one.
local function steps_for(method: string, fresh: wire.Parser?): wire.Parser
  if fresh == nil then return wire.parser(if method == "HEAD" then BARE else BODIED end) end
  if method == "HEAD" then fresh:again(BARE) end
  return fresh
end

--- [`H1.Answer.left`] of `response`, whose head `e` has read.
local function left_of(e: Exchange, response: wire.Parsed): integer?
  if not e.keep then return nil end
  local status = e.status
  if e.request.method == "HEAD" or status == 204 or status == 304 then return 0 end
  if response.headers["transfer-encoding"] ~= nil then return math.maxinteger end
  return Fields.length(response.headers["content-length"] or "")
end

--- Reads `e` to its final response's head, past each interim one, and
--- returns it. Nil and why, the exchange failed.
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
        (connection == nil or not H1.closes(connection))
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

--- Ends an exchange whose head has not come where its task is killed or
--- raises: its connection, and the task that writes its body.
local class Opening
  mut exchange?: Exchange

  function __close(self)
    local e = self.exchange
    if e ~= nil and e.state == "open" then local _, _ = e:close() end
  end
end

--- Sends `request` over `conn` and reads the final response's head. Nil
--- and why otherwise, the connection closed, and whether it ended with
--- no byte of a response: a kept connection the server closed as the
--- request went. A caller that is no task holds its thread, and a signal
--- its guard caught ends the call. `parser` is what
--- [`give_back`] was handed with `conn`, nil for a new connection.
function H1.send(conn: Net.Conn, request: H1.Request, parser?: wire.Parser): (H1.Answer) | (nil, Failure, boolean)
  local body = request.body
  local fields = request.fields
  local first: string? = nil
  if body ~= nil then
    local length = if body is string then #body else request.length end
    local framed: mut {wire.Line} = { table.unpack(fields) }
    framed[#framed + 1] = if length ~= nil then { name = "Content-Length", value = tostring(length) }
      else { name = "Transfer-Encoding", value = "chunked" } end
    fields = framed
    if body is string and (#body <= WRITTEN_FIRST or request.body_first) then first = body end
  end
  local head, unwritable = wire.request_head(request.method, request.target, fields)
  if head == nil then
    local _, _ = conn:close()
    return nil, Failure.within(unwritable, "http: cannot send the request"), false
  end
  local now, tasked = Clock.monotonic_ns(), Poll.in_task()
  local limits = request.limits
  local guarded = limits.low_speed_bytes > 0 and limits.low_speed_ns > 0
  local window: integer? = if guarded then math.min(WINDOW_NS, limits.low_speed_ns) else nil end
  local meter: Meter = { limits = limits, window = window, moved = 0, since = now, before = 0, slow_ns = 0, left = now }
  local e: Exchange = {
    conn = conn, request = request, meter = meter,
    steps = steps_for(request.method, parser), chunk = "", at = 1, spare = "", ended = false, status = 0, answered = false, keep = false,
    sending = nil, state = "open", failure = nil, skip = nil,
  }
  local opening <close>: Opening = { exchange = e }
  -- Before anything goes: a request refused for a signal is not sent.
  if interrupted(tasked) then return nil, e:fail(Failure.cancelled(Poll.INTERRUPTED)), false end
  -- One write, which the peer must take within a stall's time.
  local most: integer? = if guarded then limits.low_speed_ns else nil end
  local rest = Clock.left(limits.deadline)
  if rest ~= nil and (most == nil or rest < most) then most = rest end
  conn:set_timeout(if most ~= nil then math.min(most, Poll.MOST_NS) else nil end)
  local wrote, unsent = conn:write(head .. (first or ""))
  -- The body's bytes, not the head's: a server that never answers a GET
  -- has moved nothing from the start.
  if wrote then meter.moved = #(first or "") end
  meter:leave()
  if not wrote then
    -- The server may have answered before it closed; that answer says
    -- more than the write's failure. A write cut by a limit does not.
    if unsent.kind == "timeout" then
      unsent = meter:late(Clock.monotonic_ns()) or Failure.timeout(TOO_LONG)
    end
    if unsent.kind == "timeout" or unsent.kind == "cancelled" then
      return nil, e:fail(unsent), false
    end
    if body ~= nil and body ~= "" then
      e.sending = { text = nil, at = 1, whole = false, ended = true, over = false, asking = false }
    end
  elseif body ~= nil and first == nil then
    local by_turns: string? = if body is string and not tasked then body else nil end
    local sending: Sending = { text = by_turns, at = 1, whole = false, ended = false, over = false, asking = false }
    e.sending = sending
    if request.body_first then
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
