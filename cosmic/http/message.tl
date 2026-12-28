--- Reads and writes HTTP/1.1 messages as bytes for a program that owns its connection: a channel it encrypts itself,
--- a socket handed to it, or a protocol that shares HTTP's message grammar, such as RTSP/1.0. [`cosmic.http`] and
--- [`cosmic.http.server`] own their connections.
---
--- A reader takes bytes as they arrive and reads one message: a request, a response, or either with
--- [`Message.reader`] (decided by its first line). [`Message.response_steps`] reads a response's head and then its
--- body a piece at a time. [`Message.format_request`] and [`Message.format_response`] write a message. Nothing here
--- opens, reads or writes a connection.
---
---     local reader = Message.request_reader()
---     local read = reader:feed(bytes)
---     while read.status == "more" do read = reader:feed(more_bytes()) end
---     local request = assert(read.request, read.reason)
---
--- A reader reads one message. `feed` returns `more` until the bytes decide the message, then returns `done` or
--- `refused` with a reason. A `done` result holds the message, `consumed` (the total bytes taken across all feeds),
--- and `next` (where the remaining bytes start in the last chunk; feed that chunk from `next` to a new reader).
---
--- `finish` signals that the stream ended. It returns `done` for a response read to the end of the stream (an HTTP
--- response with no length, unless `lengthless` says otherwise), `empty` if no message began (nothing came, or only
--- blank lines), and `refused` if a message was cut short. Every result except `more` is final, and later calls
--- return the same result with `next` still pointing into the chunk that decided it. [`Message.response_steps`] reads
--- a response in steps instead: `head` and `data` come before the final result, and none reports `consumed`.
---
--- The input bytes are not trusted. A reader never raises on them, does work linear in the bytes fed, and holds no
--- more than its limits allow ([`Message.Options`]). It produces the same status, reason, message and `consumed`
--- regardless of how chunks split across feeds. The reader skips blank lines before the first line (RFC 9112 2.2). It
--- refuses what two readers could read differently:
---
--- - a line that does not end in CRLF, or a bare CR;
--- - a first line that is not `method target protocol` or `protocol status reason`, a method that is not a token, a
---   target with a byte outside visible ASCII or a `#`, a status that is not three digits from 100, or a protocol
---   other than those configured;
--- - a header line that is folded, has no `:`, has a name that is not a token (including a space before `:`), or has
---   a value with a control byte other than a tab;
--- - a `Content-Length` that is empty, is not digits, has differing values, or appears with `Transfer-Encoding`;
--- - a `Transfer-Encoding` other than `chunked` alone, or in a message that is not HTTP/1.1, or a chunked body with a
---   malformed size, extension, line end or trailer;
--- - a head, a line, a header count or a body past its limit.
---
--- Empty members in a header list are dropped (RFC 9110 5.6.1.2), so `Content-Length: 3,` is 3. Empty members in
--- `Transfer-Encoding` are not: `chunked,` is refused, as in [`cosmic.http.server`], because two chained readers
--- could disagree on whether to drop the empty coding.
---
--- A message's body is the `Content-Length` bytes after its head, or its decoded chunks (with trailers checked and
--- dropped). With neither, a request has no body, and neither does a non-HTTP response such as RTSP (RFC 2326 12.14,
--- RFC 7826 18.17). An HTTP response with neither reads every byte to the end of the stream (RFC 9112 6.3). A reader
--- with `lengthless` overrides that rule for any protocol; for example, AirPlay's HTTP/1.1 responses omit
--- `Content-Length` when they have no body on a kept-open connection. A response with status below 200, 204 or 304,
--- or read with `head_only`, has no body regardless of its headers.
---
--- The protocol is configurable. A reader with `protocol = "RTSP/1.0"` reads only RTSP/1.0 messages. The default,
--- HTTP/1.1, reads HTTP/1.0 too. A reader with `protocols = {"RTSP/1.0", "HTTP/1.1"}` accepts any listed protocol on
--- the same connection; each message records its protocol and is framed by it. Only the protocol name changes:
--- methods and headers keep HTTP's grammar, and other protocol features (such as RTSP's interleaved binary frames)
--- are not read. A reader enforces no HTTP rules above the message level. A server that requires a `Host` header or a
--- specific target form checks the parsed message itself.
--- @public

