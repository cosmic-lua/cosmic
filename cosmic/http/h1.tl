--- Internal: one HTTP/1.1 exchange over a [`Net.Conn`]: a request
--- written, its response's head read, and the body read as the caller
--- asks. [`cosmic.http.fetch`] opens the connections, follows the
--- redirects and keeps the connections an exchange leaves whole.
---
--- The response is read by [`cosmic.http.message`], the one HTTP/1.1
--- grammar. Every wait is the caller's own: no task runs for a response,
--- but one that writes a body too large to write before reading.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Message = require("cosmic.http.message")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Upload = require("cosmic.http.upload")
local type Net = require("cosmic.net")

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
    fields: {Message.Field}
    --- The body: none, all of it, or a Reader of `length` bytes, sent
    --- chunked where that is nil.
    body?: string | Stream.Reader
    length?: integer
    --- The peer, for a failure: "example.com port 80".
    peer: string
    limits: H1.Limits
    --- Takes the connection back once the response is read to its end
    --- and another request may go over it.
    give_back: function(conn: Net.Conn)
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
  end
end

--- Why a request took longer than its limits allow.
local TOO_LONG <const> = "http: the request took longer than opts.timeout_ns"

--- How much a transfer moved, against its [`H1.Limits`]. Time counts
--- only while the exchange waits for the peer: a caller that reads
--- slowly, or a body that is slow to come from it, is no stall.
local class Meter
  limits: H1.Limits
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

  --- The stretch one average covers; nil with no stall guard.
  function window(self): integer?
    local limits = self.limits
    if limits.low_speed_bytes == 0 or limits.low_speed_ns == 0 then return nil end
    return math.min(WINDOW_NS, limits.low_speed_ns)
  end

  --- The failure of a transfer past a limit at `now`, or nil.
  function late(self, now: integer): Failure?
    local limits = self.limits
    local deadline = limits.deadline
    if deadline ~= nil and now >= deadline then return Failure.timeout(TOO_LONG) end
    local window = self:window()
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
    local window = self:window()
    if window ~= nil then rest = self.since + window - now end
    local deadline = self.limits.deadline
    if deadline ~= nil and (rest == nil or deadline - now < rest) then rest = deadline - now end
    if rest == nil then return nil end
    return math.max(1, math.min(rest, Poll.MOST_NS))
  end
end

--- A body on its way from a task of its own.
local record Sending
  mut task?: Poll.Task
  --- The whole body is written.
  mut whole: boolean
  --- The exchange is over: what the task meets now is no failure.
  mut over: boolean
  --- The task waits for the caller's Reader, not for the peer.
  mut asking: boolean
  --- Why the body failed.
  mut trouble?: Failure
end

--- One exchange: its connection, and the response as it is read.
local class Exchange is Stream.Reader
  conn: Net.Conn
  request: H1.Request
  meter: Meter
  mut steps: Message.StepReader
  --- The chunk last read, and where in it the bytes not yet taken begin.
  mut chunk: string
  mut at: integer
  --- What a read's `max_bytes` left of a piece of the body.
  mut spare: string
  --- The peer ended its side.
  mut ended: boolean
  --- Whether any byte of a response has come.
  mut answered: boolean
  --- The response allows another request on its connection.
  mut keep: boolean
  mut sending?: Sending
  mut state: string
  mut failure?: Failure
  skip?: function(Exchange, n: integer): (true) | (nil, Failure)

  --- The next bytes from the peer, `false` at its end, waiting within
  --- the request's limits.
  function fill(self): (string | false) | (nil, Failure)
    local meter, conn = self.meter, self.conn
    local now = Clock.monotonic_ns()
    meter:enter(now)
    while true do
      local sending = self.sending
      if sending ~= nil and sending.asking then meter:excuse(now) end
      local late = meter:late(now)
      if late ~= nil then return nil, late end
      conn:set_timeout(meter:patience(now))
      local chunk, why = conn:read()
      if chunk ~= nil then
        if chunk ~= false then meter.moved = meter.moved + #chunk end
        meter:leave()
        return chunk
      end
      if why.kind ~= "timeout" then return nil, why end
      now = Clock.monotonic_ns()
    end
  end

  --- The next step of the response but `more`.
  function step(self): (Message.Step) | (nil, Failure)
    while true do
      local step = self.steps:feed(self.chunk, self.at)
      self.at = step.next
      if step.status ~= "more" then return step end
      local chunk, why = self:fill()
      if chunk == nil then return nil, why end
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
      trouble = Failure.within(why, "http: the connection to " .. self.request.peer .. " failed")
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
      self.request.give_back(self.conn)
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
      if step == nil then return nil, self:fail(why) end
      if step.status == "data" then
        piece = step.piece or ""
      elseif step.status == "done" then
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

--- Starts the task that writes `body`. A write that fails is no failure
--- of the request's: the server may have answered and closed, which the
--- response says, and else the read that waits for one fails.
local function send_from_task(conn: Net.Conn, meter: Meter, body: string | Stream.Reader, length: integer?): Sending
  local sending: Sending = { whole = false, over = false, asking = false }
  sending.task = Poll.spawn(function()
    if body is string then
      sending.whole = push(conn, meter, body)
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
  end)
  return sending
