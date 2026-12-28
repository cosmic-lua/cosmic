--- HTTP/1.1 wire framing. [`wire.parser`] implements the HTTP/1 message grammar, reading a message one step at a time
--- from supplied bytes. [`cosmic.http.message`]'s readers wrap the parser and gather the body. For [`Server.serve`],
--- this module reads a request head from a connection, decodes the request body as the handler reads it, and writes a
--- reply head and body. The code that reads untrusted bytes is fuzzed over arbitrary byte chunking in
--- cosmic/http/wire_fuzz_test.tl and, through its readers, in cosmic/http/message_fuzz_test.tl.
---
--- Heads are read one line at a time, with each line found in the chunk that ends it. A head sent one byte at a time
--- therefore costs the same as one sent whole. Bytes read past one request stay in [`Input`] for the next, preserving
--- pipelined requests.
--- @tree

local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Ip = require("cosmic.net.ip")
local Number = require("cosmic.number")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Url = require("cosmic.url")
local chunks_raw = require("internal.cosmic.chunks")
local fields_raw = require("internal.cosmic.fields")
local text_raw = require("internal.cosmic.text")

local record wire
  --- The bytes that begin an HTTP/2 connection (RFC 9113 section 3.4): [`H2.PREFACE`], kept here so that a server
  --- can look for them with no HTTP/2 loaded.
  H2_PREFACE: string
  FRESH_NS: integer
  --- The bounds one request is read under.
  record Limits
    --- Maximum bytes for a head, including its request line and leading blank lines. Also bounds the head plus a
    --- chunked body's chunk extensions and trailers.
    head_bytes: integer
    --- The most bytes of a body, once decoded.
    body_bytes: integer
    --- The most bytes of one line of the head, or of a chunked body's
    --- framing, its CRLF included.
    line_bytes: integer
    --- The most header lines of a head.
    max_headers: integer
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
    --- The parser of the last head read, where that request had no body:
    --- nothing feeds it again, so the next head takes it.
    mut spare?: Parser
    --- The last valid Host: requests on a connection usually share the same one.
    mut host?: string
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
    --- Headers keyed by lowercased name. Repeated values are joined with ", ", except repeated `cookie` values, which
    --- are joined with "; " (RFC 6265 5.4).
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
    --- The parser that read the head, and reads the body.
    parser: Parser
  end

  --- Why [`wire.read_head`] read no head.
  record Refusal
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

  --- State of a request body:
  --- - "open": more bytes may arrive.
  --- - "done": read to the end.
  --- - "over": passed `body_bytes` (413).
  --- - "bad": malformed chunked framing (400).
  --- - "failed": the connection failed or ended before the body did.
  enum BodyState
    "open"
    "done"
    "over"
    "bad"
    "failed"
  end

  --- A request body decoded as it is read. This [`Stream.Reader`] fails and records the reason in `state` if the body
  --- passes `body_bytes` or has invalid framing. In both cases the failure is [`Failure.coded`] with the status the
  --- server sends: 413 past `body_bytes`, 400 for framing.
  interface Body is Stream.Reader
    --- How the body stands.
    mut state: BodyState
    --- Nil until the body fails; then the failure, which every subsequent read returns until the body is closed.
    mut failure?: Failure
    --- Called once, before the first byte is read from the connection:
    --- where the server sends `100 Continue`.
    on_first_read?: function()
    --- Whether anything was asked of it yet.
    mut touched: boolean
    --- Reads and discards the remaining body. Returns true when the body is done, or false if it is over, bad or
    --- failed.
    drain: function(Body): boolean
  end

  --- A header line read.
  record Field
    --- Lowercased.
    name: string
    --- With the spaces around it trimmed.
    value: string
  end

  --- A header line to write.
  record Line
    --- A token, written in the case given.
    name: string
    --- One line's value, or a list that writes one line per element.
    value: string | {string}
  end

  --- A chunked body's size line read.
  record ChunkSize
    --- The chunk's size, 0 for the last chunk's.
    size: integer
    --- Whether the size exceeds 15 hex digits. When true, `size` is 0.
    huge: boolean
    --- Bytes of the line that count against the head limit: its extension and all leading zeros before the size
    --- except one.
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
    --- Maximum bytes for a head, including leading blank lines. Also bounds the head plus a chunked body's extensions
    --- and trailers.
    head_bytes: integer
    --- Most bytes of one line, its CRLF included.
    line_bytes: integer
    --- Most header lines.
    max_headers: integer
    --- Most bytes of a body, once decoded.
    body_bytes: integer
    --- For responses only: its head is all of it.
    head_only: boolean
    --- For responses only: how a response with neither a length nor chunks is framed, overriding what its protocol
    --- says.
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
    --- When `refused`, the status a server sends:
    --- - 413: a body past `body_bytes`, chunked framing past `head_bytes`, or a size line or trailer past
    ---   `line_bytes`.
    --- - 431: a head or one of its lines past its limit, or too many headers.
    --- - 501: a transfer coding before chunked.
    --- - 505: an HTTP version not accepted.
    --- - 400: anything else.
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
    --- Headers keyed by lowercased name. Repeated values are joined with ", ", except repeated `cookie` values, which
    --- are joined with "; " (RFC 6265 5.4). The server replaces `host` with an absolute-form target's authority.
    headers: mut {string:string}
    --- Headers sent on more than one line, keyed by lowercased name, with each line's value in the order sent. A
    --- header sent once appears in `headers` alone.
    repeated: {string:{string}}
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
  interface Parser
    --- Reads bytes of `chunk` starting at `from` up to the next step: a complete head, a body piece (of at most
    --- `most` bytes, when given), the message's end, or a refusal. Any step other than `more` leaves the remaining
    --- bytes in `chunk` starting at `next`. Once the parser reaches `done`, `refused`, or `empty`, every later call
    --- returns that same step. If a `head` or `data` step ends the message, the next call returns `done` regardless
    --- of the bytes given. `from` may be past the end of `chunk`, so a caller does not need to wait for more bytes to
    --- get `done`.
    feed: function(Parser, chunk: string, from: integer, most?: integer): Event
    --- Signals that the stream ended. Returns `done` for a response whose body ends with the stream, `empty` when no
    --- message began, or a refusal when a message was cut short. Its `next` is 1 because no chunk is given.
    finish: function(Parser): Event
    --- Returns the head after the `head` step.
    message: function(Parser): Parsed?
    --- Returns the number of message bytes taken so far.
    taken: function(Parser): integer
    --- Returns whether the whole message is read and the next step is `done`.
    ended: function(Parser): boolean
    --- Limits the body to `bytes` in place of the grammar's `body_bytes`. Call it after the `head` step and before
    --- the body's first byte; it raises otherwise. Returns a 413 refusal if the head's Content-Length already exceeds
    --- `bytes`, and every later step returns that refusal too. Returns nil if the body may be read.
    limit_body: function(Parser, bytes: integer): Event?
    --- Resets the parser to read another message under `g`, like a new parser from [`wire.parser`]. Values returned
    --- from the last message stay unchanged.
    again: function(Parser, g: Grammar)
  end

  --- A reply to write, checked by [`wire.check`] first.
  record Reply
    --- The status, from 100 to 999.
    status: integer
    --- Header names to values, written as given in name order. Content-Length (in any case) sets the body's size like
    --- `length` does, and the server writes it when framing the body. A list value writes one line per element in
    --- order, for headers that cannot be joined with ", " (such as Set-Cookie). An empty list writes nothing, and a
    --- list for Content-Length is refused.
    headers?: {string: string | {string}}
    --- nil for none, a string, or a Reader, which [`wire.send`] closes.
    mut body?: string | Stream.Reader
    --- The body's size: a string's length, a Reader's length, or 0 when there is no body. For HEAD it is the GET
    --- body's size, and for 304 it is the 200 body's size. Without `length`, a Reader is sent chunked to an HTTP/1.1
    --- client, or until the connection closes to an HTTP/1.0 client.
    mut length?: integer
    --- Whether the connection closes after the reply.
    mut close?: boolean
    --- The request's method. A nil value is treated as a method other than HEAD.
    method?: string
    --- The request's version.
    mut version?: string
    --- The Date header's value.
    mut date: string
    --- A 101 that switches the connection to another protocol: the
    --- head says `Connection: Upgrade`.
    upgrade?: boolean
    --- Cached by [`wire.check`] so [`wire.send`] does not read `headers` again. Holds the header lines to write and
    --- the Content-Length size (or false for none).
    mut fields?: string
    mut given?: integer | false
  end
