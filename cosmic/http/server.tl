--- An HTTP/1.1 and HTTP/2 server over [`Net.serve`]. [`Server.serve`] calls a handler with each [`Request`] (whose
--- body is a Reader) and writes the [`Reply`] it returns. [`Server.range`], [`Server.none_match`], and
--- [`Server.encoding`] parse a request's Range, If-None-Match, and Accept-Encoding headers, and
--- [`Transport.compress`] compresses replies. This module is separate from [`cosmic.http`], the client, so a program
--- that only fetches does not carry a server.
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
    --- The method, case-sensitive: "GET", "PUT". A HEAD request is passed as HEAD. Handle it as GET, and the server
    --- sends the reply's head, including its Content-Length (or `Transfer-Encoding: chunked`), with no body. Or
    --- return the size alone with no body: `{ status = 200, headers = { ["Content-Length"] = tostring(size) } }`.
    method: string
    --- The request target as sent: "/items/a%20b?full=1".
    target: string
    --- The target's path, still %-escaped (use [`Url.segments`] to decode it). For an absolute-form target, this is
    --- its path ("/" when none is given); for `OPTIONS *`, it is "*".
    path: string
    --- What follows the target's first "?", still escaped; "" when none.
    query: string
    --- "HTTP/1.1", "HTTP/1.0" or "HTTP/2".
    version: string
    --- The headers, keyed by lowercased name. Repeated headers have their values joined with ", ", except `cookie`,
    --- which uses "; " (RFC 6265 5.4). For an absolute-form target, `host` is the target's host and port, regardless
    --- of the Host header.
    headers: {string:string}
    --- The request body, read as it arrives: the Content-Length bytes, a decoded chunked body, or empty when the
    --- request has neither. Use [`Stream.read_all`] to read it whole. It holds at most `limits.body_bytes`, or the
    --- limit [`Server.ServeSpec.body_limit`] sets for its route. Reading past that limit fails, and the server sends
    --- 413 in place of the handler's reply. A malformed chunked body fails the same way and gets 400. In both cases,
    --- the failure's `code` is that status ([`Failure.coded`]). A read that times out fails with kind "timeout" and
    --- gets 408. A handler can `assert` the read, or return its own reply with that same status, which the server
    --- sends as given. Any unread body is read and dropped after the reply, or the connection is closed if that
    --- fails. Closing it only ends the handler's reads.
    mut body: Stream.Reader
    --- Why the server takes no body for this request: set for
    --- [`Server.ServeSpec.refuse`] alone, a Failure of `code` 413.
    mut body_refused?: Failure
    --- The Content-Length: the body's size, 0 for a request with no
    --- body, nil for a chunked one.
    length?: integer
    --- The numeric TCP address of the connection's far end, as the kernel reports it. If a proxy sits in between,
    --- this is the proxy's address (no header is read). Over a unix socket, this is a "unix" address whose `path` is
    --- empty for an unbound client. Nil when the connection has no peer ([`Net.Conn`]'s `peer` says when).
    peer?: Net.Address
    --- The listener that accepted the connection, as
    --- [`cosmic.http.server.ServeSpec.listeners`] names it: how a handler tells a request
    --- that came to one socket from another.
    listener?: Net.Address
    --- The peer's identity from the process that handed over the connection ([`cosmic.net.passage`]): its whois JSON,
    --- `null` if it is not a tailnet node, or nil if none was provided. [`cosmic.web.Web.tailnet`] reads it.
    whois?: string
    --- The user ID of the connecting process over a unix socket, when the kernel provides it ([`Net.Conn`]'s
    --- `peer_user`). Nil over TCP or when unavailable. Requests from a proxy carry the proxy's user ID.
    peer_user?: integer
    --- Returns whether the client has gone: closed the connection, ended what it sends, or reset it, as
    --- [`Net.Conn`]'s `gone` sees it. It reads nothing and waits for nothing, so a streaming reply (a Reader waiting
    --- for events) can check it between waits and stop when true instead of finding out at the next write. A later
    --- unread request from the client does not make it true, but a half-close or close does. Called after the reply,
    --- it reflects the connection rather than the request.
    gone: function(): boolean
    --- Waits up to `timeout_ns` nanoseconds (no limit when nil) for the client to be gone, as `gone` and
    --- [`Net.Conn`]'s [`wait_gone`] define it. Returns true once the client is gone, or false if the timeout expires,
    --- the task is cancelled, or the server closes the connection. A long-running handler can call this in a separate
    --- task ([`Poll.spawn`]) to stop early when it returns true. Event streams do not need it, because the server
    --- closes them when the client goes ([`Reply.until_gone`]). Another request sent by the client meanwhile does not
    --- end the wait.
    wait_gone: function(timeout_ns?: integer): boolean
    --- Details from the connection's TLS handshake (version, ALPN protocol, and client SNI host) when served with
    --- [`Server.ServeSpec.tls`]; nil in the clear.
    tls?: Tls.Info
  end

  --- A connection a 101 reply handed to another protocol: see
  --- [`Server.Reply.upgrade`].
  record Upgraded
    --- The connection, past the 101's head. Its timeout is the server's
    --- `timeout_ns`; the server closes it once `upgrade` returns.
    conn: Net.Conn
    --- Bytes the client sent after its request that the server already read. These are the start of the new protocol
    --- and must be read before `conn`. Often "".
    buffered: string
    --- The request that asked for the upgrade.
    request: Request
    --- Callback set by the protocol. Called once in its own task when the server begins to stop, so the protocol can
    --- notify its peer (such as a WebSocket close 1001) and let `upgrade` return within
    --- [`Server.ServeSpec.grace_ns`]. Any error it raises goes to `on_error`. If `stopped` is already true when you
    --- set it, call it yourself because shutdown has already begun.
    mut on_stop?: function()
    --- Whether the server has begun to stop.
    mut stopped: boolean
  end

  --- What a handler returns. The server writes `Date`, `Content-Length` (or `Transfer-Encoding: chunked`), and
  --- `Connection` itself. A handler may also provide `Content-Length` via `length` or a header; it must match the
  --- body's size, and the server writes it once.
  ---
  --- The server replaces the reply with a 500 and reports it to [`Server.ServeSpec.on_error`] if the handler returns
  --- anything other than a valid reply record, including:
  ---
  --- - `Date`, `Connection`, or `Transfer-Encoding` in headers
  --- - a header line [`Fields.sendable`] refuses (a non-token name or a value with a control byte)
  --- - a `Content-Length` that is not digits, exceeds 18 digits, appears twice in different cases, differs from
  ---   `length`, is set on a 204, or does not match the body's size
  --- - a body on a 204 or 304 reply
  record Reply
    --- The status, from 200 to 999: the server sends `100 Continue`
    --- itself, and no other 1xx but a 101 with `upgrade`.
    mut status: integer
    --- Response headers, mapped from name to value and written as given. A `Content-Length` header (in any case) acts
    --- like `length`: it must be digits matching a string body's length, or giving the size of a Reader body. Without
    --- a body (nil or ""), it must be 0, with two exceptions: on a HEAD reply it gives the size a GET would return
    --- (with no bytes sent), and on a 304 it gives the size of a 200's body (RFC 9110 8.6) and is passed through
    --- unchecked. A 204 reply cannot have a `Content-Length`. A list value writes one header line per element in
    --- order, which is needed for Set-Cookie since it cannot be joined with ", " (RFC 6265 3, RFC 9110 5.3). An empty
    --- list writes nothing. A list value for Content-Length is refused.
    mut headers?: {string: string | {string}}
    --- Nil for none, the bytes, or a Reader. The server reads a Reader to its end (or to `length`) as it writes, and
    --- closes it even if it is not read.
    mut body?: string | Stream.Reader
    --- The body's size in bytes, like a `Content-Length` header. If both are given, they must agree. A Reader without
    --- either is sent chunked, or until the connection closes for an HTTP/1.0 client.
    mut length?: integer
    --- Close the connection after this reply.
    mut close?: boolean
    --- Marks a Reader body as a stream that lasts as long as its client (such as an event stream). The server closes
    --- the Reader from another task as soon as the client disconnects, as the request's `gone` sees it. A half-close
    --- of the client's sending side counts as disconnecting, and the reply is cut short without reporting an error.
    ---
    --- A read waiting for an event must then return the end, so a quiet stream ends with its client rather than at
    --- its next write. Close may be called twice: from that task, and again when the reply ends. Another request sent
    --- after this one does not count as disconnecting.
    ---
    --- Do not use this for a body that must arrive whole, because a client that half-closes while still reading loses
    --- the rest. Once the closing task starts, it is detached from the connection, so a close that waits (an
    --- `on_close`) runs to completion after the server stops. A [`cosmic.web`] response sets this on the response a
    --- constructor returns (`res.until_gone = true`), as [`Sse.EventStream`] does.
    mut until_gone?: boolean
    --- Switches the connection to another protocol (RFC 9110 7.8), as [`cosmic.http.websocket`]'s `accept` does. The
    --- reply must be a 101 with an `Upgrade` header naming the protocol, no body, and no length. The server adds
    --- `Connection: Upgrade` itself.
    ---
    --- After the head is sent, `upgrade` runs in the connection's task and owns the connection until it returns. The
    --- server then closes the connection, and anything `upgrade` raises goes to `on_error`.
    ---
    --- Only an HTTP/1.1 request with no body and a method other than HEAD (such as GET) can upgrade. Any other
    --- request, or a request arriving as the server stops, gets 500 or 503 instead of 101. While open, the connection
    --- counts against `limits.connections` and `limits.upgrades`. Past `limits.upgrades`, a request gets 503.
    mut upgrade?: function(Upgraded)
  end

  --- Maximum limits for a server. A nil field uses its default.
  record Limits
    --- Maximum open connections at once (256). At the limit, the server closes the longest-idle connection to serve a
    --- new client (see [`Server.serve`]).
    connections?: integer
    --- Maximum bytes in a request head (64 KiB). A larger head gets 431. The same limit covers the head plus a
    --- chunked body's chunk extensions and trailers, which gets 413 when exceeded.
    head_bytes?: integer
    --- Maximum bytes in one head line, including CRLF (8 KiB). A longer line gets 431. The same limit applies to a
    --- chunked body's size line or trailer, which gets 413. Over HTTP/2, a repeated field counts as one line with its
    --- values joined.
    line_bytes?: integer
    --- Maximum header lines in a request head (100). More than this gets 431.
    max_headers?: integer
    --- Maximum bytes in a request body (1 MiB). A larger body gets 413. See [`Server.ServeSpec.body_limit`] for a
    --- per-route limit.
    body_bytes?: integer
    --- Maximum in-flight requests on one HTTP/2 connection (100), counting both running handlers and replies being
    --- sent. A stream reset by the client still counts until its handler returns. Past this limit, the server refuses
    --- new streams with REFUSED_STREAM so a client retries them.
    streams?: integer
    --- Maximum connections upgraded with 101 to another protocol (such as WebSockets via [`Server.Reply.upgrade`]) at
    --- once. Defaults to half of `connections`. Upgraded connections are never idle and are not closed to make room,
    --- so this reserves the remaining slots for ordinary requests.
    upgrades?: integer
  end

  --- Server settings shared by [`Server.ServeSpec`] and the `server` field of [`cosmic.web.ServeOptions`].
  interface Transport
    --- Where to listen, as [`Net.ServeSpec.listeners`].
    listeners?: {Net.Address}
    --- Already-open listeners, as in [`Net.ServeSpec.listening`], such as from a [`cosmic.netstack`] stack to serve
    --- over a tunnel. Either `listeners` or `listening` must provide at least one listener.
    listening?: {Net.Acceptor}
    --- How each of `listeners` and `clear` is listened at, as
    --- [`Net.ServeSpec.listen`]: a private socket file is
    --- `{ mode = 0x180, stale = "replace" }`.
    listen?: Net.ListenOptions
    --- Server limits. Nil uses all defaults.
    limits?: Limits
    --- Certificates for serving HTTPS (see [`Net.ServeSpec.tls`]). Nil serves plain HTTP. A client uses HTTP/2 when
    --- it selects `h2` via ALPN, which requires offering `h2` here:
    --- `Tls.certs(source, { alpn = { "h2", "http/1.1" } })`.
    tls?: Tls.Certs
    --- Addresses for plain HTTP alongside TLS `listeners` (see [`Net.ServeSpec.clear`]). Requests arriving here have
    --- no `tls`.
    clear?: {Net.Address}
    --- Maximum wait for a single body read or reply write (up to 64 KiB) after the request head arrives (30 seconds).
    --- See [`Net.ServeSpec.timeout_ns`].
    timeout_ns?: integer
    --- How long in-flight requests have to finish after the server stops (see [`Net.ServeSpec.grace_ns`]). Nil waits
    --- for all of them.
    grace_ns?: integer
    --- How long a connection waits for the first byte of its first or next request before closing (5 seconds).
    idle_ns?: integer
    --- Maximum time for a complete request head to arrive, measured from its first byte (30 seconds). Past this
    --- limit, the server sends 408 and closes the connection, so a client sending a head one byte at a time cannot
    --- hold a connection longer.
    head_ns?: integer
    --- Maximum total time for a request body to arrive (30 seconds), even if bytes arrive steadily. The timer starts
    --- at the handler's first body read, so handler work before reading does not count against the client. Draining a
    --- body the handler left unread gets its own window.
    ---
    --- Past the limit, the read fails like [`Poll.TIMEOUT`]. The server sends 408 instead of the handler's reply and
    --- closes the connection, so a client sending a body one byte at a time cannot hold a connection longer. If an
    --- unread body is not drained in time, the server closes the connection after sending the handler's reply.
    ---
    --- Requests with no body have no body timeout. Increase this value for servers that accept uploads taking longer
    --- than 30 seconds.
    body_ns?: integer
    --- Compresses replies according to the request's `Accept-Encoding` header. Set `true` for the defaults, or pass a
    --- [`Server.Compression`]. An unknown field raises. Nil leaves replies uncompressed. See [`Server.serve`].
    ---
    --- Compression and secrets: a reply that mixes a secret (such as a CSRF token or session data) with reflected
    --- client input can leak the secret through its compressed length (BREACH) to a script that guesses and measures.
    --- Leave `compress` off if your replies mix the two, or opt out per reply with `Cache-Control: no-transform`,
    --- which the server preserves and obeys.
    ---
    --- The server sends 406 only for a reply that would otherwise be compressed, when the client refuses both
    --- identity and every coding the server supports. Any other reply is sent uncompressed regardless of what the
    --- client refused.
    ---
    --- A Reader body is compressed as it is read, but the compressor buffers output until it has a full block. A slow
    --- Reader (such as a followed log or an event stream not using `text/event-stream`) reaches the client late. Give
    --- it `no-transform` or a content type that is not compressed.
    compress?: boolean | Compression
    --- As [`Net.ServeSpec.on_ready`].
    on_ready?: function(addresses: {Net.Address}, server: Net.Server)
    --- As [`Net.ServeSpec.on_listen`].
    on_listen?: function(addresses: {Net.Address}, server: Net.Server)
    --- Called once in a server task when the server begins to stop (see [`Net.ServeSpec.on_stop`]). By then, the
    --- server is marked stopping (in-flight replies get `Connection: close`) and idle connections are closed. Use
    --- this callback to end long-lived replies such as streams. Anything it raises goes to
    --- [`Server.ServeSpec.on_error`], and the server still stops.
    on_stop?: function(server: Net.Server)
  end

  --- A [`Server.Transport`] on its own: what a framework that has its own
  --- handler takes from its caller.
  record Options is Transport
  end

  --- Configuration for [`Server.serve`], extending [`Server.Transport`]. An unknown field or a field of the wrong
  --- shape raises with the field's name.
  record ServeSpec is Transport
    --- Handles one request, in the connection's task: see [`Server.serve`].
    handle: function(Request): Reply
    --- Returns the maximum body size in bytes for `req`, overriding `limits.body_bytes` (nil keeps the default). Use
    --- it to allow more on an upload route or less on a form route.
    ---
    --- Called in the connection's task after the head is read and before the body, only for requests that have a body
    --- (a Content-Length of 0 has none). It receives the same `req` the handler gets (method, path, headers, peer,
    --- and `tls`), so a request the app will refuse anyway (an unknown host, or a request in the clear) can keep the
    --- server's limit.
    ---
    --- Reading the body here fails, and the callback must not call [`wait_gone`]. A Content-Length past the limit
    --- gets 413 immediately, before a client using `Expect: 100-continue` sends the body. A chunked body gets 413
    --- once it exceeds the limit. Raising, or returning anything other than nil or an integer >= 0, sends 500 and
    --- reports to `on_error`. Do not wait in this callback, because nothing else bounds a head with a large
    --- Content-Length until it returns.
    body_limit?: function(req: Request): integer?
    --- Handles a request whose Content-Length exceeds its limit (or, over HTTP/2, whose body has already exceeded
    --- it). Runs instead of `handle` and the server's plain-text 413, so the app can format the error like its other
    --- errors. `req.body_refused` gives the reason, and reading the body fails with it. The server sends the reply
    --- regardless of status and then closes the connection (or ends only that stream over HTTP/2).
    refuse?: function(req: Request): Reply
    --- As [`Net.ServeSpec.on_start`]: called once in a task of the server's run before any listener opens. It may
    --- wait on [`cosmic.poll`]. If it returns a [`Failure`], [`Server.serve`] stops before listening and returns that
    --- failure.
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
    --- The smallest body to compress, in bytes (1024). A reply whose size is known and below this limit is sent as it
    --- is. A Reader body without a size is compressed regardless of its length.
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
    --- The span's last byte, counted from 0 and inclusive; set only for "span".
    last?: integer
  end

