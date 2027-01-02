--- Typed HTTP and HTTPS requests only, with no cookies and no compressed transfer-encoding. Uses HTTP/1.1 by default,
--- or HTTP/2 when [`Http.Options.version`] is "2". Requests and decodes a compressed body (`Content-Encoding`: zstd,
--- gzip or deflate) only when `opts.decompress` is set.
---
---     local got = assert(Http.get("https://example.com/", { timeout_ns = Clock.seconds(30) }))
---     if got.status // 100 ~= 2 then error("HTTP " .. tostring(got.status) .. ": " .. got.body) end
---     local put = assert(Http.request("PUT", "https://example.com/item",
---       { timeout_ns = Clock.seconds(30), headers = { ["Content-Type"] = "text/plain" }, body = "new" }))
---     local ok, trouble = Http.download(
---       "https://example.com/big.zip", "big.zip", { timeout_ns = Clock.minutes(10), digests = { ["sha256"] = "..." } })
---
--- Every request except [`Http.fetch`] requires `timeout_ns`, the limit for the whole request (use [`Http.FOREVER`]
--- for a stream meant to run until closed). A request left to wait forever is a fault no one sees.
---
--- [`Http.open`] blocks until the final response's headers arrive (following every redirect `opts.follow` allows) and
--- returns a [`Response`] whose body is a [`cosmic.stream`] Reader. Read it a chunk at a time, or pass it to
--- [`Stream.copy`], [`Stream.transform`] and the rest like a file. [`Http.request`] reads the whole body for any
--- method ([`Http.get`] for GET). [`Http.download`] streams the body straight to a file and verifies a checksum as it
--- goes. [`Http.fetch`] is the short form for a program that reads one page or API reply as data.
---
--- Environment proxy settings (`http_proxy`, `https_proxy`, `all_proxy`, `no_proxy`) work as in curl, with one
--- exception. A request to this machine (127/8, ::1, localhost and names under it) skips any proxy not on this
--- machine, so the request and any token in its headers do not leave it. With `follow`, each redirect's own host
--- decides. A proxy on loopback, such as a sandbox's relay, is still used. In a web page, the browser makes an https
--- request that the proxy refuses with the status 403.
---
--- Over the network, the client refuses numeric hosts that are not full addresses (`127.1`, `0x7f000001`) and IPv6
--- addresses with a zone. It also refuses non-ASCII host names; write their punycode (`xn--`).
---
--- To call a rate-limited API in a loop with [`Http.Options.retry`] and [`Http.Options.pace`], see [the rate-limit
--- guide](../../doc/guides/http-pacing.md).
---
--- In a [`Poll.run`] task, such as a server handler, a request waits through the run while waiting for the server, as
--- [`cosmic.net`] does. Other tasks continue, so a handler that calls another service does not stall other
--- connections, and a request to this program's own server gets its response. A cancelled task's request fails with
--- [`Poll.CANCELLED`], and a signal does not end it, as in [`cosmic.net`]. Outside [`Poll.run`], a request holds the
--- thread until the response arrives or a signal that the innermost [`Signal.guard`] caught ends it.
---
--- The server lives in [`cosmic.http.server`], separate from this client, so a program that only fetches does not
--- carry a server.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Hash = require("cosmic.hash")
local Innermost = require("internal.cosmic.innermost_guard")
local Measured = require("internal.cosmic.measured")
local Poll = require("cosmic.poll")

-- The raw module behind this one lives under the reserved
-- `internal.cosmic.` namespace, which only cosmic's own tree may require
-- (see cosmic/store.tl for why).
local x509 = require("internal.cosmic.x509")
local process = require("internal.cosmic.process")
local Trust = require("internal.cosmic.trust")
local Waits = require("internal.cosmic.waits")
-- Set as cosmic.poll loads.
local give_way <const>, task_cancelled <const> = assert(Waits.give_way), assert(Waits.cancelled)

local Stream = require("cosmic.stream")
local String = require("cosmic.string")
-- Only the type here: the networking stack loads with the first request,
-- so a program that makes none does not load it.
local type Net = require("cosmic.net")
local type Fetch = require("cosmic.http.fetch")
local type Scripts = require("cosmic.http.script")
local type Tls = require("cosmic.tls")

