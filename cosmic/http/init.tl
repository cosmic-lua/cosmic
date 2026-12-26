--- HTTP and HTTPS requests, typed: HTTP and HTTPS only, with no cookies
--- and no compressed transfer-encoding. HTTP/1.1 by default; HTTP/2
--- where [`Http.Options.version`] says "2". A compressed body
--- (`Content-Encoding`: zstd, gzip or deflate) is asked for and decoded
--- only when `opts.decompress` says so.
---
---     local got = assert(Http.get("https://example.com/", { timeout_ns = Clock.seconds(30) }))
---     if got.status // 100 ~= 2 then error("HTTP " .. tostring(got.status) .. ": " .. got.body) end
---     local put = assert(Http.request("PUT", "https://example.com/item",
---       { timeout_ns = Clock.seconds(30), headers = { ["Content-Type"] = "text/plain" }, body = "new" }))
---     local ok, trouble = Http.download(
---       "https://example.com/big.zip", "big.zip", { timeout_ns = Clock.minutes(10), digests = { ["sha256"] = "..." } })
---
--- Every request but [`Http.fetch`]'s states `timeout_ns`, how long the whole of it may take
--- ([`Http.FOREVER`] for a stream meant to run until it is closed): a
--- request left to wait for good is a fault no one sees.
---
--- [`Http.open`] blocks until the final response's headers have arrived
--- (following every redirect `opts.follow` allows) and hands back a
--- [`Response`] whose body is read a chunk at a time -- a
--- [`cosmic.stream`] Reader, so [`Stream.copy`], [`Stream.transform`] and the
--- rest take it as they take a file; [`Http.request`] reads the whole
--- body for the common case, with any method ([`Http.get`] for a GET),
--- and [`Http.download`] streams it straight to a file, verifying a
--- checksum while it goes. [`Http.fetch`] is the short form for a program
--- that reads one page or API reply as data.
---
--- A proxy that the environment names (`http_proxy`, `https_proxy`,
--- `all_proxy`, `no_proxy`) is used as curl uses it, with one exception.
--- A request to this machine (127/8, ::1, localhost and the names under
--- it) skips a proxy that is not on this machine, so the request and a
--- token in its headers do not leave the machine; with `follow`, each
--- redirect's own host decides. A proxy on loopback, such as a
--- sandbox's relay, is kept.
---
--- Over the network, a host that is a number and no address in full
--- (`127.1`, `0x7f000001`) is refused, as is an IPv6 address with a
--- zone. So is a name not in ASCII: write its punycode (`xn--`).
---
--- To call a rate-limited API in a loop, with [`Http.Options.retry`] and
--- [`Http.Options.pace`], see [the rate-limit guide](../../doc/guides/http-pacing.md).
---
--- In a task of [`Poll.run`] -- a server's handler, say -- a request waits
--- through the run, as [`cosmic.net`] waits: the other tasks go on
--- while it waits for the server, so a handler that calls another
--- service stalls no other connection, and a request to this program's
--- own server gets its response. A cancelled task's request ends with
--- [`Poll.CANCELLED`], and, as in [`cosmic.net`], a signal does not end
--- one. Anywhere else a request holds the thread until the response comes,
--- or a signal the innermost [`Signal.guard`] caught ends it.
---
--- The server is [`cosmic.http.server`], apart from this client so that a
--- program that only fetches does not carry a server.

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