end

-- The server. Each connection runs in a [`Net.serve`] task, reading requests from a [`wire.Input`] so bytes of a
-- pipelined request read with the previous one stay buffered for the next.

local KIB <const> = 1024

--- How long a closing connection is read and its incoming data dropped after a reply leaves part of the request
--- unread, so the client reads the reply before the close. Closing a TCP connection with unread bytes sends a reset
--- that can reach the client first.
local LINGER_NS <const> = Clock.seconds(1)
local LINGER_BYTES <const> = 256 * KIB
--- How long a connection that sent `LINGER_BYTES` is held before closing (which may reset it). This gives a nearby
--- client that reads as it sends time to read the reply.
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

--- Returns `v` as a table, or nil if it is not one.
local function table_of(v: any): {any: any}?
  if v is {any: any} then return v end
  return nil
end

--- Raises, naming the field, if `spec` is not a valid [`Server.ServeSpec`] ([`Net.serve`] checks addresses itself).
--- Also raises inside a task, where no server can run. Pass `serving` as true for [`Server.serving`], which sets the
--- [`Ends`] fields itself.
local function checked_spec(spec: any, serving: boolean)
  if not spec is {any: any} then
    error("http: " .. (if serving then "serving" else "serve" end) .. " takes a spec table", 3)
  end
  local listening = false
  for key, value in pairs(spec) do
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
        if not acceptor is {any: any} then spec_error("listening", wanted) end
        for _, field in ipairs({ "accept", "close", "address" }) do
          if acceptor[field] == nil then spec_error("listening", wanted) end
        end
      end
      listening = #value > 0
    end
    -- Checked where the spec is walked: reading `spec.compress` apart
    -- would be another read of untrusted data.
    if key == "compress" and type(value) ~= "boolean" then
      if not value is {any: any} then spec_error("compress", "nil, a boolean or a table") end
      for field, min_bytes in pairs(value) do
        if field ~= "min_bytes" then
          error("http: spec.compress has no field " .. tostring(field), 3)
        end
        if not (min_bytes is integer and min_bytes >= 0) then
          spec_error("compress.min_bytes", "nil or an integer from 0")
        end
      end
    end
  end
  local listeners = spec["listeners"]
  local listed = table_of(listeners)
  if not (listeners == nil and (listening or serving)) and (listed == nil or (rawlen(listed) == 0 and not listening)) then
    spec_error("listeners", "a list of one address or more, where `listening` gives none")
  end
  if type(spec["handle"]) ~= "function" then spec_error("handle", "a function of a request") end
  local given = spec["limits"]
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
    Poll.checked_ns(spec[field], "http", "spec." .. field, 3)
  end
  if Poll.in_task() then
    local fix = if serving then "call serving outside Poll.run and send them in the function you pass it" else
      "call serve outside Poll.run and send them in a task that `spec.on_ready` spawns (`Poll.spawn`), ending with " ..
        "`server:stop()`" end
    error("http: " .. (if serving then "serving" else "serve" end) .. " runs its own Poll.run and cannot be called " ..
        "inside another Poll.run task. To send requests from the same program, " .. fix, 3)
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
      if left < wait then wait = left end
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
  --- What is served, except for the fields stored and read in `ends`.
  spec: Server.ServeSpec
  ends: Ends
  limits: wire.Limits
  --- Limits used when reading a request head: `limits`, except that with [`body_limit`] set, Content-Length is not
  --- refused before the route's own limit is known.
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
  --- Each connection waiting for its next request's first byte, mapped to the time it went idle. Stopping closes all
  --- of them at once; a full server closes the one idle longest.
  idle: mut {Net.Conn: integer}
  --- Each connection in `idle` that has sent nothing yet. A full server gives it [`wire.FRESH_NS`] to send something.
  fresh: mut {Net.Conn: boolean}
  --- Makes room once one of `fresh` has had that time.
  mut later?: Poll.Task
  --- Each connection a 101 handed to another protocol, while it lasts.
  upgraded: mut {Net.Conn: Server.Upgraded}
  --- How many `upgraded` holds, and the most it may.
  mut upgrades: integer
  max_upgrades: integer
  --- Set when the server is full, a connection is waiting, and no connection is idle. The next reply sent says it
  --- closes, or the next connection to go idle closes, unless a connection opens first.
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