end

--- Whether `value`, a Connection header's, names `token`.
local function names_token(value: string, token: string): boolean
  for item in value:gmatch("[^,]+") do
    if Fields.trim(item):lower() == token then return true end
  end
  return false
end

--- The response's headers as [`H1.Answer.headers`] says, and its first
--- Location that is not empty.
local function headers_of(response: Message.Response): {string:string}, string?
  local headers: mut {string:string} = {}
  for name, value in pairs(response.headers) do
    headers[name] = value
  end
  local cookies = response.values["set-cookie"]
  if cookies ~= nil then headers["set-cookie"] = table.concat(cookies, "\n") end
  for _, value in ipairs(response.values["location"] or {}) do
    if value ~= "" then return headers, value end
  end
  return headers, nil
end

--- A reader of one response to `method`.
local function steps_for(method: string): Message.StepReader
  return Message.response_steps({
    head_bytes = HEAD_BYTES, line_bytes = HEAD_BYTES, max_headers = MOST_HEADERS, head_only = method == "HEAD",
  })
end

--- [`H1.Answer.left`] of `response`, whose head `e` has read.
local function left_of(e: Exchange, response: Message.Response): integer?
  if not e.keep then return nil end
  local status = response.status
  if e.request.method == "HEAD" or status == 204 or status == 304 then return 0 end
  if response.headers["transfer-encoding"] ~= nil then return math.maxinteger end
  return math.tointeger(tonumber(response.headers["content-length"] or ""))
end

--- Reads `e` to its final response's head, past each interim one, and
--- returns it. Nil and why, the exchange failed.
local function heard(e: Exchange, wrote: boolean): (H1.Answer) | (nil, Failure)
  for _ = 0, MOST_INTERIM do
    local step, why = e:step()
    if step == nil then return nil, e:fail(why) end
    local response = step.response
    if step.status ~= "head" or response == nil then
      if step.status == "empty" then
        return nil, e:fail(Failure.new("the server closed it with no response"))
      end
      return nil, e:fail(Failure.new("a malformed response: " .. step.reason))
    end
    local status = response.status
    if status == 101 then
      return nil, e:fail(Failure.new("the server switched to a protocol no one asked for"))
    end
    if status >= 200 then
      local connection = response.headers["connection"] or ""
      -- Nothing more can go over a connection that refused a write.
      e.keep = wrote and response.protocol == "HTTP/1.1" and not names_token(connection, "close")
      for _, field in ipairs(e.request.fields) do
        if field.name:lower() == "connection" and names_token(field.value, "close") then
          e.keep = false
        end
      end
      local headers, location = headers_of(response)
      return { status = status, headers = headers, location = location, left = left_of(e, response), body = e }
    end
    -- An interim response is its head alone.
    local over, unread = e:step()
    if over == nil then return nil, e:fail(unread) end
    e.steps = steps_for(e.request.method)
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
--- request went. In a task of [`Poll.run`].
function H1.send(conn: Net.Conn, request: H1.Request): (H1.Answer) | (nil, Failure, boolean)
  local body = request.body
  local fields: mut {Message.Field} = {}
  for _, field in ipairs(request.fields) do
    fields[#fields + 1] = field
  end
  local first: string? = nil
  if body is string then
    fields[#fields + 1] = { name = "Content-Length", value = tostring(#body) }
    if #body <= WRITTEN_FIRST then first = body end
  elseif body ~= nil then
    local length = request.length
    fields[#fields + 1] = if length ~= nil then { name = "Content-Length", value = tostring(length) }
      else { name = "Transfer-Encoding", value = "chunked" } end
  end
  local head, unwritable = Message.format_request({ method = request.method, target = request.target, fields = fields })
  if head == nil then
    local _, _ = conn:close()
    return nil, Failure.within(unwritable, "http: cannot send the request"), false
  end
  local now = Clock.monotonic_ns()
  local meter: Meter = { limits = request.limits, moved = 0, since = now, before = 0, slow_ns = 0, left = now }
  local e: Exchange = {
    conn = conn, request = request, meter = meter,
    steps = steps_for(request.method), chunk = "", at = 1, spare = "", ended = false, answered = false, keep = false,
    sending = nil, state = "open", failure = nil, skip = nil,
  }
  local opening <close>: Opening = { exchange = e }
  -- One write, which the peer must take within a stall's time.
  local limits = request.limits
  local most: integer? = if limits.low_speed_bytes > 0 and limits.low_speed_ns > 0 then limits.low_speed_ns else nil end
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
  elseif body ~= nil and first == nil then
    e.sending = send_from_task(conn, meter, body, request.length)
  end
  local answer, why = heard(e, wrote == true)
  if answer == nil then
    return nil, why, not e.answered and why.kind ~= "timeout" and why.kind ~= "cancelled"
  end
  opening.exchange = nil
  return answer
end

return H1