end

--- What a single read of the source asks for at most.
local CHUNK <const> = 64 * 1024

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

--- Returns the reason phrase for `status`, or "" if the status line leaves it bare.
function wire.reason(status: integer): string
  return REASONS[status] or ""
end

--- Returns a new Input over `source` with nothing read yet.
function wire.input(source: Stream.Reader): wire.Input
  return { source = source, buf = "", at = 1, spare = nil, host = nil }
end

--- Returns whether `input` holds bytes read and not yet taken.
function wire.buffered(input: wire.Input): boolean
  return input.at <= #input.buf
end

--- Reads one chunk into `input` when its buffer is empty. Returns true once `input` holds bytes, false at the
--- source's end, or nil and the source's [`Failure`].
function wire.fill(input: wire.Input): (boolean) | (nil, Failure)
  if wire.buffered(input) then return true end
  local chunk, why = input.source:read(CHUNK)
  if chunk == nil then return nil, why end
  if chunk == false then return false end
  input.buf, input.at = chunk, 1
  return true
end

--- Parses one header line (without its line ending) into a [`wire.Field`]. Returns nil and a Failure if the line is
--- not a valid header line.
local function field(text: string): (wire.Field) | (nil, Failure)
  local first = text:byte(1)
  if first == 32 or first == 9 then
    return nil, Failure.new("a header line is folded (obs-fold)")
  end
  local colon = text:find(":", 1, true)
  if colon == nil then return nil, Failure.new("a header line holds no ':'") end
  local name = text:sub(1, colon - 1)
  if not Fields.token(name) then
    return nil, Failure.new("a header's name is not a token (space before ':'?)")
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
  -- %c runs in C and finds tabs and every control byte. The character class check runs only when %c finds one.
  if value:find("%c") and Fields.controls(value) then
    return nil, Failure.new("header " .. name .. " holds a control byte")
  end
  return { name = name:lower(), value = value }
end

--- No head, and why.
local function refused(status: integer, why: string): (nil, wire.Refusal)
  return nil, { status = status, why = why }
end

--- Returns the size named by a Content-Length value (RFC 9112 6.3). Returns nil and a Failure if the value is empty,
--- is not digits, or is a list or repeated header whose sizes differ.
local function content_length(value: string): (integer) | (nil, Failure)
  -- One size, as nearly every message gives.
  if #value <= 18 and value:find("^%d+$") ~= nil then
    return assert(math.tointeger(tonumber(value)))
  end
  local lengths = Fields.members(value)
  if #lengths == 0 then return nil, Failure.new("Content-Length is empty") end
  local first = Fields.length_or_most(lengths[1])
  if first == nil then return nil, Failure.new("Content-Length is not digits") end
  for _, member in ipairs(lengths) do
    local n = Fields.length_or_most(member)
    if n == nil then return nil, Failure.new("Content-Length is not digits") end
    if n ~= first then return nil, Failure.new("Content-Length's values differ") end
  end
  return first
end

--- A request target's path and query.
local record Target
  path: string
  query: string
  --- The host (and port, if given) of an absolute-form target, or nil for other forms.
  authority?: string
end

--- Returns whether `value` is a valid Host value (RFC 9110 7.2), as required for a request's Host header and an
--- HTTP/2 `:authority`. Valid values are empty, a name, an IPv4 address, or a bracketed IPv6 address, followed by an
--- optional port (0 to 65535) as [`Url.parse`] reads an authority. A name holds letters, digits and `-._~!$&'()*+;=`:
--- the RFC 3986 reg-name without commas or percent escapes. Commas join two values into one, and server names need no
--- percent escapes. Excluding both prevents a proxy and the app from reading one Host two ways.
function wire.host(value: string): boolean
  if value == "" then return true end
  if value:find("[^%w%-._~!$&'()*+;=:%[%]]") then return false end
  -- A name or IPv4 address with an optional port is checked here, matching Url.parse. Any other value goes to
  -- Url.parse, which accepts only a bracketed IPv6 address. If a non-bracketed value fails the match above, it lacks
  -- a name before ':', or holds a bracket, a second ':', or a non-numeric port. Url.parse refuses all of these.
  local name, digits = value:match("^([^:%[%]]+):?(%d*)$")
  if name ~= nil and digits ~= nil then
    local bare = (digits:gsub("^0+", ""))
    return #bare <= 5 and (math.tointeger(tonumber(bare)) or 0) <= 65535
  end
  local parts, _ = Url.parse("http://" .. value .. "/")
  return parts ~= nil
end

