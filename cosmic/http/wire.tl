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
--- @tree

local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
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
  --- The bounds one request is read under.
  record Limits
    --- The most bytes of a head, its request line and blank lines before
    --- it included, and of the head with a chunked body's chunk
    --- extensions and trailers.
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
    --- The last Host found to be one: a connection's requests mostly name the same.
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
  --- cannot read. Its failure then is [`Failure.coded`] with the status
  --- the server sends: 413 past `body_bytes`, 400 for framing.
  interface Body is Stream.Reader
    --- How the body stands.
    mut state: BodyState
    --- Nil until it fails; then why, which each read returns until the
    --- body is closed.
    mut failure?: Failure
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
    --- When `refused`, the status a server answers with: 413 for a body
    --- past `body_bytes`, or a chunked body's framing past `head_bytes`
    --- or a size line or trailer past `line_bytes`; 431 for a head or one
    --- of its lines past its limit, or too many headers; 501 for a
    --- transfer coding before chunked; 505 for an HTTP version not
    --- accepted; 400 for anything else.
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
    --- but a repeated `cookie`'s with "; " (RFC 6265 5.4). The server
    --- replaces `host` with an absolute-form target's authority.
    headers: mut {string:string}
    --- By lowercased name, for a name sent on more than one line, each
    --- line's value apart, in the order sent; a name sent once is in
    --- `headers` alone.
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
    --- Whether the message is read whole: the next step is `done`.
    ended: function(Parser): boolean
    --- Holds the body to `bytes` in place of the grammar's `body_bytes`:
    --- once the `head` step, before the body's first byte (it raises
    --- otherwise). Returns the refusal, 413, where the head's
    --- Content-Length already passes it, and every later step returns
    --- it too; nil where the body may be read.
    limit_body: function(Parser, bytes: integer): Event?
    --- Makes it a parser of another message, held to `g`, as one
    --- [`wire.parser`] returns: what it gave of the last stays as it was.
    again: function(Parser, g: Grammar)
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
    mut close?: boolean
    --- The request's method; nil is taken for one that is not HEAD.
    method?: string
    --- The request's version.
    mut version?: string
    --- The Date header's value.
    mut date: string
    --- A 101 that switches the connection to another protocol: the
    --- head says `Connection: Upgrade`.
    upgrade?: boolean
    --- What [`wire.check`] read of `headers`, so that [`wire.send`] does not read them again: the lines it writes, and
    --- the size their Content-Length gives, false for none.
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

--- The reason phrase a status line gives after `status`, "" for one it
--- leaves bare.
function wire.reason(status: integer): string
  return REASONS[status] or ""
end

--- An Input over `source`, holding nothing read yet.
function wire.input(source: Stream.Reader): wire.Input
  return { source = source, buf = "", at = 1, spare = nil, host = nil }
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

--- One header line, without its line end, as a [`wire.Field`]; nil and
--- a Failure where it is no header line.
local function field(text: string): (wire.Field) | (nil, Failure)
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
  if value:find("%c") and Fields.controls(value) then
    return nil, Failure.new("header " .. name .. " holds a control byte")
  end
  return { name = name:lower(), value = value }
end

--- No head, and why.
local function refused(status: integer, why: string): (nil, wire.Refusal)
  return nil, { status = status, why = why }
end

--- The comma-separated members of a header's value, trimmed, the
--- empty ones dropped.
local function members(value: string): {string}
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

--- The size a Content-Length's value names; nil and a Failure where it is
--- empty or no digits, or is a list, or the joined values of a repeated
--- header, whose sizes differ (RFC 9112 6.3).
local function content_length(value: string): (integer) | (nil, Failure)
  -- One size, as nearly every message gives.
  if #value <= 18 and value:find("^%d+$") ~= nil then
    return assert(math.tointeger(tonumber(value)))
  end
  local lengths = members(value)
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
  -- reads it. Any other value goes to Url.parse, which takes only an
  -- IPv6 address in brackets: a value with no bracket first that fails
  -- the match above has no name before its ':', or holds a bracket, a
  -- second ':' or a port that is no number, each of which it refuses.
  local name, digits = value:match("^([^:%[%]]+):?(%d*)$")
  if name ~= nil and digits ~= nil then
    local bare = (digits:gsub("^0+", ""))
    return #bare <= 5 and (math.tointeger(tonumber(bare)) or 0) <= 65535
  end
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

