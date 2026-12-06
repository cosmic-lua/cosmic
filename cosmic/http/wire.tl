--- HTTP/1.1 on the wire: [`wire.parser`], the one HTTP/1 message
--- grammar, which reads a message a step at a time from bytes given
--- to it; and for [`Server.serve`], a request's head read from a
--- connection's bytes, its body decoded as the handler reads it, and a
--- reply's head and body written. What reads untrusted bytes is fuzzed
--- on its own (cosmic/http/wire_fuzz_test.tl and, through its readers,
--- cosmic/http/message_fuzz_test.tl), over any chunking of its bytes.
--- [`cosmic.http.message`]'s readers are the parser, the body gathered.
---
--- A head is read a line at a time, each line found in the chunk that
--- ends it, so a head sent a byte at a time costs what one sent whole
--- does; the bytes read past one request stay in the [`Input`] for the
--- next, which is how a pipelined request is kept.

local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Number = require("cosmic.number")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Url = require("cosmic.url")

local record wire
  --- The bounds one request is read under.
  record Limits
    --- The most bytes of a head, its request line and blank lines before
    --- it included, and of the head with a chunked body's chunk
    --- extensions and trailers.
    head_bytes: integer
    --- The most bytes of a body, once decoded.
    body_bytes: integer
  end

  --- A connection's bytes, read ahead: what was read past one request
  --- stays here for the next.
  record Input
    --- Where the bytes come from: the connection.
    source: Stream.Reader
    --- Bytes read and not yet taken, from `at`.
    mut buf: string
    --- Where in `buf` the bytes not yet taken start.
    mut at: integer
    --- Every byte taken from it so far.
    mut taken: integer
    --- Set where the last line asked for passed its budget.
    mut long: boolean
  end

  --- A request's head, read whole.
  record Head
    --- The method, as sent.
    method: string
    --- The request target, as sent.
    target: string
    --- The target's path, still %-escaped; "*" for an OPTIONS of the
    --- server, and an absolute-form target's path ("/" when it has none).
    path: string
    --- What follows the target's first "?", "" when none.
    query: string
    --- "HTTP/1.1" or "HTTP/1.0".
    version: string
    --- By lowercased name, a repeated name's values joined with ", ",
    --- but a repeated `cookie`'s with "; " (RFC 6265 5.4).
    headers: {string:string}
    --- The Content-Length, 0 for a request with neither it nor a
    --- chunked body, nil for a chunked one.
    length?: integer
    --- Whether the body is chunked.
    chunked: boolean
    --- Whether the connection closes after this request: the client
    --- said `Connection: close`, or is HTTP/1.0.
    close: boolean
    --- Whether the client waits for `100 Continue` before its body.
    continue: boolean
    --- Bytes of the head, counted against `head_bytes` with a chunked
    --- body's chunk extensions and trailers.
    mut spent: integer
  end

  --- What [`wire.read_head`] read: a head, or why there is none.
  record Read
    --- The head; nil where none was read.
    head?: Head
    --- The status a refused request gets, 0 where none was
    --- refused.
    status: integer
    --- Why none was read: what was refused, or how reading failed;
    --- "" where the input ended before the request's first byte.
    why: string
  end

  --- How [`wire.send`] went.
  record Sent
    --- Whether the connection must close after the reply.
    close: boolean
    --- The writer's failure, "" for none.
    write_failure: string
    --- The Reader body's failure, "" for none.
    body_failure: string
  end

  --- How a body stands: "open" while there may be more; "done" once
  --- read to its end; "over" where it passed `body_bytes` (413); "bad"
  --- where its chunked framing is malformed (400); "failed" where the
  --- connection failed or ended before the body did.
  enum BodyState
    "open"
    "done"
    "over"
    "bad"
    "failed"
  end

  --- A request's body, decoded as it is read: a [`Stream.Reader`] that
  --- fails, and says how in `state`, past `body_bytes` or on framing it
  --- cannot read.
  interface Body is Stream.Reader
    --- How the body stands.
    mut state: BodyState
    --- Why it failed, as every read after returns; "" until then.
    mut failure: string
    --- Called once, before the first byte is read from the connection:
    --- where the server sends `100 Continue`.
    on_first_read?: function()
    --- Whether anything was asked of it yet.
    mut touched: boolean
    --- Reads to the end, discarding: true once the body is done, false
    --- where it is over, bad or failed.
    drain: function(Body): boolean
  end

  --- A header line read.
  record Field
    --- Lowercased.
    name: string
    --- With the spaces around it trimmed.
    value: string
  end

  --- A chunked body's size line read.
  record ChunkSize
    --- The chunk's size, 0 for the last chunk's.
    size: integer
    --- Whether the size is past what 15 hex digits name, `size` then 0.
    huge: boolean
    --- The line's bytes that count against a head's limit: its
    --- extension, and the zeros before its size but one.
    extra: integer
  end

  --- Which kind of message a [`wire.Parser`] read.
  enum Kind
    "request"
    "response"
  end

  --- How a response that names neither a length nor chunks is framed.
  enum Lengthless
    --- It has no body: its head is all of it.
    "empty"
    --- Its body is every byte up to the end of the stream.
    "to close"
  end

  --- What a [`wire.parser`] reads, and its bounds.
  record Grammar
    --- The protocols a first line may name: a name and version each.
    accepted: {string:boolean}
    --- Most bytes of a head, with the blank lines before it, and of the
    --- head with a chunked body's extensions and trailers.
    head_bytes: integer
    --- Most bytes of one line, its CRLF included.
    line_bytes: integer
    --- Most header lines.
    max_headers: integer
    --- Most bytes of a body, once decoded.
    body_bytes: integer
    --- Of a response alone: its head is all of it.
    head_only: boolean
    --- Of a response alone: how one that names neither a length nor
    --- chunks is framed, in place of what its protocol says.
    lengthless?: Lengthless
    --- The kind of message read; nil reads either, as its first line
    --- says.
    kind?: Kind
  end

  --- How far a [`wire.Parser`]'s step went.
  enum Step
    --- Every byte given was taken, and more are needed.
    "more"
    --- The head is read: [`wire.Parser.message`] holds it.
    "head"
    --- A piece of the body, decoded, is in `piece`.
    "data"
    --- The message is read whole.
    "done"
    --- The bytes are refused: `code` and `reason` say why.
    "refused"
    --- The stream ended before a message began.
    "empty"
  end

  --- One step of a [`wire.Parser`].
  record Event
    step: Step
    --- Where in the chunk given the bytes not taken start.
    next: integer
    --- When `data`, the piece.
    piece?: string
    --- When `refused`, the status a server answers with: 400, 413
    --- (a body past `body_bytes`, or a chunked body's framing past
    --- `head_bytes`), 431 (a head or a line past its limit, or too many
    --- headers), 501 (a transfer coding before chunked) or 505 (an
    --- HTTP version not accepted); 0 otherwise.
    code: integer
    --- When `refused`, why; "" otherwise.
    reason: string
  end

  --- A message's head, as a [`wire.Parser`] read it.
  record Parsed
    kind: Kind
    --- The first line's three parts, in the order sent: method, target
    --- and protocol, or protocol, status and reason.
    first: string
    second: string
    third: string
    --- The protocol the first line names.
    protocol: string
    --- By lowercased name, a repeated name's values joined with ", ",
    --- but a repeated `cookie`'s with "; " (RFC 6265 5.4).
    headers: {string:string}
    --- By lowercased name, each line's value apart, in the order sent.
    values: {string:{string}}
    --- The Content-Length; nil for a chunked body or none.
    length?: integer
    --- Whether the body is chunked.
    chunked: boolean
    --- Whether a body follows the head.
    bodied: boolean
  end

  --- Reads one HTTP/1 message from the bytes given to it, a step at a
  --- time, holding no more than its [`wire.Grammar`] allows: the one
  --- grammar under [`cosmic.http.message`]'s readers and the server's.
  record Parser
    --- Takes bytes of `chunk` from `from` up to the next step: the
    --- head read whole, a piece of the body (of at most `most` bytes,
    --- when given), the message's end, or a refusal. A step but `more`
    --- leaves the bytes after it in the chunk, at `next`. Once `done`,
    --- `refused` or `empty`, every later call returns it again. A `head`
    --- or `data` step that ends the message is followed by `done` at the
    --- next call, whatever bytes it is given: `from` may be past the
    --- chunk's end, so a caller need not wait for more bytes to learn it.
    feed: function(Parser, chunk: string, from: integer, most?: integer): Event
    --- Says the stream ended: `done` for a response whose body is every
    --- byte up to there, `empty` where no message began, a refusal
    --- where one was cut short. Its `next` is 1: no chunk is given.
    finish: function(Parser): Event
    --- The head, once the `head` step.
    message: function(Parser): Parsed?
    --- Bytes of the message taken so far.
    taken: function(Parser): integer
  end

  --- A reply to write, checked by [`wire.check`] first.
  record Reply
    --- The status, from 100 to 999.
    status: integer
    --- Name to value, written as given, in name order, but for a
    --- Content-Length (any case of the name), which is the body's size
    --- as `length` is, and is written as the server frames the body.
    --- A list value writes one line per element, in order, for a
    --- header that cannot be joined with ", " (Set-Cookie); an empty
    --- list writes nothing, and a list of Content-Length is refused.
    headers?: {string: string | {string}}
    --- nil for none, a string, or a Reader, which [`wire.send`] closes.
    mut body?: string | Stream.Reader
    --- The body's size: a string's own, a Reader's, or, with no body,
    --- 0, but for a HEAD the size of a GET's body, and for a 304 a
    --- 200's. A Reader without it goes chunked to an HTTP/1.1 client,
    --- and to an HTTP/1.0 one until the connection closes.
    mut length?: integer
    --- Whether the connection closes after the reply.
    close?: boolean
    --- The request's method; nil is taken for one that is not HEAD.
    method?: string
    --- The request's version.
    mut version?: string
    --- The Date header's value.
    mut date: string
  end