--- Returns the request line's target as a [`Target`], or nil and a Failure.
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
    return { path = if parts.path ~= "" then parts.path else "/" end, query = parts.query or "",
      authority = Ip.authority(parts.host, parts.port) }
  end
  local mark = target:find("?", 1, true)
  if mark == nil then return { path = target, query = "" } end
  return { path = target:sub(1, mark - 1), query = target:sub(mark + 1) }
end

--- Returns the path and query of an HTTP/2 `:path` for `method`. Accepts a path starting with `/` (with the query
--- after the first `?`), or `*` for OPTIONS, parsed like a request line's target. Returns nil and a Failure for
--- anything else, including an absolute URL, which `:path` never is (RFC 9113 8.3.1).
function wire.origin_target(method: string, target: string): (string, string) | (nil, Failure)
  if target ~= "*" and target:sub(1, 1) ~= "/" then
    return nil, Failure.new("the path must start with / or be * for OPTIONS")
  end
  local parts, why = target_parts(method, target)
  if parts == nil then return nil, why end
  return parts.path, parts.query
end

--- The versions a server reads.
local SERVED <const>: {string:boolean} = { ["HTTP/1.1"] = true, ["HTTP/1.0"] = true }

--- The last grammar [`grammar_of`] built, matched by limit values rather than table identity. A server reads every
--- request under the same limits, so this avoids building a grammar per request.
local last_grammar: wire.Grammar? = nil

--- Returns the [`wire.Grammar`] a server reads requests under.
local function grammar_of(limits: wire.Limits): wire.Grammar
  local kept = last_grammar
  if kept ~= nil and kept.head_bytes == limits.head_bytes and kept.line_bytes == limits.line_bytes and
      kept.max_headers == limits.max_headers and kept.body_bytes == limits.body_bytes then
    return kept
  end
  local g: wire.Grammar = {
    accepted = SERVED, head_bytes = limits.head_bytes,
    line_bytes = limits.line_bytes, max_headers = limits.max_headers, body_bytes = limits.body_bytes,
    head_only = false, kind = "request",
  }
  last_grammar = g
  return g
end

--- Reads one request's head from `input` with a [`wire.parser`], leaving the body and anything after it in `input`.
--- Returns the head, or nil and a refusal with a status and reason:
--- - 0: reading failed. The reason is "" when the source ended before the request's first line.
--- - 400: malformed head, an unsupported target form, or a Host that is missing, repeated, or malformed.
--- - 408: a read of the source timed out.
--- - 413: Content-Length exceeds `body_bytes`.
--- - 417: an expectation other than 100-continue.
--- - 431: head exceeds `head_bytes` or `line_bytes`, or has more than `max_headers`.
--- - 501: a transfer coding appears before chunked.
--- - 505: a version other than 1.0 or 1.1.
function wire.read_head(input: wire.Input, limits: wire.Limits): (wire.Head) | (nil, wire.Refusal)
  local grammar = grammar_of(limits)
  local spare = input.spare
  local parser: wire.Parser
  if spare ~= nil then
    parser = spare
    parser:again(grammar)
    input.spare = nil
  else
    parser = wire.parser(grammar)
  end
  while true do
    if not wire.buffered(input) then
      local ok, why = wire.fill(input)
      if ok == nil then
        return refused(if why.kind == "timeout" then 408 else 0 end, tostring(why))
      end
      if ok == false then
        if parser:finish().step == "empty" then return refused(0, "") end
        return refused(0, "the connection ended within a head")
      end
    end
    local event = parser:feed(input.buf, input.at)
    if event.step == "refused" then return refused(event.code, event.reason) end
    input.at = event.next
    if event.step == "head" then break end
  end
  local parsed = assert(parser:message())
  local method, target, version, headers = parsed.first, parsed.second, parsed.third, parsed.headers
  local path, query = target, ""
  local authority: string? = nil
  if target:byte(1) == 47 then
    -- Fast path for a path target, whose bytes the parser has already validated.
    local mark = target:find("?", 1, true)
    if mark ~= nil then path, query = target:sub(1, mark - 1), target:sub(mark + 1) end
  else
    local parts, target_why = target_parts(method, target)
    if parts == nil then return refused(400, tostring(target_why)) end
    path, query, authority = parts.path, parts.query, parts.authority
  end
  if parsed.repeated["host"] ~= nil or (version == "HTTP/1.1" and parsed.headers["host"] == nil) then
    return refused(400, "an HTTP/1.1 request names exactly one Host")
  end
  local host = headers["host"]
  if host ~= nil and host ~= input.host then
    if not wire.host(host) then return refused(400, "the Host is not a host and port") end
    input.host = host
  end
  local close = version == "HTTP/1.0"
  local connection = headers["connection"]
  if connection ~= nil then
    for _, option in ipairs(Fields.members(connection:lower())) do
      if option == "close" then close = true end
    end
  end
  local expects_continue = false
  local expect = headers["expect"]
  if version == "HTTP/1.1" and expect ~= nil then
    for _, expectation in ipairs(Fields.members(expect:lower())) do
      if expectation ~= "100-continue" then
        return refused(417, "this server meets no expectation but 100-continue")
      end
      expects_continue = true
    end
  end
  -- An absolute-form target names the host, and Host is replaced by it
  -- (RFC 9112 3.2.2).
  if authority ~= nil then
    if not wire.host(authority) then
      return refused(400, "the target's host is not a host and port")
    end
    headers["host"] = authority
  end
  -- A body's Reader may be read late by a task its handler left, so it keeps its own parser.
  if not parsed.bodied then input.spare = parser end
  return {
    method = method, target = target, path = path, query = query, version = version,
    headers = headers, length = if parsed.chunked then nil else (parsed.length or 0) end, chunked = parsed.chunked,
    close = close, continue = expects_continue, parser = parser,
  }
end

--- Parses a chunked body's size line (without its line ending) into a [`wire.ChunkSize`]. Returns nil and a Failure
--- if the line is malformed.
local function chunk_size(text: string): (wire.ChunkSize) | (nil, Failure)
  local hex, rest = text:match("^(%x+)(.*)$")
  if hex == nil or rest == nil then return nil, Failure.new("a chunk's size is not hex") end
  if rest ~= "" and (not rest:find("^[ \t]*;") or Fields.controls(rest)) then
    return nil, Failure.new("a chunk's extension is malformed")
  end
  -- Leading zeros are counted too. Otherwise, a size line of zeros could carry a head's worth of bytes for each byte
  -- of body.
  local digits = #hex
  hex = hex:gsub("^0+", "")
  local extra = #rest + math.max(digits - #hex - 1, 0)
  if #hex > 15 then return { size = 0, huge = true, extra = extra } end
  return { size = if hex == "" then 0 else assert(Number.integer(hex, 16)) end, huge = false, extra = extra }