--- Whether `value` is a Host value, as a request's Host header and an
--- HTTP/2 request's `:authority` are held to: see [`valid_host`].
function wire.host(value: string): boolean
  return valid_host(value)
end

--- The path and query of an HTTP/2 request's `:path` for `method`: a
--- path from `/` with the query after its first `?`, or `*` for
--- OPTIONS, as a request line's target is read; nil and a Failure for
--- any other, an absolute URL among them, which `:path` never is (RFC
--- 9113 8.3.1).
function wire.origin_target(method: string, target: string): (string, string) | (nil, Failure)
  if target ~= "*" and target:sub(1, 1) ~= "/" then
    return nil, Failure.new("the path is neither from / nor * for OPTIONS")
  end
  local parts, why = target_parts(method, target)
  if parts == nil then return nil, why end
  return parts.path, parts.query
end

--- The versions a server reads.
local SERVED <const>: {string:boolean} = { ["HTTP/1.1"] = true, ["HTTP/1.0"] = true }

--- The last grammar [`grammar_of`] made: a server reads every request
--- under the same limits, so one is made for them once, not for each
--- request. Kept by the limits' values, not the table's identity.
local last_grammar: wire.Grammar? = nil

--- The [`wire.Grammar`] a server reads requests under.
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

--- Reads one request's head from `input` with a [`wire.parser`],
--- leaving its body and anything after where they are. Returns the
--- head; or a status and why for one refused -- what the parser refuses
--- (400 malformed; 413 a Content-Length past `body_bytes`; 431 past
--- `head_bytes` or `line_bytes`, or more than `max_headers`; 501 a
--- transfer coding before chunked; 505 a version other than 1.0 or
--- 1.1), and what HTTP asks of a request beyond its grammar (400 a Host
--- missing, repeated or malformed, or a target of no form a server
--- reads; 417 an expectation other than 100-continue); or 408, where a
--- read of the source timed out; or, with status 0, why reading failed, "" where the source ended before the
--- request's first line.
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
    -- A path, as nearly every target is, of bytes the parser has held to a target's.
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
    if not valid_host(host) then return refused(400, "the Host is no host and port") end
    input.host = host
  end
  local close = version == "HTTP/1.0"
  local connection = headers["connection"]
  if connection ~= nil then
    for _, option in ipairs(members(connection:lower())) do
      if option == "close" then close = true end
    end
  end
  local expects_continue = false
  local expect = headers["expect"]
  if version == "HTTP/1.1" and expect ~= nil then
    for _, expectation in ipairs(members(expect:lower())) do
      if expectation ~= "100-continue" then
        return refused(417, "this server meets no expectation but 100-continue")
      end
      expects_continue = true
    end
  end
  -- An absolute-form target names the host, and Host is replaced by it
  -- (RFC 9112 3.2.2).
  if authority ~= nil then
    if not valid_host(authority) then
      return refused(400, "the target's host is no host and port")
    end
    headers["host"] = authority
  end
  -- A body's Reader may be read late, by a task its handler left: its
  -- parser is its own.
  if not parsed.bodied then input.spare = parser end
  return {
    method = method, target = target, path = path, query = query, version = version,
    headers = headers, length = if parsed.chunked then nil else (parsed.length or 0) end, chunked = parsed.chunked,
    close = close, continue = expects_continue, parser = parser,
  }
end

