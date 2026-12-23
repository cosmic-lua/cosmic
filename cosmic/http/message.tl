--- HTTP/1.1 messages as bytes, for a program that owns its connection:
--- a channel it encrypts itself, a socket it was handed, or a protocol
--- with HTTP's message grammar under another name, as RTSP/1.0 is.
--- [`cosmic.http`] and [`cosmic.http.server`] own theirs. A reader here
--- is fed the bytes as they arrive and reads one message (a request,
--- a response, or with [`Message.reader`] either, as its first line
--- says; with [`Message.response_steps`] a response's head, then its
--- body a piece at a time), and [`Message.format_request`] and
--- [`Message.format_response`] write one.
--- Nothing here opens, reads or writes a connection.
---
---     local reader = Message.request_reader()
---     local read = reader:feed(bytes)
---     while read.status == "more" do read = reader:feed(more_bytes()) end
---     local request = assert(read.request, read.reason)
---
--- A reader reads one message. `feed` returns `more` until the bytes
--- decide it, then `done` with the message, `consumed` (the count of
--- bytes, of all fed, that it took) and `next` (where in the last chunk
--- fed the bytes after it start, which are the next message's: feed the
--- chunk from there to a new reader), or `refused` and why. `finish`
--- says the stream ended: it returns a response that is read to the
--- end of the stream (an HTTP one that names no length, unless
--- `lengthless` says otherwise), `empty` where no message began (nothing
--- came, or blank lines alone), and a refusal where one was cut short.
--- A result but `more` is final, and every later call gives it again,
--- its `next` still a position in the chunk that decided it.
--- [`Message.response_steps`] reads a response in steps instead: `head`
--- and `data` come before the final one, and none counts `consumed`.
---
--- The bytes are not trusted. A reader never raises on them, does work
--- linear in the bytes fed, holds no more than its limits allow
--- ([`Message.Options`]), and reads the same status, reason, message
--- and `consumed` wherever the feeds split.
--- Blank lines before the first line are passed over (RFC 9112 2.2).
--- It refuses what two readers could read differently:
---
--- - a line that does not end in CRLF, and a bare CR;
--- - a first line that is not `method target protocol` or `protocol
---   status reason`, a method that is no token, a target that holds a
---   byte outside visible ASCII or a `#`, a status that is not three
---   digits from 100, and a protocol other than those asked for;
--- - a header line that is folded, has no `:`, has a name that is no
---   token (a space before the `:` too) or a value that holds a control
---   byte other than a tab;
--- - a `Content-Length` that is empty or not digits, or whose values
---   differ, and one together with `Transfer-Encoding`;
--- - a `Transfer-Encoding` other than `chunked` alone, or in a message
---   that is not HTTP/1.1, and a chunked body whose size, extension,
---   line ends or trailers are malformed;
--- - a head, a line, a count of headers or a body past its limit.
---
--- A list's empty members are dropped, as RFC 9110 5.6.1.2 has a
--- recipient do: `Content-Length: 3,` is 3. A `Transfer-Encoding`'s
--- are not: `chunked,` is refused, as [`cosmic.http.server`] refuses
--- it, since one reader before another may drop the empty coding and
--- the other not.
---
--- A message's body is the `Content-Length` bytes after its head, or
--- its chunks decoded (the trailers checked and dropped). With neither,
--- a request has no body, and so has a response of any protocol but
--- HTTP, as RTSP has it (RFC 2326 12.14, RFC 7826 18.17); an HTTP
--- response's body is then every byte up to the end of the stream (RFC
--- 9112 6.3). A reader made with `lengthless` frames such a response
--- as it is told, whatever its protocol: AirPlay's HTTP/1.1 responses
--- name no length where they have no body, on a connection kept open. A
--- response with a status below 200, 204 or 304, and one read with
--- `head_only`, has no body whatever its headers say.
---
--- The protocol is a parameter: a reader made with `protocol =
--- "RTSP/1.0"` reads RTSP/1.0 messages and no other, and the default,
--- HTTP/1.1, reads HTTP/1.0 too. One made with `protocols = {"RTSP/1.0",
--- "HTTP/1.1"}` reads any of them, as a connection that carries both
--- does, and each message is framed by the protocol it names, which the
--- message read holds. Only the name differs: methods and headers keep
--- HTTP's grammar, and nothing else of another protocol is read (RTSP's
--- interleaved binary frames are not). A reader holds no rule of HTTP
--- above the message: a server that needs one `Host`, or a target of a
--- given form, checks it in what the reader reads.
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

  --- How a response that names neither a length nor chunks is framed:
  --- `empty`, it has no body; `to close`, its body is every byte up to
  --- the end of the stream.
  type Lengthless = wire.Lengthless

  --- Which kind of message was read: `request` or `response`.
  type Kind = wire.Kind

  --- What a reader is made with.
  record Options
    --- The protocol's name and version, "HTTP/1.1" when nil. A reader of
    --- "HTTP/1.1" reads "HTTP/1.0" messages too; any other reads its own
    --- alone.
    protocol?: string
    --- In place of `protocol`, the names of every protocol read, each as
    --- `protocol` would read it: `{"RTSP/1.0", "HTTP/1.1"}` reads RTSP/1.0,
    --- HTTP/1.1 and HTTP/1.0. Giving both, or an empty list, raises.
    protocols?: {string}
    --- Most bytes of a head, with the blank lines before it, and of the
    --- head with a chunked body's extensions and trailers (64 KiB).
    head_bytes?: integer
    --- Most bytes of one line, its CRLF included (8 KiB).
    line_bytes?: integer
    --- Most header lines (100).
    max_headers?: integer
    --- Most bytes of a body, once decoded (1 MiB).
    body_bytes?: integer
    --- Of a response alone: the response is for a HEAD, or a CONNECT
    --- that was accepted, so its head is all of it.
    head_only?: boolean
    --- Of a response alone: how one that names neither a length nor
    --- chunks is framed, in place of what its protocol says (`to close`
    --- for HTTP, `empty` for any other).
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
    --- By lowercased name, a repeated name's values joined with ", ",
    --- but a repeated `cookie`'s with "; " (RFC 6265 5.4).
    headers: {string:string}
    --- By lowercased name, each line's value apart, in the order sent:
    --- for a header whose values cannot be joined (`Set-Cookie`).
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
    --- When `done`, the bytes of everything fed that the request took;
    --- 0 until then.
    consumed: integer
    --- When `done` by a feed, where in the chunk fed the bytes after the
    --- request start, past its end where it took them all; 1 otherwise.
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
    --- Feeds the next bytes, `chunk` from the position `from` (1 when
    --- nil), and returns what all fed so far say.
    feed: function(RequestReader, chunk: string, from?: integer): RequestRead
    --- Says the stream ended: `empty` where no request began, a refusal
    --- where one was cut short.
    finish: function(RequestReader): RequestRead
  end

  --- Reads one response from the bytes fed to it.
  record ResponseReader
    --- As [`Message.RequestReader.feed`].
    feed: function(ResponseReader, chunk: string, from?: integer): ResponseRead
    --- Says the stream ended: `done` for a response whose body is every
    --- byte up to there, `empty` where no response began, a refusal
    --- where one was cut short.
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
    --- Where in the chunk fed the bytes not taken start: after any step
    --- but `more`, feed the chunk again from there, even past its end,
    --- since a message that ended with that step is `done` only at the
    --- next feed.
    next: integer
    --- When `refused`, why; "" otherwise.
    reason: string
  end

  --- Reads one response a step at a time: its head, then its body a
  --- piece at a time as the bytes come, for a body read as it arrives
  --- (a stream of events) rather than whole.
  record StepReader
    --- Feeds `chunk` from the position `from` (1 when nil), and returns
    --- the next step: `more` once every byte is taken, else a step that
    --- took the bytes up to `next`. `done`, `refused` and `empty` are
    --- final, and every later call gives the same.
    feed: function(StepReader, chunk: string, from?: integer): Step
    --- Says the stream ended: `done` for a response whose body is every
    --- byte up to there, `empty` where no response began, a refusal
    --- where one was cut short.
    finish: function(StepReader): Step
  end

  --- A header line to write, in [`Message.RequestParts.fields`].
  record Field
    --- A token: `CSeq`, `Content-Type`.
    name: string
    --- The value, one line's.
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
    --- Header lines written in the order given, before those of
    --- `headers`, for a peer that reads an order: `{ { name = "CSeq",
    --- value = "3" } }`. A name may repeat, but `Content-Length` and
    --- `Transfer-Encoding` are each given at most once across `fields`
    --- and `headers`.
    fields?: {Field}
    --- The body. Its size is written as `Content-Length` unless the
    --- headers or fields give one, which must be its size and is written
    --- where they put it; with none given, the one written goes last, so
    --- `""` writes `Content-Length: 0`. nil writes no body and no
    --- `Content-Length` but one they give.
    body?: string
  end

  --- A response to write.
  record ResponseParts
    --- From 100 to 999.
    status: integer
    --- The reason phrase; nil writes the one HTTP names for `status`, ""
    --- for a status it does not name.
    reason?: string
    --- "HTTP/1.1" when nil.
    protocol?: string
    --- As [`Message.RequestParts.headers`].
    headers?: {string: string | {string}}
    --- As [`Message.RequestParts.fields`].
    fields?: {Field}
    --- As [`Message.RequestParts.body`]. A status below 200, 204 or 304
    --- takes none but `""`, which is none: no `Content-Length` is added
    --- to it, and one the headers or fields give is written as given. A
    --- reader takes any other HTTP response written with neither a body
    --- nor a length to run to the end of the stream, unless it is made
    --- with `lengthless = "empty"`: give `""` for an empty one.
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
  --- When `done`: the message's kind, and its first line's three parts,
  --- in the order sent.
  kind?: Message.Kind
  first?: string
  second?: string
  third?: string
  headers?: {string:string}
  values?: {string:{string}}
  body?: string
