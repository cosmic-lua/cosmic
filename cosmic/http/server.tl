--- An HTTP/1.1 and HTTP/2 server, over [`Net.serve`]: [`Server.serve`] calls a handler
--- with each [`Request`], its body a Reader, and writes the [`Reply`] it
--- returns. [`Server.range`] and [`Server.none_match`] read a request's
--- Range and If-None-Match for it, [`Server.encoding`] its Accept-Encoding,
--- and [`Transport.compress`] has the server compress replies. It is apart from [`cosmic.http`], the
--- client, so a program that only fetches does not carry a server.
---
---     local Net = require("cosmic.net")
---     local Server = require("cosmic.http.server")
---
---     assert(Server.serve{
---       listeners = { Net.tcp("127.0.0.1", 8080) },
---       handle = function(req: Server.Request): Server.Reply
---         return { status = 200, body = "you asked for " .. req.path .. "\n" }
---       end,
---     })
--- @public

local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Number = require("cosmic.number")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Time = require("cosmic.time")
local type Tls = require("cosmic.tls")
local errors = require("internal.cosmic.errors")
-- Only the type: HTTP/2 loads where a connection speaks it.
local type h2_server = require("cosmic.http.h2_server")
local wire = require("cosmic.http.wire")

local record Server
  --- One request [`Server.serve`] hands its handler. Its head is read
  --- whole; its body is not read yet.
  record Request
    --- The method, case-sensitive: "GET", "PUT". A HEAD is passed on as
    --- itself: handle it as GET, and the server sends the head the GET's
    --- reply has, its Content-Length (or `Transfer-Encoding: chunked`)
    --- included, and no body; or, without the bytes, give the size alone,
    --- with no body: `{ status = 200, headers = { ["Content-Length"] =
    --- tostring(size) } }`.
    method: string
    --- The request target as sent: "/items/a%20b?full=1".
    target: string
    --- The target's path, still %-escaped -- [`Url.segments`] decodes
    --- it -- or an absolute-form target's ("/" when it names none), or
    --- "*" for `OPTIONS *`.
    path: string
    --- What follows the target's first "?", still escaped; "" when none.
    query: string
    --- "HTTP/1.1", "HTTP/1.0" or "HTTP/2".
    version: string
    --- The headers, by lowercased name; a name sent more than once has
    --- its values joined with ", ", but `cookie`'s with "; " (RFC
    --- 6265 5.4). For an absolute-form target, `host`
    --- is the target's host and port, whatever Host said.
    headers: {string:string}
    --- The body, read as it arrives: a Content-Length's bytes, or a
    --- chunked body decoded, and nothing for a request with neither.
    --- [`Stream.read_all`] reads it whole, for the common case; it
    --- holds at most `limits.body_bytes`, or what
    --- [`Server.ServeSpec.body_limit`] gives its route. A read past that fails, and
    --- the server sends 413 in place of the handler's reply; a chunked
    --- body malformed fails the same way, and gets 400. The failure's
    --- `code` is that status ([`Failure.coded`]). A read that waited too
    --- long fails with kind "timeout", and gets 408. So a handler may
    --- simply `assert` the read; a reply of its own that has the same
    --- status is sent as it is. A body the handler
    --- leaves unread is read and dropped after its reply, the
    --- connection closed instead where it fails. Closing it does
    --- nothing more than end the handler's reads.
    mut body: Stream.Reader
    --- Why the server takes no body for this request: set for
    --- [`Server.ServeSpec.refuse`] alone, a Failure of `code` 413.
    mut body_refused?: Failure
    --- The Content-Length: the body's size, 0 for a request with no
    --- body, nil for a chunked one.
    length?: integer
    --- Where the request came from: the numeric TCP address of the
    --- connection's far end, as the kernel names it, and the proxy's
    --- where one sits between (no header is read); over a unix socket a
    --- "unix" address, whose `path` is empty for a client bound nowhere.
    --- Nil where the connection has none ([`Net.Conn`]'s `peer` says
    --- when).
    peer?: Net.Address
    --- The listener that accepted the connection, as
    --- [`cosmic.http.server.ServeSpec.listeners`] names it: how a handler tells a request
    --- that came to one socket from another.
    listener?: Net.Address
    --- Who the peer is, as the process that handed the connection over
    --- said ([`cosmic.net.passage`]): the JSON of its whois, or `null`
    --- for no node of the tailnet; nil where nothing was said.
    --- [`cosmic.web.Web.tailnet`] reads it.
    whois?: string
    --- The id of the user who connected, where the request came over a
    --- unix socket and the kernel says ([`Net.Conn`]'s `peer_user`);
    --- nil over TCP, or where it cannot be told. A proxy's requests are
    --- its own user's.
    peer_user?: integer
    --- Whether the client has gone: closed the connection, ended what
    --- it sends, or reset it, as [`Net.Conn`]'s `gone` sees it. It
    --- reads nothing and waits for nothing, so a reply that streams
    --- (a Reader that waits for events) asks it between waits and
    --- ends where it is true, rather than finding out at its next
    --- write. A request the client sent after this one, not yet read,
    --- does not make it true; a client that then ends what it sends
    --- (a half-close) is gone, as one that closes is. Asked after its
    --- reply, it speaks for the connection, not the request.
    gone: function(): boolean
    --- Waits until the client has gone, as `gone` sees it, at most
    --- `timeout_ns` nanoseconds (no limit when nil), as [`Net.Conn`]'s
    --- [`wait_gone`] does: true once it has, false once the time
    --- passes, the task is cancelled or the connection is closed here.
    --- A handler that works a long time before it replies can wait on
    --- it in a task of its own ([`Poll.spawn`]) and give up once it
    --- returns true; a stream of events needs none, as the server closes
    --- it when the client goes ([`Reply.until_gone`]). A request the client
    --- sends meanwhile does not end it.
    wait_gone: function(timeout_ns?: integer): boolean
    --- What the connection's TLS handshake settled -- its version, the
    --- protocol ALPN chose, the host the client asked for (SNI) --
    --- where [`Server.ServeSpec.tls`] serves it; nil in the clear.
    tls?: Tls.Info
  end

  --- A connection a 101 reply handed to another protocol: see
  --- [`Server.Reply.upgrade`].
  record Upgraded
    --- The connection, past the 101's head. Its timeout is the server's
    --- `timeout_ns`; the server closes it once `upgrade` returns.
    conn: Net.Conn
    --- The bytes the client sent after its request that the server
    --- read with it: the new protocol's first, read before any from
    --- `conn`. Often "".
    buffered: string
    --- The request that asked for the upgrade.
    request: Request
    --- Set by the protocol: called once, in a task of its own, as the
    --- server begins to stop, so that the protocol tells its peer it
    --- goes away (a WebSocket's close 1001) and `upgrade` returns
    --- within [`Server.ServeSpec.grace_ns`]. What it raises goes to
    --- `on_error`. A protocol that sets it once `stopped` is true calls
    --- it itself: the server began to stop before it was set.
    mut on_stop?: function()
    --- Whether the server has begun to stop.
    mut stopped: boolean
  end

  --- What a handler returns. The server writes `Date`,
  --- `Content-Length` (or `Transfer-Encoding: chunked`) and
  --- `Connection` itself. A handler may give `Content-Length` too, as
  --- `length` or a header: it must be the body's size, and the server
  --- writes it once. A reply naming `Date`, `Connection` or
  --- `Transfer-Encoding`, a header line [`Fields.sendable`] refuses (a
  --- name that is no token, a value holding a control byte), a
  --- Content-Length that is no digits, past 18 of them, named twice in
  --- different cases, other than `length`, given a 204, or not the
  --- body's size, a body for a 204 or 304, or anything but such a
  --- record, is replaced by a 500 and reported to
  --- [`Server.ServeSpec.on_error`].
  record Reply
    --- The status, from 200 to 999: the server sends `100 Continue`
    --- itself, and no other 1xx but a 101 with `upgrade`.
    mut status: integer
    --- Headers, name to value, written as given, but for a
    --- `Content-Length` (any case of the name), which is the body's size
    --- as `length` is: digits, equal to a string body's length, and
    --- naming the size of a Reader body. Without a body (nil or "") it
    --- is 0, but in a reply to HEAD, where it is the size of the body a
    --- GET would get, sent with no bytes; and in a 304, where RFC 9110
    --- 8.6 has it the size of a 200's body, and it is passed on
    --- unchecked. A 204 has none. A list value writes one line per
    --- element, in order: use it for Set-Cookie, which cannot be joined
    --- with ", " (RFC 6265 3, RFC 9110 5.3). An empty list writes
    --- nothing; a list of Content-Length is refused.
    mut headers?: {string: string | {string}}
    --- nil for none, the bytes, or a Reader, which the server reads to
    --- its end (or to `length`) as it writes and then closes, read or
    --- not.
    mut body?: string | Stream.Reader
    --- The body's size in bytes, as a `Content-Length` header gives it:
    --- the two, given both, must agree. A Reader without either goes
    --- chunked, or, to an HTTP/1.0 client, until the connection closes.
    mut length?: integer
    --- Close the connection after this reply.
    mut close?: boolean
    --- The Reader body is a stream that lasts as long as its client (a
    --- stream of events): the server closes it, from another task, as
    --- soon as the client goes, as the request's `gone` sees it -- a
    --- half-close of the client's sending side counted as going -- and
    --- the reply is cut short with no report. Its read, waiting for an
    --- event, must then return the end, so a quiet stream ends with its
    --- client and not at its next write. Its close may come twice: from
    --- that task, then as the reply ends. A request the client sends
    --- after this one is no going. Not for a body that must arrive
    --- whole: a client that half-closes and still reads would lose the
    --- rest. The task that closes it is the connection's no longer once
    --- it has begun: a close that waits (an `on_close`) runs to its end
    --- after the server stops. A [`cosmic.web`] response sets it on the
    --- response a constructor returns (`res.until_gone = true`), as
    --- [`Sse.EventStream`] does.
    mut until_gone?: boolean
    --- Switches the connection to another protocol (RFC 9110 7.8), as
    --- [`cosmic.http.websocket`]'s `accept` does: the reply is a 101
    --- that names the protocol in an `Upgrade` header, with no body
    --- and no length, and the server writes `Connection: Upgrade`
    --- itself. Once the head is sent, `upgrade` runs in the
    --- connection's task, and the connection is its own until it
    --- returns, when the server closes it; what it raises goes to
    --- `on_error`. Only a GET (or other method but HEAD) of HTTP/1.1
    --- with no body is upgraded: another, and a request that comes as
    --- the server stops, gets 500 or 503 in place of the 101. The
    --- connection counts against `limits.connections` while it lasts,
    --- and against `limits.upgrades`, past which a request gets 503.
    mut upgrade?: function(Upgraded)
  end

  --- What a server takes on at most; a field left nil has its default.
  record Limits
    --- The most connections open at once (256). At the limit, a
    --- client that comes is served in the place of the connection
    --- idle longest, which is closed (see [`Server.serve`]).
    connections?: integer
    --- The most bytes of a request's head (64 KiB), past which it
    --- gets 431, and of the head with a chunked body's chunk
    --- extensions and trailers, past which 413.
    head_bytes?: integer
    --- The most bytes of one line of a head (8 KiB), its CRLF
    --- included, past which 431; and of a chunked body's size line or
    --- trailer, past which 413. Over HTTP/2 a field given more than
    --- once is one line, its values joined.
    line_bytes?: integer
    --- The most header lines of a head (100), past which 431.
    max_headers?: integer
    --- The most bytes of a request's body (1 MiB); past it, 413. See
    --- [`Server.ServeSpec.body_limit`] for a route's own.
    body_bytes?: integer
    --- The most requests an HTTP/2 connection has in flight at once
    --- (100): a handler running, or its reply being sent. A stream
    --- the client resets counts until its handler returns. Past it,
    --- a new stream is refused (REFUSED_STREAM), which a client sends
    --- again.
    streams?: integer
    --- The most connections a 101 has handed to another protocol
    --- ([`Server.Reply.upgrade`]: WebSockets) at once: half of
    --- `connections` by default. Such a connection is never idle, so
    --- none closes to make room, and ordinary requests keep the rest.
    upgrades?: integer
  end

  --- What a caller of a server sets, however the server is made:
  --- [`Server.ServeSpec`] has these, and so does the `server` of
  --- [`cosmic.web.ServeOptions`].
  interface Transport
    --- Where to listen, as [`Net.ServeSpec.listeners`].
    listeners?: {Net.Address}
    --- Listeners already open, as [`Net.ServeSpec.listening`]: a
    --- [`cosmic.netstack`] stack's, to serve over a tunnel. One or the
    --- other of `listeners` and this names at least one.
    listening?: {Net.Acceptor}
    --- How each of `listeners` and `clear` is listened at, as
    --- [`Net.ServeSpec.listen`]: a private socket file is
    --- `{ mode = 0x180, stale = "replace" }`.
    listen?: Net.ListenOptions
    --- Bounds on what the server takes on; nil for every default.
    limits?: Limits
    --- Serves HTTPS, presenting these certificates: see
    --- [`Net.ServeSpec.tls`]. Nil to serve in the clear. A client is
    --- served HTTP/2 where it chooses `h2` by ALPN, which it can only
    --- where these offer it: `Tls.certs(source, { alpn = { "h2",
    --- "http/1.1" } })`.
    tls?: Tls.Certs
    --- Where to serve plain HTTP beside `listeners`, which `tls`
    --- serves: see [`Net.ServeSpec.clear`]. A request that came this way
    --- has no `tls`.
    clear?: {Net.Address}
    --- How long any one wait of a body's read, or any one write of a
    --- reply (64 KiB at most), takes once a request's head is in (30
    --- seconds); see [`Net.ServeSpec.timeout_ns`].
    timeout_ns?: integer
    --- As [`Net.ServeSpec.grace_ns`]: how long requests in flight have
    --- to finish once the server stops; nil to wait for every one.
    grace_ns?: integer
    --- How long a connection waits for the first byte of a request, its
    --- first or the next after a reply, before it is closed (5 seconds).
    idle_ns?: integer
    --- How long a request's head may take to arrive whole, from its
    --- first byte (30 seconds): past it, 408 and the connection closed,
    --- so a client sending a head a byte at a time holds a connection
    --- no longer.
    head_ns?: integer
    --- How long a request's body may take (30 seconds), however steadily
    --- its bytes come. The time runs from the handler's first read of
    --- the body, so a handler working before it reads costs the client
    --- none; the server's own drop of a body the handler left unread
    --- has a window of its own. Past it the read fails as a
    --- [`Poll.TIMEOUT`] does and the server sends 408 in place of the
    --- handler's reply and closes, so a client sending a body a byte
    --- at a time holds a connection no longer; a body that was unread
    --- and is not dropped in time closes the connection after the
    --- handler's reply. A request with no body has none. A server taking
    --- uploads past what 30 seconds carry raises it.
    body_ns?: integer
    --- Compresses replies for the `Accept-Encoding` the request sent:
    --- `true` for the defaults, or a [`Server.Compression`]; a table
    --- with a field it has no name for raises. See [`Server.serve`].
    --- Nil leaves every reply as the handler made it.
    ---
    --- Compression and secrets: a reply that holds a secret (a CSRF
    --- token, session data) beside input the client chose and the page
    --- reflects can give the secret away through its compressed length
    --- (BREACH), to a script that tries guesses and measures. Leave
    --- `compress` off for a server whose replies mix the two, or have
    --- the handler of such a reply opt out with `Cache-Control:
    --- no-transform`, which the server leaves as it is and obeys.
    ---
    --- A 406 is sent only where a reply would otherwise have been
    --- compressed, for a client that refuses identity and each coding
    --- the server writes; any other reply goes out identity, whatever
    --- the client refused. A Reader body is compressed as it is read
    --- but the compressor holds back what it has until it has a block,
    --- so a Reader that yields slowly (a log followed, a stream of
    --- events of a type other than `text/event-stream`) reaches the
    --- client late: give it `no-transform`, or a type that is not
    --- compressed.
    compress?: boolean | Compression
    --- As [`Net.ServeSpec.on_ready`].
    on_ready?: function(addresses: {Net.Address}, server: Net.Server)
    --- As [`Net.ServeSpec.on_listen`].
    on_listen?: function(addresses: {Net.Address}, server: Net.Server)
    --- As [`Net.ServeSpec.on_stop`]: called once, as the server begins
    --- to stop, in a task of its run. The server has by then marked
    --- itself stopping (a reply in flight is sent with `Connection:
    --- close`) and closed the connections idle between requests, so it
    --- is where a long-lived reply, a stream, is told to end. What it
    --- raises goes to [`Server.ServeSpec.on_error`] and the server stops
    --- all the same.
    on_stop?: function(server: Net.Server)
  end

  --- A [`Server.Transport`] on its own: what a framework that has its own
  --- handler takes from its caller.
  record Options is Transport
  end

  --- What [`Server.serve`] takes: a [`Server.Transport`] and these. A field
  --- of the wrong shape, or one not named here, raises, naming it.
  record ServeSpec is Transport
    --- Handles one request, in the connection's task: see [`Server.serve`].
    handle: function(Request): Reply
    --- The most bytes of the body of `req`, in place of
    --- `limits.body_bytes`, which nil keeps: so an upload route takes
    --- more than the rest, or a form route less. Called for a request
    --- that has a body (a Content-Length of 0 says it has none), in the
    --- connection's task once the head is read, before the body, with
    --- the request the handler then gets: its method, path, headers,
    --- peer and `tls`, so a request the app refuses anyway (a host it
    --- does not answer to, a request in the clear) keeps the server's
    --- limit. Its body reads nothing yet: a read fails; and it must not
    --- call [`wait_gone`]. A
    --- Content-Length past the limit gets 413 at once, before a client
    --- waiting with `Expect: 100-continue` sends the body, and a
    --- chunked body 413 once past it. What it raises, or a value but
    --- nil or an integer from 0, gets 500, and goes to `on_error`. It
    --- must not wait: a head with a large Content-Length is held by
    --- nothing else until it returns.
    body_limit?: function(req: Request): integer?
    --- Answers a request whose Content-Length is past its limit (or,
    --- over HTTP/2, whose body already came that far), in place of `handle` and of the server's own 413 in plain text: so
    --- an app gives it the form of its other errors. `req.body_refused`
    --- says why, and a read of its body fails with that. The reply is
    --- sent whatever its status, and the connection then closes (an
    --- HTTP/2 stream alone ends).
    refuse?: function(req: Request): Reply
    --- As [`Net.ServeSpec.on_start`]: called once in a task of the
    --- server's run, before any listener opens; it may wait on
    --- [`cosmic.poll`], and a [`Failure`] it returns stops
    --- [`Server.serve`] before it listens, which returns it.
    on_start?: function(): (true) | (nil, Failure)
    --- As [`Net.ServeSpec.on_end`].
    on_end?: function()
    --- Given what a handler raised, with its stack, or why its reply
    --- could not be sent; nil to write each to stderr. See
    --- [`Net.ServeSpec.on_error`].
    on_error?: function(trouble: string)
  end

  --- How [`Server.ServeSpec.compress`] compresses.
  record Compression
    --- The smallest body to compress, in bytes (1024): a reply whose
    --- size is known and below it is sent as it is. A Reader body
    --- without a size is compressed, whatever its length turns out.
    min_bytes?: integer
  end

  --- What a Range header asks of a representation, as [`Server.range`]
  --- reads it: all of it, one span of its bytes, or none.
  enum RangeKind
    "whole"
    "span"
    "unsatisfiable"
  end

  --- One Range header read against a representation's size: see
  --- [`Server.range`].
  record Range
    --- "whole" for a 200 with every byte, "span" for a 206 with the
    --- bytes from `first` to `last`, "unsatisfiable" for a 416.
    kind: RangeKind
    --- The span's first byte, counted from 0; set only for "span".
    first?: integer
    --- The span's last byte, counted from 0 and sent with it; set only
    --- for "span".
    last?: integer
  end

end

-- The server. Each connection is a task of [`Net.serve`]'s, reading one
-- request after another from a [`wire.Input`] over it, so the bytes of a
-- pipelined request read with the one before stay for it.

local KIB <const> = 1024

--- How long a closing connection is read, and what it sends dropped,
--- after a reply that left part of the request unread, so the client
--- reads the reply before the close: closed with bytes unread, a TCP
--- connection resets, and the reset can reach the client first.
local LINGER_NS <const> = Clock.seconds(1)
local LINGER_BYTES <const> = 256 * KIB
--- How long a connection that sent `LINGER_BYTES` is held before its close, which may be a reset: a client that
--- reads as it sends, and is near, has the time to read the reply.
local LINGER_LAST_NS <const> = Clock.ms(10)

local SPEC_FIELDS <const>: {string:boolean} = {
  listeners = true, listening = true, listen = true, handle = true, limits = true, tls = true, clear = true, compress = true, timeout_ns = true, grace_ns = true,
  idle_ns = true, head_ns = true, body_ns = true, on_ready = true, on_listen = true, on_start = true, on_end = true, on_stop = true,
  on_error = true, body_limit = true, refuse = true,
}

local LIMIT_FIELDS <const>: {string:boolean} = {
  connections = true, head_bytes = true, body_bytes = true, line_bytes = true, max_headers = true, streams = true,
  upgrades = true,
}

local REPLY_FIELDS <const>: {string:boolean} = {
  status = true, headers = true, body = true, length = true, close = true, until_gone = true,
  upgrade = true,
}

--- Raises for the spec's `field`, at the caller of [`Server.serve`] or
--- [`Server.serving`].
local function spec_error(field: string, wanted: string): never
  error("http: spec." .. field .. " must be " .. wanted, 4)
end

--- `v` as a table, or nil when it is none.
local function table_of(v: any): {any: any}? -- declared: key_type
  if v is {any: any} then return v end -- declared: key_type
  return nil
end

--- Raises, naming the field, where `spec` is no [`Server.ServeSpec`]; an
--- address [`Net.serve`] checks itself. Raises in a task too, where no
--- server can run. `serving` where it is
--- [`Server.serving`]'s, which sets the fields of an [`Ends`] itself.
local function checked_spec(spec: any, serving: boolean)
  if not spec is {any: any} then error("http: " .. (if serving then "serving" else "serve" end) .. " takes a spec table", 3) end -- declared: key_type
  local listening = false
  for key, value in pairs(spec) do -- checked: any_use
    if not (key is string and SPEC_FIELDS[key] == true) then
      error("http: spec has no field " .. tostring(key), 3)
    end
    if serving and (key == "listeners" or key == "on_ready" or key == "on_error") then
      error("http: serving sets spec." .. key .. " itself: leave it out, or call Server.serve", 3)
    end
    if key == "listening" then
      if not value is {any} then spec_error("listening", "nil or a list of listeners") end
      for _, acceptor in ipairs(value) do
        local wanted = "a list of listeners, each with accept, close and address"
        if type(acceptor) ~= "table" then spec_error("listening", wanted) end
        for _, field in ipairs({ "accept", "close", "address" }) do
          if acceptor[field] == nil then spec_error("listening", wanted) end
        end
      end
      listening = #value > 0
    end
    -- Checked where the spec is walked: reading `spec.compress` apart
    -- would be another read of untrusted data.
    if key == "compress" and type(value) ~= "boolean" then
      if type(value) ~= "table" then spec_error("compress", "nil, a boolean or a table") end
      for field, min_bytes in pairs(value) do
        if field ~= "min_bytes" then
          error("http: spec.compress has no field " .. tostring(field), 3)
        end
        if math.type(min_bytes) ~= "integer" or min_bytes < 0 then
          spec_error("compress.min_bytes", "nil or an integer from 0")
        end
      end
    end
  end
  local listeners = spec.listeners -- checked: any_use
  local listed = table_of(listeners)
  if not (listeners == nil and (listening or serving)) and (listed == nil or (#listed == 0 and not listening)) then
    spec_error("listeners", "a list of one address or more, where `listening` gives none")
  end
  if type(spec.handle) ~= "function" then spec_error("handle", "a function of a request") end -- checked: any_use
  local given = spec.limits -- checked: any_use
  if given ~= nil then
    local limits = table_of(given)
    if limits == nil then
      spec_error("limits", "a table")
    else
      for key, value in pairs(limits) do
        if not (key is string and LIMIT_FIELDS[key] == true) then
          error("http: spec.limits has no field " .. tostring(key), 3)
        end
        if not (value is integer and value >= 1) then
          spec_error("limits." .. tostring(key), "nil or an integer from 1")
        end
      end
    end
  end
  for _, field in ipairs({ "timeout_ns", "grace_ns", "idle_ns", "head_ns", "body_ns" }) do
    Poll.checked_ns(spec[field], "http", "spec." .. field, 3) -- checked: any_use
  end
  if Poll.in_task() then
    local fix = if serving then "call serving outside any Poll.run and make them in the function it is given" else
      "call serve outside any Poll.run and make them in a task that `spec.on_ready` spawns (`Poll.spawn`), ending with " ..
        "`server:stop()`" end
    error("http: " .. (if serving then "serving" else "serve" end) .. " runs a Poll.run of its own, and cannot be called " ..
        "in a task of another: to send it requests from the same program, " .. fix, 3)
  end
end

--- A connection read under a deadline: each read waits at most `each`,
--- and none past `deadline`, a [`Clock.monotonic_ns`] reading (nil for
--- none).
local class Timed is Stream.Reader
  conn: Net.Conn
  each: integer
  mut deadline?: integer

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local wait = self.each
    local deadline = self.deadline
    if deadline ~= nil then
      local left = deadline - Clock.monotonic_ns()
      if left <= 0 then return nil, Failure.of_words(Poll.TIMEOUT) end
      if wait == nil or left < wait then wait = left end -- checked: compare_disjoint
    end
    self.conn:set_timeout(wait)
    return self.conn:read(max_bytes)
  end

  --- The connection is the server's to close.
  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- Where a server listens and whom it tells: the fields of a
--- [`Server.ServeSpec`] that [`Server.serving`] sets itself.
local record Ends
  listeners?: {Net.Address}
  on_ready?: function(addresses: {Net.Address}, server: Net.Server)
  on_error?: function(trouble: string)
end

--- A server's state for the length of its run.
local record Serving
  --- What is served, but for `ends`' fields, which are read there.
  spec: Server.ServeSpec
  ends: Ends
  limits: wire.Limits
  --- What a head is read under: `limits`, but with [`body_limit`] no
  --- Content-Length is refused before the route's own limit is known.
  head_limits: wire.Limits
  timeout_ns: integer
  idle_ns: integer
  head_ns: integer
  body_ns: integer
  mut stopping: boolean
  --- The smallest body to compress; nil where replies are not compressed.
  compress_from?: integer
  --- How many replies with a Reader body are being compressed.
  mut encoding: integer
  --- Each connection waiting for its next request's first byte, and
  --- since when: stopping closes them at once, and a full server the
  --- one idle longest.
  idle: mut {Net.Conn: integer}
  --- Each of `idle` that has sent nothing yet: a full server leaves it
  --- [`wire.FRESH_NS`] to.
  fresh: mut {Net.Conn: boolean}
  --- Makes room once one of `fresh` has had that time.
  mut later?: Poll.Task
  --- Each connection a 101 handed to another protocol, while it lasts.
  upgraded: mut {Net.Conn: Server.Upgraded}
  --- How many `upgraded` holds, and the most it may.
  mut upgrades: integer
  max_upgrades: integer
  --- Set where the server was full, a connection waiting, and none was
  --- idle: the next reply sent says it closes, or the next connection
  --- to go idle closes, unless a connection opens first.
  mut wanted: boolean
  --- What ends each HTTP/2 connection gracefully: a GOAWAY, then its
  --- streams finishing.
  stops: mut {Net.Conn: function()}
  --- The most streams of an HTTP/2 connection in flight at once.
  max_streams: integer
end

--- The second [`now_date`] last formatted, and its Date.
local record Dated
  mut second: integer
  mut text: string
end
local dated: Dated = { second = math.mininteger, text = "" }

--- The Date of a reply sent now (RFC 9110 6.6.1), formatted once a
--- second, as a busy server would otherwise format it for each reply.
local function now_date(): string
  local now = Clock.now_ns()
  local second = now // 1000000000
  if second ~= dated.second then
    dated.second, dated.text = second, Time.format_http(now)
  end
  return dated.text
end

--- Gives `trouble` to the spec's [`Server.ServeSpec.on_error`], or stderr.
local function report(s: Serving, trouble: string)
  local on_error = s.ends.on_error
  if on_error ~= nil then
    on_error(trouble)
    return
  end
  local _, _ = Fs.stderr:write(trouble .. "\n")
end

--- What a handler raised, with the stack it raised from.
local function traced(err: any): string
  return errors.trace(tostring(err), 2)
end

--- Sends the server's own reply of `status` to the request `head` (nil
--- where there is none), saying `why` in its body, and closes after it.
local function answer(s: Serving, conn: Net.Conn, head: wire.Head?, status: integer, why: string)
  local text = ("%d %s"):format(status, wire.reason(status))
  if why ~= "" then text = text .. ": " .. why end
  conn:set_timeout(s.timeout_ns)
  local _ = wire.send(conn, {
    status = status, headers = { ["Content-Type"] = "text/plain; charset=utf-8" },
    body = text .. "\n", close = true, method = if head ~= nil then head.method else "GET" end,
    version = if head ~= nil then head.version else "HTTP/1.1" end, date = now_date(),
  })
end

--- Ends what `conn` sends and reads what it still sends, dropping it,
--- for at most `LINGER_NS` and `LINGER_BYTES`, so the reply just written
--- reaches the client before the close, and holds one that sent all of
--- `LINGER_BYTES` for `LINGER_LAST_NS` more.
local function linger(conn: Net.Conn)
  local _, _ = conn:shutdown("write")
  local deadline = Clock.monotonic_ns() + LINGER_NS
  local dropped = 0
  while dropped < LINGER_BYTES do
    local left = deadline - Clock.monotonic_ns()
    if left <= 0 then return end
    conn:set_timeout(left)
    local piece, _ = conn:read()
    if piece == nil or piece == false then return end
    dropped = dropped + #piece
  end
  local _, _ = Clock.sleep(LINGER_LAST_NS)
end

--- True, or nil and a Failure saying why `reply`, what a handler returned,
--- is no reply the server can send.
local function reply_trouble(reply: any): (true) | (nil, Failure)
  if not reply is {any: any} then -- declared: key_type
    return nil, Failure.new("the handler answered " .. type(reply) .. ", not a Server.Reply")
  end
  for key in pairs(reply) do -- checked: any_use
    if not (key is string and REPLY_FIELDS[key] == true) then
      return nil, Failure.new("the reply has no field " .. tostring(key))
    end
  end
  local status = reply.status -- checked: any_use
  if not (status is integer and (status == 101 or status >= 200) and status <= 999) then
    return nil, Failure.new("the reply's status must be an integer from 200 to 999, or 101 with upgrade")
  end
  local given = reply.headers -- checked: any_use
  if given ~= nil then
    local headers = table_of(given)
    if headers == nil then
      return nil, Failure.new("the reply's headers must be a table")
    end
    for name, value in pairs(headers) do
      if not name is string then
        return nil, Failure.new("the reply's headers must map names to strings")
      end
      if value is {any: any} then -- declared: key_type
        -- A list: keys 1..n, all strings.
        local count = 0
        for key, line in pairs(value) do
          if not (key is integer and line is string) then
            return nil, Failure.new("the reply's headers must map names to strings or lists of them")
          end
          count = count + 1
        end
        for i = 1, count do
          if value[i] == nil then
            return nil, Failure.new("the reply's headers must map names to strings or lists of them")
          end
        end
      elseif not value is string then
        return nil, Failure.new("the reply's headers must map names to strings or lists of them")
      end
    end
  end
  local body = reply.body -- checked: any_use
  local reader = table_of(body)
  if body ~= nil and not body is string and
      not (reader ~= nil and type(reader.read) == "function" and type(reader.close) == "function") then
    return nil, Failure.new("the reply's body must be nil, a string or a Stream.Reader")
  end
  local length, close = reply.length, reply.close -- checked: any_use*2
  if length ~= nil and not length is integer then
    return nil, Failure.new("the reply's length must be an integer")
  end
  if close ~= nil and not close is boolean then
    return nil, Failure.new("the reply's close must be a boolean")
  end
  return true
end

--- Closes the Reader body of `reply`, what a handler returned, where it
--- has one the server will not send: checked as it runs, since the
--- handler's result is a [`Reply`] only by its declaration.
local function drop_body(reply: Server.Reply?)
  if type(reply) ~= "table" then return end
  local body = reply.body
  if body == nil then return end
  if type(body) == "table" and not body is string and type(body.close) == "function" then -- checked: interface_method_value, is_disjoint
    -- Protected: a close that raised once, in the reply's send, may again.
    local _, _ = pcall(body.close, body) -- checked: interface_method_value
  end
end

--- `reply`, what a handler returned for a request of `method`, as [`wire.send`] takes it; or nil and why the server
--- cannot send it.
local function checked_reply(reply: Server.Reply, method: string?): (wire.Reply) | (nil, Failure)
  local fine, trouble = reply_trouble(reply)
  if not fine then return nil, trouble end
  if reply.upgrade ~= nil or reply.status == 101 then
    if reply.upgrade == nil then
      return nil, Failure.new("the reply's status must be from 200 to 999, or 101 with upgrade")
    end
    if reply.status ~= 101 then
      return nil, Failure.new("a reply with upgrade is a 101, not " .. tostring(reply.status))
    end
    local named = false
    for name in pairs(reply.headers or {}) do
      if name:lower() == "upgrade" then named = true end
    end
    if not named then
      return nil, Failure.new("a 101 names the protocol it switches to in an Upgrade header")
    end
  end
  -- Whether it closes, the version and the date are set as the reply goes out.
  local out: wire.Reply = { status = reply.status, headers = reply.headers, body = reply.body, length = reply.length,
    method = method, close = nil, version = nil, date = "", fields = nil, given = nil }
  local sendable, unsendable = wire.check(out)
  if not sendable then return nil, unsendable end
  return out
end

--- Why the server cannot send `reply`, what a handler returned for a request
--- of `method` (GET when nil), or "": the checks it makes before it
--- writes one, and for which it sends 500 instead -- a field the
--- [`Server.Reply`] lacks, a header that cannot be written, a body or a
--- Content-Length that disagree. A test that calls a handler without a
--- server asks it what the server would.
---
---     assert(Server.check({ status = 200, body = "hi" }))
---     local ok, why = Server.check({ status = 200, body = "hi", length = 5 })
---     assert(not ok and tostring(why):find("Content-Length", 1, true) ~= nil)
---
--- Returns true, or nil and a Failure saying why it cannot be sent.
function Server.check(reply: Server.Reply, method?: string): (true) | (nil, Failure)
  local checked, trouble = checked_reply(reply, method)
  if checked == nil then return nil, trouble end
  return true
end

--- The reason phrase of `status` as the server writes it ("Not Found"),
--- or "" for a status it does not name.
function Server.reason(status: integer): string
  return wire.reason(status)
end

-- What a handler reads of a request's Accept-Encoding, and how the
-- server compresses a reply for it, as RFC 9110 section 12.5.3 says.

local ows <const> = Fields.ows

--- What a reply with no Reader body holds in place of the drop of one.
local NOTHING_TO_DROP <const> = Defer.new(function() end)

--- How much of a list a client sends is read element by element. A browser's own lists
--- are a tenth of it, and reading one costs time for each byte.
local LIST_BYTES <const> = 1024

--- The codings the server writes, best first.
local CODINGS <const>: {string} = { "zstd", "gzip" }

--- Chooses the content coding of a reply from the request's
--- Accept-Encoding `header` (nil where it sent none), as RFC 9110
--- section 12.5.3 says: the one of `offered` (best first; "zstd" then
--- "gzip" when nil) with the greatest qvalue, the first of them on a
--- tie, and "identity" where none has a qvalue above 0. Returns nil
--- where the client accepts neither: it refused identity, by
--- `identity;q=0` or by `*;q=0` with no `identity` of its own.
---
---     assert(Server.encoding("gzip, zstd;q=0.5") == "gzip")
---     assert(Server.encoding("*;q=0") == nil)
---     assert(Server.encoding(nil) == "identity")
---
--- Coding names compare in any case, `x-gzip` is `gzip`, and `*` stands
--- for every coding not named. A coding named twice has its first
--- weight. An element that is no coding, or whose weight is no
--- qvalue, is ignored, as are parameters other than the weight. A
--- client naming `identity` with a weight above every coding's is
--- given "identity"; one that leaves it unnamed is given a
--- coding it accepts before it. An empty header accepts identity alone.
--- `offered` is the codings the caller can write. Of a header past
--- 1024 bytes only the elements that end within them are read.
function Server.encoding(header: string?, offered?: {string}): string?
  local choices = offered or CODINGS
  if header == nil then return "identity" end
  if #header > LIST_BYTES then
    -- An element cut short would lose its weight: it goes whole.
    header = header:sub(1, LIST_BYTES + 1):match("^(.*),") or ""
  end
  local named: mut {string: integer} = {}
  local star: integer? = nil
  local from = 1
  while true do
    local comma = header:find(",", from, true)
    local element = Fields.trim(header, from, if comma ~= nil then comma - 1 else #header end)
    local semicolon = element:find(";", 1, true)
    local name = Fields.trim(element, 1, if semicolon ~= nil then semicolon - 1 else #element end):lower()
    local q: integer? = 1000
    if semicolon ~= nil then
      local given = Fields.trim(element, semicolon + 1, #element):match("^[qQ]=(.*)$")
      q = if given ~= nil then Fields.qvalue(given) else nil end
    end
    if q ~= nil then
      if name == "*" then
        if star == nil then star = q end
      elseif Fields.token(name) then
        if name == "x-gzip" then name = "gzip" end
        if named[name] == nil then named[name] = q end
      end
    end
    if comma == nil then break end
    from = comma + 1
  end
  local best: string? = nil
  local best_q = 0
  for _, coding in ipairs(choices) do
    local q = named[coding] or star or 0
    if q > best_q then best, best_q = coding, q end
  end
  local identity = named["identity"]
  if best ~= nil and not (identity ~= nil and identity > best_q) then return best end
  local accepted = if identity ~= nil then identity > 0 else star ~= 0 end
  return if accepted then "identity" else nil end
end

local named_as <const> = Fields.names
local joined <const> = Fields.joined

--- Media types besides text/* whose bytes compress. The types of
--- line-streamed bodies (application/x-ndjson, text/event-stream) are
--- not here and not compressed: Stream.transform has no flush, so the
--- compressor would hold each line until it had a block, and a slow
--- stream would reach the client late.
local COMPRESSIBLE <const>: {string: boolean} = {
  ["application/json"] = true, ["application/javascript"] = true, ["application/xml"] = true,
  ["application/wasm"] = true, ["image/svg+xml"] = true,
}

--- Whether a body of Content-Type `content_type` is worth compressing:
--- text but a stream of events, whose chunks must not wait on a
--- compressor, and the structured formats above and any `+json` or `+xml`.
local function compressible(content_type: string): boolean
  local media = Fields.trim(content_type:match("^[^;]*") or content_type):lower()
  if media == "text/event-stream" then return false end
  return media:sub(1, 5) == "text/" or COMPRESSIBLE[media] == true or
    media:find("%+json$") ~= nil or media:find("%+xml$") ~= nil
end

--- `headers` copied, but for the Content-Length, which a compressed
--- body changes, and with `Accept-Encoding` among the Vary: added to
--- the Vary as [`Fields.vary`] merges it.
local function varied(headers: {string: string | {string}}, drop_length: boolean):
    mut {string: string | {string}}
  local copy: mut {string: string | {string}} = {}
  for name, value in pairs(headers) do
    if not (drop_length and name:lower() == "content-length") then copy[name] = value end
  end
  Fields.vary(copy, "Accept-Encoding")
  return copy
end

--- Makes a strong entity tag weak in `headers`: the compressed
--- bytes are another representation than the one it names.
local function weakened(headers: mut {string: string | {string}})
  for _, name in ipairs(named_as(headers, "etag")) do
    local value = headers[name]
    if value is string and value:sub(1, 2) ~= "W/" then headers[name] = "W/" .. value end
  end
end

--- A 304 for a request of `accepts`, with the Vary and the weak ETag
--- the 200 it stands for would carry (RFC 9110 section 15.4.5) where
--- that 200 would be compressed: a coding is chosen, and the reply is
--- not marked no-transform or of a type that is left alone.
local function revalidated(accepts: string?, reply: Server.Reply): Server.Reply
  local headers = reply.headers or {}
  local content_type = joined(headers, "content-type")
  if #named_as(headers, "content-encoding") > 0 or
      joined(headers, "cache-control"):lower():find("no%-transform") ~= nil or
      (content_type ~= "" and not compressible(content_type)) then
    return reply
  end
  local coding = Server.encoding(accepts)
  if coding ~= "zstd" and coding ~= "gzip" then return reply end
  local out = varied(headers, false)
  weakened(out)
  return { status = reply.status, headers = out, body = reply.body, length = reply.length, close = reply.close,
    until_gone = reply.until_gone }
end

--- The most replies with a Reader body compressed at once: each holds
--- its encoder, which for zstd is about 3 MB, until its client has
--- taken the whole reply.
local MOST_ENCODING <const> = 32

--- A Reader body as `encoder` writes it. The first close frees the
--- encoder and closes the body, and the server closes every reply's
--- Reader; another, after a close that raised, does nothing.
local class EncodedReader is Stream.Reader
  s: Serving
  encoder: Compress.Stream
  --- The body through `encoder`.
  encoded: Stream.Reader
  mut closed: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    return self.encoded:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    self.s.encoding = self.s.encoding - 1
    local _freed <close> = self.encoder
    return self.encoded:close()
  end
end

--- `reply` for a request of `accepts` (its Accept-Encoding) compressed
--- as [`Server.serve`] describes, or as it is where it is not to be.
local function compressed(s: Serving, accepts: string?, reply: Server.Reply): Server.Reply
  local status, body = reply.status, reply.body
  if status == 304 then return revalidated(accepts, reply) end
  if status == 206 or status == 204 or body == nil or body == "" then
    return reply
  end
  local headers = reply.headers or {}
  if #named_as(headers, "content-encoding") > 0 or #named_as(headers, "content-range") > 0 then
    return reply
  end
  if joined(headers, "cache-control"):lower():find("no%-transform") ~= nil then return reply end
  local content_type = joined(headers, "content-type")
  if content_type == "" or not compressible(content_type) then return reply end
  local size: integer? = nil
  if body is string then
    size = #body
  else
    size = Fields.length(joined(headers, "content-length")) or reply.length
  end
  if size ~= nil and size < assert(s.compress_from) then return reply end
  local coding = Server.encoding(accepts)
  if coding == nil then
    drop_body(reply)
    return { status = 406, close = reply.close, body = "406 Not Acceptable: this reply is sent identity" ..
        " or compressed, and the request refuses both\n",
      headers = varied({ ["Content-Type"] = "text/plain; charset=utf-8" }, false) }
  end
  local unchanged: Server.Reply = { status = status, headers = varied(headers, false), body = body,
    length = reply.length, close = reply.close, until_gone = reply.until_gone }
  if coding == "identity" then return unchanged end
  if not body is string and s.encoding >= MOST_ENCODING then return unchanged end
  local format: Compress.Format = if coding == "zstd" then "zstd" else "gzip" end
  local smaller: string | Stream.Reader
  if body is string then
    -- Whole, so zstd knows the size and takes tables that fit it.
    local out, _ = Compress.encode(format, body)
    if out == nil or #out >= #body then return unchanged end
    smaller = out
  else
    local encoder, _ = Compress.encoder(format)
    if encoder == nil then return unchanged end
    local reader: EncodedReader = { s = s, encoder = encoder, encoded = Stream.transform(body, encoder),
      closed = false, skip = nil }
    s.encoding = s.encoding + 1
    smaller = reader
  end
  local out_headers = varied(headers, true)
  out_headers["Content-Encoding"] = coding
  weakened(out_headers)
  return { status = status, headers = out_headers, body = smaller, close = reply.close, until_gone = reply.until_gone }
end

--- The body [`Server.ServeSpec.body_limit`] and [`Server.ServeSpec.refuse`] see: no read is theirs.
local class Unread is Stream.Reader
  --- Why a read fails.
  why: Failure
  --- Not offered: nothing is read.
  skip?: function(Unread, integer): (true) | (nil, Failure)

  --- Fails.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes < 1 then
      error("http: read's max_bytes must be positive", 2)
    end
    return nil, self.why
  end

  --- Does nothing.
  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- The body of a request whose limit is not chosen yet.
local function unlimited(): Unread
  return { skip = nil, why = Failure.new("http: body_limit reads no body: it is chosen before the body is read") }
end

--- The most bytes of the body of `request` (its body not yet given it):
--- what [`Server.ServeSpec.body_limit`] gives, or the server's own where
--- it gives nil; or nil and why it gave no limit, which is reported.
local function chosen_limit(s: Serving, request: Server.Request): (integer) | (nil, string)
  local choose = s.spec.body_limit
  if choose == nil then return s.limits.body_bytes end
  local ok, chosen = xpcall(choose, traced, request)
  local trouble = ""
  if not ok then
    trouble = "body_limit raised: " .. tostring(chosen)
  elseif chosen ~= nil and not (math.type(chosen) == "integer" and chosen >= 0) then
    trouble = "body_limit returned " .. tostring(chosen) .. ", not nil or an integer from 0"
  end
  if trouble ~= "" then
    report(s, request.method .. " " .. request.target .. ": " .. trouble)
    return nil, trouble
  end
  return if chosen is integer then chosen else s.limits.body_bytes end
end

--- Sends `reply`, a 101 that [`Server.check`] passed, and hands the
--- connection to `upgrade` until it returns: false, as the connection
--- then closes. A request that cannot be upgraded gets 500 (one of
--- HTTP/1.0, a HEAD, one with a body) or 503 (as the server stops, or
--- holds its most) instead.
local function upgraded(s: Serving, conn: Net.Conn, input: wire.Input, head: wire.Head,
                        request: Server.Request, reply: Server.Reply, upgrade: function(Server.Upgraded)): boolean
  local where = head.method .. " " .. head.target
  local why = ""
  if head.version ~= "HTTP/1.1" then
    why = "an HTTP/1.0 request cannot be upgraded"
  elseif head.method == "HEAD" then
    why = "a HEAD cannot be upgraded"
  elseif head.chunked or head.length ~= 0 then
    why = "a request with a body cannot be upgraded"
  end
  if why ~= "" then
    report(s, "http: " .. where .. ": " .. why)
    answer(s, conn, head, 500, "")
    linger(conn)
    return false
  end
  if s.stopping then
    answer(s, conn, head, 503, "the server is stopping")
    return false
  end
  if s.upgrades >= s.max_upgrades then
    answer(s, conn, head, 503, "too many upgraded connections")
    return false
  end
  -- Known to a stop from before the 101 is written, which may wait.
  local handed: Server.Upgraded = {
    conn = conn, buffered = input.buf:sub(input.at), request = request, on_stop = nil, stopped = false,
  }
  input.buf, input.at = "", 1
  s.upgraded[conn] = handed
  s.upgrades = s.upgrades + 1
  local _forget <close> = Defer.new(function()
    s.upgraded[conn] = nil
    s.upgrades = s.upgrades - 1
  end)
  conn:set_timeout(s.timeout_ns)
  local sent = wire.send(conn, {
    status = 101, headers = reply.headers, method = head.method, version = head.version,
    date = now_date(), upgrade = true,
  })
  if sent.write_failure ~= "" then return false end
  local ok, raised = xpcall(upgrade, traced, handed)
  if not ok then report(s, "http: " .. where .. ": the upgrade raised: " .. tostring(raised)) end
  return false
end

--- A handler's reply as the server sends it: checked, and compressed
--- where [`Server.ServeSpec.compress`] asks; and the body the handler
--- gave, which `until_gone` closes once the client goes.
local record Settled
  reply: Server.Reply
  --- `reply` as [`wire.send`] takes it.
  out: wire.Reply
  handed?: string | Stream.Reader
end

--- What the server sends for `reply`, what a handler returned for the
--- request `where` names, of `method` with the Accept-Encoding
--- `accepts`; nil where it cannot be sent: why is reported, and the
--- reply's Reader closed, and the server answers 500 in its place.
local function settled(s: Serving, where: string, reply: Server.Reply?, method: string, accepts: string?): Settled?
  -- A handler is a Reply only by its declaration: it may return nothing.
  local out: wire.Reply?
  local trouble: Failure?
  if reply == nil then
    local _, none = reply_trouble(reply)
    trouble = none
  else
    out, trouble = checked_reply(reply, method)
  end
  if out == nil or reply == nil then
    drop_body(reply)
    report(s, "http: " .. where .. ": " .. tostring(trouble))
    return nil
  end
  local given: Server.Reply = reply
  -- The handler's own Reader, which the server closes once the client
  -- goes (`until_gone`): not the encoder compression wraps it in, whose
  -- read is the one waiting.
  local handed = reply.body
  if s.compress_from ~= nil and reply.upgrade == nil then
    local compressing, result = xpcall(compressed, traced, s, accepts, given)
    if not compressing then
      -- The encoder raised: the handler's Reader is still the server's to close.
      drop_body(given)
      report(s, "http: " .. where .. ": compressing the reply: " .. tostring(result))
      return nil
    end
    if result ~= given then
      given = result
      out = { status = given.status, headers = given.headers, body = given.body, length = given.length, method = method,
        close = nil, version = nil, date = "", fields = nil, given = nil }
    end
  end
  return { reply = given, out = out, handed = handed }
end

--- [`Server.Request.peer_user`] of a request `conn` brought from `peer`.
local function unix_user(conn: Net.Conn, peer: Net.Address?): integer?
  if peer == nil or peer.kind ~= "unix" then return nil end
  local uid, _ = conn:peer_user()
  return uid
end

--- What each request of a connection shares: its closures are made once
--- for the connection, not for each request.
local record Link
  conn: Net.Conn
  --- The connection read under the deadlines, which `input` reads.
  timed: Timed
  input: wire.Input
  --- The client's address; nil where the connection has none.
  peer?: Net.Address
  --- Every request's [`Server.Request.gone`] and [`Server.Request.wait_gone`].
  gone: function(): boolean
  wait_gone: function(timeout_ns?: integer): boolean
  --- The connection's `write_span`, as [`wire.send`] takes it.
  span: function(data: string, from: integer, last: integer): (true) | (nil, Failure)
end

--- Writes `reply` to the connection, dated now: called protected, as its
--- Reader's `read`, and the date's, may raise.
local function send_reply(link: Link, reply: wire.Reply): wire.Sent
  reply.date = now_date()
  return wire.send(link.conn, reply, link.span)
end

--- What the server answers in the handler's place where the request's
--- body stands at `state` for `failure`; nil where its connection or
--- stream is gone, and nothing is sent.
local function body_refusal(state: wire.BodyState, failure: Failure): wire.Refusal?
  if failure.kind == "timeout" then
    return { status = 408, why = "the body came slower than body_ns or timeout_ns" }
  end
  if state == "failed" then return nil end
  return { status = if state == "over" then 413 else 400 end, why = (tostring(failure):gsub("^http: ", "")) }
end

--- Sends `reply`, which the handler or [`Server.ServeSpec.refuse`] made for a request whose body is refused, saying that
--- the connection closes: false where it cannot be sent, which is reported.
local function closing_reply(s: Serving, link: Link, head: wire.Head, where: string, reply: Server.Reply?): boolean
  local done = settled(s, where, reply, head.method, head.headers["accept-encoding"])
  if done == nil then return false end
  local out = done.out
  -- Closed where the send is killed or raises, as well as where it ends: a second close does nothing.
  local _dropping <close> = Defer.new(function() drop_body(done.reply) end)
  if done.reply.upgrade ~= nil or done.reply.until_gone == true then
    report(s, "http: " .. where .. ": a request whose body is refused gets no upgrade, and no reply that lasts until the client goes")
    return false
  end
  out.close, out.version = true, head.version
  link.conn:set_timeout(s.timeout_ns)
  local sending, sent = xpcall(send_reply, traced, link, out)
  if not sending then
    report(s, "http: " .. where .. ": the reply's body: " .. tostring(sent))
  elseif sent.body_failure ~= "" then
    report(s, "http: " .. where .. ": the reply's body: " .. sent.body_failure)
  end
  return true
end

--- Holds `head`'s body to the limit [`Server.ServeSpec.body_limit`]
--- gives `request`, its body not yet given it: true where the request
--- may go on; false where it is answered (by [`Server.ServeSpec.refuse`]
--- or a 413, or with 500 for a limit it could not take) and the
--- connection closes.
local function limited(s: Serving, link: Link, head: wire.Head, request: Server.Request): boolean
  local conn = link.conn
  local bytes = chosen_limit(s, request)
  if bytes == nil then
    answer(s, conn, head, 500, "")
    linger(conn)
    return false
  end
  local refused = head.parser:limit_body(bytes)
  if refused == nil then return true end
  local refuse = s.spec.refuse
  if refuse == nil then
    answer(s, conn, head, refused.code, refused.reason)
  else
    local where = head.method .. " " .. head.target
    local why = Failure.coded("http: " .. refused.reason, refused.code)
    request.body_refused = why
    local unread: Unread = { skip = nil, why = why }
    request.body = unread
    local ok, reply = xpcall(refuse, traced, request)
    if not ok then report(s, "http: " .. where .. ": " .. tostring(reply)) end
    if not (ok and closing_reply(s, link, head, where, reply)) then
      answer(s, conn, head, 500, "")
    end
  end
  linger(conn)
  return false
end

--- Whether `reply`, what a handler returned, is itself the refusal of `status`.
local function refuses(reply: Server.Reply?, status: integer): boolean
  return type(reply) == "table" and reply.status == status
end

--- Serves the request `head` read from the connection's input: calls the
--- handler and writes its reply, or the server's own. True where the
--- connection stays open for the next request.
local function exchange(s: Serving, link: Link, head: wire.Head): boolean
  local conn, input, timed = link.conn, link.input, link.timed
  -- Whether `100 Continue` went, and whether the final head has: an
  -- interim reply after it would be read as the final reply's body.
  local continued, replied = false, false
  -- Both nil for a request with no body, as most are: nothing reads one,
  -- and a client expects no `100 Continue` it would act on.
  local go_on: function()? = nil
  local begun: function()? = nil
  if head.length ~= 0 then
    local function continue_once()
      if head.continue and not continued and not replied then
        continued = true
        conn:set_timeout(s.timeout_ns)
        local _, _ = conn:write("HTTP/1.1 100 Continue\r\n\r\n")
      end
    end
    go_on = continue_once
    -- The body's deadline starts at the handler's first read, so the
    -- handler's own time before it is the client's no more.
    begun = function()
      timed.deadline = Clock.monotonic_ns() + s.body_ns
      continue_once()
    end
  end
  local body = wire.body(input, head, begun)
  local limits_body = s.head_limits ~= s.limits and body.state == "open"
  local first_body: Stream.Reader = body
  if limits_body then
    first_body = unlimited()
  end
  local request: Server.Request = {
    method = head.method, target = head.target, path = head.path, query = head.query,
    version = head.version, headers = head.headers, body = first_body, body_refused = nil, length = head.length, peer = link.peer,
    listener = conn.listener, whois = conn.whois, peer_user = unix_user(conn, link.peer), tls = conn:tls(), gone = link.gone, wait_gone = link.wait_gone,
  }
  if limits_body then
    if not limited(s, link, head, request) then return false end
    request.body = body
  end
  local ok, reply = xpcall(s.spec.handle, traced, request)
  local where = head.method .. " " .. head.target
  -- A body that failed sets the status, whatever the handler made of
  -- it: its raise, or its reply, followed from the failed read. A reply
  -- of that status is the handler's own words for it.
  local failure = body.failure
  if failure ~= nil then
    local refusal = body_refusal(body.state, failure)
    if refusal == nil then
      if ok then drop_body(reply) end
      return false
    end
    replied = true
    local said = false
    if ok then
      if refuses(reply, refusal.status) then
        said = closing_reply(s, link, head, where, reply)
      else
        drop_body(reply)
      end
    end
    if not said then answer(s, conn, head, refusal.status, refusal.why) end
    linger(conn)
    return false
  end
  if not ok then
    report(s, "http: " .. where .. ": " .. tostring(reply))
    answer(s, conn, head, 500, "")
    if body.state == "open" then linger(conn) end
    return false
  end
  local done = settled(s, where, reply, head.method, head.headers["accept-encoding"])
  if done == nil then
    answer(s, conn, head, 500, "")
    if body.state == "open" then linger(conn) end
    return false
  end
  local given = done.reply
  local upgrade = given.upgrade
  if upgrade ~= nil then return upgraded(s, conn, input, head, request, given, upgrade) end
  local handed = done.handed
  local close = given.close == true or head.close or s.stopping
  local ended = false
  -- A task killed while it sends (a slow client when the server stops
  -- past its grace) runs only its `<close>` locals: the Reader body is
  -- closed there, so what its close releases (an upload's files) goes.
  local dropping = NOTHING_TO_DROP
  if given.body ~= nil and not given.body is string then
    dropping = Defer.new(function()
      if not ended then drop_body(given) end
    end)
  end
  local _dropping <close> = dropping
  -- A client still waiting for `100 Continue` sends its body only once
  -- told to, or not at all. A Reader reply may read the request's body
  -- as it goes, so the client is told now; after another, what follows
  -- on the connection is unknown, and it closes.
  if head.continue and not continued and body.state == "open" then
    local given_body = given.body
    local sends_body = head.method ~= "HEAD" and given.status ~= 204 and given.status ~= 304
    if given_body ~= nil and not given_body is string and sends_body and not close and go_on ~= nil then
      go_on()
    else
      close = true
    end
  end
  -- Full, a client waiting, and none idle: this reply says it closes,
  -- and the connection makes room once the client has read it. After
  -- `100 Continue` is decided, so a Reader reply still gets its body.
  local making_room = s.wanted and not close
  if making_room then
    s.wanted = false
    close = true
  end
  replied = true
  conn:set_timeout(s.timeout_ns)
  -- While a stream that lasts as long as its client is sent, a task waits
  -- for the client to go and closes the Reader then, which ends a read
  -- that waits for events.
  local watcher: Poll.Task? = nil
  local left = false
  local sends_body = head.method ~= "HEAD" and given.status >= 200 and given.status ~= 204 and given.status ~= 304
  if given.until_gone == true and handed ~= nil and not handed is string and sends_body and Poll.in_task() then
    local reader: Stream.Reader = handed
    watcher = Poll.spawn(function()
      local gone, _ = conn:wait_gone()
      -- A watcher first run after the reply ended (one sent without a
      -- wait) leaves the Reader alone.
      if not gone or ended then return end
      left = true
      local closing, raised = pcall(function() local _, _ = reader:close() end)
      if not closing then
        report(s, "http: " .. where .. ": closing the reply's body: " .. tostring(raised))
      end
    end)
  end
  local out = done.out
  out.close, out.version = close, head.version
  local sending, sent = xpcall(send_reply, traced, link, out)
  ended = true
  -- A watcher that is closing the Reader runs on to its end: its close
  -- (an SSE stream's on_close) may wait.
  if watcher ~= nil and not left then watcher:cancel() end
  if left then
    drop_body(given)
    return false
  end
  if not sending then
    -- A Reader body that raised: the reply is cut short.
    drop_body(given)
    report(s, "http: " .. where .. ": the reply's body: " .. tostring(sent))
    return false
  end
  -- Once it did not raise, `sent` is what the send returned.
  local result = sent
  if result == nil then return false end -- checked: compare_disjoint
  local failed = body.state ~= "open" and body.state ~= "done"
  if result.body_failure ~= "" and not failed then
    report(s, "http: " .. where .. ": the reply's body: " .. result.body_failure)
  end
  if result.close then
    -- A client making room may have sent its next request already:
    -- closed unread, it would reset what was sent before it.
    if result.write_failure == "" and (body.state == "open" or making_room) then linger(conn) end
    return false
  end
  -- A reply Reader that read the request's body may have ended cleanly
  -- where the body failed: what follows it on the connection is no
  -- request to read.
  if failed then
    if body.state ~= "failed" then linger(conn) end
    return false
  end
  -- What of the body the handler left is dropped, so the next request
  -- starts where this one ends.
  if body.state == "open" then
    -- A window of its own: the handler's time, and its reads', are spent.
    timed.deadline = Clock.monotonic_ns() + s.body_ns
  end
  if body.state == "open" and not body:drain() then
    linger(conn)
    return false
  end
  return true
end

--- [`body_refusal`] of an HTTP/2 request's `body`, as a reply.
local function h2_refused(body: h2_server.Body): h2_server.Reply?
  local h2 = require("cosmic.http.h2_server")
  local failure = body.failure
  local refusal = if failure ~= nil then body_refusal(body.state, failure) else nil end
  if refusal == nil then return nil end
  return h2.own(refusal.status, refusal.why)
end

--- `reply`, what a handler returned for the HTTP/2 request `head`, as its stream sends it; nil where it cannot be sent,
--- which is reported.
local function h2_settled(s: Serving, head: h2_server.Head, reply: Server.Reply?): h2_server.Reply?
  local where = head.method .. " " .. head.target
  local done = settled(s, where, reply, head.method, head.headers["accept-encoding"])
  if done == nil then return nil end
  local given = done.reply
  if given.upgrade ~= nil then
    -- HTTP/2 has no Upgrade (RFC 9113 section 8.6), and the server
    -- offers no extended CONNECT (RFC 8441) for a WebSocket.
    report(s, "http: " .. where .. ": an HTTP/2 request cannot be upgraded")
    return nil
  end
  local handed = done.handed
  local watched: Stream.Reader? = nil
  if given.until_gone == true and handed ~= nil and not handed is string then watched = handed end
  return { status = given.status, headers = given.headers, body = given.body, length = given.length,
    watched = watched }
end

--- The reply to the HTTP/2 request `call` on `conn`: the handler's, or
--- the server's own as an HTTP/1 request's would be; nil where the
--- stream is gone and nothing is sent.
local function h2_reply(s: Serving, conn: Net.Conn, peer: Net.Address?, call: h2_server.Call): h2_server.Reply?
  local h2 = require("cosmic.http.h2_server")
  local head = call.head
  local where = head.method .. " " .. head.target
  local request: Server.Request = {
    method = head.method, target = head.target, path = head.path, query = head.query, version = "HTTP/2",
    headers = head.headers, body = unlimited(), body_refused = nil, length = head.length, peer = peer, listener = conn.listener,
    whois = conn.whois, peer_user = unix_user(conn, peer), tls = conn:tls(), gone = call.gone,
    wait_gone = call.wait_gone,
  }
  local body = call.body
  local bytes = s.limits.body_bytes
  if s.spec.body_limit ~= nil and head.length ~= 0 then
    local chosen = chosen_limit(s, request)
    if chosen == nil then return h2.own(500, "") end
    bytes = chosen
  end
  local handle = s.spec.handle
  local taken = body:limit(bytes)
  if taken then
    request.body = body
  else
    local refuse, why = s.spec.refuse, body.failure
    if refuse == nil or why == nil then return h2_refused(body) end
    handle = refuse
    request.body_refused = why
    local unread: Unread = { skip = nil, why = why }
    request.body = unread
  end
  local ok, reply = xpcall(handle, traced, request)
  if taken and body.failure ~= nil then
    local refusal = h2_refused(body)
    if refusal ~= nil and ok and refuses(reply, refusal.status) then
      return h2_settled(s, head, reply) or refusal
    end
    if ok then drop_body(reply) end
    return refusal
  end
  if not ok then
    report(s, "http: " .. where .. ": " .. tostring(reply))
    return h2.own(500, "")
  end
  return h2_settled(s, head, reply) or h2.own(500, "")
end

--- Serves HTTP/2 on `conn`, `first` the bytes of it read already.
local function serve_h2(s: Serving, conn: Net.Conn, first: string, peer: Net.Address?)
  local h2 = require("cosmic.http.h2_server")
  conn:set_timeout(s.timeout_ns)
  h2.serve(conn, conn, first, {
    handle = function(call: h2_server.Call): h2_server.Reply?
      return h2_reply(s, conn, peer, call)
    end,
    report = function(trouble: string) report(s, trouble) end,
    date = now_date,
    idle = function(idle: boolean)
      if idle then
        s.idle[conn] = Clock.monotonic_ns()
        -- Room was wanted while every connection was busy.
        local stop = s.stops[conn]
        if s.wanted and stop ~= nil then
          s.wanted = false
          stop()
        end
      else
        s.idle[conn] = nil
      end
    end,
    started = function(stop: function())
      s.stops[conn] = stop
      if s.stopping then stop() end
    end,
    max_streams = s.max_streams, head_bytes = s.limits.head_bytes, max_headers = s.limits.max_headers,
    line_bytes = s.limits.line_bytes, timeout_ns = s.timeout_ns, idle_ns = s.idle_ns, body_ns = s.body_ns,
  })
  s.stops[conn] = nil
  s.idle[conn] = nil
end

--- Closes the connection idle longest, or where none is idle, the next
--- that can: the server is full, and a client waits.
local function make_room(s: Serving)
  -- The one idle longest is the least likely to be sending a request.
  local oldest: Net.Conn? = nil
  local oldest_since = math.maxinteger
  local now = Clock.monotonic_ns()
  local settles = math.maxinteger
  for conn, since in pairs(s.idle) do
    if s.fresh[conn] == true and since + wire.FRESH_NS > now then
      settles = math.min(settles, since + wire.FRESH_NS)
    elseif since < oldest_since then
      oldest, oldest_since = conn, since
    end
  end
  if oldest == nil then
    s.wanted = true
    if settles < math.maxinteger then
      if s.later ~= nil then return end
      s.later = Poll.spawn(function()
        local _, _ = Clock.sleep(settles - now)
        s.later = nil
        if s.wanted and not s.stopping then
          s.wanted = false
          make_room(s)
        end
      end)
      return
    end
    -- An HTTP/2 connection busy with requests makes room once they
    -- end: it is told GOAWAY now.
    for _, stop in pairs(s.stops) do
      stop()
      break
    end
    return
  end
  s.idle[oldest] = nil
  local stop = s.stops[oldest]
  if stop ~= nil then
    stop()
  else
    local _, _ = oldest:close()
  end
end

--- Whether `input` begins with HTTP/2's preface: true once it holds
--- all of it, false once it holds a byte that differs, nil where the
--- connection ended or failed first. Reads until it can say.
local function prior_knowledge(input: wire.Input): boolean?
  local preface = wire.H2_PREFACE
  while true do
    local held = input.buf:sub(input.at)
    local n = math.min(#held, #preface)
    if held:sub(1, n) ~= preface:sub(1, n) then return false end
    if n == #preface then return true end
    local chunk, _ = input.source:read()
    if chunk == nil or chunk == false then return nil end
    input.buf, input.at = held .. chunk, 1
  end
end

--- Serves `conn`, one request after another, until it closes, fails,
--- or idles past `idle_ns`.
local function serve_conn(s: Serving, conn: Net.Conn)
  -- A client waiting for room has it now.
  s.wanted = false
  local timed: Timed = { conn = conn, each = s.timeout_ns, deadline = nil, skip = nil }
  local input = wire.input(timed)
  -- Nil where the connection has none (its peer reset it); the request then has no peer.
  local peer, _ = conn:peer()
  -- A client that chose HTTP/2 by ALPN speaks it from its first byte.
  if s.spec.tls ~= nil then
    conn:set_timeout(s.idle_ns)
    -- Idle while it shakes hands: first to make room, closed on stopping.
    s.idle[conn], s.fresh[conn] = Clock.monotonic_ns(), true
    local shaken, _ = conn:handshake()
    s.idle[conn], s.fresh[conn] = nil, nil
    if not shaken then return end
    local info = conn:tls()
    if info ~= nil and info.alpn == "h2" then
      serve_h2(s, conn, "", peer)
      return
    end
  end
  local link: Link = {
    conn = conn, timed = timed, input = input, peer = peer,
    gone = function(): boolean return conn:gone() end,
    wait_gone = function(timeout_ns?: integer): boolean
      local gone, _ = conn:wait_gone(timeout_ns)
      return gone == true
    end,
    span = function(data: string, from: integer, last: integer): (true) | (nil, Failure)
      return conn:write_span(data, from, last)
    end,
  }
  local first = true
  while true do
    if not wire.buffered(input) then
      if s.stopping then return end
      -- Room wanted after this connection's reply was framed: it has
      -- nothing in flight now, and makes room. One that has only shaken
      -- hands has its time to ask first.
      if s.wanted and not first then
        s.wanted = false
        linger(conn)
        return
      end
      local since = Clock.monotonic_ns()
      s.idle[conn] = since
      if first then s.fresh[conn] = true end
      timed.deadline = since + s.idle_ns
      local ok, _ = wire.fill(input)
      s.idle[conn], s.fresh[conn] = nil, nil
      if ok ~= true then return end
    end
    -- In the clear, a client that knows the server speaks HTTP/2 sends
    -- its preface first (RFC 9113 3.3).
    if first then
      first = false
      if conn:tls() == nil then
        local h2c = prior_knowledge(input)
        if h2c == nil then return end
        if h2c then
          serve_h2(s, conn, input.buf:sub(input.at), peer)
          return
        end
      end
    end
    timed.deadline = Clock.monotonic_ns() + s.head_ns
    local head, refusal = wire.read_head(input, s.head_limits)
    timed.deadline = nil
    if head == nil then
      if refusal.status == 408 then
        answer(s, conn, nil, 408, "the head took longer than head_ns")
      elseif refusal.status ~= 0 then
        answer(s, conn, nil, refusal.status, refusal.why)
        linger(conn)
      end
      return
    end
    local kept = exchange(s, link, head)
    timed.deadline = nil
    if not kept then return end
  end
end

--- Serves `spec`, checked, with `ends` in place of its own fields of those
--- names, as [`Server.serve`] says.
local function serve_with(spec: Server.ServeSpec, ends: Ends): (true) | (nil, Failure)
  local listeners = ends.listeners or {}
  local limits = spec.limits or {}
  local compress = spec.compress
  local compress_from: integer? = nil
  if compress is boolean then
    if compress then compress_from = 1024 end
  elseif compress ~= nil then
    compress_from = compress.min_bytes or 1024
  end
  local held: wire.Limits = { head_bytes = limits.head_bytes or (64 * KIB), body_bytes = limits.body_bytes or (1024 * KIB),
    line_bytes = limits.line_bytes or (8 * KIB), max_headers = limits.max_headers or 100 }
  local s: Serving = {
    spec = spec,
    ends = ends,
    limits = held,
    head_limits = if spec.body_limit == nil and spec.refuse == nil then held else {
      head_bytes = held.head_bytes, body_bytes = math.maxinteger, line_bytes = held.line_bytes,
      max_headers = held.max_headers,
    } end,
    timeout_ns = spec.timeout_ns or Clock.seconds(30),
    idle_ns = spec.idle_ns or Clock.seconds(5),
    head_ns = spec.head_ns or Clock.seconds(30),
    body_ns = spec.body_ns or Clock.seconds(30),
    stopping = false,
    compress_from = compress_from,
    encoding = 0,
    idle = {},
    fresh = {},
    later = nil,
    upgraded = {},
    upgrades = 0,
    max_upgrades = limits.upgrades or math.max((limits.connections or 256) // 2, 1),
    wanted = false,
    stops = {},
    max_streams = limits.streams or 100,
  }
  -- What a request makes is garbage once it is answered, beside a program
  -- that stays: the collector's generational mode frees the one without
  -- walking the other. The program's own mode comes back as the server ends.
  local mode = collectgarbage("generational")
  local _collector <close> = Defer.new(function()
    if mode == "incremental" then
      collectgarbage("incremental")
    else
      collectgarbage("generational")
    end
  end)
  local served, why = Net.serve{
    listeners = listeners,
    listening = spec.listening,
    listen = spec.listen,
    serve = function(conn: Net.Conn) serve_conn(s, conn) end,
    limits = { connections = limits.connections or 256 },
    tls = spec.tls,
    clear = spec.clear,
    timeout_ns = s.timeout_ns,
    grace_ns = spec.grace_ns,
    on_start = spec.on_start,
    on_end = spec.on_end,
    on_ready = ends.on_ready,
    on_listen = spec.on_listen,
    on_stop = function(server: Net.Server)
      s.stopping = true
      local later = s.later
      if later ~= nil then later:cancel() end
      -- An HTTP/2 connection says GOAWAY, and ends once its streams do.
      local stops: mut {function()} = {}
      for _, stop in pairs(s.stops) do
        stops[#stops + 1] = stop
      end
      for _, stop in ipairs(stops) do
        stop()
      end
      local idle: mut {Net.Conn} = {}
      for conn in pairs(s.idle) do
        if s.stops[conn] == nil then idle[#idle + 1] = conn end
      end
      for _, conn in ipairs(idle) do
        local _, _ = conn:close()
      end
      -- Each upgraded connection's protocol tells its peer it goes, in a
      -- task of its own, so that one that waits holds back no other.
      for _, handed in pairs(s.upgraded) do
        handed.stopped = true
        local going = handed.on_stop
        if going ~= nil then
          Poll.spawn(function()
            local ok, raised = xpcall(going, traced)
            if not ok then
              report(s, "http: an upgraded connection's on_stop raised: " .. tostring(raised))
            end
          end)
        end
      end
      local on_stop = spec.on_stop
      if on_stop ~= nil then on_stop(server) end
    end,
    -- Full, with a client waiting: a connection idle between requests
    -- makes room for it. A client reopens one closed while idle, and
    -- sends again a request it had just sent there (RFC 9112 9.3.1).
    on_full = function() make_room(s) end,
    on_error = ends.on_error,
  }
  if not served then return nil, why end
  return true
end

--- Serves HTTP/1.1 at each of `spec.listeners`, calling `spec.handle`
--- for each request, until the server stops: [`Net.serve`], whose
--- connections, signals and stopping it shares, speaking HTTP. It
--- returns when [`Net.serve`] does: true, or nil and its
--- [`Failure`]. It raises for a spec of the wrong shape, naming
--- the field, and when called in a task of a [`Poll.run`]. What
--- `spec.on_ready` or `spec.on_error` raises, it raises, as [`Net.serve`]
--- does.
---
---     assert(Server.serve{
---       listeners = { Net.tcp("127.0.0.1", 8080) },
---       handle = function(req: Server.Request): Server.Reply
---         if req.method ~= "GET" then return { status = 405 } end
---         return { status = 200, headers = { ["Content-Type"] = "text/plain" },
---           body = "hello\n" }
---       end,
---     })
---
--- A connection serves one request after another (keep-alive), and
--- handles requests pipelined on it in order; it closes after a reply
--- to HTTP/1.0, to `Connection: close`, with [`Reply.close`], and once the server is
--- stopping; a 4xx or 5xx reply keeps it open (a handler wanting it
--- closed says `close`), unless the request's body was left unread and
--- could not be dropped (past `limits.body_bytes`, malformed, or slower
--- than `body_ns`), or the server replied for the handler: its own
--- 4xx and 5xx close the connection. It closes once idle
--- for `idle_ns` too, and at once when the server stops: a request in
--- flight then finishes, its reply carrying `Connection: close`. At
--- `limits.connections`, with a client waiting, the connection idle
--- longest closes at once to make room for it, but one that has sent
--- nothing yet has 250 ms to, from its handshake where it has one; where none is idle, the
--- next reply sent says `Connection: close`.
---
--- The server refuses for the handler what HTTP/1.1 (RFC 9112) says to:
--- a malformed request line or header, no Host or more than one in
--- HTTP/1.1, a Host or an absolute-form target that is no host and
--- port, a request holding both Content-Length and Transfer-Encoding, an
--- empty transfer coding, or a transfer coding other than a last chunked
--- (400, or 501 for a coding it does not decode); a version but 1.0 or
--- 1.1 (505); a head past `limits.head_bytes`, a line past
--- `limits.line_bytes` or more than `limits.max_headers` headers (431); a head slower than
--- `head_ns` (408), or a body slower than `body_ns` or one of its reads
--- slower than `timeout_ns` (408; over HTTP/2 a read waits for a whole
--- frame, of at most 64 KiB); a body past `limits.body_bytes`, or its route's [`body_limit`] (413, at once where the Content-Length
--- says so, before a client waiting with `Expect: 100-continue` sends
--- it, and in the words of [`Server.ServeSpec.refuse`] where one is given); any other expectation (417). A client sending that expectation
--- is sent `100 Continue` when the handler first reads the body.
---
--- A 500 goes out for a handler that raises, or returns what [`Reply`]
--- refuses, and what it raised, with its stack, or why its reply
--- was refused, goes to [`Server.ServeSpec.on_error`]. A HEAD's reply is the
--- GET's head, its framing headers with it, and no body: a handler
--- handles HEAD as it would GET, and a Reader body is closed unread; or
--- it gives the size alone, as a `Content-Length` header and no body (see
--- [`Server.Request.method`]).
---
--- With `compress`, a reply is compressed for the request's
--- `Accept-Encoding`, as [`Server.encoding`] chooses: zstd, or gzip,
--- by the client's weights, or identity. The server then sets
--- `Content-Encoding`, drops the `Content-Length` (a whole body gets
--- the compressed size, a Reader goes chunked), makes a strong `ETag`
--- weak, and adds `Accept-Encoding` to `Vary`, merged into the one the
--- handler wrote; a body that compressed no smaller is sent as it was,
--- and so is a Reader past the 32 that are compressed at once, HEAD or
--- GET, even where the client refused identity. One counts until it
--- ends: a Reader that waits for events is best `no-transform`.
--- A reply is left alone, and gets no `Vary`, where it has a
--- `Content-Encoding`, a `Content-Range` or the status 206 (so a range
--- from [`Server.range`] is of the bytes the handler gave), no body, a
--- `Cache-Control: no-transform`, a body below `min_bytes` (1024) of
--- known size, or a `Content-Type` that is not text, JSON, XML,
--- JavaScript, SVG or WebAssembly (and not `text/event-stream`, whose
--- events must not wait on a compressor). A HEAD whose reply has a
--- body gets the head its GET gets; one that gives the size alone is
--- sent as given. A client that refuses identity and everything the
--- server writes gets 406, where the reply would have been
--- compressed. A reply that mixes a secret with input the client
--- chose can leak the secret through its compressed length (BREACH):
--- see [`Server.ServeSpec.compress`], and mark such a reply
--- `Cache-Control: no-transform`. A 304 carries the `Vary` and weak
--- `ETag` the 200 it stands for would, where a coding would be chosen.
---
--- HTTP/2 (RFC 9113) is served to a client that chooses `h2` by ALPN
--- over [`Server.ServeSpec.tls`], and in the clear to one that sends HTTP/2's
--- preface first (prior knowledge; the `Upgrade: h2c` of HTTP/1.1 is
--- not taken). Its handler, its [`Request`] (`version` "HTTP/2", `host`
--- the `:authority`) and its [`Reply`] are HTTP/1.1's, and so are the
--- limits, timeouts, [`body_limit`], compression and replies the server
--- makes for the handler; `close` does nothing, and the fields only
--- HTTP/1.1 has (Keep-Alive, Upgrade, Proxy-Connection) are left out of
--- a reply. Each request runs in a task of its own, up to
--- `limits.streams` at once on a connection; a malformed request is
--- reset (PROTOCOL_ERROR) rather than answered. A connection with no
--- request in flight closes after `idle_ns`, and one sending frames that
--- do no work faster than the server allows ends (ENHANCE_YOUR_CALM).
--- Where the replies of a connection wait for the client's window for
--- `timeout_ns`, their waits added and the time none waited taken off,
--- before it has taken 64 KiB more of them, those that waited for most of
--- it are reset (CANCEL), and the connection ends once the other requests
--- in flight do.
--- A body that is a string is held until the client has taken it, one for
--- each of `limits.streams`: give a large one as a Reader. `head_ns` bounds
--- no head here: a client that sends part of one is closed by `idle_ns`,
--- once no request is in flight.
--- Stopping sends GOAWAY: requests in flight finish, and no new one starts.
---
--- While it serves, Lua's collector runs in its generational mode
--- (`collectgarbage`), and goes back to the mode it had as it ends.
---
--- Every handler runs in the task of its connection (over HTTP/2, of its
--- stream), and the server
--- serves the next only while one waits on the run: a read of
--- `req.body`, a [`cosmic.net`] wait, [`Http.get`] to another server,
--- [`Clock.sleep`]. A handler that blocks the thread -- a
--- [`cosmic.sqlite`] query, a long computation -- stalls every
--- connection until it returns.
function Server.serve(spec: Server.ServeSpec): (true) | (nil, Failure)
  checked_spec(spec, false)
  return serve_with(spec, { listeners = spec.listeners, on_ready = spec.on_ready, on_error = spec.on_error })
end

--- Serves `spec` on the loopback, at a port the kernel chooses, while `fn` runs with the address it listens on, and
--- stops when `fn` returns: for a test, or a program that answers requests of its own making. `spec`'s `listeners`,
--- [`on_ready`] and `on_error` are this call's own: a `spec` that gives one raises,
--- as does a call in a task of a [`Poll.run`]. What `fn` raises ends the
--- server at once, as a raise in [`on_ready`] does, and is raised again; a string raised has what had gone to
--- `on_error` added, which is often its cause.
---
---     local said = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
---       return { status = 200, body = "hi" }
---     end }, function(address: Net.Address)
---       local got = assert(Http.get("http://127.0.0.1:" .. tostring(address.port) .. "/",
---         { timeout_ns = Clock.seconds(5) }))
---       assert(got.body == "hi")
---     end))
---     assert(#said == 0)
---
--- `spec` is the server, as [`Server.serve`] takes it but for those three fields. Returns what the server passed to
--- `on_error`, in order; nil and a failure where it could not serve.
function Server.serving(spec: Server.ServeSpec, fn: function(address: Net.Address)): ({string}) | (nil, Failure)
  checked_spec(spec, true)
  local troubles: mut {string} = {}
  local served, trouble = serve_with(spec, {
    listeners = { Net.tcp("127.0.0.1", 0) },
    on_error = function(trouble: string) troubles[#troubles + 1] = trouble end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local address = assert(addresses[1], "the server listens")
      local ok, why: boolean, any = pcall(fn, address)
      if ok then
        server:stop()
      elseif why is string and #troubles > 0 then
        error(why .. "\nthe server's errors:\n" .. table.concat(troubles, "\n"), 0)
      else
        error(why, 0)
      end
    end,
  })
  if served == nil then return nil, trouble end
  return troubles
end

-- What a handler reads of a request's Range and If-None-Match, as RFC
-- 9110 sections 13 and 14 say.

--- Decimal `digits` without the zeros that lead them, but the last.
local function significant(digits: string): string
  local from = 1
  while from < #digits and digits:byte(from) == 48 do from = from + 1 end
  return digits:sub(from)
end

--- Whether the count in [`significant`] digits `a` is less than `b`'s.
local function fewer(a: string, b: string): boolean
  if #a ~= #b then return #a < #b end
  return a < b
end

local MOST <const> = tostring(math.maxinteger)

--- The count in [`significant`] `digits`, or math.maxinteger where it
--- is more: no size is, so a count compared with a size or clamped to
--- one comes out the same either way.
local function count(digits: string): integer
  if fewer(MOST, digits) then return math.maxinteger end
  return assert(Number.integer(digits))
end

--- Reads the Range `header` of a GET (nil where it sent none) against
--- a representation of `size` bytes, as RFC 9110 section 14 says. A
--- handler of [`Server.serve`] returns the reply it calls for:
---
--- - "span": 206 with `Content-Range: bytes <first>-<last>/<size>` and
---   the `last - first + 1` bytes from `first`;
--- - "unsatisfiable": 416 with `Content-Range: bytes */<size>`;
--- - "whole": 200 with every byte, as though no Range were sent.
---
---     local r = Server.range(req.headers["range"], #data)
---     local first, last = r.first, r.last
---     if first ~= nil and last ~= nil then
---       return { status = 206, body = data:sub(first + 1, last + 1),
---         headers = { ["Content-Range"] = ("bytes %d-%d/%d"):format(first, last, #data) } }
---     end
---
--- One range is served, in each of its forms: `bytes=a-b` (`b` past
--- the end taken as the last byte), `bytes=a-` (from `a` on) and
--- `bytes=-n` (the last `n`, or every byte where there are fewer). The
--- unit is "bytes" in any case; a comma-separated list may hold empty
--- elements and spaces or tabs beside its commas, but none between
--- `=` and the range, nor within it. A server may ignore Range, and
--- this one does, returning "whole", for any other unit, a range the
--- RFC holds invalid (`b` before `a`) or that is none (a sign, a
--- space), and more than one range: it writes no
--- `multipart/byteranges`. A valid range holding none of the bytes --
--- `a` at or past `size`, or `-0` -- is "unsatisfiable". `bytes=-n`
--- of an empty representation is "whole": the RFC holds it
--- satisfiable, so no 416, yet a 206 would have no bytes to carry. A count past the largest integer is read as that integer,
--- which no size passes, so the result is what the count itself would get.
---
--- Range concerns only GET, and a server ignores it for every other
--- method; a handler that honors If-Range passes nil where its
--- validator does not match. A header past 1024 bytes is "whole". A
--- `size` below 0 raises.
function Server.range(header: string?, size: integer): Server.Range
  if size < 0 then
    error("http: Server.range's size must be from 0", 2)
  end
  local unranged: Server.Range = { kind = "whole" }
  if header == nil or #header > LIST_BYTES then return unranged end
  local value = Fields.trim(header, 1, #header)
  local equals = value:find("=", 1, true)
  if equals == nil or value:sub(1, equals - 1):lower() ~= "bytes" or ows(value:byte(equals + 1)) then
    return unranged
  end
  local spec: string? = nil
  local from = equals + 1
  while true do
    local comma = value:find(",", from, true)
    local element = Fields.trim(value, from, if comma ~= nil then comma - 1 else #value end)
    if element ~= "" then
      if spec ~= nil then return unranged end
      spec = element
    end
    if comma == nil then break end
    from = comma + 1
  end
  if spec == nil then return unranged end
  local first_digits, last_digits = spec:match("^([0-9]+)%-([0-9]*)$")
  if first_digits ~= nil and last_digits ~= nil then
    local first_count, last_count = significant(first_digits), significant(last_digits)
    if last_digits ~= "" and fewer(last_count, first_count) then return unranged end
    local first = count(first_count)
    if first >= size then return { kind = "unsatisfiable" } end
    local last = size - 1
    if last_digits ~= "" then last = math.min(count(last_count), last) end
    return { kind = "span", first = first, last = last }
  end
  local suffix = spec:match("^%-([0-9]+)$")
  if suffix == nil then return unranged end
  local n = count(significant(suffix))
  if n == 0 then return { kind = "unsatisfiable" } end
  if size == 0 then return unranged end
  return { kind = "span", first = size - math.min(n, size), last = size - 1 }
end

local record EntityTag
  last: integer
  opaque: string
end

--- Where the entity tag that starts at `at` in `text` ends, and its
--- opaque tag, quotes and all, which a weak comparison compares; nil
--- where none starts there.
local function entity_tag(text: string, at: integer): EntityTag?
  local from = at
  if text:sub(at, at + 1) == "W/" then from = at + 2 end
  local _, last = text:find('^"[!\x23-\x7e\x80-\xff]*"', from)
  if last == nil then return nil end
  return { last = last, opaque = text:sub(from, last) }
end

--- Whether the If-None-Match `header` (nil where none was sent) names
--- `etag`, the entity tag the server sends for the representation
--- (`"v1"`, or `W/"v1"` for a weak one), as RFC 9110 section 13.1.2
--- says: `*` names any, and a list names each tag in it, compared
--- weakly -- `W/"v1"` and `"v1"` name the same. Where it does, the
--- request's condition fails, and a handler returns 304 Not Modified
--- for a GET or HEAD, with the ETag and no body, and 412 for any other
--- method.
---
---     local etag = '"' .. version .. '"'
---     if Server.none_match(req.headers["if-none-match"], etag) then
---       return { status = 304, headers = { ETag = etag } }
---     end
---
--- `*` names a representation that exists, so a handler asks only of
--- one it has. A list element that is no entity tag names nothing, and
--- the rest are still read. Past a list's first 1024 bytes `etag` is
--- only searched for, so it is found in what is no list, or across two
--- tags, too. An `etag` that is no entity tag raises.
function Server.none_match(header: string?, etag: string): boolean
  local own = entity_tag(etag, 1)
  if own == nil or own.last ~= #etag then
    error(("http: Server.none_match's etag %q is no entity tag, as \"v1\" or W/\"v1\""):format(etag), 2)
  end
  if header == nil then return false end
  local value = Fields.trim(header, 1, #header)
  if value == "*" then return true end
  local at = 1
  while at <= math.min(#value, LIST_BYTES) do
    local b = value:byte(at)
    if b == 44 or ows(b) then
      at = at + 1
    else
      local found = entity_tag(value, at)
      local after = if found ~= nil then found.last + 1 else at end
      after = value:find("[^ \t]", after) or (#value + 1)
      if found ~= nil and (after > #value or value:byte(after) == 44) then
        if found.opaque == own.opaque then return true end
      else
        -- What is no entity tag runs to the next comma.
        after = value:find(",", after, true) or (#value + 1)
      end
      at = after
    end
  end
  -- What is left is not read tag by tag, but never missed: a write
  -- the request forbids must not go through.
  return value:find(own.opaque, at, true) ~= nil
end

return Server