end

--- What a single read of the source asks for at most.
local CHUNK <const> = 64 * 1024

--- A byte no header value holds: a control other than HTAB, or DEL.
local VALUE_CONTROL <const> = "[%z\1-\8\10-\31\127]"

--- The reason phrase of each status this server names.
local REASONS <const>: {integer:string} = {
  [100] = "Continue", [101] = "Switching Protocols",
  [200] = "OK", [201] = "Created", [202] = "Accepted", [203] = "Non-Authoritative Information",
  [204] = "No Content", [205] = "Reset Content", [206] = "Partial Content",
  [300] = "Multiple Choices", [301] = "Moved Permanently", [302] = "Found", [303] = "See Other",
  [304] = "Not Modified", [307] = "Temporary Redirect", [308] = "Permanent Redirect",
  [400] = "Bad Request", [401] = "Unauthorized", [403] = "Forbidden", [404] = "Not Found",
  [405] = "Method Not Allowed", [406] = "Not Acceptable", [408] = "Request Timeout",
  [409] = "Conflict", [410] = "Gone", [411] = "Length Required", [412] = "Precondition Failed",
  [413] = "Content Too Large", [414] = "URI Too Long", [415] = "Unsupported Media Type",
  [416] = "Range Not Satisfiable", [417] = "Expectation Failed", [421] = "Misdirected Request",
  [422] = "Unprocessable Content", [426] = "Upgrade Required", [428] = "Precondition Required",
  [429] = "Too Many Requests", [431] = "Request Header Fields Too Large",
  [500] = "Internal Server Error", [501] = "Not Implemented", [502] = "Bad Gateway",
  [503] = "Service Unavailable", [504] = "Gateway Timeout", [505] = "HTTP Version Not Supported",
}

--- The headers the server writes itself, by lowercased name. It writes
--- Content-Length too, but a reply may give one, which [`wire.check`]
--- holds to the body.
local OWNED <const>: {string:boolean} = {
  date = true, ["transfer-encoding"] = true, connection = true,
}

--- `status`'s reason phrase, "" for one this server does not name.
function wire.reason(status: integer): string
  return REASONS[status] or ""
end

--- An Input over `source`, holding nothing read yet.
function wire.input(source: Stream.Reader): wire.Input
  return { source = source, buf = "", at = 1, taken = 0, long = false }
end

--- Whether `input` holds bytes read and not taken.
function wire.buffered(input: wire.Input): boolean
  return input.at <= #input.buf
end

--- Reads one chunk into `input` when it holds none: true once it holds
--- bytes, false at the source's end, or nil and the source's [`Failure`].
function wire.fill(input: wire.Input): (boolean) | (nil, Failure)
  if wire.buffered(input) then return true end
  local chunk, why = input.source:read(CHUNK)
  if chunk == nil then return nil, why end
  if chunk == false then return false end
  input.buf, input.at = chunk, 1
  return true
end

--- Up to `most` bytes, from what is held first, then from the source:
--- false at its end, or nil and a [`Failure`].
local function take(input: wire.Input, most: integer): (string | false) | (nil, Failure)
  if wire.buffered(input) then
    local piece = input.buf:sub(input.at, input.at + most - 1)
    input.at = input.at + #piece
    input.taken = input.taken + #piece
    return piece
  end
  local chunk, why = input.source:read(math.min(most, CHUNK))
  if chunk == nil then return nil, why end
  if chunk == false then return false end
  input.taken = input.taken + #chunk
  return chunk
end