local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local String = require("cosmic.string")
local wire = require("cosmic.http.wire")

local record Message
  --- What a reader has decided so far.
  enum Status
    "more"
    "done"
    "refused"
    "empty"
  end

  --- How a response with neither a length nor chunks is framed: `empty` means no body, and `to close` means every
  --- byte to the end of the stream.
  type Lengthless = wire.Lengthless

  --- Which kind of message was read: `request` or `response`.
  type Kind = wire.Kind

  --- What a reader is made with.
  record Options
    --- The protocol's name and version, "HTTP/1.1" when nil. A reader of
    --- "HTTP/1.1" reads "HTTP/1.0" messages too; any other reads its own
    --- alone.
    protocol?: string
    --- Replaces `protocol` to accept multiple protocols, each following the same rules as `protocol`:
    --- `{"RTSP/1.0", "HTTP/1.1"}` reads RTSP/1.0, HTTP/1.1 and HTTP/1.0. Giving both `protocol` and `protocols`, or
    --- an empty list, raises.
    protocols?: {string}
    --- Maximum bytes of a head, including leading blank lines, and of the head with a chunked body's extensions and
    --- trailers (64 KiB).
    head_bytes?: integer
    --- Maximum bytes of one line, including its CRLF (8 KiB).
    line_bytes?: integer
    --- Maximum header lines (100).
    max_headers?: integer
    --- Maximum bytes of a decoded body (1 MiB).
    body_bytes?: integer
    --- For responses only: the response is for a HEAD or an accepted CONNECT, so it has no body.
    head_only?: boolean
    --- For responses only: how a response with neither a length nor chunks is framed, overriding its protocol's
    --- default (`to close` for HTTP, `empty` for any other).
    lengthless?: Lengthless
  end

  --- A request read.
  record Request
    --- The method, as sent.
    method: string
    --- The request target, as sent.
    target: string
    --- The protocol and version, as sent.
    protocol: string
    --- Headers keyed by lowercased name. Repeated values are joined with ", ", except `cookie` values, which are
    --- joined with "; " (RFC 6265 5.4).
    headers: {string:string}
    --- Header values keyed by lowercased name, kept separate in the order sent, for headers whose values cannot be
    --- joined (such as `Set-Cookie`).
    values: {string:{string}}
    --- The body, decoded; "" for none.
    body: string
  end

  --- A response read.
  record Response
    --- The protocol and version, as sent.
    protocol: string
    --- The status, from 100 to 999.
    status: integer
    --- The reason phrase, "" for none.
    reason: string
    --- As [`Message.Request.headers`].
    headers: {string:string}
    --- As [`Message.Request.values`].
    values: {string:{string}}
    --- The body, decoded; "" for none.
    body: string
  end

  --- What a [`Message.RequestReader`]'s `feed` and `finish` return.
  record RequestRead
    --- How far the bytes have decided it.
    status: Status
    --- The request, when `done`.
    request?: Request
    --- When `done`, the total bytes the request consumed across all feeds; 0 until then.
    consumed: integer
    --- When `feed` returns `done`, the index in that chunk where bytes after the request start (past the chunk's end
    --- if all were taken); 1 otherwise.
    next: integer
    --- When `refused`, why; "" otherwise.
    reason: string
  end

  --- What a [`Message.ResponseReader`]'s `feed` and `finish` return.
  record ResponseRead
    --- How far the bytes have decided it.
    status: Status
    --- The response, when `done`.
    response?: Response
    --- As [`Message.RequestRead.consumed`].
    consumed: integer
    --- As [`Message.RequestRead.next`].
    next: integer
    --- When `refused`, why; "" otherwise.
    reason: string
  end

  --- What a [`Message.Reader`]'s `feed` and `finish` return.
  record Read
    --- How far the bytes have decided it.
    status: Status
    --- When `done`, which kind the message is: `request` is set for a
    --- request and `response` for a response.
    kind?: Kind
    --- The request, when `done` with one.
    request?: Request
    --- The response, when `done` with one.
    response?: Response
    --- As [`Message.RequestRead.consumed`].
    consumed: integer
    --- As [`Message.RequestRead.next`].
    next: integer
    --- When `refused`, why; "" otherwise.
    reason: string
  end

  --- Reads one request from the bytes fed to it.
  record RequestReader
    --- Feeds `chunk` starting at `from` (1 when nil) and returns the result of everything fed so far.
    feed: function(RequestReader, chunk: string, from?: integer): RequestRead
    --- Signals that the stream ended. Returns `empty` if no request began, or a refusal if a request was cut short.
    finish: function(RequestReader): RequestRead
  end

  --- Reads one response from the bytes fed to it.
  record ResponseReader
    --- As [`Message.RequestReader.feed`].
    feed: function(ResponseReader, chunk: string, from?: integer): ResponseRead
    --- Signals that the stream ended. Returns `done` for a response whose body ends with the stream, `empty` if no
    --- response began, or a refusal if a response was cut short.
    finish: function(ResponseReader): ResponseRead
  end

  --- Reads one message of either kind from the bytes fed to it.
  record Reader
    --- As [`Message.RequestReader.feed`].
    feed: function(Reader, chunk: string, from?: integer): Read
    --- As [`Message.ResponseReader.finish`].
    finish: function(Reader): Read
  end

  --- What a [`Message.StepReader`] has read at a step.
  enum Stepped
    --- Every byte fed was taken, and more are needed.
    "more"
    --- The head is read: `response` holds it, its body "".
    "head"
    --- A piece of the body, decoded, is in `piece`.
    "data"
    --- The message is read whole.
    "done"
    --- The bytes are refused: `reason` says why.
    "refused"
    --- The stream ended before a message began.
    "empty"
  end

  --- What a [`Message.StepReader`]'s `feed` and `finish` return.
  record Step
    --- What this step read.
    status: Stepped
    --- When `head`, the response, its body "".
    response?: Response
    --- When `data`, the piece of the body, decoded.
    piece?: string
    --- The index in the chunk where untaken bytes start. After any step except `more`, feed the chunk again from
    --- `next`, even if it is past the chunk's end. A message that ended with that step returns `done` only on the
    --- next feed.
    next: integer
    --- When `refused`, why; "" otherwise.
    reason: string
  end

  --- Reads one response in steps: first its head, then its body in pieces as bytes arrive. Use this for streaming
  --- bodies (such as event streams) instead of reading the body whole.
  record StepReader
    --- Feeds `chunk` starting at `from` (1 when nil) and returns the next step: `more` when every byte is taken, or a
    --- step that took bytes up to `next`. `done`, `refused` and `empty` are final, and later calls return the same
    --- result.
    feed: function(StepReader, chunk: string, from?: integer): Step
    --- Signals that the stream ended. Returns `done` for a response whose body is every byte up to the end, `empty`
    --- when no response began, or a refusal when one was cut short.
    finish: function(StepReader): Step
  end

  --- A header line to write, in [`Message.RequestParts.fields`].
  record Field
    --- A token: `CSeq`, `Content-Type`.
    name: string
    --- The value, on one line.
    value: string
  end

  --- A request to write.
  record RequestParts
    --- A token: `GET`, `DESCRIBE`.
    method: string
    --- Visible ASCII with no space or `#`: `/a?b`, `*`, `rtsp://host/stream`.
    target: string
    --- "HTTP/1.1" when nil.
    protocol?: string
    --- Name to value, written in name order; a list value writes one
    --- line per element. A reader trims the spaces and tabs around a
    --- value. `Content-Length` and `Transfer-Encoding` are one value
    --- each, never a list.
    headers?: {string: string | {string}}
    --- Header lines written in the order given, before `headers`, for a peer that depends on header order:
    --- `{ { name = "CSeq", value = "3" } }`. A name may repeat, but `Content-Length` and `Transfer-Encoding` may each
    --- appear at most once across `fields` and `headers`.
    fields?: {Field}
    --- The body. Its size is written as `Content-Length` at the end of the headers unless `headers` or `fields`
    --- already give one. Any given `Content-Length` must match the body size and stays in its given position. `""`
    --- writes `Content-Length: 0`. nil writes no body and adds no `Content-Length`, keeping any given one.
    body?: string
  end

  --- A response to write.
  record ResponseParts
    --- From 100 to 999.
    status: integer
    --- The reason phrase. When nil, writes the standard HTTP phrase for `status`, or "" if `status` has none.
    reason?: string
    --- "HTTP/1.1" when nil.
    protocol?: string
    --- As [`Message.RequestParts.headers`].
    headers?: {string: string | {string}}
    --- As [`Message.RequestParts.fields`].
    fields?: {Field}
    --- As [`Message.RequestParts.body`]. A status below 200, or 204 or 304, allows no body other than `""`, which is
    --- treated as no body. No `Content-Length` is added for these statuses, and any `Content-Length` in `headers` or
    --- `fields` is written as given. For any other HTTP status, a reader reads a response with neither a body nor a
    --- length to the end of the stream unless made with `lengthless = "empty"`. Pass `""` for an empty body.
    body?: string
  end