--- A response body, decoded if requested, read by one caller at a time. A second read that waited would take bytes
--- from the connection's next response once this one ends.
local class OneRead is Stream.Reader
  source: Stream.Reader
  mut closed: boolean
  --- A read is in progress.
  mut reading: boolean
  --- A read never returned because it raised or its task was killed. How much of the body it read is unknown.
  mut cut: boolean
  skip?: function(OneRead, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (Codec.Bytes | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes <= 0 then
      error("http: read's max_bytes must be positive", 2)
    end
    if not self.closed then
      if self.reading then
        return nil, Failure.new("http: another read of the response has not ended")
      end
      if self.cut then
        local _, _ = self:close()
        return nil, Failure.new("http: a read of the response was cut short")
      end
    end
    self.reading = true
    local _turn <close>: OneRead = self
    local chunk, why = self.source:read(max_bytes)
    self.reading = false
    if chunk == nil then return nil, why end
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return self.source:close()
  end

  --- Ends a read. A normal return clears `reading` before this runs.
  function __close(self)
    if self.reading then self.reading, self.cut = false, true end
  end
end

--- The class behind [`Http.Response`], the type [`Http.open`] returns.
local class Response is Stream.Reader
  --- The final response's HTTP status code, after any redirect taken.
  status: integer
  --- The response's headers, keyed by lowercased name.
  headers: {string:string}
  --- The effective URL, after every redirect taken, with no userinfo:
  --- a user name or password in the request's URL or a redirect's is
  --- left out.
  url: string
  --- Internal: where `read` takes the body from, the connection's or a decoder over it.
  --- No caller reads or writes it.
  mut body: Stream.Reader
  --- Internal: the script the response came from. No caller reads or
  --- writes it.
  script?: Scripts.Script
  --- Internal: whether `close` was called. No caller reads or writes it.
  mut closed: boolean

  --- Returns the next chunk of the body, as [`Stream.Reader`] does, decoded when `opts.decompress` is set. Only one
  --- read may run at a time. A second read is refused because waiting would take bytes from the connection's next
  --- response once this one ends. If a raise or the end of its task cuts a read short, the next read closes the
  --- response and fails.
  function read(self, max_bytes?: integer): (Codec.Bytes | false) | (nil, Failure)
    return self.body:read(max_bytes)
  end

  --- Releases the body: a decoder frees its codec and closes the
  --- connection's reader beneath it.
  function close(self): (true) | (nil, Failure)
    self.closed = true
    return self.body:close()
  end

  function __close(self)
    local _, _ = self:close()
  end

  --- Returns what the request wrote to its connections, for tests using a `script`. Raises after `close`.
  function sent(self): string
    local script = self.script
    if script == nil then
      error("http: only a response of opts.script keeps a copy of what was sent", 2)
    end
    if self.closed then error("http: the response is closed", 2) end
    return script:sent()
  end
end

local record Http
  --- When and how long [`Http.Options.retry`] sends a request again.
  record Retry
    --- Maximum total requests sent, including the first. At least 1.
    attempts: integer
    --- HTTP status codes that trigger a retry, `{429, 503}` by default. Must hold at least one status, each an
    --- integer from 100 to 599.
    statuses?: {integer}
    --- How long to wait before the first retry, in nanoseconds; 1
    --- second by default. Each retry waits twice as long as the one
    --- before, up to `max_wait_ns`.
    backoff_ns?: integer
    --- Maximum wait between retries, in nanoseconds; 60 seconds by default. A response whose `Retry-After` is longer
    --- is returned at once, with no retry.
    max_wait_ns?: integer
  end

  --- Spaces requests out: made by [`Http.pacer`], passed as
  --- [`Http.Options.pace`]. Its state is private to the module.
  interface Pacer
    --- The least time between the starts of two requests it lets through,
    --- in nanoseconds.
    interval_ns: integer
  end

  --- Options for one request. `follow` defaults to true, and `max_redirects` defaults to 10. Following a 303, or a
  --- 301 or 302 after a POST, changes the request to GET, per RFC 9110. `method` is case-sensitive and defaults to
  --- GET, or POST when `body` is set. [`Http.request`] takes the method as its first argument instead, and
  --- [`Http.get`] sends GET with no body.
  ---
  --- `redirect_protocols` lists the schemes a redirect may follow, chosen from "http" and "https". It does not
  --- restrict the starting URL. For example, `{"https"}` refuses a redirect to http and fails the request. The
  --- default is `{"https"}` for an https URL, preventing fallback to plaintext, and `{"http", "https"}` for an http
  --- URL. Pass `{"http", "https"}` to let an https request follow a redirect to http. An empty list or any other
  --- value raises; use `follow = false` to disable redirects.
  ---
  --- A redirect to another origin (a different scheme, host, or port) drops all headers in `headers` for that hop and
  --- every later hop, even if a later hop returns to the original origin. The only headers kept (in any case) are
  --- Accept, Accept-Encoding, Accept-Language, Cache-Control, Content-Length, Content-Type, Range, User-Agent, and
  --- any If-* header. Other headers may hold credentials (such as Authorization, Cookie, X-Api-Key, or Signature). To
  --- send credentials to a new origin, pass `follow = false` and follow `Location` yourself. A cross-origin redirect
  --- that would resend the request body (a 307 or 308, or a 301 or 302 after a method other than POST) fails the
  --- request, because the body belongs only to the original origin (such as a token form or client secret).
  ---
  --- [`Http.request`] and [`Http.get`] read at most `max_bytes` of the body (16 MiB by default; set `math.maxinteger`
  --- for no limit). A longer body fails the request without reading past the limit, and a body whose Content-Length
  --- exceeds `max_bytes` fails before any bytes are read. With `decompress`, the limit counts decoded bytes.
  --- [`Http.download`] enforces its own `max_bytes` the same way, with a 1 GiB default. [`Http.open`] has no body
  --- limit because the caller reads chunks directly. Response headers are limited to 300 KiB; larger headers fail the
  --- request.
  ---
  --- Headers follow [`cosmic.http.message`] rules. A response fails the request if it has a bare LF line ending, a
  --- folded line, a control byte in a value, or both Content-Length and Transfer-Encoding. The request also fails if
  --- `headers` sets Content-Length or Transfer-Encoding (which the client writes itself) or repeats a header name in
  --- different cases.
  ---
  --- When a response is read to the end, the client keeps the connection for the next request to the same server. If
  --- the server closes a kept connection before the next request, the client dials again. If the server closes it
  --- just as a request is sent, the client retries on a new connection for GET, HEAD, OPTIONS, TRACE, PUT, and
  --- DELETE. It does so once if a new connection is reset before the response, as when the program was saved with its
  --- machine ([`cosmic.machine`]) and goes on later. Any other method fails instead, because the server may have acted on it. For those other methods, the
  --- client reuses a kept connection only within two seconds of the last response and dials a new one after that. A
  --- request with a Reader `body` is read once and always uses a new connection.
  ---
  --- If the connection is reset while the body of a GET arrives, the client asks for the rest of it, if the response has a
  --- Content-Length and a strong ETag. The read fails if the server does not send the rest of the same body.
  ---
  --- If the innermost open [`Signal.guard`] holds an unread SIGHUP, SIGINT, or SIGTERM, opening a request fails with
  --- "interrupted". Every `read` of a body also fails with "interrupted", even if data is already buffered, so the
  --- guard alone stops a download that never blocks. The signal remains unread in the guard. Inside a [`Poll.run`]
  --- task, the run decides how to handle signals, as with sockets: a task's request ends when the task is cancelled,
  --- not when the signal arrives.
  ---
  --- Host addresses are raced with [`Net.dial`]. If the server drops an address during the TLS handshake, the client
  --- tries the next. A connection fails if it does not finish within `connect_timeout_ns` (default 30 seconds). A
  --- transfer fails if it moves fewer than `low_speed_bytes` (default 1) per second for `low_speed_ns` (default 60
  --- seconds) straight. Setting 0 turns either check off. `timeout_ns` bounds the whole request and is required on
  --- every request (use [`Http.FOREVER`] for no bound); omitting it raises. Only [`Http.download`] reads `digests`.
  ---
  --- In a web page, the browser makes https requests under its own rules: it verifies certificates, follows
  --- redirects, enforces cross-origin read rules, and chooses the key exchange (as with `classical`). Requests with
  --- `roots`, `ca`, `pin`, or `identity` use [`Net.dial`] instead, which reaches whatever the page can connect to.
  --- Requests with `public_only` fail in a web page. Environment proxies are not used there.
  ---
  --- `via` takes a unix address ([`Net.unix`]) and sends the request over that socket file instead of the network.
  --- The URL still sets the request line and the Host header, so `http://docker/containers/json` over
  --- `Net.unix("/var/run/docker.sock")` requests `/containers/json` from host `docker`. Its scheme must be http or
  --- https, no host name is resolved, and no proxy is used. Only kind "unix" is accepted: any other address raises,
  --- naming `via`, and an empty `path` returns `nil, err`. The path must fit the system's `sun_path` (104 bytes on
  --- macOS, 108 on Linux), or the request fails. A sandboxed process also needs permission for the socket, as with
  --- [`Net.connect`].
  ---
  --- With `via`, `follow` defaults to false because a `Location` header may name a host the socket does not serve.
  --- Setting `follow = true` follows redirects through the same socket, regardless of where the URL points. Requests
  --- over `via` use HTTP/1.1 by default, as with `dial`. The client keeps the connection for later requests to the
  --- same path and URL origin, reconnects if the server closes it under the same rules, and applies the same header
  --- grammar. If a response's request `body` is still sending, it holds its [`Poll.run`] open until the body
  --- finishes, the request times out, or the response is closed.
  ---
  --- `dial` opens each of the request's connections in place of the network, such as a tailnet node's `dial`, a
  --- [`cosmic.netstack`] stack's, or a connection through a relay. It receives the URL's host (lowercased, with no
  --- brackets on an IPv6 address) and its port (the scheme's default if the URL names none). It returns a
  --- [`Net.Conn`] in the clear that reaches them, or nil and a failure. The request runs over that connection, with
  --- TLS for an https URL, and the other options apply as they do over the network. The server's certificate is
  --- verified against the URL's host, and a followed redirect calls `dial` again for whatever host and port it names.
  --- No proxy is used, and no name is resolved. The request closes the connection. By default, a connection whose
  --- response is read to its end is kept for a later request in the same [`Poll.run`], like a network connection. A
  --- later request reuses it without dialing only when the `dial` function, host, port, `classical`, `roots`, `ca`,
  --- `pin` and `identity` all match. Make the function once and pass it to each request, rather than creating a new
  --- one per request. No request without `dial`, or with another function, takes it.
  ---
  --- A request with `dial` must run in a task of [`Poll.run`]. Calling it elsewhere raises, as does passing `via` or
  --- `script` alongside it or a `dial` that is not a function. A dial that fails or raises fails the request with its
  --- [`Failure`], its message after `http: cannot dial <host> port <port>`. `connect_timeout_ns` bounds the dial and
  --- an https handshake together. A dial still running when `connect_timeout_ns` or `timeout_ns` expires is
  --- cancelled. A connection that fails while the response comes fails the open or the body's read with its
  --- [`Failure`], after `http: the connection to <host> port <port> failed`. A 304 is never followed, whatever its
  --- Location. The low-speed check counts what is sent once the connection has taken 16 KiB of it, or all of a body
  --- up to 64 KiB.
  ---
  --- `public_only` is for an untrusted URL, such as one from a user. Each connection, including a redirect's, must go
  --- to a public address or the request fails, as [`Net.DialOptions.public_only`] says. The check is of the address
  --- dialed, not of a lookup before it. `private_hosts` lists the hosts excluded from this check, which may be at any
  --- address. A request to an internal service lists that service, and no redirect can lead it to another. An
  --- environment proxy makes the connection itself, so a request to any other host that would use one fails. Because
  --- `dial` and `via` choose the destination themselves, combining either with `public_only` raises. A connection
  --- made without the check is never reused for a request that needs it.
  ---
  --- `script` is for tests. Instead of connecting, the Nth connection opened (one request each) reads `script[N]` as
  --- the server's whole reply, and `sent` on [`Http.Response`] returns what was written. Over https that reply is the
  --- server's side of the TLS handshake, which a canned one cannot complete, but it can carry a certificate to see
  --- how it is verified.
  ---
  --- `roots`, `ca` and `pin` control which https servers and https proxies are trusted. `roots` selects the CA roots:
  --- "minimal" ([`Http.minimal_roots`]), "mozilla" (Mozilla's full root store carried by this binary), "none", or a
  --- list of carried roots by hex SHA-256 of their DER. Hex hashes may include `:` between bytes, as Mozilla's store
  --- prints them. With no `roots`, a request trusts [`Http.default_roots`]: "minimal", unless `COSMIC_CA_ROOTS` or
  --- `cosmic build --roots` says "mozilla". Certificates listed in $SSL_CERT_FILE are also trusted, except with
  --- "none". `ca` accepts one or more PEM certificates or one DER certificate. It is trusted alongside `roots`, or
  --- alone with "none", to pin a private CA or a server's own certificate in code. A request that chooses roots this
  --- way never reuses a connection or a TLS session verified against other roots. `pin` is a public key pin, given as
  --- one `sha256//<base64>` string or a list of them. The server's key must hash to one of them
  --- ([`Http.public_key_pin`] makes one from a certificate), or the request fails. A `ca` the TLS stack cannot read,
  --- or a choice that leaves nothing to trust, returns `nil, err`.
  ---
  --- `identity` is a [`Tls.Pair`] presented to an https server that requests a client certificate (mutual TLS).
  --- `cert` holds the PEM chain, leaf first, and `key` holds the leaf's PEM private key, as [`Tls.client`] reads
  --- them. Only the URL's origin receives it, including on a redirect back to that origin. Proxies and redirects to
  --- other origins do not. A request with no identity, or a different one, never reuses a connection or TLS session
  --- made with this identity. A session made with an identity is never resumed. A pair [`Tls.client`] would refuse
  --- returns `nil, err` before anything is sent.
  ---
  --- `retry` resends the request when the response status is in `retry.statuses` (429 and 503 by default) and
  --- attempts remain. The response is closed unread and the whole request is sent again, body included, regardless of
  --- method, because those statuses mean the server did not act on it. [`Http.open`], [`Http.get`], [`Http.request`]
  --- and [`Http.download`] all support `retry`. Before retrying, the request waits for the response's `Retry-After`
  --- header if present and parseable (seconds, or an HTTP date, with a past date meaning no wait). Otherwise it waits
  --- `retry.backoff_ns`, doubled on each retry and capped at `retry.max_wait_ns`. If `Retry-After` exceeds
  --- `max_wait_ns`, the request does not wait and returns that response as is. The last response is also returned
  --- when attempts run out, since a non-2xx status is not a failure. A request that fails (`nil` and why) is not
  --- retried. If the innermost open [`Signal.guard`] catches SIGHUP, SIGINT or SIGTERM during a wait, the wait ends
  --- and the call fails with "interrupted".
  ---
  --- `pace` is a [`Http.pacer`] that spaces requests out. Each request sent with it, including every `retry` attempt,
  --- waits until `interval_ns` has passed since the last start on that pacer, then marks its own start. Callers can
  --- share one pacer across calls and even across hosts. Using one pacer per rate-limited API is the expected
  --- pattern. A `retry`'s own wait counts toward the interval, so a retried request waits the longer of the two, not
  --- their sum. A request that fails to connect still counts as a start. Each call and each retry attempt is paced,
  --- not each redirect hop followed inside one open. A caller who needs every hop paced passes `follow = false` and
  --- follows `Location` itself, as the [pacing guide](../../doc/guides/http-pacing.md#every-redirect-hop) shows. The
  --- same entry points that support `retry` also support `pace`. If the innermost open [`Signal.guard`] catches
  --- SIGHUP, SIGINT or SIGTERM during the wait, the wait ends and the call fails with "interrupted".
  ---
  --- An option of the wrong shape is a bug, so [`Http.open`] raises and names the option. This covers a wrong Lua
  --- type (integers do not accept numeric strings), a fractional number, or a value out of range. Every integer must
  --- be at least 0. `max_redirects` is at most 32767, and `low_speed_ns` is at most 65535 seconds. `retry` raises the
  --- same way, naming fields such as `opts.retry.attempts`, when attempts is below 1, statuses is not a non-empty
  --- list of integers from 100 to 599, or a span is below 0. So does a `pace` that [`Http.pacer`] did not make,
  --- naming `opts.pace`. A well-shaped value that cannot be sent is treated as data and returns `nil, err`. Examples
  --- are a method that is not an HTTP token, a header [`Fields.sendable`] refuses (a non-token name or a value with a
  --- control byte), and a URL that contains NUL or fails to parse.
  ---
  --- Each call takes its own record of these: [`Http.OpenOptions`],
  --- [`Http.GetOptions`], [`Http.RequestOptions`] and
  --- [`Http.DownloadOptions`], each with the fields only it reads.
  interface Options
    --- Request headers, name to value. A request sends `User-Agent: cosmic` unless a header here names its own
    --- `User-Agent`, in any case. An empty or blank value is sent empty, except for headers the request may add
    --- itself (`Accept`, `Accept-Encoding`, `Authorization`, `Content-Length`, `Content-Type`, `Expect`,
    --- `Proxy-Authorization`, `Proxy-Connection`, `User-Agent`), which are omitted instead. An empty `Connection` is
    --- also omitted.
    headers?: {string:string}
    --- Whether to follow redirects; true by default, false with `via`.
    follow?: boolean
    --- The most redirects followed, 10 by default.
    max_redirects?: integer
    --- Whether a final status of 400 or more fails instead of returning the response, like `curl -f`. False by
    --- default, so every status is returned for the caller to check. On failure, the [`Failure`] sets `code` to the
    --- status, and its message includes the method, the sent URL (escaped as [`Http.open`] escapes it), the status,
    --- and the start of the body (`GET http://a/x: status 410: gone`). Non-ASCII and control bytes in the body's
    --- start are written as `\\xHH`.
    fail_status?: boolean
    --- The schemes a redirect may lead to: "https" alone by default
    --- for an https URL, "http" and "https" for an http one.
    redirect_protocols?: {string}
    --- A unix address to send the request over in place of the network.
    via?: Net.Address
    --- Opens each of the request's connections in place of the
    --- network, from its host and port: see above.
    dial?: function(host: string, port: integer): (Net.Conn) | (nil, Failure)
    --- How long connecting may take, in nanoseconds; 30 seconds by
    --- default, and no limit of its own in a web page, which may ask the
    --- person before it connects.
    connect_timeout_ns?: integer
    --- How long the whole request may take, in nanoseconds, above 0, or [`Http.FOREVER`] for no limit. Every request
    --- must set it, so no request waits forever.
    timeout_ns: integer
    --- The transfer rate, in bytes per second, under which a request
    --- is too slow; 1 by default and 0 turns the check off.
    low_speed_bytes?: integer
    --- How long it may stay under `low_speed_bytes`, in nanoseconds; 60
    --- seconds by default.
    low_speed_ns?: integer
    --- True to accept an https server or https proxy without hybrid ML-KEM key exchange, including TLS 1.2. Its key
    --- exchange is classical, so a recorded transfer is open to a future quantum computer. False by default: the
    --- handshake fails, and the error names this option.
    classical?: boolean
    --- Whether to ask for a compressed body and decode it. The request sends `Accept-Encoding: zstd, gzip, deflate`
    --- unless `headers` sets its own Accept-Encoding, and the body is decoded according to the response's
    --- `Content-Encoding`. `deflate` accepts zlib (RFC 9110) or raw deflate; `identity` means no coding. A response
    --- with any other coding, or two of them, fails the open (returning nil and a failure, with the response closed).
    --- Corrupt data or trailing bytes after the compressed data fail the read, and the error names the coding. A read
    --- past `timeout_ns` also fails, even if the full body has arrived. `headers` stay as the server sent them, so
    --- Content-Length counts bytes before decoding. A download's `digests` check the bytes after decoding. False by
    --- default, so a body comes as the server sent it.
    decompress?: boolean
    --- Tests only: canned replies, one per connection, in place of the network. Every entry must be a string. With
    --- `retry`, each attempt continues from the entry after the previous attempt's last connection, including any
    --- followed redirects.
    script?: {string}
    --- The retry policy: see above. None by default, so a response of
    --- any status is returned at once.
    retry?: Retry
    --- The pacer that spaces requests out: see above. None by default.
    pace?: Pacer
    --- The CA roots to trust: "minimal", "mozilla", "none", or a list of
    --- the SHA-256 digests of roots this binary carries; when nil,
    --- [`Http.default_roots`].
    roots?: string | {string}
    --- Certificates to trust besides `roots`: PEM, or one DER. With
    --- `roots = "none"` these alone are trusted, and Mozilla's distrust
    --- dates and OneCRL, which come with the carried roots, may not be
    --- read.
    ca?: Codec.Bytes
    --- Public key pins, `sha256//<base64>`, one of which the server's key must match. Pins apply to the URL's origin,
    --- so a redirect to another origin fails.
    pin?: string | {string}
    --- A certificate and its key to present to an https server that asks
    --- for one (mutual TLS), as [`Tls.ClientOptions.identity`]: see above.
    identity?: Tls.Pair
    --- Whether to connect to public addresses alone, at each redirect
    --- too: see above. False by default.
    public_only?: boolean
    --- The hosts a request with `public_only` may reach at any address. Each entry is a name or an address and
    --- applies to every port; an entry with a port raises. Valid only with `public_only`.
    private_hosts?: {string}
    --- The HTTP version: "1.1" (the default) or "2" through [`cosmic.http.h2`]. Version "2" uses TLS with `h2` ALPN
    --- for https, and HTTP/2 from the first byte (h2c, prior knowledge) for http. Requests in the same run with the
    --- same origin and options share a connection, each on its own stream. An idle connection is kept for later
    --- requests, as in version 1.1. A request with a body does not share a connection in use, and a request with a
    --- streamed body opens a new connection. A connection where a response failed, timed out, or closed before its
    --- end is not reused. An [`Http.open`] response that is not read to its end holds its run's tasks until it is
    --- closed. Version "2" uses the proxy from the environment via CONNECT or SOCKS5, for http too. It raises with
    --- `script` (which holds HTTP/1.1 bytes) and refuses a Host header (the URL names the host). [`Http.open`] with
    --- version "2" runs in a task of [`Poll.run`]; [`Http.get`], [`Http.request`] and [`Http.download`] start a run
    --- when called outside one.
    version?: Version
  end

  --- What [`Http.Options.version`] names.
  enum Version
    "1.1"
    "2"
  end

  --- What [`Http.open`] takes: [`Http.Options`], a method and a body.
  record OpenOptions is Options
    --- The HTTP method, case-sensitive; GET, or POST when there is a `body`.
    method?: string
    --- The request body: a string, sent whole, or a [`Stream.Reader`], sent as it is read so only one chunk is held
    --- at a time. A Reader is read from a task of the request's [`Poll.run`] until its end, which ends the body.
    --- Using a Reader outside a task raises, and the caller is responsible for closing it. A Reader body uses
    --- `body_length` as its Content-Length (or sends without one), uses its own connection, and is sent once. A
    --- redirect that would resend it fails the request, and `opts.retry` with a Reader raises. If a read fails or
    --- raises, the request fails with that [`Failure`] after `http: cannot read the request's body`. With
    --- `body_length`, the chunk that reaches it is sent only after the next read ends the body. A Reader raises with
    --- "HEAD". The reading task ends when the transfer finishes or when the response from [`Http.open`] is closed, so
    --- close every response.
    body?: Codec.Bytes | Stream.Reader
    --- The length in bytes of a [`Stream.Reader`] `body`, sent as its
    --- Content-Length. A body that ends shorter, or reads longer, fails
    --- the request. Only with a Reader `body`; one with a string raises.
    body_length?: integer
  end

  --- What [`Http.get`] takes: [`Http.Options`] and a limit on the body.
  record GetOptions is Options
    --- The most bytes of the body it reads, 16 MiB by default.
    max_bytes?: integer
  end

  --- What [`Http.request`] takes: [`Http.Options`], a body and a limit on the response body.
  record RequestOptions is Options
    --- The request body: a string, sent whole, or a [`Stream.Reader`], sent as it is read so only one chunk is held
    --- at a time. A Reader is read from a task of the request's [`Poll.run`] until its end, which ends the body.
    --- Using a Reader outside a task raises, and the caller is responsible for closing it. A Reader body uses
    --- `body_length` as its Content-Length (or sends without one), uses its own connection, and is sent once. A
    --- redirect that would resend it fails the request, and `opts.retry` with a Reader raises. If a read fails or
    --- raises, the request fails with that [`Failure`] after `http: cannot read the request's body`. With
    --- `body_length`, the chunk that reaches it is sent only after the next read ends the body. A Reader raises with
    --- "HEAD". The reading task ends when the transfer finishes or when the response from [`Http.open`] is closed, so
    --- close every response.
    body?: Codec.Bytes | Stream.Reader
    --- The length in bytes of a [`Stream.Reader`] `body`, sent as its
    --- Content-Length. A body that ends shorter, or reads longer, fails
    --- the request. Only with a Reader `body`; one with a string raises.
    body_length?: integer
    --- The most bytes of the response's body it reads, 16 MiB by default.
    max_bytes?: integer
  end

  --- Options for [`Http.fetch`]; every field is optional.
  record FetchOptions
    --- The method: GET by default, POST where there is a body.
    method?: string
    --- Request headers, name to value.
    headers?: {string:string}
    --- The request body.
    body?: Codec.Bytes
    --- How long the whole request may take, in nanoseconds ([`Clock.seconds`]): 30 seconds by default. As for any other
    --- request, [`Http.FOREVER`] is no limit, and 0 raises.
    timeout_ns?: integer
    --- Whether a status of 400 or more fails: true by default.
    fail_status?: boolean
    --- Whether to connect to a public address alone, for a URL that is not trusted ([`Http.Options.public_only`]).
    public_only?: boolean
    --- Tests only: canned replies in place of the network ([`Http.Options.script`]).
    script?: {string}
  end

  --- What [`Http.download`] takes: [`Http.Options`] and the digests the
  --- body must have.
  record DownloadOptions is Options
    --- Expected body digests by [`Hash.Algorithm`] as hex in either case, such as `{ ["sha256"] = "..." }`. Each
    --- digest is computed while the body is written. If any digest does not match, the download fails, naming the
    --- algorithm, expected digest and actual digest, and leaves no file. An empty digest raises.
    digests?: {Hash.Algorithm:string}
    --- The maximum decoded body size, in bytes. A larger body fails the download and leaves no file. Defaults to 1
    --- GiB; `math.maxinteger` removes the limit.
    max_bytes?: integer
    --- The file's permission bits, minus the umask, as [`Fs.create`] takes them. Defaults to 0644 regardless of any
    --- existing file at the path; use [`Fs.output_mode`] to keep a replaced file's mode.
    mode?: integer
  end

  --- An open response and a [`cosmic.stream`] Reader of its body. `status`, `headers` and `url` (the effective URL
  --- after all redirects) are available when [`Http.open`] returns. `read` returns the body a chunk at a time,
  --- `false` at a clean end, and the same [`Failure`] again after a failure. `headers` is keyed by lowercased name.
  --- Repeated headers have their values joined with ", " (RFC 9110 5.3), except Set-Cookie, which joins with "\n"
  --- because its values may contain commas. `close` always succeeds and is idempotent, and a `<close>` variable
  --- closes the response when it leaves scope. Calling `read` after closing fails, and calling `sent` after closing
  --- raises.
  type Response = Response

  --- What [`Http.request`], [`Http.get`] and [`Http.fetch`] return: a status, a whole body, and headers. They are
  --- bundled into one value because most fallible functions here return one value, or nil and a [`Failure`].
  --- [`Http.download`] and [`Http.check_certificate`] return true, or nil and a Failure.
  record Reply
    --- The final response's HTTP status code, after any redirect taken.
    status: integer
    --- The whole body, as bytes.
    body: Codec.Bytes
    --- The response headers, keyed by lower-case name, as [`Response.headers`].
    headers: {string:string}
    --- Set only by [`Http.fetch`]: whether the body exceeded the read limit and was cut there. The other functions
    --- refuse a longer body.
    cut?: true
  end

  --- The [`Http.Options.timeout_ns`] of a request meant to run until it is
  --- closed (a stream of events): no limit on the whole request. The
  --- connect limit and the stall guard (`low_speed_bytes`) still hold.
  FOREVER: integer
end

Http.FOREVER = -1

--- Returns the roots that `opts.roots = "minimal"` trusts, as a fresh list of lower-case hex SHA-256 digests of each
--- root's DER. These are the CAs that issue for most of the web: Let's Encrypt, DigiCert, Sectigo, GlobalSign,
--- Google, Amazon and Microsoft. Only roots this binary carries are trusted. A root that Mozilla withdraws and a
--- refreshed binary drops is not trusted even if listed here.
function Http.minimal_roots(): {string}
  return Trust.minimal_roots()
end

local MS <const> = Clock.ms(1)
local SECOND <const> = Clock.seconds(1)

-- How an object of this module is made: see the note on objects in
-- cosmic/stream.tl.

--- The codings [`Http.Options.decompress`] asks for, best first.
local ACCEPTED <const> = "zstd, gzip, deflate"

--- Whether `head` begins a zlib stream (RFC 1950):
--- deflate's method, and a header that is a multiple of 31.
local function zlib_header(head: string): boolean
  local cmf, flg = head:byte(1, 2)
  if cmf == nil or flg == nil then return false end -- a lone byte: raw refuses it at finish
  return (cmf & 0x0f) == 8 and (cmf * 256 + flg) % 31 == 0
end

--- A Reader of `source` decoded from `coding` ("zstd", "gzip",
--- "x-gzip" or "deflate"). Its codec is made from the first bytes, so
--- a body with none (a HEAD's, a 204's, a 304's) is empty, not a
--- truncated stream.
local class DecodingReader is Stream.Reader
  source: Stream.Reader
  coding: string
  mut codec?: Compress.Stream
  --- Bytes held until there are two, to tell zlib from raw deflate.
  mut head: string
  mut ended: boolean
  --- The failure every read returns after the first, its kind kept.
  mut failed?: Failure
  --- When the whole request ends, nil for no limit.
  deadline?: integer
  skip?: function(DecodingReader, n: integer): (true) | (nil, Failure)

  --- Fails the reader for good, as every Reader here does after an error.
  function fail(self, why: string): Failure
    local failed = Failure.new(("http: cannot decode the %s body: %s"):format(self.coding, why))
    self.failed = failed
    local _, _ = self.source:close()
    return failed
  end

  --- Called before each step because decoding buffered bytes does not wait on I/O. Lets other tasks run and returns
  --- why the read ends, or nil. Past the request's deadline or in a cancelled task, the reader fails. A caught signal
  --- ends only the read.
  function held(self): Failure?
    if not Poll.in_task() and process.child_signal_caught() then
      return Failure.cancelled(Poll.INTERRUPTED)
    end
    give_way()
    local why: Failure
    local deadline = self.deadline
    if task_cancelled() then
      why = Failure.of_words(Poll.CANCELLED)
    elseif deadline ~= nil and Clock.monotonic_ns() >= deadline then
      why = Failure.timeout("http: the request took longer than opts.timeout_ns")
    else
      return nil
    end
    self.failed = why
    local _, _ = self.source:close()
    return why
  end

  --- The codec for the reader's coding, made from `head`, the body's
  --- first bytes.
  function start(self, head: string): (Compress.Stream) | (nil, Failure)
    if self.coding == "zstd" then return Compress.decoder("zstd") end
    if self.coding == "deflate" then
      return Compress.decoder(if zlib_header(head) then "zlib" else "raw" end)
    end
    return Compress.decoder("gzip")
  end

  --- What the codec gives for `chunk`: its output, possibly "".
  function feed(self, chunk: string, max_bytes: integer?): (string) | (nil, Failure)
    local codec = self.codec
    if codec == nil then
      self.head = self.head .. chunk
      if #self.head < 2 and not self.ended then return "" end
      local made, trouble = self:start(self.head)
      if made == nil then return nil, self:fail(tostring(trouble)) end
      codec = made
      self.codec = made
      chunk, self.head = self.head, ""
    end
    local out, trouble = codec:update(chunk, max_bytes)
    if out == nil then return nil, self:fail(tostring(trouble)) end
    return out
  end

  function read(self, max_bytes?: integer): (Codec.Bytes | false) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    while true do
      local codec = self.codec
      local pending = codec ~= nil and codec:pending()
      if self.ended and not pending then return false end
      local late = self:held()
      if late ~= nil then return nil, late end
      if pending then
        local out, trouble = self:feed("", max_bytes)
        if out == nil then return nil, trouble end
        if out ~= "" then return out end
      elseif codec ~= nil and codec:done() and codec:rest() ~= "" then
        -- Now, not at the end: the codec keeps every byte that follows.
        return nil, self:fail("bytes follow the compressed data")
      else
        local chunk, why = self.source:read()
        if chunk == nil then
          -- As in `held`, a caught signal ends the read alone.
          if Poll.in_task() or why.kind ~= "cancelled" then self.failed = why end
          return nil, why
        end
        if chunk == false then
          self.ended = true
          if codec == nil and self.head == "" then return false end
          -- A lone byte is too short for any coding: the codec it starts
          -- refuses it at finish, as it does any truncated body.
          if codec == nil then
            local out, trouble = self:feed("", max_bytes)
            if out == nil then return nil, trouble end
            codec = self.codec
          end
          if codec == nil then return nil, self:fail("no codec") end
          local last, trouble = codec:finish()
          if last == nil then return nil, self:fail(tostring(trouble)) end
          if codec:rest() ~= "" then
            return nil, self:fail("bytes follow the compressed data")
          end
          if last ~= "" then return last end
          return false
        end
        local out, trouble = self:feed(chunk, max_bytes)
        if out == nil then return nil, trouble end
        if out ~= "" then return out end
      end
    end
  end

  function close(self): (true) | (nil, Failure)
    local codec = self.codec
    if codec ~= nil then
      -- Frees the decoder now, not at collection.
      do local _ <close> = codec end
      self.codec = nil
    end
    return self.source:close()
  end
end

--- Returns `response` with its body decoded according to its Content-Encoding header, or `response` itself if none is
--- set. Closes `response` and returns nil and a reason if the encoding is unsupported or if more than one encoding is
--- listed. Multiple encodings are refused because a few bytes of one can expand to gigabytes of another that decodes
--- to nothing.
local function decoded(response: Response, deadline: integer?): Response?, string
  local named = response.headers["content-encoding"]
  if named == nil then return response, "" end
  local coding = ""
  for _, one in ipairs(Fields.members(named:lower())) do
    if one ~= "identity" then
      if one ~= "zstd" and one ~= "gzip" and one ~= "x-gzip" and one ~= "deflate" then
        local _, _ = response:close()
        return nil, ("http: cannot decode a body of Content-Encoding %q"):format(one)
      end
      if coding ~= "" then
        local _, _ = response:close()
        return nil, ("http: the response's Content-Encoding lists more than one coding, %s and %s; without " ..
          "opts.decompress the body comes as sent"):format(coding, one)
      end
      coding = one
    end
  end
  if coding == "" then return response, "" end
  local reader: DecodingReader = {
    source = response.body, coding = coding, codec = nil, head = "", ended = false, failed = nil,
    deadline = deadline, skip = nil,
  }
  response.body = reader
  return response, ""
end

--- The stack level `error` uses when [`ranged`] rejects `opts`. It steps past [`request_headers`], [`opened`] or
--- [`downloading`], and the public entry point to reach the entry point's caller. No call on that path is a tail
--- call, which would leave no level of its own.
local CALLER <const> = 5

--- Raises at the caller of the public entry point (`CALLER`), naming the
--- option `name`, for an `ns` outside 0 to `most_ns`.
local function ranged(ns: integer?, most_ns: integer, name: string)
  if ns ~= nil and (ns < 0 or ns > most_ns) then
    error(("http: opts.%s must be between 0 and %d"):format(name, most_ns), CALLER)
  end
end

--- Returns the default root set ("minimal" or "mozilla") for requests that do not specify one. Uses `COSMIC_CA_ROOTS`
--- when set, else the value `cosmic build --roots` recorded in this executable, else "minimal". Returns nil and a
--- [`Failure`] if either holds another value.
function Http.default_roots(): (string) | (nil, Failure)
  local roots, why = Trust.default_roots("http")
  if roots == nil then return nil, Failure.new(why) end
  return roots
end

--- Raises at `CALLER` for an `opts.pin` of the wrong shape: each pin is
--- `sha256//` and the base64 of 32 bytes, as [`Http.public_key_pin`]
--- makes it.
local function pins_checked(opts: Http.Options)
  local pin = opts.pin
  if pin == nil then return end
  local pins: {string}
  if type(pin) == "string" then
    pins = { pin }
  elseif type(pin) == "table" then
    pins = pin
  else
    error("http: opts.pin must be a string or a list of them", CALLER)
  end
  if #pins == 0 then
    error("http: opts.pin must hold a pin", CALLER)
  end
  for i = 1, #pins do
    local one = pins[i]
    if type(one) ~= "string" or #one ~= 52 or not one:match("^sha256//[%w+/]+=$") then
      error(("http: opts.pin[%d] must be sha256// and the base64 of 32 bytes, as Http.public_key_pin makes"):
          format(i), CALLER)
    end
  end
end

--- A retry policy with its defaults filled in.
local record Policy
  attempts: integer
  statuses: {integer:boolean}
  backoff_ns: integer
  max_wait_ns: integer
end

--- Returns `value` (the `opts.retry` span `name`), or `default` when nil. Raises at `level` if `value` is not an
--- integer of at least 0.
local function span_of(value: integer?, name: string, default: integer, level: integer): integer
  if value == nil then return default end
  if math.type(value) ~= "integer" or value < 0 then
    error(("http: opts.retry.%s must be an integer of at least 0"):format(name), level + 1)
  end
  return value
end

--- Returns `opts.retry` as a [`Policy`], or nil when unset. Raises at `level`, naming the option, if its shape is
--- invalid (`CALLER` when called from [`request_headers`], where the shape is checked).
local function retry_of(opts: Http.Options, level: integer): Policy?
  local given = opts.retry
  if given == nil then return nil end
  if type(given) ~= "table" then error("http: opts.retry must be a table", level) end
  local attempts = given.attempts
  if math.type(attempts) ~= "integer" or attempts < 1 then
    error("http: opts.retry.attempts must be an integer of at least 1", level)
  end
  local statuses: mut {integer:boolean} = {}
  local listed = given.statuses
  if listed == nil then
    statuses[429], statuses[503] = true, true
  else
    local bad = "http: opts.retry.statuses must be a list of one or more integers from 100 to 599"
    if type(listed) ~= "table" or #listed == 0 then error(bad, level) end
    for index = 1, #listed do
      local status = listed[index]
      if status == nil or math.type(status) ~= "integer" or status < 100 or status > 599 then
        error(bad, level)
      end
      statuses[status] = true
    end
  end
  local backoff = span_of(given.backoff_ns, "backoff_ns", SECOND, level)
  local max_wait = span_of(given.max_wait_ns, "max_wait_ns", 60 * SECOND, level)
  return { attempts = attempts, statuses = statuses, backoff_ns = backoff, max_wait_ns = max_wait }
end

-- The pacer [`Http.pacer`] makes. Its private state records when the last request started, once one has.
local class PacerObject is Http.Pacer
  interval_ns: integer
  mut started: boolean
  mut last_ns: integer
end

local function new_pacer(interval_ns: integer): PacerObject
  local made: PacerObject = { interval_ns = interval_ns, started = false, last_ns = 0 }
  return made
end

--- Returns a pacer that spaces requests `interval_ns` apart, to pass as [`Http.Options.pace`] with each request. A
--- pacer shares no global state and tracks only requests sent through itself, so make one per rate-limited API and
--- pass it to every call to that API.
---
--- For a loop over items, make one pacer before the loop and pass it with a `retry` to each call:
--- `local api = Http.pacer(Clock.ms(250))`, then
--- `Http.get(base .. id, { timeout_ns = Clock.seconds(30), pace = api, retry = { attempts = 3 } })`.
---
--- Each call and each retry attempt counts as one request to the pacer. Redirect hops followed inside one open are
--- not paced. To pace each hop, pass `follow = false` and follow `Location` by hand
--- ([guide](../../doc/guides/http-pacing.md#every-redirect-hop)). A request that fails to connect still counts as a
--- start, because the attempt loads the API. The first request through a pacer does not wait. Raises, naming
--- `interval_ns`, if it is not an integer of at least 0.
function Http.pacer(interval_ns: integer): Http.Pacer
  if math.type(interval_ns) ~= "integer" or interval_ns < 0 then
    error("http: pacer interval_ns must be an integer of at least 0", 2)
  end
  return new_pacer(interval_ns)
end

--- `opts.pace` as the PacerObject it is, or nil when there is none. Raises at
--- `level`, naming the option, for a value [`Http.pacer`] did not make.
local function pace_of(opts: Http.Options, level: integer): PacerObject?
  local given = opts.pace
  if given == nil then return nil end
  if given is PacerObject then return given end
  error("http: opts.pace must be made by Http.pacer", level)
end

--- The method and body a request sends, from the options of the call
--- that takes them.
local record Sent
  method?: string
  body?: Codec.Bytes | Stream.Reader
  --- A streamed body's length in bytes, as `opts.body_length` gives it.
  length?: integer
end

--- Returns whether `value` is nil, for fields that Teal requires but a Lua caller may omit.
local function absent(value: any): boolean
  return value == nil
end

--- Returns why a request with `method` and `headers` cannot be sent, or "": either `method` is not an HTTP token, or
--- [`Fields.sendable`] refuses a header line. This is the only check on a request's head, preventing CR or LF from
--- smuggling in another line.
local function unsendable(method: string?, headers: {string:string}): string
  if method ~= nil and not Fields.token(method) then
    return "invalid method: must be an HTTP token"
  end
  for name, value in pairs(headers) do
    local fine, why = Fields.sendable(name, value)
    if not fine then return tostring(why) end
  end
  return ""
end

--- Returns a fresh header table for `opts` (adding Accept-Encoding when `opts.decompress` is set), or nil and a
--- reason if the request cannot be sent. Raises at `CALLER` if an option has the wrong shape or is out of range.
--- `sent`, when given, holds the method and body.
local function request_headers(opts: Http.Options, sent?: Sent): {string:string}?, string
  if absent(opts.timeout_ns) or opts.timeout_ns == 0 then
    error("http: opts.timeout_ns is required: how long the whole request may take, in nanoseconds, above 0, " ..
        "or Http.FOREVER",
      CALLER - 1)
  end
  -- A Lua caller may pass a non-string despite the Teal type.
  if sent ~= nil and type(sent.method) ~= "nil" and type(sent.method) ~= "string" then
    error("http: the method must be a string", CALLER - 1)
  end
  local via = opts.via
  if via ~= nil then
    if via.kind ~= "unix" or type(via.path) ~= "string" then
      -- One level nearer than [`ranged`]'s, raised from here directly.
      error("http: opts.via must be a unix address, as Net.unix builds one", CALLER - 1)
    end
    if via.path == "" then return nil, "invalid unix_socket: empty" end
    if via.path!:find("\0", 1, true) ~= nil then
      return nil, "invalid unix_socket: contains a NUL byte"
    end
  end
  local streamed = false
  if sent ~= nil and sent.body ~= nil then
    local sending = sent.body
    streamed = type(sending) == "table" or type(sending) == "userdata"
    if not streamed and type(sending) ~= "string" then
      error("http: opts.body must be a string or a Stream.Reader", CALLER - 1)
    end
  end
  local length = sent and sent.length
  if length ~= nil then
    if not streamed then
      error("http: opts.body_length is for a Stream.Reader body; a string already has a length", CALLER - 1)
    end
    if math.type(length) ~= "integer" or length < 0 then
      error("http: opts.body_length must be an integer, 0 or more", CALLER - 1)
    end
  end
  if streamed then
    if not Poll.in_task() then
      error("http: a Stream.Reader opts.body needs a task of Poll.run", CALLER - 1)
    end
    if sent!.method == "HEAD" then
      error("http: a HEAD request sends no body", CALLER - 1)
    end
    if opts.retry ~= nil then
      error("http: opts.retry cannot resend a Stream.Reader opts.body", CALLER - 1)
    end
  end
  local dial = opts.dial
  if dial ~= nil then
    if type(dial) ~= "function" then
      error("http: opts.dial must be a function(host, port) that returns a Net.Conn", CALLER - 1)
    end
    if via ~= nil or opts.script ~= nil then
      error("http: opts.dial takes no opts.via or opts.script: each says where the request goes", CALLER - 1)
    end
    if not Poll.in_task() then
      error("http: opts.dial needs a task of Poll.run, in which the request waits", CALLER - 1)
    end
  end
  -- Only to raise at `CALLER`, which no deeper call can; [`opened`] reads
  -- the policy it uses.
  local _ = retry_of(opts, CALLER)
  local _ = pace_of(opts, CALLER)
  local identity = opts.identity
  if identity ~= nil and (type(identity) ~= "table" or type(identity.cert) ~= "string" or
      type(identity.key) ~= "string") then
    error("http: opts.identity must be a table of cert and key, PEM strings, as Tls.Pair", CALLER - 1)
  end
  if opts.roots ~= nil or opts.ca ~= nil then
    local _, untold = Trust.chosen(opts.roots, opts.ca, "http", CALLER - 1)
    if untold ~= "" then return nil, untold end
  end
  -- The caller's table, checked once, could change before a retry sends
  -- again, so the request sends a copy.
  local headers: mut {string:string} = {}
  local named = false
  for name, value in pairs(opts.headers or {}) do
    headers[name] = value
    if name:lower() == "accept-encoding" then named = true end
  end
  if opts.decompress == true and not named then headers["Accept-Encoding"] = ACCEPTED end
  local script = opts.script
  if script ~= nil then
    local listed = type(script) == "table"
    if listed then
      for _, entry in ipairs(script) do
        listed = listed and type(entry) == "string"
      end
    end
    if not listed then error("http: opts.script must be a list of strings", CALLER - 1) end
    if opts.version == "2" then
      error("http: opts.script takes no opts.version \"2\": its entries are the bytes of HTTP/1.1 responses", CALLER - 1)
    end
  end
  if opts.timeout_ns ~= Http.FOREVER then ranged(opts.timeout_ns, math.maxinteger, "timeout_ns") end
  ranged(opts.connect_timeout_ns, math.maxinteger, "connect_timeout_ns")
  ranged(opts.low_speed_ns, 65535 * SECOND, "low_speed_ns")
  pins_checked(opts)
  local unsent = unsendable(sent and sent.method, headers)
  if unsent ~= "" then return nil, unsent end
  return headers, ""
end

--- Returns `url` ready to send, or nil and a reason. Past the scheme and authority, each `%` not followed by two hex
--- digits becomes `%25`. (Python requests escapes every `%` when it finds one such; this keeps the escapes around
--- it.) Each byte in `escape_unsafe` is also escaped, so a URL without them is sent as written and an already-escaped
--- URL is not escaped again. A space or control byte in the authority is refused, naming it, because a host takes no
--- escapes. The scheme is parsed as curl parses it, with any number of slashes after `:`. A URL without a scheme
--- starts with its authority.
local function sendable(url: string): string?, string
  -- Nearly every URL: nothing in it to escape or refuse.
  if not url:find('[\0-\32\127-\255"<>\\^`{|}%%]') then return url, "" end
  local _, scheme_end = url:find("^[A-Za-z][A-Za-z0-9+.-]*:/*")
  local rest = url:find("[/?#]", (scheme_end or 0) + 1) or (#url + 1)
  local at = url:sub(1, rest - 1):find("[\0-\32\127]")
  if at ~= nil then
    local byte = url:byte(at)
    if byte == nil then return nil, "http: the URL holds a control byte" end
    local what = if byte == 32 then "a space" elseif byte == 0 then "a NUL" else ("control byte 0x%02x"):format(byte) end
    local user_end = url:find("@", at, true)
    if user_end ~= nil and user_end < rest then
      return nil, ("http: the URL holds %s at byte %d, in its user info; " ..
        "escape the user name or password with Url.escape"):format(what, at)
    end
    return nil, ("http: the URL holds %s at byte %d, in its host, where none is allowed"):format(what, at)
  end
  return url:sub(1, rest - 1) .. Fields.escaped(url:sub(rest)), ""
end

--- Returns how long a `Retry-After` header value asks to wait, in nanoseconds, or nil if it is neither delta-seconds
--- nor an HTTP date. A date in the past returns 0. The date reader is loaded here because cosmic.time pulls in
--- cosmic.fs, which a program that never sees a dated header does not need.
local function retry_after(text: string): integer?
  local value = String.trim(text)
  if value:find("^%d+$") then
    local digits = value:gsub("^0+(%d)", "%1")
    -- Nine digits is more seconds than any `max_wait_ns` a nanosecond
    -- count holds, and keeps the product below from overflowing.
    if #digits > 9 then return math.maxinteger end
    return (math.tointeger(tonumber(digits)) or 0) * SECOND
  end
  local Time = require("cosmic.time")
  local at, _ = Time.parse_http(value)
  if at == nil then return nil end
  return math.max(math.max(at, 0) - Clock.now_ns(), 0)
end

--- Returns how long to wait before retry number `retry` (1 for the first) for a response with `headers`. Uses
--- `Retry-After` when present and valid (which may exceed `policy.max_wait_ns`), else the backoff.
local function retry_wait(headers: {string:string}, retry: integer, policy: Policy): integer
  local text = headers["retry-after"]
  if text ~= nil then
    local asked = retry_after(text)
    if asked ~= nil then return asked end
  end
  local wait = policy.backoff_ns
  for _ = 2, retry do
    if wait > policy.max_wait_ns // 2 then return policy.max_wait_ns end
    wait = wait * 2
  end
  return math.min(wait, policy.max_wait_ns)
end

-- The longest stretch a wait sleeps before asking the guard again.
local PAUSE_SLICE <const> = 100 * MS

--- Waits `ns` nanoseconds in slices, returning true and "" when done. Returns false and "interrupted" immediately if
--- the innermost open [`Signal.guard`] has an unread signal (matching how an open or read behaves). Also returns
--- false and "interrupted" after a slice if the guard catches a signal or closes during the wait. In a task, other
--- tasks run during the wait, and a cancelled task returns false and [`Poll.CANCELLED`].
local function pause(ns: integer): boolean, string
  local guard = Innermost.active()
  local stamp = 0
  if guard ~= nil then
    local before = guard.state.read
    local _ = guard:cancelled()
    stamp = guard.state.read
    if stamp ~= before then return false, "interrupted" end
  end
  local began = Clock.monotonic_ns()
  local in_task = Poll.in_task()
  while true do
    local left = ns - (Clock.monotonic_ns() - began)
    if left <= 0 then return true, "" end
    local slice = math.min(left, PAUSE_SLICE)
    -- A task's wait ends early when the task is cancelled. A sleep of the
    -- thread resumes through signals, and ends early only where the system
    -- refuses it, which ends the pause.
    local slept, why = Clock.sleep(slice)
    if not slept and in_task then return false, why.message end
    if guard ~= nil then
      local _ = guard:cancelled()
      if guard.state.closed or guard.state.read ~= stamp then return false, "interrupted" end
    end
    if not slept then return true, "" end
  end
end

--- Waits out the remainder of `pacer`'s interval since its last start, ending as [`pause`] does, then records now as
--- its start. Returns false and a reason without marking a start if the wait is cut short.
local function take_turn(pacer: PacerObject): boolean, string
  if pacer.started then
    local left = pacer.interval_ns - (Clock.monotonic_ns() - pacer.last_ns)
    if left > 0 then
      local waited, why = pause(left)
      if not waited then return false, why end
    end
  end
  pacer.started, pacer.last_ns = true, Clock.monotonic_ns()
  return true, ""
end

--- Raises at the public entry point's caller if `opts` is missing or has an option of the wrong shape, because a Lua
--- caller is not type-checked. [`request_headers`] checks the rest, starting with `timeout_ns`.
local function stated(opts: Http.Options)
  if absent(opts) then
    error("http: opts is required, with timeout_ns: how long the whole request may take", 3)
  end
  -- Data the checker never saw may hold other types.
  local version, follow, most, headers = opts.version, opts.follow, opts.max_redirects, opts.headers
  if version ~= nil and version ~= "1.1" and version ~= "2" then
    error(("http: opts.version is \"1.1\" or \"2\", not %s"):format(tostring(version)), 3)
  end
  local low_bytes, low_ns = opts.low_speed_bytes, opts.low_speed_ns
  if opts.classical ~= nil and type(opts.classical) ~= "boolean" then
    error("http: opts.classical must be a boolean", 3)
  end
  if low_bytes ~= nil and (math.type(low_bytes) ~= "integer" or low_bytes < 0) then
    error("http: opts.low_speed_bytes must be an integer, 0 or more", 3)
  end
  if low_ns ~= nil and math.type(low_ns) ~= "integer" then
    error("http: opts.low_speed_ns must be an integer", 3)
  end
  if follow ~= nil and type(follow) ~= "boolean" then
    error("http: opts.follow must be a boolean", 3)
  end
  if most ~= nil and (math.type(most) ~= "integer" or most < 0 or most > 0x7fff) then
    error("http: opts.max_redirects must be between 0 and 32767", 3)
  end
  if headers ~= nil then
    if type(headers) ~= "table" then
      error("http: opts.headers must be a table", 3)
    end
    for name, value in pairs(headers) do
      if type(name) ~= "string" or type(value) ~= "string" then
        error("http: opts.headers must be a table mapping strings to strings", 3)
      end
    end
  end
  local public, hosts = opts.public_only, opts.private_hosts
  if public ~= nil and type(public) ~= "boolean" then
    error("http: opts.public_only must be a boolean", 3)
  end
  if public == true and (opts.dial ~= nil or opts.via ~= nil) then
    error("http: opts.public_only takes no opts.dial or opts.via: each says where the request goes", 3)
  end
  if hosts ~= nil then
    local listed = type(hosts) == "table" and public == true
    if listed then
      for _, host in ipairs(hosts) do
        -- One colon, or one past a bracket, is before a port.
        if type(host) ~= "string" or host == "" or host:find("^[^:]*:[^:]*$") ~= nil or host:find("]:", 1, true) ~= nil then
          listed = false
        end
      end
    end
    if not listed then
      error("http: opts.private_hosts must be a list of hosts with no port, beside opts.public_only", 3)
    end
  end
  local protocols = opts.redirect_protocols
  if protocols ~= nil then
    local listed = type(protocols) == "table" and #protocols > 0
    if listed then
      for _, scheme in ipairs(protocols) do
        if scheme ~= "http" and scheme ~= "https" then listed = false end
      end
    end
    if not listed then
      error("http: opts.redirect_protocols must be a list of one or more of \"http\" and \"https\"", 3)
    end
  end
end

--- Returns the failure for a response with status 400 or more under `opts.fail_status`, and closes `response`. The
--- message includes the method, URL, status and the start of the body, with control bytes and bytes past ASCII
--- escaped.
local function refused_status(response: Response, method: string, url: string): Failure
  local held <close>: Response = response
  local head, _ = Stream.read_up_to(held, 4096)
  local start = head or ""
  start = require("cosmic.http.h2_rules").shown(String.trim((start:gsub("%s+", " "))))
  local message = method .. " " .. require("cosmic.url").without_userinfo(url) .. ": status " .. tostring(response.status)
  if start ~= "" then message = message .. ": " .. start end
  return Failure.coded(message, response.status)
end

--- The request's method: the one named, else POST with a body and GET
--- with none.
local function method_of(sent: Sent?): string
  if sent == nil then return "GET" end
  return sent.method or (if sent.body ~= nil then "POST" else "GET" end)
end

--- Returns `value`, copying it if it is a list.
local function own(value: (string | {string})?): (string | {string})?
  if value == nil or value is string then return value end
  return { table.unpack(value) }
end

--- Builds the fetch options for the Teal client from `opts` and the `headers` that [`request_headers`] produced. Runs
--- once for all attempts and copies every caller table so the caller cannot change one while the request waits.
local function taken(opts: Http.Options, headers: {string:string}): (Fetch.Options) | (nil, Failure)
  -- An identity the TLS stack cannot present fails before anything is
  -- sent, whatever the URL's scheme.
  local identity = opts.identity
  if identity ~= nil then
    -- verify = false: no roots to load, so only the identity can fail.
    local _, unpresentable = require("cosmic.tls").client({ identity = identity, verify = false })
    if unpresentable ~= nil then
      return nil, Failure.new("invalid identity: " .. unpresentable.message)
    end
  end
  -- A redirect's Location names a host the socket may not serve.
  local follow = if opts.follow == nil and opts.via ~= nil then false else opts.follow end
  local schemes, via, hosts = opts.redirect_protocols, opts.via, opts.private_hosts
  return {
    version = opts.version, dial = opts.dial, via = if via ~= nil then { kind = via.kind, path = via.path } else nil end, script = nil, headers = headers, follow = follow, max_redirects = opts.max_redirects,
    redirect_protocols = if schemes ~= nil then { table.unpack(schemes) } else nil end, connect_timeout_ns = opts.connect_timeout_ns,
    timeout_ns = opts.timeout_ns, low_speed_bytes = opts.low_speed_bytes, low_speed_ns = opts.low_speed_ns,
    classical = opts.classical, roots = own(opts.roots), ca = opts.ca, pin = own(opts.pin),
    identity = if identity ~= nil then { cert = identity.cert, key = identity.key } else nil end,
    public_only = opts.public_only, private_hosts = if hosts ~= nil then { table.unpack(hosts) } else nil end,
    escape = sendable,
  }
end

--- Sends one request with an escaped `url` and `opts` from [`taken`].
local function fetched(url: string, opts: Fetch.Options, sent: Sent?): (Response) | (nil, Failure)
  local method = method_of(sent)
  local body = sent and sent.body
  -- A HEAD sends no body, and a POST always says how long its body is.
  if method == "HEAD" then
    body = nil
  elseif method == "POST" and body == nil then
    body = ""
  end
  local began = if Measured.tell ~= nil then Clock.monotonic_ns() else 0 end
  local got, why = require("cosmic.http.fetch").open(url, method, { body = body, length = sent and sent.length }, opts)
  local tell = Measured.tell
  if tell ~= nil then
    local at = require("cosmic.url").parse(url)
    tell("request", if at ~= nil then at.host else "" end, began, got == nil or got.status >= 400)
  end
  if got == nil then return nil, why end
  local response: Response = {
    status = got.status, headers = got.headers, url = got.url, script = opts.script, closed = false, body = got.body, skip = nil,
  }
  return response
end

--- Implements [`Http.open`] with `sent`'s method and body. Each public entry point that opens a request calls it
--- directly (`CALLER`).
local function opened(url: string, opts: Http.Options, sent: Sent?): (Response) | (nil, Failure)
  local escaped, refused = sendable(url)
  if escaped == nil then
    return nil, Failure.of_words(refused)
  end
  url = escaped
  local headers, unmade = request_headers(opts, sent)
  if headers == nil then
    return nil, Failure.of_words(unmade)
  end
  local policy = retry_of(opts, CALLER - 1)
  local pacer = pace_of(opts, CALLER - 1)
  local held, unmet = taken(opts, headers)
  if held == nil then return nil, unmet end
  -- Read once too: the caller may write to them while an attempt waits.
  local scripted = opts.script
  local replies = if scripted ~= nil then { table.unpack(scripted) } else nil end
  local decompress, fail_status = opts.decompress == true, opts.fail_status == true
  local attempt = 1
  -- The `opts.script` index where the next attempt starts. Each open starts its script over, so each attempt gets the
  -- entries after the previous attempt's last connection.
  local first = 1
  while true do
    if pacer ~= nil then
      local turned, why = take_turn(pacer)
      if not turned then return nil, Failure.of_words(why) end
    end
    local began = Clock.monotonic_ns()
    held.script = if replies ~= nil then require("cosmic.http.script").new(replies, first) else nil end
    local response, trouble = fetched(url, held, sent)
    if response == nil then
      return nil, trouble
    end
    local again = false
    if policy ~= nil and attempt < policy.attempts and policy.statuses[response.status] == true then
      local wait = retry_wait(response.headers, attempt, policy)
      if wait <= policy.max_wait_ns then
        local script = response.script
        if script ~= nil then first = first + script.opened end
        local _, _ = response:close()
        if wait > 0 then
          local waited, why = pause(wait)
          if not waited then return nil, Failure.of_words(why) end
        end
        again = true
      end
    end
    if not again then
      if decompress then
        local plain, why = decoded(response,
          if held.timeout_ns >= 0 then began + math.min(held.timeout_ns, Poll.MOST_NS) else nil end)
        if plain == nil then return nil, Failure.of_words(why) end
        response = plain
      end
      local one: OneRead = { source = response.body, closed = false, reading = false, cut = false, skip = nil }
      response.body = one
      if fail_status and response.status >= 400 then
        return nil, refused_status(response, method_of(sent), url)
      end
      return response
    end
    attempt = attempt + 1
  end
end

--- The most bytes of a body [`Http.request`] and [`Http.get`] read
--- when `opts.max_bytes` is not given.
local DEFAULT_MAX_BYTES <const> = 16 << 20

--- The same for [`Http.download`], whose body goes to the disk.
local DOWNLOAD_MAX_BYTES <const> = 1 << 30

--- Returns `given` (an `opts.max_bytes`) or `default`. Raises at the public entry point's caller if `given` is not an
--- integer of at least 0.
local function body_limit(given: integer?, default: integer): integer
  if given == nil then return default end
  if math.type(given) ~= "integer" or given < 0 then
    error("http: opts.max_bytes must be an integer of at least 0", 3)
  end
  return given
end

--- Why a body longer than `limit` is refused.
local function over(limit: integer): string
  return "http: the body is longer than opts.max_bytes, " .. String.counted(limit, "byte")
end

--- Returns whether the Content-Length of `response` is greater than `limit`. Returns false when `encoded` is true,
--- because Content-Length counts bytes before Content-Encoding is decoded. Also returns false for a HEAD `method` or
--- a 1xx, 204 or 304 status, whose Content-Length describes a body that is never sent (RFC 9110 8.6).
local function said_over(response: Response, limit: integer, encoded: boolean, method: string): boolean
  local status = response.status
  if encoded or method == "HEAD" or status // 100 == 1 or status == 204 or status == 304 then
    return false
  end
  local length = Fields.length_or_most(response.headers["content-length"] or "")
  return length ~= nil and length > limit
end

--- Reads the whole body of `response`, closes it and returns an [`Http.Reply`]. Returns nil and a [`Failure`] if
--- reading fails or the body exceeds `limit` bytes, reading at most one byte past `limit`. `encoded` and `method` are
--- passed to [`said_over`].
local function whole(response: Response, limit: integer, encoded: boolean, method: string): (Http.Reply) | (nil, Failure)
  -- A task killed as it reads leaves no connection behind.
  local held <close>: Response = response
  if said_over(held, limit, encoded, method) then
    local _, _ = response:close()
    return nil, Failure.new(over(limit))
  end
  local body, longer = Stream.read_at_most(response, limit)
  local _, _ = response:close()
  if body == nil then return nil, longer end
  if longer then return nil, Failure.new(over(limit)) end
  return { status = response.status, body = body, headers = response.headers }
end

--- Raises on invalid `opts` at the public entry point's caller, as [`opened`] does. A version 2 request checks its
--- options here, before entering its run, because a stack level inside the run would not reach the caller. Keeps the
--- same call depth to [`request_headers`] as [`opened`].
local function checked(opts: Http.Options, sent?: Sent)
  local _, _ = request_headers(opts, sent)
end

--- Runs `fetch()` in a [`Poll.run`] task, reusing the current task or run coroutine when present and starting a new
--- run otherwise ([`Poll.within`]).
local function within(fetch: function(): (Http.Reply) | (nil, Failure)): (Http.Reply) | (nil, Failure)
  local body: Http.Reply? = nil
  local failure: Failure? = nil
  Poll.within(function()
    body, failure = fetch()
  end)
  local got = body
  if got ~= nil then return got end
  return nil, failure or Failure.new("http: the request ended with no response")
end

--- Opens `url` and blocks until the final response's headers arrive. The body is not read yet. Call
--- `response:read(max_bytes)` until it returns `false` for a clean end, or use [`Http.request`] or [`Http.get`] to
--- read it all at once.
---
--- Past the host, `url` is sent with each invalid byte escaped as `%` and two uppercase hex digits, as Python
--- requests does. This covers spaces, control bytes, bytes past ASCII (UTF-8 bytes, so "é" becomes `%C3%A9`), and
--- `"` `<` `>` `\` `^` `` ` `` `{` `|` `}`. A `%` not followed by two hex digits is sent as `%25`. Everything else
--- goes as written: existing escapes stay as they are so an escaped URL is not escaped twice, and reserved bytes (`/`
--- `?` `#` `&` `=` `+` `:` `@` `;` `,` `$` `!` `'` `(` `)` `*` `[` `]`) keep the meaning you gave them. To include a
--- literal reserved byte or `%` (such as a file named "50% off?.txt"), pass each path segment or query value through
--- [`Url.escape`]. A space or control byte in the host or user info fails and names the byte; pass a user name or
--- password through [`Url.escape`].
---
--- Returns nil and a [`Failure`] on error. Its kind is "cancelled" when a caught signal stopped the request,
--- "timeout" when a [`Poll`] task wait ([`Poll.TIMEOUT`]) or a limit such as `opts.timeout_ns` expired, and "other"
--- otherwise.
function Http.open(url: string, opts: Http.OpenOptions): (Response) | (nil, Failure)
  stated(opts)
  local response, trouble = opened(url, opts, { method = opts.method, body = opts.body, length = opts.body_length })
  if response == nil then
    return nil, trouble
  end
  return response
end

--- Sends a GET request for `url` and reads the whole body, like [`Http.request`] with "GET". Escapes `url` and fails
--- on connection or protocol errors the same way [`Http.open`] does. A non-2xx status is not a failure; check
--- `result.status`. Use [`Http.request`] to send another method or a body.
function Http.get(url: string, opts: Http.GetOptions): (Http.Reply) | (nil, Failure)
  stated(opts)
  local limit = body_limit(opts.max_bytes, DEFAULT_MAX_BYTES)
  if opts.version == "2" then
    checked(opts)
    return within(function(): (Http.Reply) | (nil, Failure)
      local response, trouble = opened(url, opts, nil)
      if response == nil then return nil, trouble end
      return whole(response, limit, opts.decompress == true, "GET")
    end)
  end
  local response, trouble = opened(url, opts, nil)
  if response == nil then return nil, trouble end
  return whole(response, limit, opts.decompress == true, "GET")
end

--- Sends `method` to `url`, with `opts.body` when given, and reads the whole response (status, headers and body).
--- `method` is case-sensitive, as in HTTP ("PUT", "DELETE", "PATCH", ...). [`Http.open`] sends the same request but
--- reads the body a chunk at a time. Escapes `url` and fails on connection or protocol errors the same way
--- [`Http.open`] does. A non-2xx status is not a failure; check `result.status`. A body uses the `Content-Type`
--- header if given, or `application/x-www-form-urlencoded` otherwise, as curl sends it.
---
---     local put = assert(Http.request("PUT", "https://example.com/items/1",
---       { timeout_ns = Clock.seconds(30), headers = { ["Content-Type"] = "application/json" }, body = '{"n":1}' }))
---     local gone = assert(Http.request("DELETE", "https://example.com/items/1", { timeout_ns = Clock.seconds(30) }))
---     print(put.status, gone.status)
---
--- An empty `method`, or an `opts.body` with "HEAD", raises: the
--- request would not be the one asked for. A GET may carry a body (a
--- search API's query), sent as it is with the method named.
function Http.request(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
  stated(opts)
  if method == "" then
    error("http: Http.request's method is empty; pass one such as \"GET\" or \"PUT\"", 2)
  end
  if opts.body ~= nil and method == "HEAD" then
    error(("http: Http.request sends no body with %s"):format(method), 2)
  end
  local limit = body_limit(opts.max_bytes, DEFAULT_MAX_BYTES)
  local sent: Sent = { method = method, body = opts.body, length = opts.body_length }
  if opts.version == "2" then
    checked(opts, sent)
    return within(function(): (Http.Reply) | (nil, Failure)
      local response, trouble = opened(url, opts, sent)
      if response == nil then return nil, trouble end
      return whole(response, limit, opts.decompress == true, method)
    end)
  end
  local response, trouble = opened(url, opts, sent)
  if response == nil then return nil, trouble end
  return whole(response, limit, opts.decompress == true, method)
end

--- The most bytes of a body [`Http.fetch`] reads, which keeps what a program prints or returns within a reply.
local FETCH_BYTES <const> = 384 << 10

--- Fetches a page or API reply with no options required. It follows no redirects, fails on a status of 400 or more
--- (as `curl -f` does), and cuts a body past 384 KiB (setting `cut` in the reply).
---
---     local got = assert(Http.fetch("https://example.com/"))
---     print(got.status, #got.body)
---
--- A status failure includes the method, URL, status and the start of the body. Set `fail_status = false` to return
--- the reply instead when you need to read an error body. A 3xx response is returned with its `location` header; make
--- a new call to follow it. A URL without `http://` or `https://` fails so nothing goes in the clear when the scheme
--- is omitted. [`Http.request`] accepts every option of [`Http.Options`], refuses a body that is too long, and
--- follows redirects unless told not to.
function Http.fetch(url: string, opts?: Http.FetchOptions): (Http.Reply) | (nil, Failure)
  local o: Http.FetchOptions = opts or {}
  local full: Http.OpenOptions = { timeout_ns = o.timeout_ns or Clock.seconds(30), headers = o.headers,
    follow = false, fail_status = o.fail_status ~= false, public_only = o.public_only, script = o.script }
  stated(full)
  if url:find("^%a[%w+.-]*://") == nil then
    return nil, Failure.new("http: the URL does not start with http:// or https://")
  end
  local response, why = opened(url, full, { method = o.method, body = o.body })
  if response == nil then
    if why.code ~= nil and why.kind == "library" then
      return nil, Failure.coded(why.message .. "; give {fail_status = false} to read the response as a value", why.code)
    end
    return nil, why
  end
  -- A task killed as it reads leaves no connection behind.
  local held <close>: Response = response
  local body, cut = Stream.read_at_most(held, FETCH_BYTES)
  if body == nil then return nil, cut end
  return { status = held.status, headers = held.headers, body = body, cut = if cut then true else nil end }
end

--- An algorithm and the hex digest a download must have by it.
local record Given
  algorithm: Hash.Algorithm
  wanted: string
end

--- The level of a download's public entry point's caller, from
--- [`wanted_digests`], which `downloading` calls first.
local DIGESTS_CALLER <const> = 4

--- Every [`Hash.Algorithm`], ranked in the order a download checks
--- them, so the first mismatch reported is the same each time: sha256,
--- sha512 and sha3-256 first, then [`Hash.algorithms`]' order.
local DIGEST_RANKS <const>: mut {string:integer} = { ["sha256"] = 1, ["sha512"] = 2, ["sha3-256"] = 3 }
do
  local rank = 3
  for _, name in ipairs(Hash.algorithms) do
    if DIGEST_RANKS[name] == nil then
      rank = rank + 1
      DIGEST_RANKS[name] = rank
    end
  end
end

--- Returns the digests from `opts.digests` in [`DIGEST_RANKS`] order. Raises at the public entry point's caller on an
--- empty digest or an unknown [`Hash`] algorithm.
local function wanted_digests(opts: Http.DownloadOptions): {Given}
  local by: mut {Hash.Algorithm:string} = {}
  for algorithm, hex in pairs(opts.digests or {}) do
    if DIGEST_RANKS[algorithm] == nil then
      error(("http: opts.digests names %s, which is not a Hash.Algorithm"):format(tostring(algorithm)), DIGESTS_CALLER)
    end
    if hex == "" then
      error(("http: opts.digests[%q] must be a digest in hex, not empty"):format(algorithm), DIGESTS_CALLER)
    end
    by[algorithm] = hex:lower()
  end
  local out: mut {Given} = {}
  for algorithm, hex in pairs(by) do
    out[#out + 1] = { algorithm = algorithm, wanted = hex }
  end
  table.sort(out, function(a: Given, b: Given): boolean
    return assert(DIGEST_RANKS[a.algorithm]) < assert(DIGEST_RANKS[b.algorithm])
  end)
  return out
end

--- How many bytes of a download go to its file at once. The disk of a web page keeps each write as a transaction
--- ([`cosmic.volume`]), which costs far more than its bytes, and a network gives a few KB at a time.
local DOWNLOAD_PART <const> = 1 << 20

--- [`Http.download`]'s work.
local function downloading(url: string, path: string,
                           opts: Http.DownloadOptions, limit: integer): (true) | (nil, Failure)
  local record Check
    algorithm: Hash.Algorithm
    hex: string
    hashing: Stream.Hashing
  end
  local given: {Given} = wanted_digests(opts)
  local checks: mut {Check} = {}
  for _, pair in ipairs(given) do
    local hashing, trouble = Stream.hashing(pair.algorithm)
    if hashing == nil then return nil, trouble end
    checks[#checks + 1] = { algorithm = pair.algorithm, hex = pair.wanted, hashing = hashing }
  end
  -- Own both resources while a writer or a hasher may raise: a failed
  -- call must not leave a staged file waiting for garbage collection.
  local record Pending
    mut response?: Response
    mut file?: Stream.FileWriter
  end
  local pending: Pending = {}
  local _ <close> = Defer.new(function()
    local response, file = pending.response, pending.file
    if response ~= nil then local _, _ = response:close() end
    if file ~= nil then local _, _ = file:abort() end
  end)
  -- `opts` is checked here, so a refusal is raised at `CALLER`; the open
  -- goes through [`opened`], a level deeper, which finds nothing more to
  -- refuse.
  local _, _ = request_headers(opts)
  local response, open_trouble = opened(url, opts, nil)
  pending.response = response
  if response == nil then
    return nil, open_trouble
  end
  if response.status < 200 or response.status >= 300 then
    local status = response.status
    return nil, Failure.coded(require("cosmic.url").without_userinfo(url) .. ": HTTP " .. tostring(status), status)
  end
  if said_over(response, limit, opts.decompress == true, "GET") then
    return nil, Failure.new(over(limit))
  end
  local file, create_trouble = Stream.create(path, opts.mode)
  pending.file = file
  if file == nil then
    return nil, create_trouble
  end
  local sink: Stream.Writer = file
  for _, check in ipairs(checks) do
    sink = Stream.tee(sink, check.hashing)
  end
  -- One byte past the limit tells a body that ends at it from a longer one.
  local body = if limit == math.maxinteger then response else Stream.limit(response, limit + 1) end
  local copied = 0
  repeat
    local part, trouble = Stream.read_up_to(body, DOWNLOAD_PART)
    if part == nil then return nil, trouble end
    local wrote, write_trouble = sink:write(part)
    if not wrote then return nil, write_trouble end
    copied = copied + #part
  until #part < DOWNLOAD_PART
  local _, _ = response:close()
  pending.response = nil
  if copied > limit then return nil, Failure.new(over(limit)) end
  for _, check in ipairs(checks) do
    local digest, digest_trouble = check.hashing:digest()
    if digest == nil then
      return nil, digest_trouble
    end
    local hex = Codec.hex(digest)
    if hex ~= check.hex then
      return nil, Failure.mismatch(check.algorithm .. " mismatch: want " .. check.hex .. ", got " .. hex, path)
    end
  end
  local committed, commit_trouble = file:sync()
  if committed then committed, commit_trouble = file:close() end
  if not committed then
    return nil, commit_trouble
  end
  pending.file = nil
  return true
end

--- Raises on `opts.digests` at the public entry point's caller, as
--- [`downloading`] would, for a version 2 download that reads them in a
--- run.
local function digests_checked(opts: Http.DownloadOptions)
  local _ = wanted_digests(opts)
end

--- Downloads `url` to `path` as `curl -fLo` or `wget` does.
---
--- Streams to a fresh temporary file beside `path` using [`Stream.create`], so two downloads never share a file and a
--- planted symlink is never followed. Renames the temporary file into place only after the transfer is complete,
--- synced to disk and, if `opts.digests` is given, verified. A reader never sees a partial file at `path`. Fails on a
--- non-2xx status (after any redirects `opts.follow` took), a body longer than `opts.max_bytes`, or a checksum
--- mismatch. Removes the temporary file on every failure, including a signal caught by the innermost [`Signal.guard`]
--- ("interrupted"). Every read of the body checks the guard, including the final read that finds the body's end.
---
--- Returns `true`, or nil and a [`Failure`]. An HTTP status failure (like `curl -f`) has kind "library", `code` set
--- to the status, and message `url: HTTP 404` without the user info of `url`. A checksum mismatch has kind
--- "mismatch", path `path`, and a message naming the algorithm and both digests. Other failures keep their message,
--- with kind "cancelled" when a signal stopped the download and "timeout" when a limit expired, as in [`Http.open`].
function Http.download(url: string, path: string, opts: Http.DownloadOptions): (true) | (nil, Failure)
  stated(opts)
  local limit = body_limit(opts.max_bytes, DOWNLOAD_MAX_BYTES)
  if opts.version == "2" then
    checked(opts)
    digests_checked(opts)
    local done, failure: boolean?, Failure? = nil, nil
    Poll.within(function() done, failure = downloading(url, path, opts, limit) end)
    if done == true then return true end
    return nil, failure or Failure.new("http: the download ended with no result")
  end
  -- Not a tail call: `CALLER` counts this level.
  local done, failure = downloading(url, path, opts, limit)
  if not done then return nil, failure end
  return true
end

--- Checks whether the TLS stack reads `der` as one X.509 certificate, the same way it reads each CA root this binary
--- trusts. Returns true, or nil and a [`Failure`]. The stack never trusts a certificate it cannot read, so check a
--- set of roots with this before a binary carries it. Raises when there is no memory to read it.
function Http.check_certificate(der: string): (true) | (nil, Failure)
  local ok, why = x509.check_certificate(der)
  if not ok then return nil, Failure.new(why) end
  return true
end

--- Returns the public key pin of `cert`, one PEM or DER certificate. The pin has the form `opts.pin` and curl's
--- `--pinnedpubkey` take: `sha256//` and the base64 of the SHA-256 of its SubjectPublicKeyInfo. Returns nil and a
--- [`Failure`] if the TLS stack cannot read `cert` as exactly one certificate. Raises if there is no memory to read
--- it.
---
---     local pin = assert(Http.public_key_pin(assert(Fs.read("server.pem"))))
---     local got = assert(Http.get("https://internal.example/", { timeout_ns = Clock.seconds(30), pin = pin }))
function Http.public_key_pin(cert: string): (string) | (nil, Failure)
  local spki, why = x509.public_key(cert)
  if spki == nil then
    return nil, Failure.new(why)
  end
  return "sha256//" .. Codec.base64(Hash.sha256(spki))
end

return Http