end

-- The Body is a record of its own, as a Stream's Readers are (see the
-- note on objects in cosmic/stream.tl).

local class BodyReader is wire.Body
  input: wire.Input
  parser: wire.Parser
  mut closed: boolean

  --- Fails the body for good: `state` says how, and `why` is what every
  --- later read returns.
  function fail(self, state: wire.BodyState, why: Failure): (nil, Failure)
    self.state, self.failure = state, why
    return nil, why
  end

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.closed then return nil, Failure.new("http: the request body is closed") end
    local failure = self.failure
    if failure ~= nil then return nil, failure end
    if self.state == "done" then return false end
    local most = max_bytes or CHUNK
    if most < 1 then error("http: read's max_bytes must be positive", 2) end
    if not self.touched then
      self.touched = true
      if self.on_first_read ~= nil then self.on_first_read() end
    end
    local input = self.input
    while true do
      if not wire.buffered(input) then
        local ok, why = wire.fill(input)
        if ok == nil then return self:fail("failed", why) end
        if ok == false then
          return self:fail("failed", Failure.new("http: the request body ended early"))
        end
      end
      local event = self.parser:feed(input.buf, input.at, most)
      local step = event.step
      if step == "refused" then
        -- Past a limit is 413; any other refusal is framing the server
        -- cannot read (400).
        local state: wire.BodyState = if event.code == 413 then "over" else "bad" end
        -- The status is the failure's code: a reader tells "too large"
        -- from "malformed" by it, not by the words.
        return self:fail(state, Failure.coded("http: " .. event.reason, event.code))
      end
      input.at = event.next
      if step == "data" then
        if self.parser:ended() then self.state = "done" end
        return event.piece or ""
      elseif step == "done" then
        self.state = "done"
        return false
      end
    end
  end

  --- Closing the body leaves the connection open. The server discards any unread body bytes before the next request.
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

--- Returns the body for `head`, read lazily from `input` using the head's parser. The parser takes no bytes from the
--- connection until the first read, which calls `on_first_read` if given.
function wire.body(input: wire.Input, head: wire.Head, on_first_read?: function()): wire.Body
  local bodied = assert(head.parser:message()).bodied
  local r: BodyReader = {
    input = input, parser = head.parser, failure = nil, closed = false, touched = false,
    on_first_read = on_first_read, state = if bodied then "open" else "done" end, skip = nil,
  }
  return r
end