end

local KIB <const> = 1024

--- What any reader's `feed` and `finish` return, before it is a
--- [`Message.RequestRead`], a [`Message.ResponseRead`] or a
--- [`Message.Read`].
local record Outcome
  status: Message.Status
  consumed: integer
  next: integer
  reason: string
  --- When `done`: the message's head, and its whole body.
  head?: wire.Parsed
  body: string
end

local MORE <const>: Outcome = { status = "more", consumed = 0, next = 1, reason = "", body = "" }

--- Returns `value` for option `name`, or `default` when nil. Raises if `value` is below 1.
local function bound(name: string, value: integer?, default: integer): integer
  if value == nil then return default end
  if value < 1 then error("http: " .. name .. " must be positive", 4) end
  return value
end

--- Converts `opts` into a [`wire.Grammar`] for a reader of `kind`. Raises if a protocol lacks a name and version, if
--- both `protocol` and `protocols` are set, if `protocols` is empty, or if any limit is below 1.
local function settings(opts: Message.Options?, kind: Message.Kind?): wire.Grammar
  local o: Message.Options = opts or {}
  local protocols = o.protocols or { o.protocol or "HTTP/1.1" }
  if o.protocols ~= nil and o.protocol ~= nil then
    error("http: give protocol or protocols, not both", 3)
  end
  if #protocols == 0 then error("http: protocols is empty", 3) end
  local accepted: mut {string:boolean} = {}
  for _, protocol in ipairs(protocols) do
    if not wire.protocol(protocol) then
      error(("http: the protocol %q is not a name and version, as HTTP/1.1 is"):format(protocol), 3)
    end
    accepted[protocol] = true
    if protocol == "HTTP/1.1" then accepted["HTTP/1.0"] = true end
  end
  return {
    accepted = accepted,
    head_bytes = bound("head_bytes", o.head_bytes, 64 * KIB),
    line_bytes = bound("line_bytes", o.line_bytes, 8 * KIB),
    max_headers = bound("max_headers", o.max_headers, 100),
    body_bytes = bound("body_bytes", o.body_bytes, 1024 * KIB),
    head_only = o.head_only == true,
    lengthless = o.lengthless,
    kind = kind,
  }