--- Shuts down writes on `conn` and reads and drops incoming bytes for at most `LINGER_NS` and `LINGER_BYTES`, so the
--- reply reaches the client before the close. If the client sends all `LINGER_BYTES`, holds the connection for
--- `LINGER_LAST_NS` more.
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

--- Returns true if `reply` (returned by a handler) can be sent, or nil and a Failure explaining why not.
local function reply_trouble(reply: any): (true) | (nil, Failure)
  if not reply is {any: any} then
    return nil, Failure.new("the handler returned " .. type(reply) .. ", not a Server.Reply")
  end
  for key in pairs(reply) do
    if not (key is string and REPLY_FIELDS[key] == true) then
      return nil, Failure.new("the reply has no field " .. tostring(key))
    end
  end
  local status = reply["status"]
  if not (status is integer and (status == 101 or status >= 200) and status <= 999) then
    return nil, Failure.new("the reply's status must be an integer from 200 to 999, or 101 with upgrade")
  end
  local given = reply["headers"]
  if given ~= nil then
    local headers = table_of(given)
    if headers == nil then
      return nil, Failure.new("the reply's headers must be a table")
    end
    for name, value in pairs(headers) do
      if not name is string then
        return nil, Failure.new("the reply's headers must map names to strings")
      end
      if value is {any: any} then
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
  local body = reply["body"]
  local reader = table_of(body)
  if body ~= nil and not body is string and
      not (reader ~= nil and type(reader["read"]) == "function" and type(reader["close"]) == "function") then
    return nil, Failure.new("the reply's body must be nil, a string or a Stream.Reader")
  end
  local length, close = reply["length"], reply["close"]
  if length ~= nil and not length is integer then
    return nil, Failure.new("the reply's length must be an integer")
  end
  if close ~= nil and not close is boolean then
    return nil, Failure.new("the reply's close must be a boolean")
  end
  return true