--- Returns `headers` as lines to write in name order, omitting any header whose lowercased name is `skip`.
function wire.lines(headers?: {string: string | {string}}, skip?: string): {wire.Line}
  local given = headers or {}
  local names: mut {string} = {}
  for name in pairs(given) do
    if skip == nil or name:lower() ~= skip then names[#names + 1] = name end
  end
  table.sort(names)
  local out: mut {wire.Line} = {}
  for i, name in ipairs(names) do
    out[i] = { name = name, value = given[name]! }
  end
  return out
end

--- Returns true if all `lines` can be written. Otherwise returns nil and a Failure explaining why, such as a
--- non-token name or a control byte in a value (see [`Fields.sendable`]).
function wire.lines_trouble(lines: {wire.Line}): (true) | (nil, Failure)
  for _, line in ipairs(lines) do
    local fine, why = Fields.sendable(line.name, line.value)
    if not fine then return nil, why end
  end
  return true
end

--- Appends `lines` (already validated by [`wire.lines_trouble`]) to `out` as "name: value" strings, writing one line
--- per element of a list value.
function wire.write_lines(out: mut {string}, lines: {wire.Line})
  for _, line in ipairs(lines) do
    local value = line.value
    if value is string then
      out[#out + 1] = line.name .. ": " .. value
    else
      for _, entry in ipairs(value) do
        out[#out + 1] = line.name .. ": " .. entry
      end
    end
  end
end

--- Returns an HTTP/1.1 request head including its trailing blank line. Returns nil and a Failure if `method` is not a
--- token, `target` holds a byte outside visible ASCII, or [`Fields.sendable`] refuses a line.
function wire.request_head(method: string, target: string, lines: {wire.Line}): (string) | (nil, Failure)
  if not Fields.token(method) then return nil, Failure.new("the method is not a token") end
  if not wire.target(target) then
    return nil, Failure.new("the target holds a byte outside visible ASCII, or a '#'")
  end
  local sendable, trouble = wire.lines_trouble(lines)
  if not sendable then return nil, trouble end
  local out: mut {string} = { method .. " " .. target .. " HTTP/1.1" }
  wire.write_lines(out, lines)
  out[#out + 1] = "\r\n"
  return table.concat(out, "\r\n")
end

--- Returns whether a reply with `status` carries no body (1xx, 204, or 304).
local function bodiless(status: integer): boolean
  return status < 200 or status == 204 or status == 304
end

--- Returns the formatted header lines for `headers` and the Content-Length value (matching any case) or false if
--- absent. Returns nil and a Failure if a header cannot be sent:
--- - [`Fields.sendable`] refuses the line.
--- - The server writes the header itself (Date, Transfer-Encoding, or Connection).
--- - Content-Length is given twice, as a list, as non-digits, or with more than 18 digits.
---
--- The checks run in that order, with names in byte order within each check. The first failure is reported.
local function fields_of(headers: {string: string | {string}}): (string, integer | false) | (nil, Failure)
  local text, length, name = text_raw.http_field_lines(headers)
  if text == nil then
    if length == "unsendable" then
      local _, why = Fields.sendable(name, assert(headers[name]))
      return nil, why!
    elseif length == "owned" then
      return nil, Failure.new(("header %s: the server writes it itself"):format(name))
    elseif length == "twice" then
      return nil, Failure.new(("headers %s: Content-Length is given twice"):format(name))
    end
    return nil, Failure.new(("header %s: Content-Length is one value, not a list"):format(name))
  end
  if length == false then return text, false end
  local size = Fields.length_or_most(length)
  if size == nil then
    return nil, Failure.new(("header %s: %q is not digits"):format(name, length))
  end
  if size == math.maxinteger then
    return nil, Failure.new(("header %s: %s is too large"):format(name, length))
  end
  return text, size
end

--- Validates `reply` and returns true, or nil and a Failure if it cannot be sent:
--- - The status is outside 100 to 999.
--- - [`fields_of`] refuses a header.
--- - A 1xx, 204, or 304 reply has a body.
--- - A size declared by Content-Length or `length` is below 0, differs between the two, or is given on a 1xx or 204
---   reply (RFC 9110 8.6).
--- - The declared size does not match the body: a string's length, or 0 when the body is nil or "", except for HEAD
---   where the size is the GET body's. A 304's declared size is the 200 body's size (RFC 9110 8.6) and is passed on
---   as given.
---
--- On success, `reply` keeps its header lines for [`wire.send`], so do not change its headers afterward.
function wire.check(reply: wire.Reply): (true) | (nil, Failure)
  local status = reply.status
  if status < 100 or status > 999 then
    return nil, Failure.new("the status is not from 100 to 999")
  end
  local fields, given = fields_of(reply.headers or {})
  if fields == nil then return nil, given end
  reply.fields, reply.given = fields, given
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

--- Returns how a reply is framed: the Content-Length to write (or nil for none), whether to use chunked encoding, and
--- whether to close the connection afterward.
local function framing(reply: wire.Reply, settled: integer | false): integer?, boolean, boolean
  local close = reply.close == true
  local size = if settled == false then reply.length else settled end
  if bodiless(reply.status) then
    return if reply.status == 304 then size else nil end, false, close
  end
  local body = reply.body
  if body == nil or body == "" then return size or 0, false, close end
  if body is string then return #body, false, close end
  if size ~= nil then return size, false, close end
  if reply.version == "HTTP/1.1" then return nil, true, close end
  -- An HTTP/1.0 client reads no chunks: the body ends where the
  -- connection does.
  return nil, false, true
end

--- Returns the Content-Length for a `reply` that [`wire.check`] passed when sent without chunked framing (as over
--- HTTP/2), or nil if none is sent. A 1xx or 204 reply has none, and a 304 uses its declared size. A reply with no
--- body has 0 unless it declares a size for HEAD. A string body uses its length, and a Reader uses its declared size
--- or nil.
function wire.sent_length(reply: wire.Reply): integer?
  local fields, settled = fields_of(reply.headers or {})
  assert(fields, "wire: sent_length: the reply's headers are ones wire.check refuses")
  local length, _, _ = framing(reply, settled)
  return length
end

--- Returns the head of `reply`, framed by `length` and `chunked`, with header lines `fields` as [`fields_of`] wrote
--- them.
local function head_text(reply: wire.Reply, fields: string, length: integer?, chunked: boolean,
                         close: boolean): string
  local sized = if length ~= nil then "Content-Length: " .. tostring(length) .. "\r\n" else "" end
  local rest = if chunked then "Transfer-Encoding: chunked\r\n" else "" end
  if reply.upgrade == true then
    rest = rest .. "Connection: Upgrade\r\n"
  elseif close then
    rest = rest .. "Connection: close\r\n"
  end
  return "HTTP/1.1 " .. tostring(reply.status) .. " " .. wire.reason(reply.status) .. "\r\nDate: " .. reply.date ..
    "\r\n" .. fields .. sized .. rest .. "\r\n"
end

--- Copies a Reader body to `w` as `length` bytes, as chunks, or until it ends. Returns "" and "" once sent, or the
--- writer's failure first or the Reader's second when one fails. A Reader that ends short of `length`, or fails, cuts
--- the reply short.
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
    -- A user's Reader may still break the Reader contract. An empty chunk would end a chunked body early. A chunk
    -- longer than asked for would run past the Content-Length, causing the bytes after it to be read as a separate
    -- reply.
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

--- Writes `reply`, which [`wire.check`] passed, to `w`, and closes its Reader body if it has one. A HEAD reply has
--- the same head as a GET reply and no body. A 1xx, 204 or 304 reply has no body, and includes Content-Length only
--- when a 304 gives one. A reply cut short by a writer or Reader failure closes the connection. When `span` is given,
--- it writes bytes `from` through `to` of a string to what `w` writes to, as `w:write` writes them ([`Net.Conn`]'s
--- `write_span`). A string body that does not fit in one slice with the head goes out through `span` after the head
--- alone, one slice at a time, with no slice copied out.
function wire.send(w: Stream.Writer, reply: wire.Reply,
                   span?: function(data: string, from: integer, to: integer): (true) | (nil, Failure)): wire.Sent
  local fields, settled = reply.fields, reply.given
  if fields == nil or settled == nil then
    local written, given = fields_of(reply.headers or {})
    assert(written, "wire: send: the reply's headers are ones wire.check refuses")
    fields, settled = written, given
  end
  local length, chunked, close = framing(reply, settled)
  local head = head_text(reply, fields, length, chunked, close)
  local body = reply.body
  local reader: Stream.Reader? = nil
  if body ~= nil and not body is string then reader = body end
  local write_why, body_why = "", ""
  if reply.method == "HEAD" or bodiless(reply.status) then
    local ok, why = w:write(head)
    if not ok then write_why = tostring(why) end
  elseif reader == nil then
    -- Sends the body in CHUNK slices, like a Reader body. A write timeout bounds the whole write, so a large body
    -- over a slow link would exceed it. The head goes with the first slice in one write.
    local text = if body is string then body else "" end
    local first = math.max(CHUNK - #head, 0)
    local ok: true?
    local why: Failure?
    if #text <= first then
      ok, why = w:write(head .. text)
    elseif span ~= nil then
      -- Writes the head alone, then the body in spans of the string itself. Joining the head to a first slice
      -- allocates a fresh 64 KiB string per reply, which costs about 20 page faults per reply for a 200 KB body, more
      -- than the head's own packet.
      first = 0
      ok, why = w:write(head)
    else
      ok, why = w:write(head .. text:sub(1, first))
    end
    if not ok then write_why = tostring(why) end
    local from = first + 1
    while ok == true and from <= #text do
      local last = math.min(from + CHUNK - 1, #text)
      local wrote: true?
      local trouble: Failure?
      if span ~= nil then
        wrote, trouble = span(text, from, last)
      else
        wrote, trouble = w:write(text:sub(from, last))
      end
      ok = wrote
      if not ok then write_why = tostring(trouble) end
      from = last + 1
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

-- One step-by-step parser handles every HTTP/1 message read here. [`cosmic.http.message`]'s readers feed it their
-- input, and the server feeds it bytes from the connection. Its work is linear in the bytes given, it holds no more
-- than its Grammar allows, and it produces the same result regardless of how the bytes split.

--- A protocol's name and version: `HTTP/1.1`, `RTSP/1.0`.
local PROTOCOL <const> = "^%u+/%d%.%d$"

--- A request target: visible ASCII except `#`. A `#` starts a fragment, which is never sent in a request target (RFC
--- 9112 3.2). A reader that cut at `#` and one that did not would see two different targets.
local TARGET <const> = "^[!-\"$-~]+$"

--- Whether `text` is a protocol's name and version, as `HTTP/1.1` is.
function wire.protocol(text: string): boolean
  return text:find(PROTOCOL) ~= nil
end

--- Whether `text` is a request target a [`wire.Parser`] reads: visible ASCII except `#`.
function wire.target(text: string): boolean
  return text:find(TARGET) ~= nil
end

--- Where a parser is in its message. A line phase reads to the next LF. "length", "data" and "end" take body bytes.
--- "complete" has read the whole message.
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

local function settle(p: StepParser, answer: wire.Event): wire.Event
  p.final = answer
  if #p.pieces > 0 then p.pieces = {} end
  return answer
end

local function refuse(p: StepParser, code: integer, why: string): wire.Event
  return settle(p, { step = "refused", next = 1, code = code, reason = why })
end

local function done(p: StepParser, at: integer): wire.Event
  p.phase = "complete"
  return settle(p, { step = "done", next = at, code = 0, reason = "" })
end

--- Sets the budget of a line of the head that starts here.
local function head_line(p: StepParser)
  local left = p.g.head_bytes - p.used
  if left < p.g.line_bytes then
    p.budget, p.budget_of = left, "head"
  else
    p.budget, p.budget_of = p.g.line_bytes, "line"
  end
end

--- Sets the budget of a chunked body's line that starts here.
local function body_line(p: StepParser, phase: Phase)
  p.phase = phase
  if phase == "data end" then
    p.budget, p.budget_of = 2, "data end"
  else
    p.budget, p.budget_of = p.g.line_bytes, "chunk line"
  end
end

--- Returns the refusal for a line past its budget. Error messages are built here instead of for each line read.
local function over_budget(p: StepParser): wire.Event
  local kind = p.budget_of
  if kind == "head" then
    return refuse(p, 431, "the head is longer than " .. String.counted(p.g.head_bytes, "byte"))
  elseif kind == "data end" then
    return refuse(p, 400, "a chunk's data is not followed by CRLF")
  end
  return refuse(p, if kind == "line" then 431 else 413 end,
    "a line is longer than " .. String.counted(p.g.line_bytes, "byte"))
end

--- Counts `bytes` of a chunked body's framing against the head's limit, and returns whether they fit.
local function spend(p: StepParser, bytes: integer): boolean
  p.spent = p.spent + bytes
  return p.spent <= p.g.head_bytes
end

local function over_head(p: StepParser): wire.Event
  return refuse(p, 413, "a chunked body's extensions and trailers exceed " .. String.counted(p.g.head_bytes, "byte"))
end

local function over_body(p: StepParser): wire.Event
  return refuse(p, 413, "the body is longer than " .. String.counted(p.body_bytes, "byte"))
end

--- Parses the first line and returns a refusal, or nil to continue.
local function first_line(p: StepParser, text: string): wire.Event?
  local protocol: string
  if p.g.kind == nil then
    -- A status line starts with a protocol, which contains a `/` that no method may have. The first word tells
    -- requests and responses apart.
    p.response = (text:match("^[^ ]*") or ""):find(PROTOCOL) ~= nil
  end
  if p.response then
    local name, status, rest = text:match("^([^ ]+) (%d%d%d)(.*)$")
    if name == nil or status == nil or rest == nil or (rest ~= "" and rest:sub(1, 1) ~= " ") then
      return refuse(p, 400, "the status line is not protocol, status and reason")
    end
    if status < "100" then return refuse(p, 400, "the status is below 100") end
    if Fields.controls(rest) then
      return refuse(p, 400, "the reason phrase holds a control byte")
    end
    protocol = name
    p.first, p.second, p.third = name, status, rest:sub(2)
  else
    -- When the parser accepts either kind and the first word is not a valid method, the line is neither a request nor
    -- a status line. Reporting a bad request line would mislead for input like `HTTP/2 200 OK`.
    if p.g.kind == nil and not Fields.token(text:match("^[^ ]*") or "") then
      return refuse(p, 400, "the first line is neither a request line nor a status line")
    end
    local method, target, name = text:match("^([^ ]+) ([^ ]+) ([^ ]+)$")
    if method == nil or target == nil or name == nil then
      return refuse(p, 400, "the request line is not method, target and protocol")
    end
    if not Fields.token(method) then return refuse(p, 400, "the method is not a token") end
    if not target:find(TARGET) then
      return refuse(p, 400, "the target holds a byte outside visible ASCII, or a '#'")
    end
    protocol = name
    p.first, p.second, p.third = method, target, name
  end
  if p.g.accepted[protocol] ~= true then
    local names: mut {string} = {}
    for accepted in pairs(p.g.accepted) do
      names[#names + 1] = accepted
    end
    table.sort(names)
    -- A server rejects another HTTP version with 505. Anything else is not a valid request.
    local code = if protocol:find("^HTTP/%d%.%d$") then 505 else 400 end
    return refuse(p, code, "the protocol is not " .. table.concat(names, " or "))
  end
  p.phase = "headers"
  return nil
end

--- Returns the values of header `name`, one per line, or nil if it was not sent.
local function values_of(p: StepParser, name: string): {string}?
  local first = p.headers[name]
  if first == nil then return nil end
  return p.repeated[name] or { first }
end

--- Returns the completed head as a [`wire.Parsed`]. The caller sets `phase`.
local function parsed(p: StepParser, after: integer, protocol: string, length: integer?, chunked: boolean, bodied: boolean): wire.Event
  -- Repeated header values are joined once the whole head is read. Joining them as each line arrives would be
  -- quadratic in the head size.
  local headers = p.headers
  for name, list in pairs(p.repeated) do
    headers[name] = Fields.join(name, list)
  end
  p.head = {
    kind = if p.response then "response" else "request" end, first = p.first, second = p.second,
    third = p.third, protocol = protocol, headers = headers, repeated = p.repeated, length = length,
    chunked = chunked, bodied = bodied,
  }
  return { step = "head", next = after, code = 0, reason = "" }
end

--- Determines body framing from the completed head and sets `phase` for what follows. Returns the `head` step, with
--- the remaining bytes starting at `after` in the given chunk, or a refusal.
local function framed(p: StepParser, after: integer): wire.Event
  p.spent = p.used
  local te, cl = values_of(p, "transfer-encoding"), values_of(p, "content-length")
  if te ~= nil and cl ~= nil then
    return refuse(p, 400, "a message holds both Content-Length and Transfer-Encoding")
  end
  local protocol = if p.response then p.first else p.third end
  local length: integer? = nil
  if te ~= nil then
    if protocol ~= "HTTP/1.1" then
      return refuse(p, 400, "a message that is not HTTP/1.1 holds Transfer-Encoding")
    end
    -- An empty member or empty line is not a valid coding and is refused rather than ignored. A front end may
    -- interpret "chunked, " and "chunked" differently.
    for _, value in ipairs(te) do
      for member in (value .. ","):gmatch("([^,]*),") do
        if not member:find("[^ \t]") then
          return refuse(p, 400, "a Transfer-Encoding names an empty coding")
        end
      end
    end
    local codings = Fields.members(table.concat(te, ", "):lower())
    if #codings ~= 1 or codings[1] ~= "chunked" then
      -- A coding before a single final `chunked` is valid, but the server does not decode it (501). Any other list
      -- does not frame a body.
      local code = 400
      if codings[#codings] == "chunked" then
        code = 501
        for i = 1, #codings - 1 do
          if codings[i] == "chunked" then code = 400 end
        end
      end
      return refuse(p, code, "the transfer coding is not chunked alone")
    end
  elseif cl ~= nil then
    local size, why = content_length(if #cl == 1 then cl[1]! else table.concat(cl, ", ") end)
    if size == nil then return refuse(p, 400, tostring(why)) end
    length = size
  end
  if p.response then
    local status = p.second
    if p.g.head_only or status < "200" or status == "204" or status == "304" then
      p.phase = "complete"
      return parsed(p, after, protocol, length, te ~= nil, false)
    end
  end
  if te ~= nil then
    body_line(p, "size")
    return parsed(p, after, protocol, nil, true, true)
  end
  if length == nil then
    if not p.response then
      p.phase = "complete"
      return parsed(p, after, protocol, nil, false, false)
    end
    local mode = p.g.lengthless or (if protocol:sub(1, 5) == "HTTP/" then "to close" else "empty" end)
    if mode == "empty" then
      p.phase = "complete"
      return parsed(p, after, protocol, nil, false, false)
    end
    p.phase = "end"
    return parsed(p, after, protocol, nil, false, true)
  end
  if length > p.body_bytes then return over_body(p) end
  if length == 0 then
    p.phase = "complete"
    return parsed(p, after, protocol, 0, false, false)
  end
  p.left, p.phase = length, "length"
  return parsed(p, after, protocol, length, false, true)
end

--- Processes a complete line without its CRLF and returns a step, or nil to continue. `after` is where the given
--- chunk continues after the line.
local function whole_line(p: StepParser, text: string, after: integer): wire.Event?
  if text:find("\r", 1, true) then return refuse(p, 400, "a line holds a bare CR") end
  local phase = p.phase
  if phase == "start" then
    -- Ignores leading blank lines before the first line (RFC 9112 2.2).
    if text == "" then
      head_line(p)
      return nil
    end
    local answer = first_line(p, text)
    if answer == nil then head_line(p) end
    return answer
  elseif phase == "headers" then
    if text == "" then
      return framed(p, after)
    end
    p.count = p.count + 1
    if p.count > p.g.max_headers then
      return refuse(p, 431, "more than " .. String.counted(p.g.max_headers, "header"))
    end
    local got, why = field(text)
    if got == nil then return refuse(p, 400, tostring(why)) end
    local name, value = got.name, got.value
    local first = p.headers[name]
    if first == nil then
      p.headers[name] = value
    else
      local list = p.repeated[name]
      if list == nil then
        p.repeated[name] = { first, value }
      else
        list[#list + 1] = value
      end
    end
    head_line(p)
    return nil
  elseif phase == "size" then
    local chunk, why = chunk_size(text)
    if chunk == nil then return refuse(p, 400, tostring(why)) end
    if not spend(p, chunk.extra) then return over_head(p) end
    if chunk.huge then return over_body(p) end
    if chunk.size == 0 then
      body_line(p, "trailers")
      return nil
    end
    if chunk.size > p.body_bytes - p.body_size then return over_body(p) end
    p.left, p.phase = chunk.size, "data"
    return nil
  elseif phase == "data end" then
    -- The line after a chunk's data has a budget of 2 bytes, so only a bare CRLF can reach this point. Any other byte
    -- is refused by [`over_budget`] before the line ends.
    body_line(p, "size")
    return nil
  end
  -- Trailers are checked as header lines and dropped.
  if text == "" then return done(p, after) end
  if not spend(p, #text + 2) then return over_head(p) end
  local got, why = field(text)
  if got == nil then return refuse(p, 400, "a trailer is malformed: " .. tostring(why)) end
  body_line(p, "trailers")
  return nil
end

--- A parser and its state: a class, so that making one per request
--- makes no closures.
local class StepParser is wire.Parser
  mut g: wire.Grammar
  mut final?: wire.Event
  mut phase: Phase
  --- Whether the message is a response, which the first line settles.
  mut response: boolean
  --- Bytes of the message taken so far.
  mut used: integer
  --- The unfinished line's pieces, and their bytes.
  mut pieces: mut {string}
  mut line_size: integer
  --- Maximum bytes the current line may take, and which limit applies: "head", "line", "chunk line" or "data end".
  --- The limit sets the status code and reason when a line exceeds it, and is fixed when the line starts so chunk
  --- boundaries do not affect either.
  mut budget: integer
  mut budget_of: string
  --- Bytes counted against `head_bytes`: the head, then a chunked body's
  --- extensions and trailers.
  mut spent: integer
  mut first: string
  mut second: string
  mut third: string
  --- Each header's first value by lowercased name, and every value of
  --- a name repeated.
  mut headers: mut {string:string}
  mut repeated: mut {string: mut {string}}
  mut count: integer
  --- Bytes left of the Content-Length, or of the chunk being read.
  mut left: integer
  mut body_size: integer
  --- Maximum body bytes: from the grammar, or as set by [`limit_body`].
  mut body_bytes: integer
  --- The head, once read.
  mut head?: wire.Parsed

  function feed(self, chunk: string, from: integer, most?: integer): wire.Event
    if most ~= nil and most < 1 then error("http: a parser's most must be positive", 2) end
    local final = self.final
    if final ~= nil then return final end
    local size = #chunk
    local pos = math.min(math.max(from, 1), size + 1)
    if self.phase == "complete" then return done(self, pos) end
    while pos <= size do
      local phase = self.phase
      if phase == "headers" and #self.pieces == 0 then
        -- Reads complete header lines in this chunk in the core, stopping at the first line it does not take
        -- directly: the blank line, a repeated header name, or a line the code below refuses.
        local after, taken, bytes = fields_raw.read(chunk, pos, self.g.line_bytes,
          self.g.head_bytes - self.used, self.g.max_headers - self.count, self.headers)
        if taken > 0 then
          pos, self.count, self.used = after, self.count + taken, self.used + bytes
          head_line(self)
          if pos > size then return { step = "more", next = pos, code = 0, reason = "" } end
        end
        -- Handles the blank line that ends the head when it is whole in this chunk.
        if self.budget >= 2 and self.line_size == 0 and chunk:find("^\r\n", pos) ~= nil then
          self.used = self.used + 2
          return framed(self, pos + 2)
        end
      end
      if phase == "size" and self.line_size == 0 then
        -- Reads and joins complete chunks in this buffer in the core, stopping at the first chunk it does not take
        -- directly: one with an extension, a truncated or malformed chunk, the final chunk, or one exceeding the byte
        -- limit. The code below handles or refuses that chunk. The size lines it accepts are at most 9 bytes, which
        -- fits within any `line_bytes` that accepted `Transfer-Encoding: chunked`.
        local room = self.body_bytes - self.body_size
        if most ~= nil and most < room then room = most end
        local piece, after = chunks_raw.join(chunk, pos, room)
        if piece ~= nil then
          self.used = self.used + (after - pos)
          self.body_size = self.body_size + #piece
          return { step = "data", next = after, piece = piece, code = 0, reason = "" }
        end
      end
      if LINE_PHASE[phase] == true then
        local lf = chunk:find("\n", pos, true)
        local stop = lf or (size + 1)
        local got = stop - pos + (if lf ~= nil then 1 else 0 end)
        if self.line_size + got > self.budget then return over_budget(self) end
        self.used = self.used + got
        if lf == nil then
          if stop > pos then
            local piece = chunk:sub(pos, stop - 1)
            self.pieces[#self.pieces + 1] = piece
          end
          self.line_size = self.line_size + got
          return { step = "more", next = size + 1, code = 0, reason = "" }
        end
        -- A line must end in CRLF. A bare LF is refused because a reader before this one may end the line elsewhere.
        local text: string
        if #self.pieces == 0 then
          -- The line is whole in this chunk, as most head lines are.
          if lf == pos or chunk:byte(lf - 1) ~= 13 then
            return refuse(self, 400, "a line ends in a bare LF")
          end
          text = chunk:sub(pos, lf - 2)
        else
          if lf > pos then
            local piece = chunk:sub(pos, lf - 1)
            self.pieces[#self.pieces + 1] = piece
          end
          local raw = table.concat(self.pieces)
          self.pieces = {}
          if raw:byte(-1) ~= 13 then return refuse(self, 400, "a line ends in a bare LF") end
          text = raw:sub(1, -2)
        end
        self.line_size = 0
        pos = lf + 1
        local answer = whole_line(self, text, pos)
        if answer ~= nil then return answer end
      elseif phase == "end" then
        local got = size - pos + 1
        if most ~= nil and most < got then got = most end
        if got > self.body_bytes - self.body_size then return over_body(self) end
        -- Passes through a chunk that is all body without copying, since copying costs as much as reading it.
        local piece = if pos == 1 and got == size then chunk else chunk:sub(pos, pos + got - 1) end
        self.body_size = self.body_size + got
        self.used = self.used + got
        return { step = "data", next = pos + got, piece = piece, code = 0, reason = "" }
      else
        local want = self.left
        if most ~= nil and most < want then want = most end
        -- Clamped to the available bytes first. A length of `math.maxinteger` (from a number with more than 18
        -- digits) would overflow when added to the position.
        want = math.min(want, size - pos + 1)
        local piece = if pos == 1 and want == size then chunk else chunk:sub(pos, pos + want - 1) end
        pos = pos + #piece
        self.body_size = self.body_size + #piece
        self.used = self.used + #piece
        self.left = self.left - #piece
        if self.left == 0 then
          if phase == "length" then
            self.phase = "complete"
          else
            body_line(self, "data end")
          end
        end
        return { step = "data", next = pos, piece = piece, code = 0, reason = "" }
      end
    end
    return { step = "more", next = pos, code = 0, reason = "" }
  end

  function finish(self): wire.Event
    local final = self.final
    if final ~= nil then return final end
    if self.phase == "end" or self.phase == "complete" then return done(self, 1) end
    if self.phase == "start" and self.line_size == 0 then
      return settle(self, { step = "empty", next = 1, code = 0, reason = "" })
    end
    return refuse(self, 400, "the stream ended within a message")
  end

  function message(self): wire.Parsed?
    return self.head
  end

  function taken(self): integer
    return self.used
  end

  function ended(self): boolean
    return self.phase == "complete"
  end

  function limit_body(self, bytes: integer): wire.Event?
    if bytes < 0 then error("http: a parser's body limit must be from 0", 2) end
    if self.head == nil or self.body_size > 0 then
      error("http: a parser's body limit is set after the head and before the body", 2)
    end
    self.body_bytes = bytes
    if self.phase == "length" and self.left > bytes then return over_body(self) end
    return nil
  end

  function again(self, g: wire.Grammar)
    self.g, self.final, self.head, self.phase, self.response = g, nil, nil, "start", g.kind == "response"
    self.first, self.second, self.third, self.line_size = "", "", "", 0
    if #self.pieces > 0 then self.pieces = {} end
    self.used, self.spent, self.count, self.left, self.body_size, self.body_bytes = 0, 0, 0, 0, 0, g.body_bytes
    self.headers, self.repeated = {}, {}
    head_line(self)
  end
end

--- Returns a parser configured with `g`.
function wire.parser(g: wire.Grammar): wire.Parser
  local p: StepParser = {
    g = g, phase = "start", response = g.kind == "response", used = 0, pieces = {}, line_size = 0,
    budget = 0, budget_of = "", spent = 0, first = "", second = "", third = "", headers = {}, repeated = {},
    count = 0, left = 0, body_size = 0, body_bytes = g.body_bytes, final = nil, head = nil,
  }
  head_line(p)
  return p
end

--- Grace period before a new connection with no request yet counts as idle. A client sends its first request as it
--- connects, so a full server that closed new connections before reading them would serve none.
wire.FRESH_NS = 250000000
wire.H2_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

return wire