--- A response's body, decoded where that was asked, read by one caller at
--- a time: a second read that waited would take the bytes of the
--- connection's next response, once this one is read to its end.
local class OneRead is Stream.Reader
  source: Stream.Reader
  mut closed: boolean
  --- A read is in progress.
  mut reading: boolean
  --- One never returned: it raised, or its task was killed. What it had
  --- taken of the body is not known.
  mut cut: boolean
  skip?: function(OneRead, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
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

  --- Ends a read, which returned where `reading` is false.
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

  --- The next chunk of the body, as [`Stream.Reader`] reads it; decoded
  --- when `opts.decompress` asked for it. One read at a time: a second
  --- that waited would take the bytes of the connection's next response,
  --- once this one is read to its end, so it is refused. A read that a
  --- raise or the end of its task cut short is the last: the next one
  --- closes the response and says so.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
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

  --- What the request wrote to its connections; for tests with a
  --- `script`. Raises after `close`.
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
    --- The most requests sent in all, the first included: at least 1.
    attempts: integer
    --- The statuses that are sent again, `{429, 503}` by default. At
    --- least one, each an integer from 100 to 599.
    statuses?: {integer}
    --- How long to wait before the first retry, in nanoseconds; 1
    --- second by default. Each retry waits twice as long as the one
    --- before, up to `max_wait_ns`.
    backoff_ns?: integer
    --- The longest one wait, in nanoseconds; 60 seconds by default.
    --- Also the longest `Retry-After` that is waited out.
    max_wait_ns?: integer
  end

  --- Spaces requests out: made by [`Http.pacer`], passed as
  --- [`Http.Options.pace`]. Its state is private to the module.
  interface Pacer
    --- The least time between the starts of two requests it lets through,
    --- in nanoseconds.
    interval_ns: integer
  end

  --- One request. `follow` defaults to true, `max_redirects` to 10;
  --- a followed 303, or a 301/302 after a POST, turns the request
  --- into a GET, as RFC 9110 says. `method` is case-sensitive, as
  --- HTTP's are, and defaults to GET, or POST when there is a `body`;
  --- [`Http.request`] takes the method as its first argument instead,
  --- and [`Http.get`] sends GET and no body.
  ---
  --- `redirect_protocols`, a list of "http" and "https", names the
  --- schemes a redirect may lead to (the start URL's own is not limited
  --- by it): `{"https"}` refuses a redirect to http, and the redirect
  --- refused fails the request. By default it is `{"https"}` for a URL
  --- that starts with https, so such a request never falls back to
  --- plaintext, and both for one that starts with http;
  --- `{"http", "https"}` lets an https request follow a redirect to
  --- http. An empty list or any other entry raises (`follow = false`
  --- is how to take no redirect).
  ---
  --- A redirect to another origin (another scheme, host or port than
  --- the URL it redirects from) drops every header of `headers` from that hop
  --- and every later one, a hop back to the first origin included, but
  --- Accept, Accept-Encoding, Accept-Language, Cache-Control,
  --- Content-Length, Content-Type, Range, User-Agent and each If-*, in
  --- any case: any other might be a credential (Authorization, Cookie,
  --- X-Api-Key, Signature and whatever an API names). A caller who must
  --- send one to the new origin passes `follow = false` and follows
  --- `Location` itself. A redirect to another origin that would send the
  --- request's body again -- a 307 or 308, or a 301 or 302 after a
  --- method other than POST -- fails the request instead: a body is the
  --- caller's for the origin it named (a token form, a client secret).
  ---
  --- [`Http.request`] and [`Http.get`] read at most `max_bytes` of the
  --- body (16 MiB by default; `math.maxinteger` lifts it): a longer one
  --- fails the request, unread past the limit, and one whose
  --- Content-Length says it is longer fails before any of it is read.
  --- With `decompress` the limit counts the decoded bytes.
  --- [`Http.download`] has a `max_bytes` of its own, 1 GiB by default,
  --- held the same way. [`Http.open`] takes none: its caller
  --- reads the body a chunk at a time. A response's headers are bounded
  --- to 300 KiB, past which the request fails.
  ---
  --- The headers are read as [`cosmic.http.message`] reads them: a
  --- response with a line that ends in a bare LF, a folded line, a
  --- control byte in a value, or both a Content-Length and a
  --- Transfer-Encoding fails the request. So does a Content-Length or
  --- Transfer-Encoding in `headers`, which the request writes itself,
  --- and a header named there twice in two cases.
  ---
  --- A connection whose response was read to its end is kept for the
  --- next request to the same server. One the server closed meanwhile is
  --- dialed again; one it closes just as a request goes is too, where
  --- the request is a GET, HEAD, OPTIONS, TRACE, PUT or DELETE. One of
  --- any other method fails, as the server may have acted on it, so it
  --- goes over a kept connection only within two seconds of the last
  --- response, and over a new one after. One with a Reader `body`, which
  --- is read once, always goes over a new one.
  ---
  --- While the innermost open [`Signal.guard`] has caught SIGHUP, SIGINT or SIGTERM
  --- that nothing has read, an open fails with "interrupted", and so
  --- does every `read` of a body, data at hand or not, so the guard
  --- alone ends a download whose body never makes it wait. The signal
  --- stays the guard's to read. In a task of [`Poll.run`] what a signal
  --- means is the run's to say, as for a socket: a task's request ends
  --- when the task is cancelled, not at the signal itself.
  ---
  --- The addresses of the host's name are raced ([`Net.dial`]), and the
  --- next is tried where the server drops one in the TLS handshake.
  --- A connection not made within `connect_timeout_ns` (default 30
  --- seconds) fails, and so does a transfer that moves fewer than
  --- `low_speed_bytes` (default 1) per second for `low_speed_ns`
  --- (default 60 seconds) straight; 0 turns either check off.
  --- `timeout_ns` bounds the whole request, and every request states
  --- it ([`Http.FOREVER`] for no bound): one without it raises.
  --- `digests` is read only by [`Http.download`].
  ---
  --- In a program that runs in a web page, the browser makes an https
  --- request, by its own rules: it checks the certificate, follows
  --- redirects itself, and lets the page read only what the site lets
  --- other origins read. The key exchange is the browser's choice too, as
  --- with `classical`. One with `roots`, `ca`, `pin` or `identity` is made
  --- by [`Net.dial`] instead, which reaches what the page can connect to,
  --- and one held by `public_only` fails. The proxies of the environment
  --- are not used there.
  ---
  --- `via`, a unix address ([`Net.unix`]), sends the request over the
  --- socket file at its path instead of the network. The URL still gives
  --- the request line and the Host header, so `http://docker/containers/json`
  --- over `Net.unix("/var/run/docker.sock")` asks for `/containers/json` of
  --- host `docker`; its scheme must be http or https, and no name is
  --- resolved. A proxy is never used. Only kind "unix" is taken: any
  --- other address raises, naming `via`; an empty `path` returns `nil, err`.
  --- The path must fit the system's `sun_path` (104 bytes on macOS, 108
  --- on Linux), or the request fails; a sandboxed process also needs
  --- the socket permitted, as [`Net.connect`] to a unix address does.
  --- With `via`, `follow` defaults to false, since a `Location` names a
  --- host the socket may not serve; `follow = true` follows redirects, each
  --- one through the same socket, wherever its URL points. A request over
  --- the socket is HTTP/1.1 by default, as one with `dial` is: its connection is kept
  --- for a later request to the same path and URL origin, a kept one the
  --- server closes is made again under the same rules, and the headers
  --- are held to the same grammar. A response whose request `body` is
  --- still going out holds a [`Poll.run`] it was opened in until the body
  --- has gone, the request's time is up, or the response is closed.
  ---
  --- `dial` opens each of the request's connections in place of the
  --- network: it is called with the URL's host (lowercased, an IPv6
  --- address without its brackets), never resolved, and its port (the
  --- scheme's default where the URL names none), and returns a
  --- [`Net.Conn`] in the clear that reaches them, or nil and why: a
  --- tailnet node's `dial`, a [`cosmic.netstack`] stack's, or a
  --- connection through a relay. The request goes over it,
  --- with TLS for an https URL, and the rest of these options hold as
  --- they do over the network: the server's certificate is verified
  --- against the URL's host, and a followed redirect calls `dial` again
  --- for the host and port it names, whatever they are. No proxy is
  --- used, and no name is resolved. The connection is the request's to
  --- close. By default one whose response is read to its end is kept for a later
  --- request of the same [`Poll.run`], as one over the network is, with
  --- the same `dial` function to the same host and port, with the same
  --- `classical`, `roots`, `ca`, `pin` and `identity`, which then dials nothing: so make the
  --- function once, and pass it to each request, rather than a new one
  --- per request. No request without `dial`, or with another function,
  --- takes it.
  ---
  --- A request with `dial` is made in a task of [`Poll.run`]: anywhere
  --- else it raises, as it does with `via` or `script` beside it, or a
  --- `dial` that is no function. A dial that fails, or raises, fails the
  --- request with its [`Failure`], its message after
  --- `http: cannot dial <host> port <port>`. `connect_timeout_ns` bounds
  --- the dial and an https URL's handshake together, and a dial still
  --- running then, or when `timeout_ns` ends the request, is cancelled.
  --- A connection that fails while the response comes fails the open or
  --- the body's read with its [`Failure`], after
  --- `http: the connection to <host> port <port> failed`. A 304 is
  --- never followed, whatever its Location. The low-speed check counts
  --- what is sent once the connection has taken 16 KiB of it, or all of
  --- a body up to 64 KiB.
  ---
  --- `public_only` is for a URL that is not trusted, such as one a user
  --- gave: each connection, a redirect's too, goes to a public address or
  --- fails the request, as [`Net.DialOptions.public_only`] says. The check
  --- is of the address dialed, not of a lookup before it. `private_hosts`
  --- names the hosts it does not hold for, which may be at any address: a
  --- request to an internal service lists that service, and no redirect
  --- leads it to another. A proxy the environment names makes the
  --- connection itself, so a request to any other host that would go
  --- through one fails; `dial` and `via` say themselves where the request
  --- goes, so either with `public_only` raises. A connection made without
  --- the check is never reused for a request that needs it.
  ---
  --- `script` is for tests: instead of connecting anywhere, the Nth
  --- connection opened (one request each) reads `script[N]` as the
  --- server's whole reply, and the `sent` of a [`Http.Response`] returns what was written.
  --- Over https that reply is the server's side of the TLS handshake,
  --- which a canned one cannot complete, but it can carry a certificate
  --- to see how it is verified.
  ---
  --- `roots`, `ca` and `pin` choose whom an https server, and an https
  --- proxy, is trusted as. `roots` names the CA roots: "minimal"
  --- ([`Http.minimal_roots`]), "mozilla", every root this binary carries
  --- (Mozilla's root store), "none", or a list of roots this binary
  --- carries by the SHA-256 of their DER, as hex (a `:` between bytes is
  --- taken, as Mozilla's store prints them). With no `roots` a request
  --- trusts [`Http.default_roots`]: "minimal", unless `COSMIC_CA_ROOTS`
  --- or `cosmic build --roots` says "mozilla". The certificates
  --- $SSL_CERT_FILE names are trusted with any of these but "none".
  --- `ca`, PEM (one certificate or more) or one DER certificate, is
  --- trusted besides them, and alone with "none": it is how a private
  --- CA, or one server's own certificate, is pinned in code. A request
  --- that chooses roots this way never reuses a connection or a TLS
  --- session verified against other roots.
  --- `pin`, one `sha256//<base64>` or a list of them, is a public key
  --- pin: the server's key must hash to one of them
  --- ([`Http.public_key_pin`] makes one from a certificate), or the
  --- request fails. A `ca` the TLS stack cannot read, or a choice that
  --- leaves nothing to trust, returns `nil, err`.
  ---
  --- `identity`, a [`Tls.Pair`], is the certificate an https server that
  --- asks for one (mutual TLS) is shown: `cert` the PEM chain, leaf
  --- first, and `key` the leaf's PEM private key, read as [`Tls.client`]
  --- reads one. Only the URL's origin is shown it, a redirect back to it
  --- included: not a proxy, nor a redirect to another origin. A request
  --- presenting no identity, or another, never reuses a connection or
  --- a TLS session one presenting it made; a session made with one is
  --- not resumed at all. A pair [`Tls.client`] would refuse returns
  --- `nil, err` before anything is sent.
  ---
  --- `retry` sends the request again when the response's status is one
  --- of `retry.statuses` (429 and 503 by default) and attempts are left:
  --- the response is closed unread and the whole request goes again,
  --- body and all, whatever its method, since those statuses say the
  --- server did not act on it. [`Http.open`], [`Http.get`],
  --- [`Http.request`] and [`Http.download`]
  --- all do it. The wait before a retry is the response's `Retry-After`
  --- when it has one this module reads (a number of seconds, or an HTTP
  --- date, a date in the past being no wait), else `retry.backoff_ns`,
  --- doubled with each retry and capped at `retry.max_wait_ns`. A
  --- `Retry-After` longer than `max_wait_ns` is not waited out: that
  --- response is returned as it is. So is the last response when the
  --- attempts run out, as a non-2xx status is not a failure here. A
  --- request that fails (`nil` and why) is not retried. While the
  --- innermost open [`Signal.guard`] catches SIGHUP, SIGINT or SIGTERM during a
  --- wait, the wait ends and the call fails with "interrupted".
  ---
  --- `pace`, a [`Http.pacer`], spaces requests out: each request sent
  --- with it, every `retry` attempt included, first waits until the
  --- pacer's `interval_ns` has passed since the last request that pacer
  --- let start, then marks its own start. The pacer is the caller's to
  --- share: one passed to many calls spaces all of them, and across hosts
  --- if the caller passes it so; one per rate-limited API is the expected
  --- use. A `retry`'s own wait counts toward the interval, so a retried
  --- request waits the longer of the two, not their sum. A request
  --- that fails to connect still counts as a start. Each call and each
  --- retry attempt is paced, not each redirect hop followed inside one
  --- open. A caller who needs every hop paced
  --- passes `follow = false` and follows `Location` itself, as the
  --- [pacing guide](../../doc/guides/http-pacing.md#every-redirect-hop)
  --- shows. The same entry points as `retry` pace. The wait ends as a
  --- retry's does: the call fails with "interrupted" when the innermost open
  --- [`Signal.guard`] catches SIGHUP, SIGINT or SIGTERM during it.
  ---
  --- An option of the wrong shape is a bug, and [`Http.open`] raises
  --- for it, naming the option: a value of the wrong Lua type (the
  --- integers take no numeric strings), a number with a fraction, or
  --- one out of range. Every integer must be at least 0;
  --- `max_redirects` is at most 32767 and `low_speed_ns` at most
  --- 65535 seconds. A `retry` raises the same way, naming
  --- `opts.retry.attempts` and the like: attempts below 1, statuses not
  --- a list of one or more integers from 100 to 599, or a span below 0.
  --- So does a `pace` that [`Http.pacer`] did not make, naming `opts.pace`.
  --- A value of the right shape that cannot be sent as given is data,
  --- returned as `nil, err`: a method that is no HTTP token, a header
  --- line [`Fields.sendable`] refuses (a name that is no token, a value
  --- holding a control byte), a URL holding NUL or one that does not parse.
  ---
  --- Each call takes its own record of these: [`Http.OpenOptions`],
  --- [`Http.GetOptions`], [`Http.RequestOptions`] and
  --- [`Http.DownloadOptions`], each with the fields only it reads.
  interface Options
    --- Request headers, name to value. A request sends `User-Agent: cosmic`
    --- unless a header here names its own `User-Agent`, in any case. An
    --- empty or blank value is sent empty, but a header the request may
    --- add itself (`Accept`, `Accept-Encoding`, `Authorization`,
    --- `Content-Length`, `Content-Type`, `Expect`, `Proxy-Authorization`,
    --- `Proxy-Connection`, `User-Agent`) is then not sent, and an empty
    --- `Connection` neither.
    headers?: {string:string}
    --- Whether to follow redirects; true by default, false with `via`.
    follow?: boolean
    --- The most redirects followed, 10 by default.
    max_redirects?: integer
    --- Whether a final status of 400 or more fails, as `curl -f` does,
    --- in place of returning it: the [`Failure`] has the status as its
    --- `code`, and its message the method, the URL, the status and the
    --- start of the body (`GET http://a/x: status 410: gone`), the URL as it
    --- was sent, escaped as [`Http.open`] escapes it. False by
    --- default, which returns every status for the caller to check.
    --- The body's start is ASCII there: any other byte, and a control
    --- byte, is written `\\xHH`.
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
    --- How long the whole request may take, in nanoseconds, above 0;
    --- [`Http.FOREVER`] for no limit. Every request states it, so that
    --- none waits for good unseen.
    timeout_ns: integer
    --- The transfer rate, in bytes per second, under which a request
    --- is too slow; 1 by default and 0 turns the check off.
    low_speed_bytes?: integer
    --- How long it may stay under `low_speed_bytes`, in nanoseconds; 60
    --- seconds by default.
    low_speed_ns?: integer
    --- True to take an https server, or https proxy, that offers no
    --- hybrid ML-KEM key exchange, over TLS 1.2 too: its key exchange is
    --- classical, so a recording of the transfer is open to a future
    --- quantum computer. False by default, which fails such a handshake,
    --- the error naming this option.
    classical?: boolean
    --- Whether to ask for a compressed body and decode it: the request
    --- carries `Accept-Encoding: zstd, gzip, deflate` unless `headers`
    --- names an Accept-Encoding of its own, and the body is read through
    --- the coding the response's `Content-Encoding` names. `deflate` is
    --- read as zlib (RFC 9110) or, as servers also send it, raw deflate;
    --- `identity` is no coding. A response that names any other coding,
    --- or two of them, fails the open (nil and why, the response closed).
    --- Corrupt data, or bytes after the compressed data, fail the read,
    --- naming the coding. A read past `timeout_ns` fails too, though all
    --- of the body has come. `headers` stay as the server
    --- sent them, so a Content-Length counts the bytes before decoding;
    --- a download's `digests` are of the bytes after it.
    --- False by default, so a body comes as the server sent it.
    decompress?: boolean
    --- Tests only: canned replies, one per connection, in place of the
    --- network. Every entry must be a string. With `retry`, an attempt
    --- reads on from the entry after the last connection the one before
    --- it opened, a followed redirect's included.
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
    ca?: string
    --- Public key pins, `sha256//<base64>`, one of which the server's
    --- key must match. They are the URL's origin's: a redirect to
    --- another origin fails.
    pin?: string | {string}
    --- A certificate and its key to present to an https server that asks
    --- for one (mutual TLS), as [`Tls.ClientOptions.identity`]: see above.
    identity?: Tls.Pair
    --- Whether to connect to public addresses alone, at each redirect
    --- too: see above. False by default.
    public_only?: boolean
    --- The hosts a request with `public_only` may reach at any address,
    --- each a name or an address, which holds for every port; one with a
    --- port raises. Only with `public_only`.
    private_hosts?: {string}
    --- The HTTP version: "1.1", the default; or "2",
    --- through [`cosmic.http.h2`]: TLS that must choose
    --- `h2` by ALPN for https, and HTTP/2 from the first byte (h2c, prior
    --- knowledge) for http. Requests of one run with the same origin and
    --- options share a connection, each on a stream of its own, and one
    --- with none on it is kept for a later request, as version 1.1 keeps
    --- its. A request with a body joins no connection in use, and one
    --- with a streamed body goes on a new connection. A connection on
    --- which a response failed, timed out or was closed before its end
    --- serves no later request. An [`Http.open`] response not read to its
    --- end holds its run's tasks until it is closed.
    --- It goes through the proxy that the environment names, by CONNECT
    --- or SOCKS5, for http too. It raises with `script`, which holds the
    --- bytes of HTTP/1.1, and refuses a Host header (the URL names the
    --- host). [`Http.open`] with it runs in a task of [`Poll.run`];
    --- [`Http.get`], [`Http.request`] and [`Http.download`] start a run
    --- where they are called outside one.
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
    --- The request body: a string, sent whole, or a [`Stream.Reader`],
    --- sent as it reads, so that no more than a chunk of it is held at a
    --- time. A Reader is read from a task of the request's [`Poll.run`]
    --- (a request with one made outside a task raises), to its end, which
    --- ends the body; it stays the caller's to close. Its body goes with
    --- `body_length` as its Content-Length, or without one, on a
    --- connection of its own, and is sent once: a redirect that would
    --- send it again fails the request, and `opts.retry` with one raises.
    --- A read that fails, or raises, fails the request with its
    --- [`Failure`], after `http: cannot read the request's body`; with
    --- `body_length`, the chunk that reaches it is sent only once the
    --- read after it ends the body. With "HEAD" a Reader raises. The task reading
    --- it ends with the transfer, or when the response from
    --- [`Http.open`] is closed: close each one.
    body?: string | Stream.Reader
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

  --- What [`Http.request`] takes: [`Http.Options`], a body and a limit on
  --- the response's.
  record RequestOptions is Options
    --- The request body: a string, sent whole, or a [`Stream.Reader`],
    --- sent as it reads, so that no more than a chunk of it is held at a
    --- time. A Reader is read from a task of the request's [`Poll.run`]
    --- (a request with one made outside a task raises), to its end, which
    --- ends the body; it stays the caller's to close. Its body goes with
    --- `body_length` as its Content-Length, or without one, on a
    --- connection of its own, and is sent once: a redirect that would
    --- send it again fails the request, and `opts.retry` with one raises.
    --- A read that fails, or raises, fails the request with its
    --- [`Failure`], after `http: cannot read the request's body`; with
    --- `body_length`, the chunk that reaches it is sent only once the
    --- read after it ends the body. With "HEAD" a Reader raises. The task reading
    --- it ends with the transfer, or when the response from
    --- [`Http.open`] is closed: close each one.
    body?: string | Stream.Reader
    --- The length in bytes of a [`Stream.Reader`] `body`, sent as its
    --- Content-Length. A body that ends shorter, or reads longer, fails
    --- the request. Only with a Reader `body`; one with a string raises.
    body_length?: integer
    --- The most bytes of the response's body it reads, 16 MiB by default.
    max_bytes?: integer
  end

  --- What [`Http.fetch`] may be told; every field may be left out.
  record FetchOptions
    --- The method: GET by default, POST where there is a body.
    method?: string
    --- Request headers, name to value.
    headers?: {string:string}
    --- The request body.
    body?: string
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
    --- The digests the body must have, as hex in either case, by
    --- algorithm: any [`Hash.Algorithm`], as `{ ["sha256"] = "..." }`.
    --- Each is computed while the body is written and must match, or the
    --- download fails naming the algorithm, the digest wanted and the one
    --- got, leaving no file. An empty digest raises.
    digests?: {Hash.Algorithm:string}
    --- The longest body it takes, in bytes, decoded; a longer one fails
    --- the download, leaving no file. 1 GiB by default;
    --- `math.maxinteger` lifts it.
    max_bytes?: integer
    --- The file's permission bits, less the umask, as [`Fs.create`] takes them; 0644 when nil, whatever file was at
    --- the path ([`Fs.output_mode`] is what keeps a replaced file's).
    mode?: integer
  end

  --- An open response, and a [`cosmic.stream`] Reader of its body.
  --- `status`, `headers` and `url` (the effective URL, after every
  --- redirect taken) are already known when [`Http.open`] returns them;
  --- `read` pulls the body a chunk at a time, `false` at its clean
  --- end and the same [`Failure`] again after a failure. `headers` is keyed
  --- by lowercased name, and a name the response repeats has its
  --- values joined with ", " (RFC 9110 5.3) -- Set-Cookie's, which may
  --- hold commas themselves, with "\n" instead. `close` always
  --- succeeds and is idempotent, a `<close>` variable closes the
  --- response when it goes out of scope, and a `read` after either
  --- fails. `sent` after close raises.
  type Response = Response

  --- What [`Http.request`], [`Http.get`] and [`Http.fetch`] return: a status, a whole
  --- body, and headers, bundled into one value since most fallible
  --- functions here return one value, or nil and a [`Failure`].
  --- [`Http.download`] and [`Http.check_certificate`] return true, or
  --- nil and a Failure.
  record Reply
    --- The final response's HTTP status code, after any redirect taken.
    status: integer
    --- The whole body, as bytes.
    body: string
    --- The response headers, keyed by lower-case name, as [`Response.headers`].
    headers: {string:string}
    --- Of [`Http.fetch`] alone: whether the body was longer than the most it reads, and cut there. The others refuse
    --- a longer body.
    cut?: true
  end

  --- The [`Http.Options.timeout_ns`] of a request meant to run until it is
  --- closed (a stream of events): no limit on the whole request. The
  --- connect limit and the stall guard (`low_speed_bytes`) still hold.
  FOREVER: integer
end

Http.FOREVER = -1

--- The roots `opts.roots = "minimal"` trusts: those of the CAs that
--- issue for most of the web (Let's Encrypt, DigiCert, Sectigo,
--- GlobalSign, Google, Amazon, Microsoft), by the SHA-256 of each
--- root's DER as lower-case hex, in a list of the caller's own. Only
--- those this binary carries are trusted, so a root Mozilla withdraws,
--- and a refreshed binary drops, is not trusted for being listed here.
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

  --- Asked before each step, since one that decodes bytes already here
  --- waits for nothing: lets the run's other tasks go on, and says why
  --- the read ends, if it does. Past the request's deadline or in a
  --- cancelled task the reader fails; a caught signal ends the read alone.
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

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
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

--- `response` with its body decoded from the coding its
--- Content-Encoding names, or nil and why when that is none this reads,
--- or it names two (the response is closed then). `response` itself when
--- it names none. Two are refused because a few bytes of the one could
--- hold gigabytes of the other, which itself decodes to nothing.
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
        return nil, ("http: the response's Content-Encoding names more than one coding, %s and %s; without " ..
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

--- The level `error` raises a refusal of `opts` at from [`ranged`]:
--- past [`request_headers`], the local function that called it ([`opened`]
--- or [`downloading`]) and the public entry point that called that
--- itself, at the entry point's caller. No call on that path is a tail
--- call, which would leave no level of its own.
local CALLER <const> = 5

--- Raises at the caller of the public entry point (`CALLER`), naming the
--- option `name`, for an `ns` outside 0 to `most_ns`.
local function ranged(ns: integer?, most_ns: integer, name: string)
  if ns ~= nil and (ns < 0 or ns > most_ns) then
    error(("http: opts.%s must be between 0 and %d"):format(name, most_ns), CALLER)
  end
end

--- The roots a request that names none trusts, "minimal" or "mozilla":
--- `COSMIC_CA_ROOTS` when it is set, else what `cosmic build --roots`
--- recorded in this executable, else "minimal". Nil and a [`Failure`]
--- when either names anything else.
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

--- `value`, a span of `opts.retry` called `name`, or `default` when nil;
--- raises at `level` for one that is no integer or is below 0.
local function span_of(value: integer?, name: string, default: integer, level: integer): integer
  if value == nil then return default end
  if math.type(value) ~= "integer" or value < 0 then
    error(("http: opts.retry.%s must be an integer of at least 0"):format(name), level + 1)
  end
  return value
end

--- `opts.retry` as a [`Policy`], or nil when there is none. Raises, naming
--- the option, for one of the wrong shape, at `level` (`CALLER` when the
--- caller is one function below [`request_headers`], which is where the
--- shape is checked).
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

-- The pacer [`Http.pacer`] makes. Its state is fields no caller is told
-- of: when its last request started, once one has.
local class PacerObject is Http.Pacer
  interval_ns: integer
  mut started: boolean
  mut last_ns: integer
end

local function new_pacer(interval_ns: integer): PacerObject
  local made: PacerObject = { interval_ns = interval_ns, started = false, last_ns = 0 }
  return made
end

--- A pacer that spaces requests `interval_ns` apart, to pass as
--- [`Http.Options.pace`] with each request. Nothing is shared behind it:
--- a pacer waits on the requests sent through itself alone, so make one
--- per rate-limited API and pass it to every call to that API.
---
--- A loop over items makes one pacer before it and passes it, with a
--- `retry`, to each call: `local api = Http.pacer(Clock.ms(250))`, then
--- `Http.get(base .. id, { timeout_ns = Clock.seconds(30), pace = api, retry = { attempts = 3 } })`.
---
--- A call and each of its retry attempts is one request to a pacer; the
--- redirect hops followed inside one open are not paced; to pace each,
--- pass `follow = false` and follow `Location` by hand
--- ([guide](../../doc/guides/http-pacing.md#every-redirect-hop)). A
--- request that fails to connect still counts as a start, since the
--- attempt loads the API. The first request through a pacer does not
--- wait. Raises, naming `interval_ns`, for one that is not an integer of
--- at least 0.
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
  body?: string | Stream.Reader
  --- A streamed body's length in bytes, as `opts.body_length` gives it.
  length?: integer
end

--- Whether `value` is nil: of what the types say is there, which a Lua
--- caller may leave out.
local function absent(value: any): boolean
  return value == nil
end

--- Why a request of `method` with `headers` cannot be sent as given, or
--- "": a method that is no token, or a header line [`Fields.sendable`]
--- refuses. This is the one check of a request's head: a CR or LF would
--- smuggle in another line.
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

--- The headers a request of `opts` sends, in a table no one else holds,
--- with the Accept-Encoding that `opts.decompress` asks for; or nil and
--- why where the request cannot be sent. Raises at `CALLER` for an option
--- of the wrong shape or out of range. `sent`, when given, is the method
--- and body.
local function request_headers(opts: Http.Options, sent?: Sent): {string:string}?, string
  if absent(opts.timeout_ns) or opts.timeout_ns == 0 then
    error("http: opts.timeout_ns is required: how long the whole request may take, in nanoseconds, above 0, " ..
        "or Http.FOREVER",
      CALLER - 1)
  end
  -- What the types say is a string, a Lua caller may make another value.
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
      error("http: opts.body_length is for a body that is a Stream.Reader; a string's is its own", CALLER - 1)
    end
    if math.type(length) ~= "integer" or length < 0 then
      error("http: opts.body_length must be an integer, 0 or more", CALLER - 1)
    end
  end
  if streamed then
    if not Poll.in_task() then
      error("http: a Stream.Reader opts.body is sent from a task of Poll.run", CALLER - 1)
    end
    if sent!.method == "HEAD" then
      error("http: a HEAD request sends no body", CALLER - 1)
    end
    if opts.retry ~= nil then
      error("http: opts.retry would send the body again, which a Stream.Reader opts.body cannot be", CALLER - 1)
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

--- `url` as it is sent, or nil and why: past its scheme and
--- authority, each `%` not followed by two hex digits is written `%25`
--- (requests, finding one, writes every `%` so; this keeps the escapes
--- around it), and each byte `escape_unsafe` holds is escaped, so a URL
--- holding none of them is sent as written and one escaped already is
--- not escaped again. A space or control byte in the authority is
--- refused, naming it: a host takes no escape. The scheme is read as curl
--- reads it, with any number of slashes after its `:`, and a URL with
--- none starts with its authority.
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
        "a user name or password goes in through Url.escape"):format(what, at)
    end
    return nil, ("http: the URL holds %s at byte %d, in its host, which holds none"):format(what, at)
  end
  return url:sub(1, rest - 1) .. Fields.escaped(url:sub(rest)), ""
end

--- How long a `Retry-After` header value asks to wait, in nanoseconds, or
--- nil when it is neither delta-seconds nor an HTTP date. A date in the
--- past is 0. The date reader is loaded here, for cosmic.time brings in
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

--- How long to wait before retry number `retry` (1 for the first) of a
--- response with `headers`: its `Retry-After` when it has one that
--- reads, which may exceed `policy.max_wait_ns`, else the backoff.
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

--- Waits `ns`, in slices: true and "" once it has, or false and
--- "interrupted" at once where the innermost open [`Signal.guard`] has
--- caught a signal nothing has read yet, as an open or a read refuses
--- then, and as soon as it catches one or closes during the wait, asked
--- after each slice. In a task the other tasks go on meanwhile, and a
--- cancelled task's pause returns false and [`Poll.CANCELLED`].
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

--- Waits out what is left of `pacer`'s interval since its last start, ending
--- as [`pause`] does, then marks now as its start. False and why, and no
--- start marked, when the wait was cut short.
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

--- Raises, blaming the caller of a public entry point, where `opts` is
--- missing or holds an option of the wrong shape: a Lua caller is not
--- type-checked. [`request_headers`] holds the rest, `timeout_ns` first.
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

--- The failure of a response whose status is 400 or more, for
--- `opts.fail_status`: the method, URL, status and the start of the body
--- with its control bytes and those past ASCII escaped. Closes `response`.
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

--- `value`, a list copied.
local function own(value: (string | {string})?): (string | {string})?
  if value == nil or value is string then return value end
  return { table.unpack(value) }
end

--- What the client in Teal takes of `opts`, checked, and of `headers`,
--- which [`request_headers`] made of them: once for every attempt, and with
--- no table of the caller's, who may write to one while the request
--- waits.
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

--- One request sent: `url` escaped, and `opts` as [`taken`]
--- made them.
local function fetched(url: string, opts: Fetch.Options, sent: Sent?): (Response) | (nil, Failure)
  local method = method_of(sent)
  local body = sent and sent.body
  -- A HEAD sends no body, and a POST always says how long its is.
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

--- [`Http.open`]'s work, which each public entry point that opens
--- calls itself (`CALLER`), sending `sent`'s method and body.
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
  -- The entry of `opts.script` the attempt starts at: every open starts
  -- its script over, so each is handed the entries after the last
  -- connection of the one before.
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

--- `given`, an `opts.max_bytes`, or `default`; raises at the caller
--- of the public entry point for one that is no integer of at least 0.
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

--- Whether the Content-Length of `response` says that its body is longer
--- than `limit`. `encoded` says the body is decoded from a
--- Content-Encoding, whose Content-Length counts the bytes before
--- decoding. That of a response to `method` HEAD, or of a 1xx, 204 or
--- 304, names a body that is never sent (RFC 9110 8.6), so it says
--- nothing.
local function said_over(response: Response, limit: integer, encoded: boolean, method: string): boolean
  local status = response.status
  if encoded or method == "HEAD" or status // 100 == 1 or status == 204 or status == 304 then
    return false
  end
  local length = Fields.length_or_most(response.headers["content-length"] or "")
  return length ~= nil and length > limit
end

--- `response`'s whole body, read and closed, as [`Http.Reply`]; nil and
--- a [`Failure`] for one that fails to read or is longer than `limit`
--- bytes, read no further than the byte past it. `encoded` and `method`
--- are [`said_over`]'s.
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

--- Raises a refusal of `opts` at the public entry point's caller, as
--- [`opened`] would: a version 2 request checks its options here, before
--- the run it opens in, since a level counted inside the run would not
--- reach the caller. A level of its own for [`request_headers`], as
--- [`opened`] is.
local function checked(opts: Http.Options, sent?: Sent)
  local _, _ = request_headers(opts, sent)
end

--- `fetch()` in a task of [`Poll.run`]: where it is called, in a task or
--- a run's coroutine, else in a run of its own ([`Poll.within`]).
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

--- Opens `url`, blocking until the final response's headers arrive.
--- The body is not read yet -- call `response:read(max_bytes)` until it
--- returns `false` for a clean end, or use [`Http.request`] (or
--- [`Http.get`]) to read it all at once.
---
--- Past its host, `url` is sent with each byte a URL never holds
--- literally written as `%` and two uppercase hex digits -- a space,
--- a control byte, a byte past ASCII (UTF-8's, so "é" goes as `%C3%A9`),
--- and `"` `<` `>` `\` `^` `` ` `` `{` `|` `}`, as Python requests
--- escapes them -- and a `%` not followed by two hex digits as `%25`.
--- Everything else goes as written: an escape already there, so an
--- escaped URL is not escaped twice, and every reserved byte (`/` `?`
--- `#` `&` `=` `+` `:` `@` `;` `,` `$` `!` `'` `(` `)` `*` `[` `]`), whose
--- meaning in the URL is the caller's. So a name meant literally that
--- may hold a reserved byte or a `%` (a file named "50% off?.txt") goes
--- in through [`Url.escape`], a path segment or query value at a time.
--- A space or control byte in the host or user info fails, naming
--- the byte; a user name or password goes in through [`Url.escape`].
--- A failure is nil and a [`Failure`]: of kind "cancelled" when a caught
--- signal stopped it, "timeout" when the wait of a
--- [`Poll`] task ran out ([`Poll.TIMEOUT`]) or a limit such as
--- `opts.timeout_ns` did, else "other".
function Http.open(url: string, opts: Http.OpenOptions): (Response) | (nil, Failure)
  stated(opts)
  local response, trouble = opened(url, opts, { method = opts.method, body = opts.body, length = opts.body_length })
  if response == nil then
    return nil, trouble
  end
  return response
end

--- Sends a GET for `url` and reads the whole body: [`Http.request`]
--- with "GET", `url` escaped as [`Http.open`] escapes it. Fails on a
--- connection or protocol error the same way [`Http.open`] does; a
--- non-2xx status is not itself a failure here -- check
--- `result.status`. [`Http.request`] sends any method, and a body.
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

--- Sends `method` to `url`, with `opts.body` when given, and reads the
--- whole response: its status, headers and body. `method` is
--- case-sensitive, as HTTP's are ("PUT", "DELETE", "PATCH", ...);
--- [`Http.open`] is the same request with its body read a chunk at a
--- time, and escapes `url` as this does. Fails on a connection or
--- protocol error the same way [`Http.open`] does; a non-2xx status is
--- not itself a failure here -- check `result.status`. A body goes
--- with the `Content-Type` its headers name, or
--- `application/x-www-form-urlencoded` without one, as curl sends it.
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
  if method == nil or method == "" then -- checked: compare_disjoint
    error("http: Http.request's method is empty; name one, as \"GET\" or \"PUT\"", 2)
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

--- One page or API reply as data, with no options needed: it follows no redirect, fails on a status of 400 or more, as
--- `curl -f` does, and cuts a body past 384 KiB (`cut` in the reply says so).
---
---     local got = assert(Http.fetch("https://example.com/"))
---     print(got.status, #got.body)
---
--- The failure of a status holds the method, URL, status and the start of the body; `fail_status = false` returns the
--- reply instead, for a program that reads an error's body. A 3xx is returned, its `location` header with it: a program
--- that follows it makes a new call. A URL that does not say `http://` or `https://` fails, so that nothing goes in the
--- clear for want of a word. [`Http.request`] is the same with every option of [`Http.Options`], and refuses a
--- body that is too long. It follows redirects unless told not to.
function Http.fetch(url: string, opts?: Http.FetchOptions): (Http.Reply) | (nil, Failure)
  local o: Http.FetchOptions = opts or {}
  local full: Http.OpenOptions = { timeout_ns = o.timeout_ns or Clock.seconds(30), headers = o.headers,
    follow = false, fail_status = o.fail_status ~= false, public_only = o.public_only, script = o.script }
  stated(full)
  if url:find("^%a[%w+.-]*://") == nil then
    return nil, Failure.new("http: " .. require("cosmic.url").without_userinfo(url) .. " names no scheme: give an http or https URL")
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

--- The digests a download is held to, from `opts.digests`, in
--- [`DIGEST_RANKS`]' order. Raises, blaming the public entry point's
--- caller, on an empty digest or an algorithm [`Hash`] does not know.
local function wanted_digests(opts: Http.DownloadOptions): {Given}
  local by: mut {Hash.Algorithm:string} = {}
  for algorithm, hex in pairs(opts.digests or {}) do
    if DIGEST_RANKS[algorithm] == nil then
      error(("http: opts.digests names %s, which is no Hash.Algorithm"):format(tostring(algorithm)), DIGESTS_CALLER)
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
  local copied, trouble = Stream.copy(body, sink)
  local _, _ = response:close()
  pending.response = nil
  if copied == nil then
    return nil, trouble
  end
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

--- Downloads `url` to `path` as `curl -fLo` or `wget` would.
---
--- It streams to a fresh temporary file beside `path`
--- ([`Stream.create`]'s, so two downloads never share one and a planted
--- symlink is never followed) and renames it into place only once the
--- transfer is complete, synced to disk and, when `opts.digests` is
--- given, verified: a reader never sees a partial file at the final name. Fails on a non-2xx status (a
--- redirect `opts.follow` already took does not count), a body longer
--- than `opts.max_bytes` or a checksum mismatch, and removes the temporary file on every failure, a signal
--- the innermost [`Signal.guard`] caught ("interrupted") included: every
--- read of the body asks the guard, the last one, which finds the body's
--- end, among them.
---
--- It returns `true`, or nil and a [`Failure`]. An HTTP rejection,
--- a status `curl -f` fails on too, is of kind "library", its `code` the status and its message
--- `url: HTTP 404`, less the user info of `url`. A checksum mismatch is of kind "mismatch", its path
--- `path` and its message naming the algorithm and both digests. Other failures keep their words, of kind
--- "cancelled" where a signal stopped it and
--- "timeout" where a limit ran out, as [`Http.open`] gives them.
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

--- Whether the TLS stack reads `der` as one X.509 certificate, as it
--- reads each CA root this binary trusts: true, or nil and a
--- [`Failure`]. A certificate it cannot read is one it would never
--- trust, so a set of roots is worth checking with this before a binary
--- carries it. Raises when there was no memory to read it.
function Http.check_certificate(der: string): (true) | (nil, Failure)
  local ok, why = x509.check_certificate(der)
  if not ok then return nil, Failure.new(why) end
  return true
end

--- The public key pin of `cert`, one certificate as PEM or DER, as
--- `opts.pin` and curl's `--pinnedpubkey` take it: `sha256//` and the
--- base64 of the SHA-256 of its SubjectPublicKeyInfo. Nil and a
--- [`Failure`] when the TLS stack cannot read `cert` as exactly one
--- certificate. Raises when there was no memory to read it.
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