end

--- Closes the Reader body of a handler's `reply` when the server will not send it. Types are checked at runtime
--- because the handler's result is a [`Reply`] only by declaration.
local function drop_body(reply: Server.Reply?)
  if type(reply) ~= "table" then return end
  local body = reply.body
  if body == nil or body is string then return end
  -- Protected: a close that raised while sending the reply may raise again, and a body without a close method also
  -- raises.
  local _, _ = pcall(function() local _, _ = body:close() end)
end

--- Returns a handler's `reply` for a `method` request in the form [`wire.send`] takes, or nil and a Failure
--- explaining why the server cannot send it.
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

--- Checks whether the server can send `reply`, returned by a handler for a `method` request (GET when nil). Runs the
--- same checks the server makes before writing a reply, where a failure sends 500 instead: a field [`Server.Reply`]
--- lacks, a header that cannot be written, or a body and Content-Length that disagree. A test that calls a handler
--- without a server can run the same checks.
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

--- Chooses the content coding for a reply from the request's Accept-Encoding `header` (nil if absent), per RFC 9110
--- section 12.5.3. Picks the coding in `offered` (best first; "zstd" then "gzip" when nil) with the highest qvalue,
--- breaking ties by order, or "identity" if none has a qvalue above 0. Returns nil if the client accepts neither,
--- having refused identity with `identity;q=0` or `*;q=0` without an explicit `identity`.
---
---     assert(Server.encoding("gzip, zstd;q=0.5") == "gzip")
---     assert(Server.encoding("*;q=0") == nil)
---     assert(Server.encoding(nil) == "identity")
---
--- Coding names are case-insensitive, `x-gzip` is `gzip`, and `*` stands for every coding not named. A coding named
--- twice uses its first weight. An element that is not a coding, or whose weight is not a qvalue, is ignored, as are
--- parameters other than the weight. A client naming `identity` with a weight above every other coding's gets
--- "identity"; one that leaves `identity` unnamed gets an accepted coding before "identity". An empty header accepts
--- identity alone. `offered` lists the codings the caller can write. For a header longer than 1024 bytes, only
--- elements that end within the first 1024 bytes are read.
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