--- A chunked body's size line, without its line end, as a
--- [`wire.ChunkSize`]; nil and a Failure where it is malformed.
local function chunk_size(text: string): (wire.ChunkSize) | (nil, Failure)
  local hex, rest = text:match("^(%x+)(.*)$")
  if hex == nil or rest == nil then return nil, Failure.new("a chunk's size is not hex") end
  if rest ~= "" and (not rest:find("^[ \t]*;") or Fields.controls(rest)) then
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

--- The body of the request `head` describes, read from `input` by the
--- parser that read the head, as the caller reads it: no byte is taken
--- from the connection before the first read, which calls
--- `on_first_read` (nil for none).
function wire.body(input: wire.Input, head: wire.Head, on_first_read?: function()): wire.Body
  local bodied = assert(head.parser:message()).bodied
  local r: BodyReader = {
    input = input, parser = head.parser, failure = nil, closed = false, touched = false,
    on_first_read = on_first_read, state = if bodied then "open" else "done" end, skip = nil,
  }
  return r
end

--- `headers` as lines to write, in name order, leaving out one whose
--- lowercased name is `skip`.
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

--- True, or nil and a Failure that says why one of `lines` cannot be
--- written: a name that is no token or a value that holds a control
--- byte, as [`Fields.sendable`] says.
function wire.lines_trouble(lines: {wire.Line}): (true) | (nil, Failure)
  for _, line in ipairs(lines) do
    local fine, why = Fields.sendable(line.name, line.value)
    if not fine then return nil, why end
  end
  return true
end

--- Appends `lines`, which [`wire.lines_trouble`] passed, to `out` as
--- "name: value" text, one per value of a list.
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

--- The head of a request of HTTP/1.1, its blank line included, or nil
--- and a Failure that says why it cannot be written: a `method` that is
--- no token, a `target` with a byte outside visible ASCII, or a line
--- [`Fields.sendable`] refuses.
function wire.request_head(method: string, target: string, lines: {wire.Line}): (string) | (nil, Failure)
  if not Fields.token(method) then return nil, Failure.new("the method is no token") end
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

--- The size a Content-Length value to write names, the rule its reader
--- holds to: nil for a list, for no digits, or for a size past 18 of
--- them.
function wire.length_of(value: string | {string}): integer?
  if not value is string then return nil end
  return Fields.length(value)
end

--- Whether a reply of `status` carries no body: a 1xx, 204 or 304.
local function bodiless(status: integer): boolean
  return status < 200 or status == 204 or status == 304
end

--- The lines of `headers` as the head writes them, and the size their
--- Content-Length, under any case of its name, gives, false for none; or
--- nil and a Failure saying why a reply cannot send them: a line
--- [`Fields.sendable`] refuses, a header the server writes itself (Date,
--- Transfer-Encoding, Connection), or a Content-Length given twice, as a
--- list, as no digits, or past 18 of them. Those are tried in that
--- order, and within one, names in byte order: the first refused is said.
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

--- True, or nil and a Failure saying why `reply` cannot be sent: a status outside 100 to 999, a
--- header [`fields_of`] refuses, a body given to a 1xx, 204 or
--- 304, or a size it declares, by Content-Length or `length`, that is
--- below 0, that the two give differently, that a 1xx or 204 is given
--- (RFC 9110 8.6), or that is not the body's: a string's own length, or
--- 0 where there is no body (nil or ""), but to HEAD, whose size is the
--- GET's. A 304's is the size of a 200's body, as RFC 9110 8.6 asks,
--- which no body here shows, and is passed on as given. A reply it passes keeps its header lines for
--- [`wire.send`], so its headers must not change between.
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

--- How a reply is framed: the Content-Length to write (nil for none),
--- whether it goes chunked, and whether the connection closes after it.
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

--- The size `reply`, which [`wire.check`] passed, is sent with where no
--- chunks frame it, as over HTTP/2: what its Content-Length line
--- carries, nil for none. A 1xx and a 204 have none, and a 304 the one
--- it gives; a reply with no body has 0 but where it gives a size (to
--- HEAD); a string body its length; and a Reader its declared size, or
--- none.
function wire.sent_length(reply: wire.Reply): integer?
  local fields, settled = fields_of(reply.headers or {})
  assert(fields, "wire: sent_length: the reply's headers are ones wire.check refuses")
  local length, _, _ = framing(reply, settled)
  return length