end

--- The reader under all three: of `g.kind`, or of either kind.
local record Machine<T>
  feed: function(chunk: string, from: integer): T
  finish: function(): T
end

--- Returns each header's values from `head`, keeping each line separate.
local function values_of(head: wire.Parsed): {string:{string}}
  local values: mut {string:{string}} = {}
  for name, value in pairs(head.headers) do
    values[name] = head.repeated[name] or { value }
  end
  return values
end

--- Returns a reader governed by `g`. Runs [`wire.parser`], collects the body, and converts each outcome with `view`.
--- A final outcome is cached and returned on further calls.
local function machine<T>(g: wire.Grammar, view: function(Outcome): T): Machine<T>
  local parser = wire.parser(g)
  local body: mut {string} = {}
  local last: mut {T} = {}

  --- Converts final step `event` into an outcome.
  local function outcome(event: wire.Event): T
    local kept = last[1]
    if kept ~= nil then return kept end
    local head = parser:message()
    local out: T
    if event.step ~= "done" or head == nil then
      local status: Message.Status = if event.step == "empty" then "empty" else "refused" end
      out = view({ status = status, consumed = 0, next = 1, reason = event.reason, body = "" })
    else
      out = view({ status = "done", consumed = parser:taken(), next = event.next, reason = "", head = head,
        body = table.concat(body) })
    end
    last[1] = out
    return out
  end

  local function feed(chunk: string, from: integer): T
    local pos = from
    while true do
      local event = parser:feed(chunk, pos)
      local step = event.step
      if step == "more" then return view(MORE) end
      if step == "data" then
        body[#body + 1] = event.piece or ""
        pos = event.next
      elseif step == "head" then
        pos = event.next
      else
        return outcome(event)
      end
    end
  end

  return { feed = feed, finish = function(): T return outcome(parser:finish()) end }
end

--- The request whose head is `head`.
local function request_of(head: wire.Parsed, body: string): Message.Request
  return { method = head.first, target = head.second, protocol = head.third, headers = head.headers,
    values = values_of(head), body = body }
end

--- The response whose head is `head`.
local function response_of(head: wire.Parsed, body: string): Message.Response
  -- The parser refuses a status that is not three digits.
  local status = assert(math.tointeger(tonumber(head.second)), "a status the parser took is a number")
  return { protocol = head.first, status = status, reason = head.third, headers = head.headers,
    values = values_of(head), body = body }
end

--- Converts `read` into the result that [`Message.reader`] returns, with the message under its kind.
local function either_read(read: Outcome): Message.Read
  local head = read.head
  local kind = head and head.kind
  return {
    status = read.status, kind = kind, consumed = read.consumed, next = read.next, reason = read.reason,
    request = if head ~= nil and kind == "request" then request_of(head, read.body) else nil end,
    response = if head ~= nil and kind == "response" then response_of(head, read.body) else nil end,
  }
end

--- Returns a reader for one request, for the server side of a connection. A request with neither `Content-Length` nor
--- chunked encoding has no body. Uses default options when `opts` is nil. Raises if any option breaks
--- [`Message.Options`].
function Message.request_reader(opts?: Message.Options): Message.RequestReader
  local reader = machine(settings(opts, "request"), function(read: Outcome): Message.RequestRead
    local head = read.head
    return { status = read.status, consumed = read.consumed, next = read.next, reason = read.reason,
      request = if head ~= nil then request_of(head, read.body) else nil end }
  end)
  return {
    feed = function(_: Message.RequestReader, chunk: string, from?: integer): Message.RequestRead
      return reader.feed(chunk, from or 1)
    end,
    finish = function(_: Message.RequestReader): Message.RequestRead return reader.finish() end,
  }
end

--- Returns a reader for one response, for the client side. Takes the same `opts` as [`Message.request_reader`], plus
--- `head_only` for a HEAD response and `lengthless` for a peer that omits the length when sending no body. Call
--- `finish` when the stream ends to complete a response read to the end of the stream.
function Message.response_reader(opts?: Message.Options): Message.ResponseReader
  local reader = machine(settings(opts, "response"), function(read: Outcome): Message.ResponseRead
    local head = read.head
    return { status = read.status, consumed = read.consumed, next = read.next, reason = read.reason,
      response = if head ~= nil then response_of(head, read.body) else nil end }
  end)
  return {
    feed = function(_: Message.ResponseReader, chunk: string, from?: integer): Message.ResponseRead
      return reader.feed(chunk, from or 1)
    end,
    finish = function(_: Message.ResponseReader): Message.ResponseRead return reader.finish() end,
  }
end

--- Returns a reader for one message of either kind, for a bidirectional stream or a peer that skips incoming requests
--- while waiting for a response. The first line identifies the kind: a status line starts with a protocol, and a
--- method never does. A first line whose first word is neither a protocol nor a method (`HTTP/2 200 OK`) is refused.
--- Takes the same `opts` as [`Message.response_reader`], with `head_only` applying only to responses. Each message is
--- framed like a reader of its own kind.
function Message.reader(opts?: Message.Options): Message.Reader
  local reader = machine(settings(opts, nil), either_read)
  return {
    feed = function(_: Message.Reader, chunk: string, from?: integer): Message.Read
      return reader.feed(chunk, from or 1)
    end,
    finish = function(_: Message.Reader): Message.Read return reader.finish() end,
  }
end

--- Returns a streaming reader for one response. Like [`Message.response_reader`], but delivers the head as soon as it
--- is read and yields body pieces as bytes arrive without buffering them. Takes the same `opts` as
--- [`Message.response_reader`], except `body_bytes` limits the total body read and is unbounded when nil, so an event
--- stream can run for the life of the connection.
---
---     local reader = Message.response_steps()
---     local step = reader:feed(bytes)
---     while step.status == "head" or step.status == "data" do
---       if step.status == "data" then handle(step.piece) end
---       step = reader:feed(bytes, step.next)
---     end
---     -- `more`: feed the next bytes; `done`, `refused` or `empty`: final.
function Message.response_steps(opts?: Message.Options): Message.StepReader
  local o: Message.Options = opts or {}
  local grammar = settings({
    protocol = o.protocol, protocols = o.protocols, head_bytes = o.head_bytes, line_bytes = o.line_bytes,
    max_headers = o.max_headers, body_bytes = o.body_bytes or math.maxinteger, head_only = o.head_only,
    lengthless = o.lengthless,
  }, "response")
  local parser = wire.parser(grammar)
  local final: Message.Step? = nil
  local function step_of(event: wire.Event): Message.Step
    local kept = final
    if kept ~= nil then return kept end
    local step = event.step
    if step == "more" then return { status = "more", next = event.next, reason = "" } end
    if step == "data" then
      return { status = "data", piece = event.piece or "", next = event.next, reason = "" }
    end
    if step == "head" then
      local head = assert(parser:message(), "a parser that read a head holds it")
      return { status = "head", next = event.next, reason = "", response = response_of(head, "") }
    end
    local stepped: Message.Stepped = if step == "done" then "done" elseif step == "empty" then "empty" else "refused" end
    final = { status = stepped, next = event.next, reason = event.reason }
    return assert(final)
  end
  return {
    feed = function(_: Message.StepReader, chunk: string, from?: integer): Message.Step
      return step_of(parser:feed(chunk, from or 1))
    end,
    finish = function(_: Message.StepReader): Message.Step
      return step_of(parser:finish())
    end,
  }
end

--- Formats a message from `first` line, `fields`, `headers` and `body`, or returns nil and a [`Failure`]. `bodiless`
--- is true for a response status that allows no body, and `chunkable` is true for HTTP/1.1.
local function written(first: string, fields: {Message.Field}, headers: {string: string | {string}},
                       body: string?, bodiless: boolean, chunkable: boolean): (string) | (nil, Failure)
  local header_lines = wire.lines(headers)
  if #fields > 0 then
    local all: mut {wire.Line} = {}
    for i, field in ipairs(fields) do
      all[i] = { name = field.name, value = field.value }
    end
    header_lines = table.move(header_lines, 1, #header_lines, #all + 1, all)
  end
  local sendable, trouble = wire.lines_trouble(header_lines)
  if not sendable then return nil, trouble end
  local given: integer? = nil
  local coded = false
  for _, header in ipairs(header_lines) do
    local value = header.value
    -- Most header names can be distinguished from the two checked names by length alone.
    local size = #header.name
    local lower = if size == #"content-length" or size == #"transfer-encoding" then header.name:lower() else "" end
    if lower == "content-length" then
      if given ~= nil then return nil, Failure.new("Content-Length is given twice") end
      given = if value is string then Fields.length(value) else nil end
      if given == nil then
        return nil, Failure.new("Content-Length is not one value of at most 18 digits")
      end
    elseif lower == "transfer-encoding" then
      if coded then return nil, Failure.new("Transfer-Encoding is given twice") end
      coded = true
      if body ~= nil then
        return nil, Failure.new("a body is written by its Content-Length: give no body with Transfer-Encoding")
      end
      if not chunkable then
        return nil, Failure.new("Transfer-Encoding goes with HTTP/1.1 alone")
      end
      if not (value is string and value:lower() == "chunked") then
        return nil, Failure.new("the Transfer-Encoding is not chunked alone")
      end
    end
  end
  if coded and given ~= nil then
    return nil, Failure.new("Content-Length and Transfer-Encoding are both given")
  end
  if bodiless and body ~= nil and body ~= "" then
    return nil, Failure.new("no body goes with the status")
  end
  if given ~= nil and body ~= nil and not bodiless and given ~= #body then
    local size = String.counted(#body, "byte")
    return nil, Failure.new(("the Content-Length is %d, but the body is %s"):format(given, size))
  end
  local lines: mut {string} = { first }
  wire.write_lines(lines, header_lines)
  if body ~= nil and given == nil and not bodiless then
    local length = "Content-Length: " .. tostring(#body)
    lines[#lines + 1] = length
  end
  return table.concat(lines, "\r\n") .. "\r\n\r\n" .. (body or "")
end

--- Formats `parts` as request bytes, or returns nil and a [`Failure`]. Fails if a method, target, protocol or header
--- line would be refused by a reader, if `Content-Length` does not match the body size or exceeds 18 digits, or if
--- `Transfer-Encoding` is not `chunked` alone, is used outside HTTP/1.1, or is combined with a body or
--- `Content-Length`. A reader still enforces its own length limits and may refuse the output as too long.
function Message.format_request(parts: Message.RequestParts): (string) | (nil, Failure)
  local protocol = parts.protocol or "HTTP/1.1"
  if not wire.protocol(protocol) then
    return nil, Failure.new("the protocol is not a name and version, as HTTP/1.1 is")
  end
  if not Fields.token(parts.method) then
    return nil, Failure.new("the method is not an HTTP token")
  end
  if not wire.target(parts.target) then
    return nil, Failure.new("the target holds a byte outside visible ASCII, or a '#'")
  end
  return written(parts.method .. " " .. parts.target .. " " .. protocol, parts.fields or {}, parts.headers or {},
    parts.body, false, protocol == "HTTP/1.1")
end

--- Formats `parts` as response bytes, or returns nil and a [`Failure`]. Fails if the status or reason would be
--- refused by a reader, if a body is given for a status that allows none, or for any protocol, header,
--- `Content-Length` or `Transfer-Encoding` error refused by [`Message.format_request`].
function Message.format_response(parts: Message.ResponseParts): (string) | (nil, Failure)
  local protocol = parts.protocol or "HTTP/1.1"
  if not wire.protocol(protocol) then
    return nil, Failure.new("the protocol is not a name and version, as HTTP/1.1 is")
  end
  local status = parts.status
  if status < 100 or status > 999 then
    return nil, Failure.new("the status is not from 100 to 999")
  end
  local reason = parts.reason or wire.reason(status)
  if Fields.controls(reason) then
    return nil, Failure.new("the reason phrase holds a control byte")
  end
  local bodiless = status < 200 or status == 204 or status == 304
  return written(("%s %d %s"):format(protocol, status, reason), parts.fields or {}, parts.headers or {},
    parts.body, bodiless, protocol == "HTTP/1.1")
end

return Message