--- The next line, its LF taken and not returned, a CR before it kept:
--- nil and a Failure once it would take more than `budget` bytes with its
--- LF, `input.long` set; false where the source ends first, or nil and
--- its Failure. Each chunk read is searched once, the first one at most
--- twice, so a line costs its length however it arrives.
local function line(input: wire.Input, budget: integer): (string | false) | (nil, Failure)
  input.long = false
  do
    -- The line whole in the buffer, as a head's lines mostly are.
    local at = input.at
    local lf = input.buf:find("\n", at, true)
    if lf ~= nil and lf - at + 1 <= budget then
      input.at = lf + 1
      input.taken = input.taken + (lf - at + 1)
      return input.buf:sub(at, lf - 1)
    end
  end
  local parts: mut {string} = {}
  local size = 0
  while true do
    local buf, at = input.buf, input.at
    local lf = buf:find("\n", at, true)
    local stop = lf or #buf + 1
    size = size + (stop - at) + (if lf ~= nil then 1 else 0 end)
    if size > budget then
      input.long = true
      return nil, Failure.new("a line passes the bytes left of limits.head_bytes")
    end
    parts[#parts + 1] = buf:sub(at, stop - 1)
    input.taken = input.taken + (stop - at) + (if lf ~= nil then 1 else 0 end)
    if lf ~= nil then
      input.at = lf + 1
      return table.concat(parts)
    end
    input.buf, input.at = "", 1
    local chunk, why = input.source:read(CHUNK)
    if chunk == nil then return nil, why end
    if chunk == false then return false end
    input.buf = chunk
  end
end

--- `text`, a line [`line`] took, without the CR that ends it: nil and
--- a Failure where it ends in a bare LF or holds a bare CR. A proxy before
--- this server may read either otherwise, ending a line where this
--- server reads on or the other way round.
local function without_crlf(text: string): (string) | (nil, Failure)
  if text:sub(-1) ~= "\r" then return nil, Failure.new("a line ends in a bare LF") end
  local bare = text:sub(1, -2)
  if bare:find("\r", 1, true) then return nil, Failure.new("a line holds a bare CR") end
  return bare
end

--- Whether `text` holds a byte no header value holds.
function wire.controls(text: string): boolean
  return text:find(VALUE_CONTROL) ~= nil
end

--- One header line, without its line end, as a [`wire.Field`]; nil and
--- a Failure where it is no header line.
function wire.field(text: string): (wire.Field) | (nil, Failure)
  local first = text:byte(1)
  if first == 32 or first == 9 then
    return nil, Failure.new("a header line is folded (obs-fold)")
  end
  local colon = text:find(":", 1, true)
  if colon == nil then return nil, Failure.new("a header line holds no ':'") end
  local name = text:sub(1, colon - 1)
  if not Fields.token(name) then
    return nil, Failure.new("a header's name is no token (space before ':'?)")
  end
  local start = text:find("[^ \t]", colon + 1)
  local value = ""
  if start ~= nil then
    local last = #text
    while true do
      local byte = text:byte(last)
      if byte ~= 32 and byte ~= 9 then break end
      last = last - 1
    end
    value = text:sub(start, last)
  end
  -- %c, a test in C, finds a tab and every control byte: the class is
  -- tried only where it finds one.
  if value:find("%c") and value:find(VALUE_CONTROL) then
    return nil, Failure.new("header " .. name .. " holds a control byte")
  end
  return { name = name:lower(), value = value }
end

--- A refusal's status and why, where there is no head to return.
local function refused(status: integer, why: string): wire.Read
  return { status = status, why = why }
end

--- The comma-separated members of a header's value, trimmed, the
--- empty ones dropped.
function wire.members(value: string): {string}
  if not value:find(",", 1, true) then
    local bare = Fields.trim(value)
    return if bare == "" then {} else { bare } end
  end
  local out: mut {string} = {}
  for member in value:gmatch("[^,]+") do
    local bare = Fields.trim(member)
    if bare ~= "" then out[#out + 1] = bare end
  end
  return out
end

--- The size a Content-Length's digits name, `math.maxinteger` for one
--- past what an integer holds; nil where they are no digits.
local function decimal(digits: string): integer?
  if not digits:find("^%d+$") then return nil end
  digits = digits:gsub("^0+", "")
  if digits == "" then return 0 end
  if #digits > 18 then return math.maxinteger end
  return assert(Number.integer(digits))
end

--- The size a Content-Length's value names; nil and a Failure where it is
--- empty or no digits, or is a list, or the joined values of a repeated
--- header, whose sizes differ (RFC 9112 6.3).
function wire.content_length(value: string): (integer) | (nil, Failure)
  local lengths = wire.members(value)
  if #lengths == 0 then return nil, Failure.new("Content-Length is empty") end
  local first = decimal(lengths[1])
  if first == nil then return nil, Failure.new("Content-Length is not digits") end
  for _, member in ipairs(lengths) do
    local n = decimal(member)
    if n == nil then return nil, Failure.new("Content-Length is not digits") end
    if n ~= first then return nil, Failure.new("Content-Length's values differ") end
  end
  return first
end

--- A request target's path and query.
local record Target
  path: string
  query: string
  --- An absolute-form target's host, and port when it names one; nil
  --- for another form.
  authority?: string
end

--- Whether `value` is a Host value (RFC 9110 7.2): empty, or a name or
--- an IPv4 address, or an IPv6 address in brackets, then a port from 0
--- to 65535 or not, as [`Url.parse`] reads an authority. A name holds
--- letters, digits and `-._~!$&'()*+;=`: the reg-name of RFC 3986 less
--- its comma, which is how two values join into one, and its percent
--- escapes, which no name a server goes by needs, so that a proxy in
--- front and the app cannot read one Host two ways.
local function valid_host(value: string): boolean
  if value == "" then return true end
  if value:find("[^%w%-._~!$&'()*+;=:%[%]]") then return false end
  -- A name or IPv4 address, and a port or not, is read here as Url.parse
  -- reads it, and an IPv6 address in brackets goes to Url.parse. Any
  -- other value is one Url.parse refuses, and is refused here.
  local name, digits = value:match("^([^:%[%]]+):?(%d*)$")
  if name ~= nil and digits ~= nil then
    local bare = (digits:gsub("^0+", ""))
    return #bare <= 5 and (math.tointeger(tonumber(bare)) or 0) <= 65535
  end
  if value:sub(1, 1) ~= "[" then return false end
  local parts, _ = Url.parse("http://" .. value .. "/")
  return parts ~= nil
end

--- The request line's target as a [`Target`], or nil and a Failure.
local function target_parts(method: string, target: string): (Target) | (nil, Failure)
  if target == "*" then
    if method ~= "OPTIONS" then return nil, Failure.new("the target * is for OPTIONS alone") end
    return { path = "*", query = "" }
  end
  if not target:find("^[!-\"$-~]+$") then
    return nil, Failure.new("the target holds a byte no URL holds, or a '#'")
  end
  if target:sub(1, 1) ~= "/" then
    local parts, why = Url.parse(target)
    if parts == nil then
      return nil, Failure.new("the target is neither a path nor an absolute URL: " .. tostring(why))
    end
    if parts.scheme ~= "http" and parts.scheme ~= "https" then
      return nil, Failure.new("an absolute target's scheme is not http or https")
    end
    if parts.userinfo ~= nil then return nil, Failure.new("an absolute target holds userinfo") end
    local host = if parts.host:find(":", 1, true) then "[" .. parts.host .. "]" else parts.host end
    local port = parts.port
    return { path = if parts.path ~= "" then parts.path else "/" end, query = parts.query or "",
      authority = if port ~= nil then host .. ":" .. tostring(port) else host end }
  end
  local mark = target:find("?", 1, true)
  if mark == nil then return { path = target, query = "" } end
  return { path = target:sub(1, mark - 1), query = target:sub(mark + 1) }
end

--- Reads one request's head from `input`, leaving its body and anything
--- after where they are. Returns the head; or a status and why for one
--- refused -- 400 malformed, 413 a Content-Length past `body_bytes`, 417
--- an expectation other than 100-continue, 431 past `head_bytes`, 501 a
--- transfer coding other than chunked, 505 a version other than 1.0 or
--- 1.1; or, with status 0, why reading
--- failed, "" where the source ended before the request's first byte.
function wire.read_head(input: wire.Input, limits: wire.Limits): wire.Read
  local start = input.taken
  -- Why the head is refused, once a line says so.
  local stopped: mut {wire.Read} = {}
  --- The refusal `next_line` has recorded: it returns nil only after one,
  --- and a connection that ended is the result should it ever not.
  local function halted(): wire.Read
    return stopped[1] or refused(0, "")
  end
  --- The next line of the head, without its CRLF; nil, `stopped` set, where
  --- there is none or it does not end in CRLF.
  local function next_line(): string?
    local text, why = line(input, limits.head_bytes - (input.taken - start))
    if text == nil then
      if input.long then
        stopped[1] = refused(431, "the head is longer than limits.head_bytes")
      else
        stopped[1] = refused(0, tostring(why))
      end
      return nil
    elseif text == false then
      if input.taken == start then
        stopped[1] = refused(0, "")
      else
        stopped[1] = refused(0, "the connection ended within a head")
      end
      return nil
    end
    local bare, bare_why = without_crlf(text)
    if bare == nil then stopped[1] = refused(400, tostring(bare_why)) end
    return bare
  end
  -- A blank line or more before the request line is passed over (RFC
  -- 9112 2.2).
  local request_line: string
  repeat
    local got_line = next_line()
    if got_line == nil then return halted() end
    request_line = got_line
  until request_line ~= ""
  local method, target, version = request_line:match("^([^ ]+) ([^ ]+) ([^ ]+)$")
  if method == nil or target == nil or version == nil then
    return refused(400, "the request line is not method, target and version")
  end
  if not Fields.token(method) then return refused(400, "the method is no token") end
  if not version:find("^HTTP/%d%.%d$") then return refused(400, "the version is not HTTP/d.d") end
  if version ~= "HTTP/1.1" and version ~= "HTTP/1.0" then
    return refused(505, "this server speaks HTTP/1.1 and HTTP/1.0")
  end
  local parts, target_why = target_parts(method, target)
  if parts == nil then return refused(400, tostring(target_why)) end
  -- Each name's first value, and the values of a name repeated, joined
  -- once the head is read: joined as each came, a name repeated through
  -- the head would cost the square of it.
  local headers: mut {string:string} = {}
  local repeated: mut {string: mut {string}} = {}
  while true do
    local text = next_line()
    if text == nil then return halted() end
    if text == "" then break end
    local got, why = wire.field(text)
    if got == nil then return refused(400, tostring(why)) end
    local name, value = got.name, got.value
    local had = headers[name]
    if had == nil then
      headers[name] = value
    else
      local list = repeated[name]
      if list == nil then
        repeated[name] = { had, value }
      else
        list[#list + 1] = value
      end
    end
  end
  for name, list in pairs(repeated) do
    -- Cookie pairs are separated by "; " (RFC 6265 5.4, RFC 9113 8.2.3).
    headers[name] = table.concat(list, if name == "cookie" then "; " else ", " end)
  end
  local spent = input.taken - start
  local host = headers["host"]
  if repeated["host"] ~= nil or (version == "HTTP/1.1" and host == nil) then
    return refused(400, "an HTTP/1.1 request names exactly one Host")
  end
  if host ~= nil and not valid_host(host) then
    return refused(400, "the Host is no host and port")
  end
  local length: integer? = 0
  local chunked = false
  local te = headers["transfer-encoding"]
  local cl = headers["content-length"]
  if te ~= nil then
    if cl ~= nil then
      return refused(400, "a request holds both Content-Length and Transfer-Encoding")
    end
    if version == "HTTP/1.0" then
      return refused(400, "an HTTP/1.0 request holds Transfer-Encoding")
    end
    -- An empty member, or an empty line, is no coding, and is refused
    -- rather than passed over: a front end may read "chunked, " and
    -- "chunked" apart.
    for member in (te .. ","):gmatch("([^,]*),") do
      if not member:find("[^ \t]") then
        return refused(400, "a Transfer-Encoding names an empty coding")
      end
    end
    local codings = wire.members(te:lower())
    if codings[#codings] ~= "chunked" then
      return refused(400, "a request's last transfer coding is not chunked")
    end
    for i = 1, #codings - 1 do
      if codings[i] == "chunked" then return refused(400, "a request is chunked twice") end
    end
    if #codings > 1 then
      return refused(501, "this server decodes no transfer coding but chunked")
    end
    chunked, length = true, nil
  elseif cl ~= nil then
    local first, length_why = wire.content_length(cl)
    if first == nil then return refused(400, tostring(length_why)) end
    length = first
    if first > limits.body_bytes then
      return refused(413, "the body is longer than limits.body_bytes")
    end
  end
  local close = version == "HTTP/1.0"
  for _, option in ipairs(wire.members((headers["connection"] or ""):lower())) do
    if option == "close" then close = true end
  end
  local expects_continue = false
  local expect = headers["expect"]
  if version == "HTTP/1.1" and expect ~= nil then
    for _, expectation in ipairs(wire.members(expect:lower())) do
      if expectation ~= "100-continue" then
        return refused(417, "this server meets no expectation but 100-continue")
      end
      expects_continue = true
    end
  end
  local authority = parts.authority
  -- An absolute-form target names the host, and Host is replaced by it
  -- (RFC 9112 3.2.2).
  if authority ~= nil then
    if not valid_host(authority) then
      return refused(400, "the target's host is no host and port")
    end
    headers["host"] = authority
  end
  return { status = 0, why = "", head = {
    method = method, target = target, path = parts.path, query = parts.query, version = version,
    headers = headers, length = length, chunked = chunked, close = close,
    continue = expects_continue, spent = spent,
  } }
end

-- The Body over Content-Length and over chunked framing are records of
-- their own, as a Stream's Readers are (see the note on objects in
-- cosmic/stream.tl).

--- Fails the body for good: `state` says how, `why` is what every later
--- read returns, and `failure` its words.
local function fail(self: BodyReader, state: wire.BodyState, why: Failure): (nil, Failure)
  self.state, self.failure, self.held = state, tostring(why), why
  return nil, why
end

--- [`fail`], returned as a step that did not go.
local function stopped(self: BodyReader, state: wire.BodyState, why: Failure): (nil, Failure)
  self.state, self.failure, self.held = state, tostring(why), why
  return nil, why
end

--- A chunked body's next line, ended by CRLF as a head's is. No line
--- passes `head_bytes`, and `spent` counts a trailer against it, and a
--- size line's extension and the zeros before its size
--- ([`next_chunk`]), but not the framing every chunk has, so many small
--- chunks pass as one large one does.
local function meta_line(self: BodyReader): (string) | (nil, Failure)
  local text, why = line(self.input, self.limits.head_bytes)
  if text == nil then
    if self.input.long then
      return fail(self, "over", Failure.new("http: a chunked body's extensions and trailers pass limits.head_bytes"))
    end
    return fail(self, "failed", why)
  end
  if text == false then
    return fail(self, "failed", Failure.new("http: the request body ended early"))
  end
  local bare, bare_why = without_crlf(text)
  if bare == nil then
    return fail(self, "bad", Failure.new("http: in a chunked body, " .. tostring(bare_why)))
  end
  return bare
end

--- A chunked body's size line, without its line end, as a
--- [`wire.ChunkSize`]; nil and a Failure where it is malformed.
function wire.chunk_size(text: string): (wire.ChunkSize) | (nil, Failure)
  local hex, rest = text:match("^(%x+)(.*)$")
  if hex == nil or rest == nil then return nil, Failure.new("a chunk's size is not hex") end
  if rest ~= "" and (not rest:find("^[ \t]*;") or rest:find(VALUE_CONTROL) ~= nil) then
    return nil, Failure.new("a chunk's extension is malformed")
  end
  -- Zeros before a size are counted too: a size line of nothing else
  -- would otherwise carry a head's worth of bytes for each byte of body.
  local digits = #hex
  hex = hex:gsub("^0+", "")
  local extra = #rest + math.max(digits - #hex - 1, 0)
  if #hex > 15 then return { size = 0, huge = true, extra = extra } end
  return { size = if hex == "" then 0 else assert(Number.integer(hex, 16)) end, huge = false, extra = extra }
end

--- Reads the next chunked size line, `left` and `phase` set from it:
--- true, or nil and a Failure where it fails.
local function next_chunk(self: BodyReader): (true) | (nil, Failure)
  local text, why = meta_line(self)
  if text == nil then return nil, why end
  local chunk, chunk_why = wire.chunk_size(text)
  if chunk == nil then return stopped(self, "bad", Failure.new("http: " .. tostring(chunk_why))) end
  self.head.spent = self.head.spent + chunk.extra
  if self.head.spent > self.limits.head_bytes then
    return stopped(self, "over", Failure.new("http: a chunked body's extensions and trailers pass limits.head_bytes"))
  end
  if chunk.huge then
    return stopped(self, "over", Failure.new("http: the body is longer than limits.body_bytes"))
  end
  local size = chunk.size
  if size == 0 then
    self.phase = "trailers"
    return true
  end
  if size > self.limits.body_bytes - self.total then
    return stopped(self, "over", Failure.new("http: the body is longer than limits.body_bytes"))
  end
  self.left, self.phase = size, "data"
  return true
end

--- Reads a chunked body's trailers, checked as header lines and
--- dropped: true at the blank line after them, or nil and a Failure.
local function trailers(self: BodyReader): (true) | (nil, Failure)
  while true do
    local text, why = meta_line(self)
    if text == nil then return nil, why end
    if text == "" then
      self.state = "done"
      return true
    end
    self.head.spent = self.head.spent + #text + 2
    if self.head.spent > self.limits.head_bytes then
      return stopped(self, "over", Failure.new("http: a chunked body's extensions and trailers pass limits.head_bytes"))
    end
    local got, field_why = wire.field(text)
    if got == nil then
      return stopped(self, "bad", Failure.new("http: a trailer is malformed: " .. tostring(field_why)))
    end
  end
end

local class BodyReader is wire.Body
  input: wire.Input
  limits: wire.Limits
  head: wire.Head
  --- Bytes left of the Content-Length, or of the chunk being read.
  mut left: integer
  --- Chunked only: "size", "data", "data end", "trailers".
  mut phase: string
  --- Bytes of the body read so far.
  mut total: integer
  mut failure: string
  --- The Failure `failure` says in words, with its kind.
  mut held?: Failure
  mut closed: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.closed then return nil, Failure.new("http: the request body is closed") end
    local held = self.held
    if held ~= nil then return nil, held end
    if self.failure ~= "" then return nil, Failure.of_words(self.failure) end
    if self.state == "done" then return false end
    local most = max_bytes or CHUNK
    if most < 1 then error("http: read's max_bytes must be positive", 2) end
    if not self.touched then
      self.touched = true
      if self.on_first_read ~= nil then self.on_first_read() end
    end
    if not self.head.chunked then
      if self.left == 0 then
        self.state = "done"
        return false
      end
      local piece, why = take(self.input, math.min(most, self.left))
      if piece == nil then return fail(self, "failed", why) end
      if piece == false then
        return fail(self, "failed", Failure.new("http: the request body ended early"))
      end
      self.left = self.left - #piece
      self.total = self.total + #piece
      if self.left == 0 then self.state = "done" end
      return piece
    end
    while true do
      if self.phase == "size" then
        local ok, why = next_chunk(self)
        if not ok then return nil, why end
      elseif self.phase == "data" then
        local piece, why = take(self.input, math.min(most, self.left))
        if piece == nil then return fail(self, "failed", why) end
        if piece == false then
          return fail(self, "failed", Failure.new("http: the request body ended early"))
        end
        self.left = self.left - #piece
        self.total = self.total + #piece
        if self.left == 0 then self.phase = "data end" end
        return piece
      elseif self.phase == "data end" then
        local text, why = meta_line(self)
        if text == nil then return nil, why end
        if text ~= "" then
          return fail(self, "bad", Failure.new("http: a chunk's data runs past its size"))
        end
        self.phase = "size"
      else
        local ok, why = trailers(self)
        if not ok then return nil, why end
        return false
      end
    end
  end

  --- Closing the body leaves the connection be: what of it is unread,
  --- the server discards before the next request.
  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end

  function drain(self): boolean
    -- Read past a close: the server discards what the handler left.
    local closed = self.closed
    self.closed = false
    while self.state == "open" do
      local piece, _ = self:read()
      if piece == nil then break end
    end
    self.closed = closed
    return self.state == "done"
  end
end

--- The body of the request `head` describes, read from `input` as the
--- caller reads it: no byte is taken from the connection before the
--- first read, which calls `on_first_read` (nil for none).
function wire.body(input: wire.Input, head: wire.Head, limits: wire.Limits,
                   on_first_read?: function()): wire.Body
  local r: BodyReader = {
    input = input, limits = limits, head = head, left = head.length or 0,
    phase = "size", total = 0, failure = "", held = nil, closed = false, touched = false,
    on_first_read = on_first_read,
    state = if (not head.chunked and (head.length or 0) == 0) then "done" else "open" end, skip = nil,
  }
  return r
end

--- True, or nil and why the server cannot send `headers` as given: a name that is
--- no token, a value holding CR, LF or NUL, or a header the server
--- writes itself.
local function headers_trouble(headers: {string: string | {string}}): (true) | (nil, Failure)
  for name, value in pairs(headers) do
    if not Fields.token(name) then
      return nil, Failure.new(("header %q: its name is no token"):format(name))
    end
    if value is string then
      if value:find("[\r\n%z]") then
        return nil, Failure.new(("header %s: its value holds CR, LF or NUL"):format(name))
      end
    else
      for _, entry in ipairs(value) do
        if entry:find("[\r\n%z]") then
          return nil, Failure.new(("header %s: its value holds CR, LF or NUL"):format(name))
        end
      end
    end
    if OWNED[name:lower()] == true then
      return nil, Failure.new(("header %s: the server writes it itself"):format(name))
    end
  end
  return true
end

--- Whether a reply of `status` carries no body: a 1xx, 204 or 304.
local function bodiless(status: integer): boolean
  return status < 200 or status == 204 or status == 304
end

--- The size a reply's Content-Length header gives, under any case of
--- its name, false for none; or nil and a Failure saying why it cannot
--- be sent: no digits,
--- a size past 18 of them, or the name given twice in different cases.
local function given_length(headers: {string: string | {string}}): (integer | false) | (nil, Failure)
  local names: mut {string} = {}
  for name in pairs(headers) do
    if name:lower() == "content-length" then names[#names + 1] = name end
  end
  if #names == 0 then return false end
  if #names > 1 then
    table.sort(names)
    return nil, Failure.new(("headers %s: Content-Length is given twice"):format(table.concat(names, " and ")))
  end
  local name, value = names[1], headers[names[1]]
  if value is {string} then -- checked: is_on_record
    return nil, Failure.new(("header %s: Content-Length is one value, not a list"):format(name))
  end
  assert(value, "wire: a name collected from the headers holds a value")
  local size = decimal(value)
  if size == nil then
    return nil, Failure.new(("header %s: %q is not digits"):format(name, value))
  end
  if size == math.maxinteger then
    return nil, Failure.new(("header %s: %s is too large"):format(name, value))
  end
  return size
end

--- The size `reply`, which [`wire.check`] passed, declares: its
--- Content-Length header's or its `length`, nil for neither.
local function declared(reply: wire.Reply): integer?
  local size, _ = given_length(reply.headers or {})
  if size == nil or size == false then return reply.length end
  return size
end

--- True, or nil and a Failure saying why `reply` cannot be sent: a status outside 100 to 999, a
--- header [`headers_trouble`] refuses, a body given to a 1xx, 204 or
--- 304, or a size it declares, by Content-Length or `length`, that is
--- below 0, that the two give differently, that a 1xx or 204 is given
--- (RFC 9110 8.6), or that is not the body's: a string's own length, or
--- 0 where there is no body (nil or ""), but to HEAD, whose size is the
--- GET's. A 304's is the size of a 200's body, as RFC 9110 8.6 asks,
--- which no body here shows, and is passed on as given.
function wire.check(reply: wire.Reply): (true) | (nil, Failure)
  local status = reply.status
  if status < 100 or status > 999 then
    return nil, Failure.new("the status is not from 100 to 999")
  end
  local headers = reply.headers or {}
  local fine, trouble = headers_trouble(headers)
  if not fine then return nil, trouble end
  local given, why = given_length(headers)
  if given == nil then return nil, why end
  local length = reply.length
  if length ~= nil and length < 0 then return nil, Failure.new("the length is below 0") end
  if given ~= false and length ~= nil and given ~= length then
    return nil, Failure.new(("the Content-Length header is %d, but the length is %d"):format(given, length))
  end
  local size = if given == false then length else given end
  local body = reply.body
  if body == "" then body = nil end
  if bodiless(status) then
    if body ~= nil then
      return nil, Failure.new(("no body goes with status %d"):format(status))
    end
    if size ~= nil and status ~= 304 then
      return nil, Failure.new(("no Content-Length goes with status %d"):format(status))
    end
    return true
  end
  if size == nil then return true end
  if body is string then
    if size ~= #body then
      return nil, Failure.new(("the Content-Length is %d, but the body is %s"):format(size, String.counted(#body, "byte")))
    end
  elseif body == nil and size ~= 0 and reply.method ~= "HEAD" then
    return nil, Failure.new(("the Content-Length is %d, but the reply has no body: only a reply to HEAD gives a size" ..
      " without its bytes"):format(size))
  end
  return true
end

--- How a reply is framed: the Content-Length to write (nil for none),
--- whether it goes chunked, and whether the connection closes after it.
local function framing(reply: wire.Reply): integer?, boolean, boolean
  local close = reply.close == true
  local size = declared(reply)
  if bodiless(reply.status) then return reply.status == 304 and size or nil, false, close end -- checked: and_ternary
  local body = reply.body
  if body == nil or body == "" then return size or 0, false, close end
  if body is string then return #body, false, close end
  if size ~= nil then return size, false, close end
  if reply.version == "HTTP/1.1" then return nil, true, close end
  -- An HTTP/1.0 client reads no chunks: the body ends where the
  -- connection does.
  return nil, false, true
end

--- The head of `reply`, framed by `length` and `chunked`.
local function head_text(reply: wire.Reply, length: integer?, chunked: boolean,
                         close: boolean): string
  local lines: mut {string} = {
    ("HTTP/1.1 %d %s"):format(reply.status, wire.reason(reply.status)),
    "Date: " .. reply.date,
  }
  local names: mut {string} = {}
  local headers = reply.headers or {}
  for name in pairs(headers) do
    if name:lower() ~= "content-length" then names[#names + 1] = name end
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local value = headers[name]
    if value is string then
      lines[#lines + 1] = name .. ": " .. value
    elseif value ~= nil then
      for _, entry in ipairs(value) do
        lines[#lines + 1] = name .. ": " .. entry
      end
    end
  end
  if length ~= nil then lines[#lines + 1] = "Content-Length: " .. tostring(length) end
  if chunked then lines[#lines + 1] = "Transfer-Encoding: chunked" end
  if close then lines[#lines + 1] = "Connection: close" end
  return table.concat(lines, "\r\n") .. "\r\n\r\n"
end

--- Copies a Reader body to `w` as `length` bytes, as chunks, or until
--- it ends: "" and "" once sent; the writer's failure first, or the
--- Reader's second, where one failed. A Reader that ends short of
--- `length`, or fails, cuts the reply short.
local function copy_body(w: Stream.Writer, body: Stream.Reader, length: integer?,
                         chunked: boolean): string, string
  local left = length
  while left == nil or left > 0 do
    local piece, why = body:read(if left ~= nil then math.min(left, CHUNK) else CHUNK end)
    if piece == nil then return "", tostring(why) end
    if piece == false then
      if left ~= nil then
        return "", "the reply body ended " .. String.counted(left, "byte") .. " short of its length"
      end
      break
    end
    -- What the Reader contract rules out, a user's Reader may still do:
    -- an empty chunk would end a chunked body early, and one longer than
    -- asked for run past the Content-Length, the bytes after read as a
    -- reply of their own.
    if piece == "" then return "", "the reply body's Reader gave an empty chunk" end
    if left ~= nil and #piece > left then
      return "", "the reply body's Reader gave more bytes than asked for"
    end
    if left ~= nil then left = left - #piece end
    local ok, write_why = w:write(if chunked then ("%x\r\n"):format(#piece) .. piece .. "\r\n" else piece end)
    if not ok then return tostring(write_why), "" end
  end
  if chunked then
    local ok, why = w:write("0\r\n\r\n")
    if not ok then return tostring(why), "" end
  end
  return "", ""
end

--- Writes `reply`, which [`wire.check`] passed, to `w`, and closes its
--- Reader body, if any. A HEAD's reply has the head a GET's would and
--- no body; a 1xx, 204 or 304 has no body, and a Content-Length only
--- where a 304 gives one.
--- A reply cut short, by the writer or the Reader body failing, closes
--- the connection.
function wire.send(w: Stream.Writer, reply: wire.Reply): wire.Sent
  local length, chunked, close = framing(reply)
  local head = head_text(reply, length, chunked, close)
  local body = reply.body
  local reader: Stream.Reader? = nil
  if body ~= nil and not body is string then reader = body end
  local write_why, body_why = "", ""
  if reply.method == "HEAD" or bodiless(reply.status) then
    local ok, why = w:write(head)
    if not ok then write_why = tostring(why) end
  elseif reader == nil then
    -- In CHUNK slices, as a Reader body goes: a write's timeout bounds
    -- the whole write, and a large body over a slow link would pass it.
    -- The head goes with the body's first slice, in one write.
    local text = if body is string then body else "" end
    local first = math.max(CHUNK - #head, 0)
    local ok, why = w:write(if #text <= first then head .. text else head .. text:sub(1, first) end)
    if not ok then write_why = tostring(why) end
    local from = first + 1
    while ok == true and from <= #text do
      local wrote, trouble = w:write(text:sub(from, from + CHUNK - 1))
      ok = wrote
      if not wrote then write_why = tostring(trouble) end
      from = from + CHUNK
    end
  else
    local ok, why = w:write(head)
    if not ok then
      write_why = tostring(why)
    else
      write_why, body_why = copy_body(w, reader, length, chunked)
    end
  end
  if reader ~= nil then local _, _ = reader:close() end
  return { close = close or write_why ~= "" or body_why ~= "", write_failure = write_why,
    body_failure = body_why }
end

-- One parser, a step at a time, for every HTTP/1 message read here:
-- [`cosmic.http.message`]'s readers feed it what they are fed, and the
-- server feeds it its connection's bytes. It does work linear in the
-- bytes given, holds no more than its Grammar allows, and decides the
-- same wherever the bytes split.

--- A protocol's name and version: `HTTP/1.1`, `RTSP/1.0`.
local PROTOCOL <const> = "^%u+/%d%.%d$"

--- A request target: visible ASCII but `#`, which starts a fragment, a
--- part of a URL never sent (RFC 9112 3.2): a reader that cut the
--- target there and one that did not would read two targets.
local TARGET <const> = "^[!-\"$-~]+$"

--- Whether `text` is a protocol's name and version, as `HTTP/1.1` is.
function wire.protocol(text: string): boolean
  return text:find(PROTOCOL) ~= nil
end

--- Whether `text` is a request target a [`wire.Parser`] reads: visible
--- ASCII but `#`.
function wire.target(text: string): boolean
  return text:find(TARGET) ~= nil
end

--- Where a parser is in its message. A line phase reads to the next LF;
--- "length", "data" and "end" take body bytes; "complete" has read the
--- message whole.
local enum Phase
  "start"
  "headers"
  "length"
  "size"
  "data"
  "data end"
  "trailers"
  "end"
  "complete"
end

local LINE_PHASE <const>: {Phase:boolean} = {
  start = true, headers = true, size = true, ["data end"] = true, trailers = true,
}

--- A parser's state.
local record ParserState
  mut final?: wire.Event
  mut phase: Phase
  --- Whether the message is a response, which the first line settles.
  mut response: boolean
  --- Bytes of the message taken so far.
  mut taken: integer
  --- The unfinished line's pieces, and their bytes.
  mut pieces: mut {string}
  mut line_size: integer
  --- Most bytes the line being read may take, and the code and reason a
  --- longer one is refused with. They are settled where the line
  --- starts, so that where the bytes split decides none of them.
  mut budget: integer
  mut budget_code: integer
  mut budget_reason: string
  --- Bytes counted against `head_bytes`: the head, then a chunked body's
  --- extensions and trailers.
  mut spent: integer
  mut first: string
  mut second: string
  mut third: string
  --- Each header's values by lowercased name, and the names in the
  --- order first sent.
  values: mut {string: mut {string}}
  names: mut {string}
  mut count: integer
  --- Bytes left of the Content-Length, or of the chunk being read.
  mut left: integer
  mut body_size: integer
  mut parsed?: wire.Parsed
end

--- A parser held to `g`.
function wire.parser(g: wire.Grammar): wire.Parser
  local st: ParserState = {
    phase = "start", response = g.kind == "response", taken = 0, pieces = {}, line_size = 0, budget = 0,
    budget_code = 0, budget_reason = "", spent = 0, first = "", second = "", third = "", values = {}, names = {},
    count = 0, left = 0, body_size = 0,
  }

  local function settle(answer: wire.Event): wire.Event
    st.final = answer
    st.pieces = {}
    return answer
  end

  local function refuse(code: integer, why: string): wire.Event
    return settle({ step = "refused", next = 1, code = code, reason = why })
  end

  local function done(at: integer): wire.Event
    st.phase = "complete"
    return settle({ step = "done", next = at, code = 0, reason = "" })
  end

  --- Sets the budget of a line of the head that starts here.
  local function head_line()
    local left = g.head_bytes - st.taken
    if left < g.line_bytes then
      st.budget, st.budget_code = left, 431
      st.budget_reason = "the head is longer than " .. String.counted(g.head_bytes, "byte")
    else
      st.budget, st.budget_code = g.line_bytes, 431
      st.budget_reason = "a line is longer than " .. String.counted(g.line_bytes, "byte")
    end
  end

  --- Sets the budget of a chunked body's line that starts here.
  local function body_line(phase: Phase)
    st.phase = phase
    if phase == "data end" then
      st.budget, st.budget_code, st.budget_reason = 2, 400, "a chunk's data is not followed by CRLF"
    else
      st.budget, st.budget_code = g.line_bytes, 413
      st.budget_reason = "a line is longer than " .. String.counted(g.line_bytes, "byte")
    end
  end

  --- Counts `bytes` of a chunked body's framing against the head's
  --- limit: whether they fit.
  local function spend(bytes: integer): boolean
    st.spent = st.spent + bytes
    return st.spent <= g.head_bytes
  end

  local OVER_HEAD <const> = "a chunked body's extensions and trailers pass " ..
    String.counted(g.head_bytes, "byte")
  local OVER_BODY <const> = "the body is longer than " .. String.counted(g.body_bytes, "byte")

  --- What the first line decides: a refusal, or nil to go on.
  local function first_line(text: string): wire.Event?
    local protocol: string
    if g.kind == nil then
      -- A status line starts with a protocol, which holds a `/` that no
      -- method may: the first word tells the kinds apart.
      st.response = (text:match("^[^ ]*") or ""):find(PROTOCOL) ~= nil
    end
    if st.response then
      local name, status, rest = text:match("^([^ ]+) (%d%d%d)(.*)$")
      if name == nil or status == nil or rest == nil or (rest ~= "" and rest:sub(1, 1) ~= " ") then
        return refuse(400, "the status line is not protocol, status and reason")
      end
      if status < "100" then return refuse(400, "the status is below 100") end
      if wire.controls(rest) then return refuse(400, "the reason phrase holds a control byte") end
      protocol = name
      st.first, st.second, st.third = name, status, rest:sub(2)
    else
      -- A parser of either kind whose first word is no method has met
      -- neither kind: describing the request line would mislead, as for
      -- `HTTP/2 200 OK`.
      if g.kind == nil and not Fields.token(text:match("^[^ ]*") or "") then
        return refuse(400, "the first line is neither a request line nor a status line")
      end
      local method, target, name = text:match("^([^ ]+) ([^ ]+) ([^ ]+)$")
      if method == nil or target == nil or name == nil then
        return refuse(400, "the request line is not method, target and protocol")
      end
      if not Fields.token(method) then return refuse(400, "the method is no token") end
      if not target:find(TARGET) then
        return refuse(400, "the target holds a byte outside visible ASCII, or a '#'")
      end
      protocol = name
      st.first, st.second, st.third = method, target, name
    end
    if g.accepted[protocol] ~= true then
      local names: mut {string} = {}
      for accepted in pairs(g.accepted) do
        names[#names + 1] = accepted
      end
      table.sort(names)
      -- Another version of HTTP is one a server names in its answer
      -- (505); anything else is no request it reads.
      local code = if protocol:find("^HTTP/%d%.%d$") then 505 else 400 end
      return refuse(code, "the protocol is not " .. table.concat(names, " or "))
    end
    st.phase = "headers"
    return nil
  end

  --- The head, read whole, as a [`wire.Parsed`]; `phase` is set by the
  --- caller.
  local function parsed(after: integer, protocol: string, length: integer?, chunked: boolean, bodied: boolean): wire.Event
    local headers: mut {string:string} = {}
    for _, name in ipairs(st.names) do
      local list = st.values[name]
      if list ~= nil then
        -- Cookie pairs are separated by "; " (RFC 6265 5.4, RFC 9113 8.2.3).
        headers[name] = table.concat(list, if name == "cookie" then "; " else ", " end)
      end
    end
    st.parsed = {
      kind = if st.response then "response" else "request" end, first = st.first, second = st.second,
      third = st.third, protocol = protocol, headers = headers, values = st.values, length = length,
      chunked = chunked, bodied = bodied,
    }
    return { step = "head", next = after, code = 0, reason = "" }
  end

  --- What the head, read whole, says of the body: the `head` step, the
  --- bytes after it at `after` of the chunk given, or a refusal; `phase`
  --- is set for what follows.
  local function framed(after: integer): wire.Event
    st.spent = st.taken
    local te, cl = st.values["transfer-encoding"], st.values["content-length"]
    if te ~= nil and cl ~= nil then
      return refuse(400, "a message holds both Content-Length and Transfer-Encoding")
    end
    local protocol = if st.response then st.first else st.third end
    local length: integer? = nil
    if te ~= nil then
      if protocol ~= "HTTP/1.1" then
        return refuse(400, "a message that is not HTTP/1.1 holds Transfer-Encoding")
      end
      -- An empty member, or an empty line, is no coding, and is refused
      -- rather than passed over: a front end may read "chunked, " and
      -- "chunked" apart.
      for _, value in ipairs(te) do
        for member in (value .. ","):gmatch("([^,]*),") do
          if not member:find("[^ \t]") then
            return refuse(400, "a Transfer-Encoding names an empty coding")
          end
        end
      end
      local codings = wire.members(table.concat(te, ", "):lower())
      if #codings ~= 1 or codings[1] ~= "chunked" then
        -- A coding before a last `chunked` alone is one a server could
        -- decode and does not (501); any other list frames no body.
        local code = 400
        if codings[#codings] == "chunked" then
          code = 501
          for i = 1, #codings - 1 do
            if codings[i] == "chunked" then code = 400 end
          end
        end
        return refuse(code, "the transfer coding is not chunked alone")
      end
    elseif cl ~= nil then
      local size, why = wire.content_length(table.concat(cl, ", "))
      if size == nil then return refuse(400, tostring(why)) end
      length = size
    end
    if st.response then
      local status = st.second
      if g.head_only or status < "200" or status == "204" or status == "304" then
        st.phase = "complete"
        return parsed(after, protocol, length, te ~= nil, false)
      end
    end
    if te ~= nil then
      body_line("size")
      return parsed(after, protocol, nil, true, true)
    end
    if length == nil then
      if not st.response then
        st.phase = "complete"
        return parsed(after, protocol, nil, false, false)
      end
      local mode = g.lengthless or (if protocol:sub(1, 5) == "HTTP/" then "to close" else "empty" end)
      if mode == "empty" then
        st.phase = "complete"
        return parsed(after, protocol, nil, false, false)
      end
      st.phase = "end"
      return parsed(after, protocol, nil, false, true)
    end
    if length > g.body_bytes then return refuse(413, OVER_BODY) end
    if length == 0 then
      st.phase = "complete"
      return parsed(after, protocol, 0, false, false)
    end
    st.left, st.phase = length, "length"
    return parsed(after, protocol, length, false, true)
  end

  --- What a whole line, without its LF, decides: a step, or nil to go
  --- on. `after` is where the chunk given goes on after the line.
  local function whole_line(raw: string, after: integer): wire.Event?
    if raw:sub(-1) ~= "\r" then return refuse(400, "a line ends in a bare LF") end
    local text = raw:sub(1, -2)
    if text:find("\r", 1, true) then return refuse(400, "a line holds a bare CR") end
    local phase = st.phase
    if phase == "start" then
      -- A blank line or more before the first line is passed over (RFC
      -- 9112 2.2).
      if text == "" then
        head_line()
        return nil
      end
      local answer = first_line(text)
      if answer == nil then head_line() end
      return answer
    elseif phase == "headers" then
      if text == "" then
        return framed(after)
      end
      st.count = st.count + 1
      if st.count > g.max_headers then
        return refuse(431, "more than " .. String.counted(g.max_headers, "header"))
      end
      local got, why = wire.field(text)
      if got == nil then return refuse(400, tostring(why)) end
      if st.values[got.name] == nil then
        st.values[got.name] = {}
        st.names[#st.names + 1] = got.name
      end
      local list = assert(st.values[got.name])
      list[#list + 1] = got.value
      head_line()
      return nil
    elseif phase == "size" then
      local chunk, why = wire.chunk_size(text)
      if chunk == nil then return refuse(400, tostring(why)) end
      if not spend(chunk.extra) then return refuse(413, OVER_HEAD) end
      if chunk.huge then return refuse(413, OVER_BODY) end
      if chunk.size == 0 then
        body_line("trailers")
        return nil
      end
      if chunk.size > g.body_bytes - st.body_size then return refuse(413, OVER_BODY) end
      st.left, st.phase = chunk.size, "data"
      return nil
    elseif phase == "data end" then
      if text ~= "" then return refuse(400, "a chunk's data is not followed by CRLF") end
      body_line("size")
      return nil
    end
    -- Trailers are checked as header lines and dropped.
    if text == "" then return done(after) end
    if not spend(#text + 2) then return refuse(413, OVER_HEAD) end
    local got, why = wire.field(text)
    if got == nil then return refuse(400, "a trailer is malformed: " .. tostring(why)) end
    body_line("trailers")
    return nil
  end

  head_line()

  local function feed(_: wire.Parser, chunk: string, from: integer, most?: integer): wire.Event
    if most ~= nil and most < 1 then error("http: a parser's most must be positive", 2) end
    local final = st.final
    if final ~= nil then return final end
    local size = #chunk
    local pos = math.min(math.max(from, 1), size + 1)
    if st.phase == "complete" then return done(pos) end
    while pos <= size do
      local phase = st.phase
      if LINE_PHASE[phase] == true then
        local lf = chunk:find("\n", pos, true)
        local stop = lf or size + 1
        local got = stop - pos + (if lf ~= nil then 1 else 0 end)
        if st.line_size + got > st.budget then return refuse(st.budget_code, st.budget_reason) end
        st.taken = st.taken + got
        if lf == nil then
          if stop > pos then
            local piece = chunk:sub(pos, stop - 1)
            st.pieces[#st.pieces + 1] = piece
          end
          st.line_size = st.line_size + got
          return { step = "more", next = size + 1, code = 0, reason = "" }
        end
        local raw: string
        if #st.pieces == 0 then
          -- The line whole in this chunk, as a head's lines mostly are.
          raw = chunk:sub(pos, lf - 1)
        else
          if lf > pos then
            local piece = chunk:sub(pos, lf - 1)
            st.pieces[#st.pieces + 1] = piece
          end
          raw = table.concat(st.pieces)
          st.pieces = {}
        end
        st.line_size = 0
        pos = lf + 1
        local answer = whole_line(raw, pos)
        if answer ~= nil then return answer end
      elseif phase == "end" then
        local got = size - pos + 1
        if most ~= nil and most < got then got = most end
        if got > g.body_bytes - st.body_size then return refuse(413, OVER_BODY) end
        local piece = chunk:sub(pos, pos + got - 1)
        st.body_size = st.body_size + got
        st.taken = st.taken + got
        return { step = "data", next = pos + got, piece = piece, code = 0, reason = "" }
      else
        local want = st.left
        if most ~= nil and most < want then want = most end
        local piece = chunk:sub(pos, pos + want - 1)
        pos = pos + #piece
        st.body_size = st.body_size + #piece
        st.taken = st.taken + #piece
        st.left = st.left - #piece
        if st.left == 0 then
          if phase == "length" then
            st.phase = "complete"
          else
            body_line("data end")
          end
        end
        return { step = "data", next = pos, piece = piece, code = 0, reason = "" }
      end
    end
    return { step = "more", next = pos, code = 0, reason = "" }
  end

  local function finish(_: wire.Parser): wire.Event
    local final = st.final
    if final ~= nil then return final end
    if st.phase == "end" or st.phase == "complete" then return done(1) end
    if st.phase == "start" and st.line_size == 0 then
      return settle({ step = "empty", next = 1, code = 0, reason = "" })
    end
    return refuse(400, "the stream ended within a message")
  end

  return {
    feed = feed,
    finish = finish,
    message = function(_: wire.Parser): wire.Parsed? return st.parsed end,
    taken = function(_: wire.Parser): integer return st.taken end,
  }
end

return wire