end

--- The head of `reply`, framed by `length` and `chunked`, its header
--- lines `fields` as [`fields_of`] wrote them.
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
--- `span`, where given, writes bytes `from` through `to` of a string
--- to what `w` writes to, as `w:write` writes them: a string body that
--- does not fit in one slice with the head goes out through it after
--- the head alone, a slice at a time, with no slice of it copied out
--- ([`Net.Conn`]'s `write_span`).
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
    -- In CHUNK slices, as a Reader body goes: a write's timeout bounds
    -- the whole write, and a large body over a slow link would pass it.
    -- The head goes with the body's first slice, in one write.
    local text = if body is string then body else "" end
    local first = math.max(CHUNK - #head, 0)
    local ok: true?
    local why: Failure?
    if #text <= first then
      ok, why = w:write(head .. text)
    elseif span ~= nil then
      -- The head alone, then the body in spans of the string itself: a
      -- head joined to a first slice is a fresh 64 KiB string each
      -- reply, which cost about 20 page faults a reply for a 200 KB
      -- body, more than the head's own packet.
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

--- The refusal of a line past its budget. Its words are made here
--- alone, not for each line read.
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

--- Counts `bytes` of a chunked body's framing against the head's
--- limit: whether they fit.
local function spend(p: StepParser, bytes: integer): boolean
  p.spent = p.spent + bytes
  return p.spent <= p.g.head_bytes
end

local function over_head(p: StepParser): wire.Event
  return refuse(p, 413, "a chunked body's extensions and trailers pass " .. String.counted(p.g.head_bytes, "byte"))
end

local function over_body(p: StepParser): wire.Event
  return refuse(p, 413, "the body is longer than " .. String.counted(p.body_bytes, "byte"))
end

--- What the first line decides: a refusal, or nil to go on.
local function first_line(p: StepParser, text: string): wire.Event?
  local protocol: string
  if p.g.kind == nil then
    -- A status line starts with a protocol, which holds a `/` that no
    -- method may: the first word tells the kinds apart.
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
    -- A parser of either kind whose first word is no method has met
    -- neither kind: describing the request line would mislead, as for
    -- `HTTP/2 200 OK`.
    if p.g.kind == nil and not Fields.token(text:match("^[^ ]*") or "") then
      return refuse(p, 400, "the first line is neither a request line nor a status line")
    end
    local method, target, name = text:match("^([^ ]+) ([^ ]+) ([^ ]+)$")
    if method == nil or target == nil or name == nil then
      return refuse(p, 400, "the request line is not method, target and protocol")
    end
    if not Fields.token(method) then return refuse(p, 400, "the method is no token") end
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
    -- Another version of HTTP is one a server names in its answer
    -- (505); anything else is no request it reads.
    local code = if protocol:find("^HTTP/%d%.%d$") then 505 else 400 end
    return refuse(p, code, "the protocol is not " .. table.concat(names, " or "))
  end
  p.phase = "headers"
  return nil
end

--- The values of the header `name`, each line's apart; nil where it was
--- not sent.
local function values_of(p: StepParser, name: string): {string}?
  local first = p.headers[name]
  if first == nil then return nil end
  return p.repeated[name] or { first }
end

--- The head, read whole, as a [`wire.Parsed`]; `phase` is set by the
--- caller.
local function parsed(p: StepParser, after: integer, protocol: string, length: integer?, chunked: boolean, bodied: boolean): wire.Event
  -- The values of a name repeated are joined once the head is read:
  -- joined as each came, a name repeated through the head would cost
  -- the square of it.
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

--- What the head, read whole, says of the body: the `head` step, the
--- bytes after it at `after` of the chunk given, or a refusal; `phase`
--- is set for what follows.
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
    -- An empty member, or an empty line, is no coding, and is refused
    -- rather than passed over: a front end may read "chunked, " and
    -- "chunked" apart.
    for _, value in ipairs(te) do
      for member in (value .. ","):gmatch("([^,]*),") do
        if not member:find("[^ \t]") then
          return refuse(p, 400, "a Transfer-Encoding names an empty coding")
        end
      end
    end
    local codings = members(table.concat(te, ", "):lower())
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

--- What a whole line, without its CRLF, decides: a step, or nil to go
--- on. `after` is where the chunk given goes on after the line.
local function whole_line(p: StepParser, text: string, after: integer): wire.Event?
  if text:find("\r", 1, true) then return refuse(p, 400, "a line holds a bare CR") end
  local phase = p.phase
  if phase == "start" then
    -- A blank line or more before the first line is passed over (RFC
    -- 9112 2.2).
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
    -- The line after a chunk's data has a budget of 2 bytes, so the
    -- only line that ends here is a bare CRLF: any other byte there is
    -- refused by [`over_budget`] before the line ends.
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
  --- Most bytes the line being read may take, and which limit it is:
  --- "head", "line", "chunk line" or "data end", which say the code and
  --- reason a longer one is refused with. They are settled where the
  --- line starts, so that where the bytes split decides neither.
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
  --- The most bytes of the body: the grammar's, or what [`limit_body`] set.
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
        -- Header lines whole in this chunk, as most are, read in the core up to
        -- the first it would not take as it is: the blank line, a name
        -- repeated, or one the lines below refuse.
        local after, taken, bytes = fields_raw.read(chunk, pos, self.g.line_bytes,
          self.g.head_bytes - self.used, self.g.max_headers - self.count, self.headers)
        if taken > 0 then
          pos, self.count, self.used = after, self.count + taken, self.used + bytes
          head_line(self)
          if pos > size then return { step = "more", next = pos, code = 0, reason = "" } end
        end
        -- The blank line that ends the head, whole too.
        if self.budget >= 2 and self.line_size == 0 and chunk:find("^\r\n", pos) ~= nil then
          self.used = self.used + 2
          return framed(self, pos + 2)
        end
      end
      if phase == "size" and self.line_size == 0 then
        -- Chunks whole in the bytes given, as most small ones are, read in
        -- the core and joined up to the first it would not take as it is:
        -- one with an extension, one cut short or malformed, the last, or
        -- one past what may be given, which the lines below read or refuse.
        -- The size lines it takes, of 9 bytes at most, are within any
        -- `line_bytes` that took the head's `Transfer-Encoding: chunked`.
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
        -- A line ends in CRLF: one that ends in a bare LF is refused, as
        -- a reader before this one may end it elsewhere.
        local text: string
        if #self.pieces == 0 then
          -- The line whole in this chunk, as a head's lines mostly are.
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
        -- A chunk that is all body, as most of a long one are, goes on
        -- as it is: a copy costs as much as its read.
        local piece = if pos == 1 and got == size then chunk else chunk:sub(pos, pos + got - 1) end
        self.body_size = self.body_size + got
        self.used = self.used + got
        return { step = "data", next = pos + got, piece = piece, code = 0, reason = "" }
      else
        local want = self.left
        if most ~= nil and most < want then want = most end
        -- Held to what is here first: a length of `math.maxinteger`, which
        -- one of more than 18 digits is read as, would overflow where it is added to.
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

--- A parser held to `g`.
function wire.parser(g: wire.Grammar): wire.Parser
  local p: StepParser = {
    g = g, phase = "start", response = g.kind == "response", used = 0, pieces = {}, line_size = 0,
    budget = 0, budget_of = "", spent = 0, first = "", second = "", third = "", headers = {}, repeated = {},
    count = 0, left = 0, body_size = 0, body_bytes = g.body_bytes, final = nil, head = nil,
  }
  head_line(p)
  return p
end

wire.H2_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

return wire