--- Returns whether a body of Content-Type `content_type` is worth compressing: text/* except text/event-stream (whose
--- chunks must not wait on a compressor), the structured formats above, and any `+json` or `+xml` type.
local function compressible(content_type: string): boolean
  local media = Fields.trim(content_type:match("^[^;]*") or content_type):lower()
  if media == "text/event-stream" then return false end
  return media:sub(1, 5) == "text/" or COMPRESSIBLE[media] == true or
    media:find("%+json$") ~= nil or media:find("%+xml$") ~= nil
end

--- Returns a copy of `headers` without Content-Length when `drop_length` is true (a compressed body changes it), and
--- with `Accept-Encoding` merged into Vary via [`Fields.vary`].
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

--- Returns a 304 `reply` for `accepts` with the Vary and weak ETag that the corresponding 200 would carry (RFC 9110
--- section 15.4.5). Applies only when that 200 would be compressed: a coding is chosen, and the reply is neither
--- marked no-transform nor of an uncompressible type.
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

--- A Reader body compressed through `encoder`. The first close frees the encoder and closes the body (the server
--- closes every reply's Reader); any further close, such as after one that raised, does nothing.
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

--- Returns `reply` compressed for `accepts` (the request's Accept-Encoding) as [`Server.serve`] describes, or
--- unchanged when it is not compressed.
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

--- The body [`Server.ServeSpec.body_limit`] and [`Server.ServeSpec.refuse`] see; they cannot read it.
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

--- Returns the body of a request whose limit is not chosen yet.
local function unlimited(): Unread
  return { skip = nil, why = Failure.new("http: body_limit reads no body: it is chosen before the body is read") }
end

--- Returns the maximum body size in bytes for `request` (before its body is attached). Uses
--- [`Server.ServeSpec.body_limit`], or the server's limit when that returns nil. Returns nil and the reason, which is
--- reported, when no limit is given.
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

--- Sends `reply` (a 101 that passed [`Server.check`]) and hands the connection to `upgrade` until it returns. Returns
--- false because the connection then closes. Sends 500 for a request that cannot be upgraded (HTTP/1.0, HEAD, or one
--- with a body), or 503 when the server is stopping or at its limit.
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
  -- Registered before writing the 101, which may block, so a stop sees this connection.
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

--- A handler's reply prepared for sending: checked, and compressed when [`Server.ServeSpec.compress`] requests it.
--- Also holds the body the handler gave, which `until_gone` closes once the client goes.
local record Settled
  reply: Server.Reply
  --- `reply` as [`wire.send`] takes it.
  out: wire.Reply
  handed?: string | Stream.Reader
end

--- Prepares a handler's `reply` for `where` (with `method` and Accept-Encoding `accepts`) for sending. Returns nil if
--- it cannot be sent; the reason is reported, the reply's Reader is closed, and the server sends 500 in its place.
local function settled(s: Serving, where: string, reply: Server.Reply?, method: string, accepts: string?): Settled?
  -- A handler's type promises a Reply, but it may still return nil.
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
  -- The handler's own Reader, which `until_gone` closes when the client goes, not the compression wrapper whose read
  -- is waiting.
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

--- Returns [`Server.Request.peer_user`] for a request on `conn` from `peer`.
local function unix_user(conn: Net.Conn, peer: Net.Address?): integer?
  if peer == nil or peer.kind ~= "unix" then return nil end
  local uid, _ = conn:peer_user()
  return uid
end

--- What each request of a connection shares: its closures are made once
--- for the connection, not for each request.
local record Link
  conn: Net.Conn
  --- The connection wrapped with deadlines that `input` reads from.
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

--- Writes `reply` to the connection with the current date. Call protected because the Reader's `read` and the date
--- function may raise.
local function send_reply(link: Link, reply: wire.Reply): wire.Sent
  reply.date = now_date()
  return wire.send(link.conn, reply, link.span)
end

--- Returns the refusal the server sends in place of the handler when the request body is at `state` with `failure`.
--- Returns nil when the connection or stream is gone and nothing is sent.
local function body_refusal(state: wire.BodyState, failure: Failure): wire.Refusal?
  if failure.kind == "timeout" then
    return { status = 408, why = "the body came slower than body_ns or timeout_ns" }
  end
  if state == "failed" then return nil end
  return { status = if state == "over" then 413 else 400 end, why = (tostring(failure):gsub("^http: ", "")) }
end

--- Sends `reply` (from the handler or [`Server.ServeSpec.refuse`]) for a request with a refused body, marking the
--- connection to close. Returns false and reports the error if it cannot be sent.
local function closing_reply(s: Serving, link: Link, head: wire.Head, where: string, reply: Server.Reply?): boolean
  local done = settled(s, where, reply, head.method, head.headers["accept-encoding"])
  if done == nil then return false end
  local out = done.out
  -- Closes the body if the send ends, raises, or is killed; a second close does nothing.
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

--- Applies [`Server.ServeSpec.body_limit`] to `head`'s body for `request` (before its body is attached). Returns true
--- if the request may continue. Returns false if the server replies (with [`Server.ServeSpec.refuse`], 413, or 500
--- for an invalid limit) and closes the connection.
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

--- Returns true if a handler's `reply` is a refusal with `status`.
local function refuses(reply: Server.Reply?, status: integer): boolean
  return type(reply) == "table" and reply.status == status
end

--- Serves the request `head` from the connection's input by calling the handler and writing its reply (or the
--- server's own). Returns true if the connection stays open for the next request.
local function exchange(s: Serving, link: Link, head: wire.Head): boolean
  local conn, input, timed = link.conn, link.input, link.timed
  -- Tracks whether `100 Continue` or the final response head has been sent. An interim reply after the final head
  -- would be read as the final reply's body.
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
    -- The body's deadline starts at the handler's first read, so handler time before that does not count against the
    -- client.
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
  -- A failed body sets the status regardless of what the handler raised or returned, since both followed from the
  -- failed read. If the handler returned that same status, use the handler's reply.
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
  -- A task killed while sending (for example, a slow client past the server's stop grace) runs only its `<close>`
  -- locals. Closing the Reader body there ensures its resources (such as an upload's files) are released.
  local dropping = NOTHING_TO_DROP
  if given.body ~= nil and not given.body is string then
    dropping = Defer.new(function()
      if not ended then drop_body(given) end
    end)
  end
  local _dropping <close> = dropping
  -- A client waiting for `100 Continue` sends its body only if told to. A Reader reply may read the request body as
  -- it streams, so send `100 Continue` now. For any other reply, the connection state is unknown, so close it.
  if head.continue and not continued and body.state == "open" then
    local given_body = given.body
    local sends_body = head.method ~= "HEAD" and given.status ~= 204 and given.status ~= 304
    if given_body ~= nil and not given_body is string and sends_body and not close and go_on ~= nil then
      go_on()
    else
      close = true
    end
  end
  -- When the server is full with a client waiting and no idle connections, mark this reply to close so the connection
  -- makes room after the client reads it. Decide this after `100 Continue` so a Reader reply still gets its body.
  local making_room = s.wanted and not close
  if making_room then
    s.wanted = false
    close = true
  end
  replied = true
  conn:set_timeout(s.timeout_ns)
  -- For an `until_gone` stream, spawn a task that waits for the client to go and then closes the Reader, unblocking
  -- any read waiting for events.
  local watcher: Poll.Task? = nil
  local left = false
  local sends_body = head.method ~= "HEAD" and given.status >= 200 and given.status ~= 204 and given.status ~= 304
  if given.until_gone == true and handed ~= nil and not handed is string and sends_body and Poll.in_task() then
    local reader: Stream.Reader = handed
    watcher = Poll.spawn(function()
      local gone, _ = conn:wait_gone()
      -- If the watcher runs only after the reply has already ended (for example, a reply sent without waiting), leave
      -- the Reader alone.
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
  local failed = body.state ~= "open" and body.state ~= "done"
  if result.body_failure ~= "" and not failed then
    report(s, "http: " .. where .. ": the reply's body: " .. result.body_failure)
  end
  if result.close then
    -- When closing to make room, the client may have already sent its next request. Closing with unread bytes would
    -- reset the connection and discard the reply just sent.
    if result.write_failure == "" and (body.state == "open" or making_room) then linger(conn) end
    return false
  end
  -- A reply Reader that read the request body may have ended cleanly even though the body failed. What follows on the
  -- connection is not a valid next request.
  if failed then
    if body.state ~= "failed" then linger(conn) end
    return false
  end
  -- Drain any unread request body so the next request starts on a clean boundary.
  if body.state == "open" then
    -- Give draining its own deadline because the handler's time and reads are already spent.
    timed.deadline = Clock.monotonic_ns() + s.body_ns
  end
  if body.state == "open" and not body:drain() then
    linger(conn)
    return false
  end
  return true
end

--- Returns [`body_refusal`] for an HTTP/2 request's `body` as a reply.
local function h2_refused(body: h2_server.Body): h2_server.Reply?
  local h2 = require("cosmic.http.h2_server")
  local failure = body.failure
  local refusal = if failure ~= nil then body_refusal(body.state, failure) else nil end
  if refusal == nil then return nil end
  return h2.own(refusal.status, refusal.why)
end

--- Prepares a handler's `reply` for the HTTP/2 request `head` for its stream. Returns nil and reports the reason if
--- it cannot be sent.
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

--- Returns the reply for the HTTP/2 request `call` on `conn`: the handler's reply, or the server's own as in HTTP/1.
--- Returns nil when the stream is gone and nothing is sent.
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

--- Serves HTTP/2 on `conn`, with `first` holding any bytes already read from it.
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

--- Closes the connection idle the longest, or the next connection that can close if none is idle, when the server is
--- full and a client is waiting.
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
    -- Send GOAWAY now to a busy HTTP/2 connection so it closes once its current requests finish.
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

--- Returns true if `input` starts with the HTTP/2 preface, false if a byte differs, or nil if the connection ends or
--- fails first. Reads until it can decide.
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
      -- If room was requested after this connection's reply was framed, it has nothing in flight and closes now. A
      -- fresh connection that has only completed its handshake gets time to send its first request.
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

--- Serves a validated `spec`, using `ends` in place of its matching fields, as [`Server.serve`] describes.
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
  -- Request allocations become garbage as soon as a request finishes, while the rest of the program stays live.
  -- Generational GC collects short-lived request garbage without scanning live program data, and the previous GC mode
  -- is restored when the server stops.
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
      -- Run each upgraded connection's `on_stop` in its own task to notify its peer, so one that blocks does not
      -- delay the others.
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
    -- When full with a client waiting, an idle connection closes to make room. A client reopens a connection closed
    -- while idle and retries any request just sent on it (RFC 9112 9.3.1).
    on_full = function() make_room(s) end,
    on_error = ends.on_error,
  }
  if not served then return nil, why end
  return true
end

--- Serves HTTP/1.1 on each of `spec.listeners`, calling `spec.handle` for each request until the server stops. It
--- builds on [`Net.serve`] and shares its connection, signal, and stopping behavior. It returns when [`Net.serve`]
--- does: true, or nil and a [`Failure`]. It raises if `spec` has the wrong shape (naming the field), or if called
--- inside a [`Poll.run`] task. Any error raised by `spec.on_ready` or `spec.on_error` propagates, as in
--- [`Net.serve`].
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
--- A connection serves requests one after another (keep-alive) and handles pipelined requests in order. It closes
--- after a reply to HTTP/1.0, a `Connection: close` request, a reply with [`Reply.close`], or once the server is
--- stopping. A 4xx or 5xx reply from the handler keeps the connection open (set `close` to close it), unless the
--- unread request body cannot be drained (past `limits.body_bytes`, malformed, or slower than `body_ns`). The
--- server's own 4xx and 5xx replies always close the connection.
---
--- An idle connection closes after `idle_ns`, and closes immediately when the server stops. A request in flight
--- finishes first, with `Connection: close` on its reply. At `limits.connections` with a client waiting, the
--- connection idle the longest closes immediately to make room. A connection that has not sent anything yet gets 250
--- ms first (from its handshake, if it has one). If no connection is idle, the next reply carries
--- `Connection: close`.
---
--- The server rejects invalid HTTP/1.1 requests (RFC 9112) before calling the handler:
---
--- - 400 (or 501 for an unsupported transfer coding): a malformed request line or header; a missing or duplicate Host
---   in HTTP/1.1; a Host or absolute-form target that is not a host and port; both Content-Length and
---   Transfer-Encoding; an empty transfer coding; or a transfer coding other than a final chunked.
--- - 505: a version other than 1.0 or 1.1.
--- - 431: a head past `limits.head_bytes`, a line past `limits.line_bytes`, or more than `limits.max_headers`
---   headers.
--- - 408: a head slower than `head_ns`, a body slower than `body_ns`, or a body read slower than `timeout_ns` (over
---   HTTP/2, a read waits for a whole frame of at most 64 KiB).
--- - 413: a body past `limits.body_bytes` or its route's [`body_limit`], using [`Server.ServeSpec.refuse`] if set.
---   When Content-Length exceeds the limit, the server replies immediately before a client waiting with
---   `Expect: 100-continue` sends the body.
--- - 417: any expectation other than `100-continue`.
---
--- For `Expect: 100-continue`, the server sends `100 Continue` when the handler first reads the body.
---
--- If a handler raises or returns a reply that [`Reply`] refuses, the server sends 500. It passes the raised value
--- with its stack, or the reason the reply was refused, to [`Server.ServeSpec.on_error`]. For HEAD, the server sends
--- the GET headers (including framing headers) and no body. A handler can handle HEAD like GET, and the server closes
--- a Reader body unread. Or the handler can return only a `Content-Length` header and no body (see
--- [`Server.Request.method`]).
---
--- With `compress`, the server compresses replies for `Accept-Encoding`, using [`Server.encoding`] to pick zstd, gzip
--- (by the client's weights), or identity. When it compresses a reply, the server sets `Content-Encoding`, drops
--- `Content-Length` (setting the compressed size for a whole body, or chunking a Reader), weakens a strong `ETag`,
--- and merges `Accept-Encoding` into `Vary`. If a body does not shrink when compressed, the server sends it
--- uncompressed. The server compresses at most 32 Readers at once (HEAD or GET) and sends any more uncompressed, even
--- if the client refused identity. A Reader holds a slot until it ends, so mark a Reader that waits for events
--- `no-transform`.
---
--- A reply is left uncompressed, with no `Vary`, if any of these hold:
---
--- - it has `Content-Encoding`, `Content-Range`, or status 206 (so a range from [`Server.range`] matches the bytes
---   the handler gave);
--- - it has no body, or has a known size below `min_bytes` (1024);
--- - it sets `Cache-Control: no-transform`;
--- - its `Content-Type` is not text, JSON, XML, JavaScript, SVG, or WebAssembly, or is `text/event-stream` (whose
---   events must not wait on a compressor).
---
--- A HEAD reply with a body gets the same headers as its GET. A HEAD reply with only a size is sent as given. If a
--- reply would be compressed but the client refuses identity and every coding the server supports, the server sends
--- 406. A reply that mixes a secret with client-chosen input can leak the secret through its compressed length
--- (BREACH): mark such a reply `Cache-Control: no-transform` (see [`Server.ServeSpec.compress`]). A 304 carries the
--- `Vary` and weak `ETag` that its 200 would have when a coding would be chosen.
---
--- The server speaks HTTP/2 (RFC 9113) to a client that chooses `h2` by ALPN over [`Server.ServeSpec.tls`], and in
--- the clear to one that sends the HTTP/2 preface first (prior knowledge). It does not accept HTTP/1.1
--- `Upgrade: h2c`.
---
--- HTTP/2 uses the same handler, [`Request`] (`version` "HTTP/2", `host` from `:authority`), [`Reply`], limits,
--- timeouts, [`body_limit`], compression, and server-generated replies as HTTP/1.1. `close` does nothing, and
--- HTTP/1.1-only headers (Keep-Alive, Upgrade, Proxy-Connection) are omitted from replies.
---
--- Each request runs in its own task, up to `limits.streams` at once on a connection. A malformed request is reset
--- (PROTOCOL_ERROR) rather than answered. A connection with no request in flight closes after `idle_ns`. A connection
--- sending frames that do no work faster than the server allows closes (ENHANCE_YOUR_CALM).
---
--- If replies on a connection wait for the client's window for `timeout_ns` (summing their waits and subtracting time
--- when none waited) before the client consumes 64 KiB more, the server resets the streams that waited for most of it
--- (CANCEL) and closes the connection once the other requests in flight finish.
---
--- A string body stays in memory until the client takes it, up to one per `limits.streams`, so pass a large body as a
--- Reader. `head_ns` does not bound headers here: a client that sends a partial header block is closed by `idle_ns`
--- once no request is in flight. Stopping sends GOAWAY: requests in flight finish, and no new ones start.
---
--- While serving, Lua's garbage collector runs in generational mode (`collectgarbage`) and returns to its previous
--- mode when the server stops.
---
--- Each handler runs in the task of its connection (or its stream over HTTP/2). The server runs another handler only
--- while the current one yields to the loop: reading `req.body`, waiting on [`cosmic.net`], calling [`Http.get`], or
--- calling [`Clock.sleep`]. A handler that blocks the thread, such as a [`cosmic.sqlite`] query or a long
--- computation, stalls every connection until it returns.
function Server.serve(spec: Server.ServeSpec): (true) | (nil, Failure)
  checked_spec(spec, false)
  return serve_with(spec, { listeners = spec.listeners, on_ready = spec.on_ready, on_error = spec.on_error })
end

--- Serves `spec` on loopback at a kernel-chosen port while `fn` runs with the listening address, and stops when `fn`
--- returns. Use this for tests or programs that serve their own requests. `fn` is given the server too, so that a test
--- can take it away from its clients ([`Net.Server.suspend`]) and bring it back.
---
--- This call owns `spec`'s `listeners`, [`on_ready`], and `on_error`: passing any of them in `spec` raises, as does
--- calling this inside a [`Poll.run`] task. If `fn` raises, the server stops at once (as when [`on_ready`] raises)
--- and re-raises the error. When `fn` raises a string, any `on_error` messages are appended to it, as they often show
--- its cause.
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
--- `spec` configures the server as in [`Server.serve`], except for those three fields. Returns the messages passed to
--- `on_error` in order, or nil and a failure if it could not serve.
function Server.serving(spec: Server.ServeSpec, fn: function(address: Net.Address, server: Net.Server)): ({string}) | (nil, Failure)
  checked_spec(spec, true)
  local troubles: mut {string} = {}
  local served, trouble = serve_with(spec, {
    listeners = { Net.tcp("127.0.0.1", 0) },
    on_error = function(trouble: string) troubles[#troubles + 1] = trouble end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local address = assert(addresses[1], "the server listens")
      local ok, why: boolean, any = pcall(fn, address, server)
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

--- Returns decimal `digits` without leading zeros, keeping the last digit.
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

--- Returns the integer value of [`significant`] `digits`, clamped to math.maxinteger. No size exceeds
--- math.maxinteger, so comparisons and clamps against a size give the same result.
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
--- Serves one range, in each of its forms: `bytes=a-b` (`b` past the end means the last byte), `bytes=a-` (from `a`
--- on), and `bytes=-n` (the last `n` bytes, or all bytes if there are fewer). The unit is "bytes" in any case. A
--- comma-separated list may hold empty elements, and spaces or tabs beside its commas. Spaces or tabs are not
--- allowed between `=` and the range or within the range.
---
--- A server may ignore Range. This function returns "whole" for any other unit, a range the RFC holds invalid (`b`
--- before `a`), a malformed range (a sign or a space), or more than one range. It writes no `multipart/byteranges`.
--- A valid range that holds none of the bytes (`a` at or past `size`, or `-0`) returns "unsatisfiable". `bytes=-n`
--- of an empty representation returns "whole": the RFC holds it satisfiable, so 416 does not apply, yet a 206 would
--- have no bytes to carry. A count past the largest integer is read as that integer. No size exceeds it, so the
--- result is the same as for the count itself.
---
--- Range applies only to GET, and a server ignores it for every other method. A handler that honors If-Range passes
--- nil when its validator does not match. A header past 1024 bytes returns "whole". A `size` below 0 raises.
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

--- Returns the end index and quoted opaque tag of the entity tag starting at `at` in `text` (for weak comparison), or
--- nil if none starts there.
local function entity_tag(text: string, at: integer): EntityTag?
  local from = at
  if text:sub(at, at + 1) == "W/" then from = at + 2 end
  local _, last = text:find('^"[!\x23-\x7e\x80-\xff]*"', from)
  if last == nil then return nil end
  return { last = last, opaque = text:sub(from, last) }
end

--- Returns whether the If-None-Match `header` (nil if absent) matches `etag`, the entity tag for the representation
--- (`"v1"`, or `W/"v1"` for a weak tag), per RFC 9110 section 13.1.2. `*` matches any tag, and a list matches each
--- tag in it using weak comparison (`W/"v1"` and `"v1"` match). When it matches, the condition fails: return 304 Not
--- Modified with the ETag and no body for GET or HEAD, or 412 for any other method.
---
---     local etag = '"' .. version .. '"'
---     if Server.none_match(req.headers["if-none-match"], etag) then
---       return { status = 304, headers = { ETag = etag } }
---     end
---
--- `*` matches any existing representation, so call this only when one exists. A list element that is not a valid
--- entity tag is ignored, and the rest are still checked. Past the first 1024 bytes, `etag` is matched by substring
--- search, which can match non-list text or across two tags. An invalid `etag` raises.
function Server.none_match(header: string?, etag: string): boolean
  local own = entity_tag(etag, 1)
  if own == nil or own.last ~= #etag then
    error(("http: Server.none_match's etag %q is not an entity tag, such as \"v1\" or W/\"v1\""):format(etag), 2)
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