end

local MORE <const>: Outcome = { status = "more", consumed = 0, next = 1, reason = "" }

--- The integer `value` of the option `name`, or `default`; raises where
--- it is below 1.
local function bound(name: string, value: integer?, default: integer): integer
  if value == nil then return default end
  if value < 1 then error("http: " .. name .. " must be positive", 4) end
  return value
end

--- The grammar of a reader with no options, by kind.
local DEFAULTS <const>: mut {string: wire.Grammar} = {}

--- `opts` as a [`wire.Grammar`] of a reader of `kind`; raises on a protocol
--- that is no name and version, on `protocol` and `protocols` both or
--- an empty list, and on a limit below 1.
local function settings(opts: Message.Options?, kind: Message.Kind?): wire.Grammar
  if opts == nil then
    local held = DEFAULTS[kind or ""]
    if held ~= nil then return held end
  end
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
  local made: wire.Grammar = {
    accepted = accepted,
    head_bytes = bound("head_bytes", o.head_bytes, 64 * KIB),
    line_bytes = bound("line_bytes", o.line_bytes, 8 * KIB),
    max_headers = bound("max_headers", o.max_headers, 100),
    body_bytes = bound("body_bytes", o.body_bytes, 1024 * KIB),
    head_only = o.head_only == true,
    lengthless = o.lengthless,
    kind = kind,
  }
  if opts == nil then DEFAULTS[kind or ""] = made end
  return made
