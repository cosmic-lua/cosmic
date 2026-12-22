-- HTTP/HTTPS at the Lua boundary, as the core (core/http.c, over curl,
-- c-ares and AWS-LC) provides it: one blocking call to open a
-- request and read its response's headers, then a handle that reads
-- the body in chunks. A fallible function returns `value, ""` on
-- success and `nil, err` on failure.
--- @kind binding

local type raw_socket = require("internal.cosmic.socket")

local record http
  -- One connection of a `dial` transfer, for its caller to carry.
  record Dialed
    -- The far end of the socketpair curl holds the other end of, as
    -- its connection: what curl sends is read from it, and what is
    -- written to it is the server's reply.
    socket: raw_socket.Socket
    -- The host of the URL the connection is for (a redirect's, once
    -- followed), as curl reads it; an IPv6 address normalised, without
    -- brackets, its zone, if any, after a `%`.
    host: string
    -- Its port, the scheme's default where the URL names none.
    port: integer
    -- curl's id for the connection, as [`connection_id`] and
    -- [`dials_closed`] name it.
    id: integer
  end

  -- Closed by `close`, by `__close` (a `<close>` variable) or by the
  -- collector; any method but `close` on a closed handle raises.
  record Handle
    userdata
    __close: function(Handle)

    -- The final response's status code.
    status: function(Handle): integer
    -- The effective URL: the one that was actually fetched, after
    -- every redirect `open`'s `follow` option let it take.
    url: function(Handle): string
    -- The final response's headers, by lowercased name; a repeated
    -- name's values joined with ", " (Set-Cookie's with "\n").
    headers: function(Handle): {string:string}
    -- One chunk of the body, at most `max_bytes` bytes (a default when
    -- omitted), and "". `nil, ""` at a clean end of body; `nil, err`
    -- on failure, and for a failure of curl's the code `open` names;
    -- `nil, "interrupted"` on a handle `open` waited for, while the
    -- innermost [`Signal.guard`] has caught a signal nothing has read,
    -- a chunk at hand or not.
    read: function(Handle, max_bytes?: integer): string?, string, string?
    -- What curl has written to a scripted transfer's connections so
    -- far; "" for one over the network. Raises if recording it ran
    -- out of memory.
    sent: function(Handle): string
    -- How many of a scripted transfer's canned replies curl has taken,
    -- one per connection it opened, a followed redirect's included; 0
    -- for a transfer over the network.
    connections: function(Handle): integer
    -- Whether the final response's headers are known, or the transfer
    -- is over: an `open` with `wait = false` is pumped until it is.
    ready: function(Handle): boolean
    -- Once ready: true and "", or, where the transfer failed before any
    -- header arrived, nil, why and the failure's code, as a waiting
    -- `open` returns.
    settled: function(Handle): boolean?, string, string?
    -- Whether `read` would pump first: no body held and
    -- the transfer not over. A paused transfer is resumed first, as
    -- `read` resumes it.
    waiting: function(Handle): boolean
    -- The connections a `dial` transfer opened since the last call,
    -- each now the caller's to carry; an empty list for any other, and
    -- for a closed handle, which this alone takes without raising.
    dials: function(Handle): {Dialed}
    -- A `body_stream` transfer's end of the socketpair curl reads the
    -- body from, once, now the caller's to write the body into and close
    -- at its end; nil for any other transfer, and after the first call.
    body_socket: function(Handle): raw_socket.Socket?
    -- Says the caller's streamed body failed: the end of its socket then
    -- fails the transfer, rather than end the body.
    fail_body: function(Handle)
    -- curl's id for the connection the transfer uses now, or used
    -- last (-1 before it has one), and whether the transfer goes on:
    -- once it is over, curl may give the connection to another.
    connection_id: function(Handle): integer, boolean
    close: function(Handle)
  end

  -- An interface, so [`cosmic.http`]'s own Options, which adds what only
  -- Teal reads, is one of these.
  interface Options
    -- The HTTP method, case-sensitive; GET, or POST when there is a `body`.
    method: string
    -- Request headers, name to value.
    headers?: {string:string}
    -- The request body, sent whole.
    body?: string
    -- Whether the body is read, as it comes, from a socketpair whose
    -- end [`body_socket`] hands to the caller; it is sent once, so a
    -- redirect that would send it again fails the request. Only with
    -- `wait = false` and no `body`, or the request fails.
    body_stream?: boolean
    -- A streamed body's length in bytes, sent as Content-Length; without
    -- it the body goes chunked. Only with `body_stream`.
    body_length?: integer
    -- Whether to follow redirects; true by default.
    follow?: boolean
    -- Whether `open` waits for the headers itself; true by default.
    -- False returns the handle at once, for a caller that waits
    -- through [`pump_fds`] and [`pump`] until `ready`, then `settled`.
    wait?: boolean
    -- The most redirects followed, 10 by default.
    max_redirects?: integer
    -- The schemes a redirect may lead to, "http" and "https" by default.
    redirect_protocols?: {string}
    -- How long connecting may take, in milliseconds; 30000 by default.
    connect_timeout_ms?: integer
    -- How long the whole request may take, in milliseconds; no limit by default.
    timeout_ms?: integer
    -- The transfer rate, in bytes per second, under which a request
    -- is too slow; 1 by default and 0 turns the check off.
    low_speed_bytes?: integer
    -- How many seconds it may stay under `low_speed_bytes`; 60 by default.
    low_speed_seconds?: integer
    -- Whether TLS takes a classical key exchange and TLS 1.2; false by
    -- default, which takes TLS 1.3 and the hybrid ML-KEM groups only.
    classical?: boolean
    -- The path of a unix domain socket to connect to in place of the
    -- network: the URL still gives the request line and the Host header.
    -- curl uses no proxy then and sends every redirect it follows
    -- through the same socket. A path longer than the system's
    -- `sun_path` (104 bytes on macOS, 108 on Linux) fails the request.
    unix_socket?: string
    -- Tests only: canned replies, one per connection, in place of the
    -- network. Every entry must be a string.
    script?: {string}
    -- An id, 1 to 2^24 - 1, for the function that opens the request's
    -- connections: each is one end of a socketpair, whose other end
    -- `dials` hands to the caller to carry, in place of the network.
    -- curl resolves no name, uses no proxy, and reuses a connection only
    -- for a later request with the same id, until [`dials_closed`] names
    -- it. Not with `unix_socket` or `script`, which fails the request.
    dial?: integer
    -- PEM certificates to verify the server, and an https proxy, against
    -- in place of the trust store. curl keys connection reuse and TLS
    -- session resumption on them, so no connection verified otherwise is
    -- reused. An empty one fails the request.
    ca_blob?: string
    -- CURLOPT_PINNEDPUBLICKEY: one or more `sha256//<base64>` joined by
    -- `;`, one of which the server's public key must hash to. An empty
    -- one, or one holding NUL, fails the request.
    pin?: string
    -- The client's identity, presented to the origin (not a proxy) that
    -- asks for one: `cert_blob` its PEM chain, leaf first, and
    -- `key_blob` the leaf's PEM private key. curl keys connection reuse
    -- and TLS session resumption on both. One without the other, or a
    -- pair Tls.client refuses (cosmic_tls_identity_chain), fails the
    -- request; curl is given the chain as the TLS stack writes it again.
    cert_blob?: string
    key_blob?: string
  end

  -- The trust store's certificates, as DER.
  record Roots
    -- The binary's own roots, each as the TLS stack reads it.
    carried: {string}
    -- Those $SSL_CERT_FILE added.
    extra: {string}
  end

  -- Blocks until the final response's headers have arrived (after
  -- every redirect `opts.follow` allows) and returns the handle and
  -- "", or `nil, err` once the request fails outright (a bad URL, a
  -- refused connection, a TLS failure, an option curl refuses, ...).
  -- An option of the wrong shape raises, naming it: a wrong Lua type
  -- (no numeric strings for the integers), a non-integer, or an
  -- integer out of range (below 0, `max_redirects` above 32767,
  -- `low_speed_seconds` above 65535). Data that cannot be sent as
  -- given returns `nil, err`: a URL holding NUL, a `unix_socket` that
  -- is empty or holds NUL. The method and header lines are not checked
  -- here: cosmic.http, the one caller, refuses a method that is no
  -- token and a line Fields.sendable refuses before it calls. While the
  -- innermost [`Signal.guard`] has caught a signal nothing has read, a
  -- waiting `open` returns `nil, "interrupted"`.
  --
  -- A request curl itself failed (not one refused up front, as above)
  -- also returns a third value naming the failure: "couldnt_connect"
  -- when it could not connect, "timed_out" when a time limit ran out,
  -- "failed" for any other.
  open: function(url: string, opts?: Options): Handle?, string, string?

  -- What the shared transfers wait on, for a caller that waits itself:
  -- the descriptors, the poll(2) events of each, and how long curl's
  -- timers let it wait, in milliseconds (-1: no limit).
  pump_fds: function(): {integer}, {integer}, integer

  -- Does what the shared transfers have to do now, without waiting:
  -- true and "", or nil and the failure of curl's multi handle.
  pump: function(): boolean?, string

  -- The ids of the `dial` connections curl closed since the last call:
  -- what carried each may close too.
  dials_closed: function(): {integer}

  -- Puts the connected stream socket `fd` in place of curl's end of the
  -- `dial` connection curl's `id` names, under curl's descriptor number,
  -- so curl reads and writes it itself. The caller first moves on to
  -- `fd` all curl wrote to its end, and calls this before the next
  -- pump. `fd` stays the caller's to close. False and why where curl
  -- has closed its end (EBADF) or `fd` cannot take its place.
  adopt: function(id: integer, fd: integer): boolean, string, integer

  -- The trust store `open` verifies a server against when given no
  -- `ca_blob`, made the first time it is wanted, and "", or `nil, err`
  -- when it cannot be made, as `open` would fail.
  roots: function(): Roots?, string

  -- The DER of the SubjectPublicKeyInfo of `cert`, one certificate as
  -- PEM or DER, and "", or `nil, err` when the TLS stack cannot read it
  -- as exactly one. Raises when there was no memory to read it.
  public_key: function(cert: string): string?, string

  -- True and "" when the TLS stack reads `der` as one X.509
  -- certificate, as it reads each CA root the binary carries; false
  -- and its reason when it does not. Raises when there was no memory
  -- to read it.
  check_certificate: function(der: string): boolean, string

  -- True and "" when `chain` (DER, the leaf first) chains to one of
  -- `anchors` (DER) at `at`, seconds since the epoch, and, when given,
  -- the leaf names DNS name `host` and is for code signing; false and
  -- why otherwise. Raises on a list of the wrong shape or length, and
  -- when there was no memory.
  verify_chain: function(chain: {string}, anchors: {string}, at: integer, host?: string,
    code_signing?: boolean): boolean, string

  -- Whether `signature` is one of `message` under the key of `cert`
  -- (DER): DER ECDSA or RSA PKCS #1 v1.5 over `digest`, or Ed25519 with
  -- `digest` "none". Raises on another digest.
  verify_signature: function(cert: string, digest: string, message: string, signature: string): boolean
end

return http