end

--- The reader under all three: of `g.kind`, or of either kind.
local record Machine
  feed: function(chunk: string, from: integer): Outcome
  finish: function(): Outcome
end

--- Each header's values in `head`, each line's apart.
local function values_of(head: wire.Parsed): {string:{string}}
  local values: mut {string:{string}} = {}
  for name, value in pairs(head.headers) do
    values[name] = head.repeated[name] or { value }
  end
  return values
end

--- A reader held to `g`: [`wire.parser`]'s steps, the body gathered.
local function machine(g: wire.Grammar): Machine
  local parser = wire.parser(g)
  local body: mut {string} = {}

  --- `event`, a final step, as an outcome.
  local function outcome(event: wire.Event): Outcome
    local head = parser:message()
    if event.step ~= "done" or head == nil then
      local status: Message.Status = if event.step == "empty" then "empty" else "refused" end
      return { status = status, consumed = 0, next = 1, reason = event.reason }
    end
    return {
      status = "done", consumed = parser:taken(), next = event.next, reason = "", kind = head.kind,
      first = head.first, second = head.second, third = head.third, headers = head.headers,
      values = values_of(head), body = table.concat(body),
    }
  end

  local function feed(chunk: string, from: integer): Outcome
    local pos = from
    while true do
      local event = parser:feed(chunk, pos)
      local step = event.step
      if step == "more" then return MORE end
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

  local function finish(): Outcome
    return outcome(parser:finish())
  end

  return { feed = feed, finish = finish }
end

--- `read` as a request reader's result.
local function request_read(read: Outcome): Message.RequestRead
  local method, target, protocol, headers, values, body =
    read.first, read.second, read.third, read.headers, read.values, read.body
  if read.status ~= "done" or method == nil or target == nil or protocol == nil or headers == nil or
      values == nil or body == nil then
    return { status = read.status, consumed = 0, next = 1, reason = read.reason }
  end
  return {
    status = "done", consumed = read.consumed, next = read.next, reason = "",
    request = { method = method, target = target, protocol = protocol, headers = headers, values = values,
      body = body },
  }
end

--- `read` as a response reader's result.
local function response_read(read: Outcome): Message.ResponseRead
  local protocol, status, reason, headers, values, body =
    read.first, math.tointeger(tonumber(read.second or "")), read.third, read.headers, read.values, read.body
  if read.status ~= "done" or protocol == nil or status == nil or reason == nil or headers == nil or
      values == nil or body == nil then
    return { status = read.status, consumed = 0, next = 1, reason = read.reason }
  end
  return {
    status = "done", consumed = read.consumed, next = read.next, reason = "",
    response = { protocol = protocol, status = status, reason = reason, headers = headers, values = values,
      body = body },
  }
end

--- `read` as the result of a reader of either kind.
local function either_read(read: Outcome): Message.Read
  if read.kind == "request" then
    local got = request_read(read)
    return { status = got.status, kind = "request", request = got.request, consumed = got.consumed,
      next = got.next, reason = got.reason }
  elseif read.kind == "response" then
    local got = response_read(read)
    return { status = got.status, kind = "response", response = got.response, consumed = got.consumed,
      next = got.next, reason = got.reason }
  end
  return { status = read.status, consumed = 0, next = 1, reason = read.reason }
end

--- A reader of one request, for the side of a connection that is asked:
--- a request with neither a `Content-Length` nor chunks has no body.
--- `opts` are the defaults when nil; an option that is not what
--- [`Message.Options`] says raises.
function Message.request_reader(opts?: Message.Options): Message.RequestReader
  local reader = machine(settings(opts, "request"))
  local last: mut {Message.RequestRead} = {}
  --- One record for each outcome of the machine, so a final outcome is
  --- the same value at every call.
  local function answer(read: Outcome): Message.RequestRead
    local kept = last[1]
    if kept ~= nil and read.status ~= "more" then return kept end
    local out = request_read(read)
    if read.status ~= "more" then last[1] = out end
    return out
  end
  return {
    feed = function(_: Message.RequestReader, chunk: string, from?: integer): Message.RequestRead
      return answer(reader.feed(chunk, from or 1))
    end,
    finish = function(_: Message.RequestReader): Message.RequestRead
      return answer(reader.finish())
    end,
  }
end

--- A reader of one response, for the side that asked. Its `opts` are
--- [`Message.request_reader`]'s, with `head_only` for the response to a
--- HEAD and `lengthless` for a peer that names no length where it sends
--- no body; the caller says when the stream ends, with `finish`, which
--- is where a response read to the end of the stream ends.
function Message.response_reader(opts?: Message.Options): Message.ResponseReader
  local reader = machine(settings(opts, "response"))
  local last: mut {Message.ResponseRead} = {}
  local function answer(read: Outcome): Message.ResponseRead
    local kept = last[1]
    if kept ~= nil and read.status ~= "more" then return kept end
    local out = response_read(read)
    if read.status ~= "more" then last[1] = out end
    return out
  end
  return {
    feed = function(_: Message.ResponseReader, chunk: string, from?: integer): Message.ResponseRead
      return answer(reader.feed(chunk, from or 1))
    end,
    finish = function(_: Message.ResponseReader): Message.ResponseRead
      return answer(reader.finish())
    end,
  }
end

--- A reader of one message of either kind, for a connection whose
--- requests and responses share a stream (each side asks the other),
--- or a side that passes over what it is asked while it waits for a
--- response. Its first line says which kind it is: a status line starts
--- with a protocol, and a method is never one. A first line whose first
--- word is neither a protocol nor a method (`HTTP/2 200 OK`) is refused
--- as neither kind. Its `opts` are
--- [`Message.response_reader`]'s, `head_only` holding of a response
--- alone, and a message is framed as the reader of its own kind would.
function Message.reader(opts?: Message.Options): Message.Reader
  local reader = machine(settings(opts, nil))
  local last: mut {Message.Read} = {}
  local function answer(read: Outcome): Message.Read
    local kept = last[1]
    if kept ~= nil and read.status ~= "more" then return kept end
    local out = either_read(read)
    if read.status ~= "more" then last[1] = out end
    return out
  end
  return {
    feed = function(_: Message.Reader, chunk: string, from?: integer): Message.Read
      return answer(reader.feed(chunk, from or 1))
    end,
    finish = function(_: Message.Reader): Message.Read
      return answer(reader.finish())
    end,
  }
end

--- A reader of one response a step at a time, for the side that asked
--- and reads the body as it comes: [`Message.response_reader`]'s, but
--- the head is given as soon as it is read and the body in the pieces
--- the bytes bring, never held. Its `opts` are
--- [`Message.response_reader`]'s, but `body_bytes` bounds the body
--- read in all, and is no bound when nil: a stream of events may run
--- for as long as its connection does.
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
      -- The parser refuses a status that is not three digits.
      local status = assert(math.tointeger(tonumber(head.second)), "a status the parser took is a number")
      return {
        status = "head", next = event.next, reason = "",
        response = { protocol = head.first, status = status, reason = head.third, headers = head.headers,
          values = values_of(head), body = "" },
      }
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

--- The message of `first` line, `fields` then `headers`, and `body` as
--- bytes, or nil and a [`Failure`] that says why it cannot be written.
--- `bodiless` is a response whose status takes no body, `chunkable` a
--- message of HTTP/1.1.
local function written(first: string, fields: {Message.Field}, headers: {string: string | {string}},
                       body: string?, bodiless: boolean, chunkable: boolean): (string) | (nil, Failure)
  local header_lines: {wire.Line} = wire.lines(headers)
  if fields[1] ~= nil then
    local all: mut {wire.Line} = {}
    for i, field in ipairs(fields) do
      all[i] = { name = field.name, value = field.value }
    end
    table.move(header_lines, 1, #header_lines, #all + 1, all)
    header_lines = all
  end
  local sendable, trouble = wire.lines_trouble(header_lines)
  if not sendable then return nil, trouble end
  local given: integer? = nil
  local coded = false
  for _, header in ipairs(header_lines) do
    local value = header.value
    local size = #header.name
    local lower = if size == 14 or size == 17 then header.name:lower() else "" end
    if lower == "content-length" then
      if given ~= nil then return nil, Failure.new("Content-Length is given twice") end
      given = wire.length_of(value)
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
  lines[#lines + 1] = ""
  lines[#lines + 1] = body or ""
  return table.concat(lines, "\r\n")
end

--- `parts` as the bytes of a request, or nil and a [`Failure`] that
--- says why it cannot be written: a method, target, protocol or header
--- line that a reader refuses, a `Content-Length` that is not the body's
--- size or is past 18 digits, or a `Transfer-Encoding` that is not
--- `chunked` alone, is given a message that is not HTTP/1.1, or comes
--- with a body or a `Content-Length`. A reader's limits are its own: it may still refuse
--- what is written here as too long.
function Message.format_request(parts: Message.RequestParts): (string) | (nil, Failure)
  local protocol = parts.protocol or "HTTP/1.1"
  if not wire.protocol(protocol) then
    return nil, Failure.new("the protocol is not a name and version, as HTTP/1.1 is")
  end
  if not Fields.token(parts.method) then return nil, Failure.new("the method is no token") end
  if not wire.target(parts.target) then
    return nil, Failure.new("the target holds a byte outside visible ASCII, or a '#'")
  end
  return written(parts.method .. " " .. parts.target .. " " .. protocol, parts.fields or {}, parts.headers or {},
    parts.body, false, protocol == "HTTP/1.1")
end

--- `parts` as the bytes of a response, or nil and a [`Failure`] that
--- says why it cannot be written: a status or reason that a reader
--- refuses, a body with a status that takes none, and what
--- [`Message.format_request`] refuses of a protocol, a header, a
--- `Content-Length` and a `Transfer-Encoding`.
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
