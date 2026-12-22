--- The sandbox relay's serving core: the only way out of a program held
--- by a [`cosmic.sandbox`] policy with `connect`, an HTTP CONNECT and a
--- SOCKS5 listener whose requests it matches against the policy's `connect`
--- grants, resolves, checks and connects, and then carries bytes for. It
--- runs in the tasks of one [`Poll.run`]: a connection leaves through the
--- `connect` it is given, which is handed only addresses the relay has
--- checked. The relay parses what the untrusted program sends, and the
--- sandbox's relay may connect anywhere its checks allow, so these checks
--- are the only ones between the program and the network.
---
--- Each connection is decided in this order, and the decision is one line
--- on the relay's log, naming the remedy of a refusal
--- ("not granted: --connect api.github.com:443"):
---
--- 1. The request is read by [`internal.cosmic.relay_wire`]'s readers. Within the
---    `head` timeout and `header_bytes`, or it is refused saying so.
--- 2. A host that is a name must be named by a grant of `host:port`, or of
---    `*:port`, `host:*` or `*:*`; the host matches exactly, as the reader
---    wrote it (lower case, no trailing dot): a grant opens no subdomain,
---    for the policy's grammar has no wildcard but a whole host or port.
---    A host that is an IP address is refused unless a grant names that
---    address and port literally ([`cosmic.relay.address`]'s `granted`),
---    whatever the address is. Nothing is resolved before this passes.
--- 3. A target the spec's `routed` matches is handed to its `route`, which
---    the sandbox's starter answers ([`internal.cosmic.relay_route`]): no
---    lookup, no upstream, and steps 3 and 4 are its. Any other
---    name is resolved once, right now, with no cache, within the
---    `resolve` timeout, as written: the sandbox's relay asks the name
---    servers its starter read, under no `search` domain, so a grant
---    names the fully qualified host. The addresses
---    [`cosmic.relay.address`]'s `permitted` allows are the only ones
---    connected to, tried in the order received (step 4): never another.
---    A loopback, private or metadata address is allowed only by a literal
---    grant of that address.
--- 4. The `connect` connects the first of them that accepts, one after
---    another within the one `connect` timeout, each given an equal share
---    of what is left, so with several addresses a slow but working first
---    one gets only its share (the `connect` timeout divided by their
---    number); the program is told of one failure, naming every address
---    tried, only when all failed, and its status is the last failure's.
--- 5. The program is told it has succeeded, and the first bytes it sends
---    are read as a TLS ClientHello when they are one: a hello that
---    carries Encrypted Client Hello or encrypted SNI, one whose server
---    name differs from the requested host, one that is malformed, and one
---    with no server name on a TLS port (443 and 853, or `tls_ports`)
---    close the connection, with a TLS alert, and log why. So does a TLS
---    record that is no handshake where another record follows it: a server
---    may skip the first (a warning alert) and read a hello the relay would not. So does a
---    hello the program ends its side before finishing. Bytes that
---    are not TLS pass: ssh on port 22 and every other protocol, on any port.
---    A client that does not send first (a server that speaks first, like
---    ssh and SMTP) is not waited for. A protocol that upgrades to TLS
---    after its own greeting (STARTTLS) is not seen, and a hello after
---    the first bytes is not read.
--- 6. Bytes are carried both ways until both sides have ended what they
---    send, one side fails, or no byte moves in either direction for the
---    `idle` timeout. A side that ends is passed on to the other as a
---    half-close.
---
--- Behind an upstream proxy ([`Relay.Upstream`], from [`relay_config.upstream`]),
--- steps 2 and 5 are the same and steps 3 and 4 connect to the upstream
--- instead -- at the addresses its starter resolved once
--- ([`Relay.Upstream.addresses`]), which a spec must give, connected
--- through the `connect` -- and ask it to CONNECT: the upstream resolves the
--- name, so the address checks do not apply to what it reaches, which the
--- relay says once, at its start. The upstream's own address is the one the
--- caller's `https_proxy` names, so it needs no grant (a proxy on loopback or
--- a private network is the usual one), and a program that asks for that
--- address by IP is refused as any other literal. A `*` host grant would let
--- a name such as `internal.corp` reach what the upstream's own network
--- resolves it to, which this relay cannot see: `localhost`, `*.localhost`
--- and the loopback aliases /etc/hosts files ship ([`loopback_name`]) are
--- refused in this mode unless `routed` matches them, and the rest is the upstream's to refuse.
---
--- Caps, each refused with its own reason in the program's reply: the
--- connections open at once (`connections`), the bytes of a request
--- (`header_bytes`) and the connections the relay serves in all
--- (`total`). A connection past the first is still read as far as its
--- request, to be refused, but at most [`Relay.Limits.connections`] more
--- than the cap are accepted: the listeners wait beyond that.
---
--- Name resolution waits through the run ([`Net.resolve`] in a task), so
--- only the connection resolving waits for its result, at most the
--- `resolve` timeout; the others, their deadlines and the stop go on.
---
--- The relay asks for no credentials unless its spec carries a `token`, as
--- the listeners of a sandbox whose network is its own need none. With one,
--- it is the first thing every connection is held to, before the grants:
--- a CONNECT carries it as the password of a Basic `Proxy-Authorization`
--- (any user name), and a SOCKS5 client as the password of RFC 1929's
--- username and password (any user name), the only method it selects. A
--- connection that does not is refused (407, or a failed authentication
--- and a close) and logged as one short line that never holds a credential;
--- it is no flow. A connection counts against `connections`, `total` and
--- the stats only once it has authenticated; until then it counts against
--- [`Relay.Limits.pre_auth`] alone, which the `auth` timeout bounds in time,
--- so a program that opens connections and never authenticates cannot
--- spend what an authenticated one is given. Authenticating has a wait of
--- its own, the `auth` timeout (3 seconds, from the connection's first read
--- to the credential, the `head` wait starting after it). A process that can
--- reach the listener can still fill the pre-auth slots and keep them
--- filled, each held for at most the `auth` timeout, and so delay a
--- connection that arrives meanwhile by about that long: the relay bounds
--- the harm, and cannot tell that process from the program. The user name
--- is any value: a SOCKS5 one must be 1 to 255 bytes (RFC 1929) and an empty
--- one is refused; `cosmic sandbox connect` sends "cosmic" for an empty one.
--- macOS's start draws one for each sandbox, whose relay listens on the
--- host's loopback ([`internal.cosmic.relay_main`]).
---
--- A `mixed` listener serves both protocols at its port: a connection whose
--- first byte is 5, SOCKS5's version, is read as SOCKS5, and any other as
--- an HTTP CONNECT, whose method begins with a letter. That byte is read
--- within the wait of the reader it chooses, and is the reader's first.
---
---     local server = Relay.start({
---       http = http_listener, socks = socks_listener,
---       grants = { "api.github.com:443" },
---       connect = function(address, port, timeout_ns)
---         return Net.connect(Net.tcp(address, port), { timeout_ns = timeout_ns })
---       end,
---     })
---     server:wait()

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Hash = require("cosmic.hash")
local Log = require("cosmic.log")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Config = require("internal.cosmic.relay_config")
local Wire = require("internal.cosmic.relay_wire")
local Address = require("cosmic.relay.address")
local Grant = require("cosmic.relay.grant")
local String = require("cosmic.string")

local record Relay
  --- Connects to the numeric `address` and `port` the relay has checked,
  --- waiting at most `timeout_ns`: the connection, or nil and why
  --- ("Connection refused", [`Poll.TIMEOUT`], ...). The sandbox's is
  --- [`Net.connect`] of the address.
  type Connect = function(address: string, port: integer, timeout_ns: integer): Net.Conn?, string

  --- Connects to a routed target the relay has checked, `host` as the
  --- request named it (a name, or a numeric address without brackets),
  --- waiting at most `timeout_ns`: the connection, or nil and why. The
  --- sandbox's asks its starter ([`internal.cosmic.relay_route`]).
  type Route = function(host: string, port: integer, timeout_ns: integer): Net.Conn?, string

  --- How long each wait may last, in nanoseconds; a nil field takes its
  --- default.
  record Timeouts
    --- A name's lookup (5 seconds).
    resolve?: integer
    --- A connection's making, and an upstream's CONNECT (10 seconds).
    connect?: integer
    --- No byte in either direction of a tunnel (5 minutes).
    idle?: integer
    --- A request, and a ClientHello that has begun, to be read whole (10
    --- seconds): a program that dribbles one is not held.
    head?: integer
    --- With a [`Spec.token`], the whole of authenticating: a CONNECT's head
    --- with its credential, a SOCKS5 greeting with its username and password
    --- (3 seconds). The `head` wait starts only after it.
    auth?: integer
  end

  --- What the relay takes on at most; a nil field takes its default.
  record Limits
    --- Connections open at once (64).
    connections?: integer
    --- Bytes of a request head (16384, the most [`internal.cosmic.relay_wire`] reads).
    header_bytes?: integer
    --- Connections served in all, the relay's life being the sandbox's
    --- (100000).
    total?: integer
    --- With a [`Spec.token`], connections open at once that have not yet
    --- authenticated (64): the listeners wait while that many are, and each
    --- is ended by the `auth` timeout at the latest. Unused without one.
    pre_auth?: integer
  end

  --- The proxy a caller's `https_proxy` names, and the hosts `no_proxy`
  --- says to reach directly ([`internal.cosmic.relay_config`]'s [`Upstream`]).
  type Upstream = Config.Upstream

  --- What a relay serves, and how.
  record Spec
    --- The listener that takes HTTP CONNECT requests, already bound; nil
    --- for none.
    http?: Net.Listener
    --- The listener that takes SOCKS5 requests, already bound; nil for
    --- none.
    socks?: Net.Listener
    --- Listeners that take both, each connection read as its first byte
    --- says (a relay on the host's loopback holds one port on 127.0.0.1
    --- and ::1); nil or empty for none. One of the three is needed.
    mixed?: {Net.Listener}
    --- The policy's `connect` targets, `host:port`.
    grants: {string}
    --- How a connection is made.
    connect: Connect
    --- The targets whose connections `route` makes, not `connect`: a
    --- request one of them matches, as a grant matches it, is handed to
    --- `route` once `grants` allow it, and is neither resolved nor sent
    --- through the upstream. A target here that no grant allows is never
    --- reached. Nil or empty for none.
    routed?: {string}
    --- What makes a routed target's connection; needed with `routed`.
    route?: Route
    --- The resolver's options ([`Net.ResolveOptions`]): `servers` and
    --- `hosts_file`, which are the trusted caller's own; nil for the
    --- system's. Its `timeout_ns` is [`Timeouts.resolve`]'s.
    resolve?: Net.ResolveOptions
    --- The host's own addresses, which the relay refuses to connect to
    --- ([`cosmic.relay.address`]'s `own_addresses`).
    own_addresses?: {string}
    --- The proxy to connect through, or nil to connect directly.
    upstream?: Upstream
    --- The ports that carry TLS (443 and 853 by default): a hello on one
    --- must name its server.
    tls_ports?: {integer}
    --- The waits' lengths.
    timeouts?: Timeouts
    --- The caps.
    limits?: Limits
    --- Where decision lines go, one call each; nil for stderr.
    log?: function(line: string)
    --- The per-sandbox token every connection must present, 16 to 255 bytes
    --- with no control byte (255 is the most RFC 1929 carries), or nil to ask
    --- for none. A caller draws 128 bits or more from a secure source and
    --- writes them in a printable form (hex, base64url): a guess is bounded
    --- by nothing but the token's entropy.
    token?: string
  end

  --- What a running relay has done.
  record Stats
    --- Connections open now. With a [`Spec.token`], only those that have
    --- authenticated.
    open: integer
    --- Connections accepted in all. With a [`Spec.token`], only those that
    --- have authenticated.
    accepted: integer
    --- Connections refused, for any reason, those that failed to
    --- authenticate included.
    refused: integer
  end

  --- A running relay, from [`Relay.start`].
  record Serving
    --- Closes the listeners and every open connection, and ends every
    --- task of the relay once they have noticed.
    stop: function(Serving)
    --- Waits for every task of the relay to end: the listeners' (which
    --- end at `stop`) and then the connections'.
    wait: function(Serving)
    --- What it has done so far.
    stats: function(Serving): Stats
  end
end

--- A running relay's timeouts: each of [`Relay.Timeouts`] chosen, its
--- default where the spec gave none.
local record HeldTimeouts
  resolve: integer
  connect: integer
  idle: integer
  head: integer
  auth: integer
end

--- A running relay's limits: each of [`Relay.Limits`] chosen.
local record HeldLimits
  connections: integer
  header_bytes: integer
  total: integer
  pre_auth: integer
end

local DEFAULT_TIMEOUTS <const>: HeldTimeouts = {
  resolve = Clock.seconds(5), connect = Clock.seconds(10), idle = Clock.minutes(5), head = Clock.seconds(10),
  auth = Clock.seconds(3),
}
local DEFAULT_LIMITS <const>: HeldLimits = { connections = 64, header_bytes = 16384, total = 100000, pre_auth = 64 }
local DEFAULT_TLS_PORTS <const>: {integer} = { 443, 853 }

--- How many connections past `connections` are accepted to be refused
--- by name; the listeners wait beyond that.
local REFUSING <const> = 16

--- The most bytes of a log line.
local MAX_LOG <const> = 600

--- The most bytes read at once.
local CHUNK <const> = 16384

--- A fatal TLS handshake_failure alert, the reply to a hello the relay
--- refuses.
local TLS_ALERT <const> = "\21\3\3\0\2\2\40"

local lower <const> = Wire.lower

--- `ns` in words: whole seconds, or milliseconds below one.
local function span(ns: integer): string
  if ns >= Clock.seconds(1) then
    return String.counted(ns // Clock.seconds(1), "second")
  end
  return String.counted(ns // Clock.ms(1), "millisecond")
end

--- One grant of a name, as the relay matches it.
local record NameGrant
  --- The host, as a request's is written, or "*".
  host: string
  --- The port, 0 for any.
  port: integer
end

--- The grants that match names, and a note for each that opens nothing.
--- A grant a policy validated ([`cosmic.relay.grant`]) has none; a relay
--- started on its own configuration may be given one.
local function name_grants(grants: {string}): {NameGrant}, {string}
  local names: mut {NameGrant} = {}
  local notes: mut {string} = {}
  for _, grant in ipairs(grants) do
    local parsed, why = Grant.parse(grant)
    if parsed == nil then
      notes[#notes + 1] = ("grant \"%s\" opens nothing: %s"):format(grant, tostring(why))
    elseif parsed.kind == "any" or parsed.kind == "name" then
      -- An address is matched literally, by [`cosmic.relay.address`]'s `granted`.
      names[#names + 1] = { host = parsed.host, port = parsed.port }
    end
  end
  return names, notes
end

--- Whether `names` grant the name `host` on `port`.
local function name_granted(names: {NameGrant}, host: string, port: integer): boolean
  for _, grant in ipairs(names) do
    if (grant.host == "*" or grant.host == host) and (grant.port == 0 or grant.port == port) then
      return true
    end
  end
  return false
end

--- `host:port`, an IPv6 host in brackets.
local function target(host: string, port: integer): string
  if host:find(":", 1, true) then host = "[" .. host .. "]" end
  return host .. ":" .. tostring(port)
end

--- Whether `no_proxy` says to reach `host` on `port` directly.
local function bypasses(no_proxy: {string}, host: string, port: integer): boolean
  for _, listed in ipairs(no_proxy) do
    local entry = lower(listed)
    if entry == "*" then return true end
    local name, at = entry:match("^(.-):(%d+)$")
    local port_differs = false
    if name ~= nil and not entry:find("::", 1, true) and not entry:find("^%[") then
      if tonumber(at) ~= port then
        port_differs = true
      else
        entry = name
      end
    end
    if not port_differs then
      entry = entry:gsub("^%*?%.", "")
      if host == entry or (host:sub(-#entry - 1) == "." .. entry) then return true end
    end
  end
  return false
end

--- The state of one running relay.
local record Running
  spec: Relay.Spec
  names: {NameGrant}
  --- The routed targets that match names.
  routed_names: {NameGrant}
  own: {{integer}}
  timeouts: HeldTimeouts
  limits: HeldLimits
  tls_ports: {integer: boolean}
  log: function(line: string)
  --- The SHA-256 of the spec's token, or nil where it has none.
  token_digest?: string
  mut stopping: boolean
  --- Connections that have not authenticated yet, where there is a token.
  mut pending: integer
  mut open: integer
  mut accepted: integer
  mut refused: integer
  mut next_id: integer
  --- The connections open, by id, to be closed at stop.
  live: mut {integer: {Net.Conn}}
  tasks: mut {integer: Poll.Task}
  acceptors: mut {Poll.Task}
  --- The lookups in progress, each a task of its own that `stop` cancels,
  --- so a connection waiting for a name does not hold the stop back.
  lookups: mut {Poll.Task: boolean}
end

--- One connection's request and what has been decided of it.
local record Request
  id: integer
  --- "connect" or "socks5".
  mut protocol: string
  client: Net.Conn
  mut host: string
  mut kind: Wire.Kind
  mut port: integer
  --- The bytes the program sent after its request.
  mut leftover: string
end

--- Why a connection is refused, and what the program is told.
local record Refusal
  --- The reason, which names the remedy.
  reason: string
  --- The HTTP status of the CONNECT reply.
  http: integer
  --- The SOCKS5 reply code.
  socks: Wire.SocksReply
end

local function refusal(reason: string, http: integer, socks: Wire.SocksReply): Refusal
  return { reason = reason, http = http, socks = socks }
end

--- Whether `given` is the token, compared in constant time: both are
--- hashed to a fixed length, and every byte of the digests is compared.
local function is_token(run: Running, given: string): boolean
  local have = Hash.sha256(given)
  local want = assert(run.token_digest)
  local diff = #have ~ #want
  for i = 1, #want do
    local given_byte, wanted_byte = have:byte(i), want:byte(i)
    -- Digests of unequal length differ already, in `diff`.
    if given_byte == nil or wanted_byte == nil then return false end
    diff = diff | (given_byte ~ wanted_byte)
  end
  return diff == 0
end

--- The password of a Basic `Proxy-Authorization` value, or nil and why not
--- (a reason that holds none of the value).
local function basic_password(authorization: string?): string?, string
  if authorization == nil then return nil, "no Proxy-Authorization" end
  local scheme, rest = authorization:match("^(%S+)%s+(.*)$")
  if scheme == nil or rest == nil or lower(scheme) ~= "basic" then
    return nil, "Proxy-Authorization is not Basic"
  end
  local decoded, _ = Codec.unbase64(String.trim(rest))
  if decoded == nil then return nil, "Proxy-Authorization is not base64" end
  local password = decoded:match("^[^:]*:(.*)$")
  if password == nil then return nil, "Proxy-Authorization is not user:password" end
  return password, ""
end

--- How a failure of connecting is told to the program.
local function connect_failure(address: string, why: string): Refusal
  local text = ("could not connect to %s: %s"):format(address, why)
  local lowered = lower(why)
  if why == Poll.TIMEOUT or lowered:find("timed out", 1, true) ~= nil then
    return refusal(text, 504, "ttl_expired")
  elseif lowered:find("refused", 1, true) then
    return refusal(text, 502, "refused")
  elseif lowered:find("unreachable", 1, true) then
    return refusal(text, 502, "network_unreachable")
  end
  return refusal(text, 502, "host_unreachable")
end

--- `conn`'s read within `deadline`: the bytes, or nil and why ("" at the end).
local function read_before(conn: Net.Conn, deadline: integer, most: integer): string?, string
  local left = deadline - Clock.monotonic_ns()
  if left <= 0 then return nil, Poll.TIMEOUT end
  conn:set_timeout(left)
  local data, why = conn:read(most)
  if data == nil then return nil, why.message end
  if data == false then return nil, "" end
  return data, ""
end

--- Sends `text` to `conn`, waiting at most `ns`.
local function send(conn: Net.Conn, text: string, ns: integer): boolean
  conn:set_timeout(ns)
  local ok, _ = conn:write(text)
  return ok == true
end

--- Ends a refused connection after its reply: the program's side is
--- shut and what it still sends read for a moment, so that the reply
--- is not lost to a reset that unread bytes make.
local function close_refused(conn: Net.Conn)
  local _, _ = conn:shutdown("write")
  conn:set_timeout(Clock.ms(200))
  for _ = 1, 2 do
    local data, _ = conn:read(CHUNK)
    if data == nil or data == false then break end
  end
  local _, _ = conn:close()
end

--- The first wait of a connection, from its first read: with a token, the
--- head or greeting and its credential are one wait, the auth timeout's.
local function first_wait(run: Running): integer
  return if run.token_digest ~= nil then run.timeouts.auth else run.timeouts.head end
end

--- The request of a CONNECT connection, or a refusal to reply with.
--- `first` is what was read of it already, within the wait that ends at
--- `deadline`.
local function read_connect(run: Running, conn: Net.Conn, first: string, deadline: integer): Wire.Connect, string
  local reader = Wire.connect_reader()
  local limit = first_wait(run)
  local cap = run.limits.header_bytes
  local all = ""
  local pending = first
  while true do
    local data: string?
    local why = ""
    if pending ~= "" then
      data, why, pending = pending, "", ""
    else
      data, why = read_before(conn, deadline, CHUNK)
    end
    if data == nil then
      if why == Poll.TIMEOUT then
        return { status = "refused", consumed = 0, http_status = 408,
          reason = ("%s not received within %s"):format(if run.token_digest ~= nil then "request and credential" else "request" end,
            span(limit)) }, ""
      end
      return { status = "refused", consumed = 0, http_status = 0, reason = "the program closed before its request was whole" }, ""
    end
    all = all .. data
    local answer = reader:feed(data)
    if answer.status == "refused" then return answer, "" end
    if answer.status == "done" then
      if answer.consumed > cap then
        return { status = "refused", consumed = 0, http_status = 431,
          reason = ("request head longer than %s (the relay's cap)"):format(String.counted(cap, "byte")) }, ""
      end
      return answer, all:sub(answer.consumed + 1)
    end
    if #all >= cap then
      return { status = "refused", consumed = 0, http_status = 431,
        reason = ("request head longer than %s (the relay's cap)"):format(String.counted(cap, "byte")) }, ""
    end
  end
end

--- A SOCKS5 request: what it asked, and the bytes after it; or why not.
local record Socks
  status: Wire.Status
  reason: string
  reply: Wire.SocksReply
  host: string
  kind: Wire.Kind
  port: integer
  leftover: string
  --- Whether the program gets a reply at all.
  answer: boolean
end

--- The request of a SOCKS5 connection, or a refusal. `first` is what was
--- read of it already, within the wait that ends at `deadline`; with a
--- token, the request's own wait, the head timeout's, starts once the
--- credential has passed.
local function read_socks(run: Running, conn: Net.Conn, authenticated: function(), first: string,
                          deadline: integer): Socks
  local tokened = run.token_digest ~= nil
  local limit = first_wait(run)
  local authing = tokened
  local cap = run.limits.header_bytes
  local function early(why: string, reply: Wire.SocksReply, answer: boolean): Socks
    return { status = "refused", reason = why, reply = reply, answer = answer, host = "", kind = "name", port = 0, leftover = "" }
  end
  local function timed_out(): Socks
    return early(("%s not received within %s"):format(
      if authing then "greeting and credential" else "request" end, span(limit)),
      "ttl_expired", false)
  end
  local greeting = Wire.socks_greeting_reader(run.token_digest ~= nil)
  local all = ""
  local greeted: Wire.SocksGreeting
  local pending = first
  while true do
    local data: string?
    local why = ""
    if pending ~= "" then
      data, why, pending = pending, "", ""
    else
      data, why = read_before(conn, deadline, CHUNK)
    end
    if data == nil then
      if why == Poll.TIMEOUT then return timed_out() end
      return early("the program closed before its request was whole", "failure", false)
    end
    all = all .. data
    greeted = greeting:feed(data)
    if greeted.status ~= "more" then break end
    if #all >= cap then return early("greeting longer than the relay's cap", "failure", false) end
  end
  if greeted.status == "refused" then
    if greeted.method == 255 then
      local _ = send(conn, Wire.socks_method_reply(255), run.timeouts.head)
    end
    return early(assert(greeted.reason), "failure", false)
  end
  -- Whatever the greeting reader chose, a relay with a token serves nothing
  -- but a client that has sent it.
  if tokened and greeted.method ~= 2 then
    local _ = send(conn, Wire.socks_method_reply(255), run.timeouts.head)
    return early("not authenticated: the relay takes only username/password authentication", "failure", false)
  end
  if not send(conn, Wire.socks_method_reply(assert(greeted.method)), run.timeouts.head) then
    return early("the program closed before its request was whole", "failure", false)
  end
  local rest = all:sub(greeted.consumed + 1)
  if tokened then
    local auth = Wire.socks_auth_reader()
    local given: Wire.SocksAuth
    local fed = ""
    while true do
      local data: string
      if rest ~= "" then
        data, rest = rest, ""
      else
        local got, why = read_before(conn, deadline, CHUNK)
        if got == nil then
          if why == Poll.TIMEOUT then return timed_out() end
          return early("the program closed before its request was whole", "failure", false)
        end
        data = got
      end
      fed = fed .. data
      given = auth:feed(data)
      if given.status ~= "more" then
        -- What follows the message is the request's.
        rest = fed:sub(given.consumed + 1)
        break
      end
    end
    if given.status == "refused" then
      local _ = send(conn, Wire.socks_auth_reply(false), run.timeouts.head)
      return early("not authenticated: " .. assert(given.reason), "failure", false)
    end
    if not is_token(run, assert(given.password)) then
      local _ = send(conn, Wire.socks_auth_reply(false), run.timeouts.head)
      return early("not authenticated: the password is not the sandbox's token", "failure", false)
    end
    if not send(conn, Wire.socks_auth_reply(true), run.timeouts.head) then
      return early("the program closed before its request was whole", "failure", false)
    end
    authenticated()
    limit = run.timeouts.head
    authing = false
    deadline = Clock.monotonic_ns() + limit
  end
  local request = Wire.socks_request_reader()
  local held = ""
  while true do
    local data: string
    if rest ~= "" then
      data, rest = rest, ""
    else
      local got, why = read_before(conn, deadline, CHUNK)
      if got == nil then
        if why == Poll.TIMEOUT then return timed_out() end
        return early("the program closed before its request was whole", "failure", false)
      end
      data = got
    end
    held = held .. data
    local answer = request:feed(data)
    if answer.status == "refused" then
      return early(assert(answer.reason), assert(answer.reply), true)
    end
    if answer.status == "done" then
      local host, kind, port = answer.host, answer.kind, answer.port
      if host == nil or kind == nil or port == nil then
        return early("the request names no target", "failure", true)
      end
      return { status = "done", reason = "", reply = "succeeded", host = host, kind = kind,
        port = port, leftover = held:sub(answer.consumed + 1), answer = true }
    end
    if #held >= cap then return early("request longer than the relay's cap", "failure", true) end
  end
end

--- The addresses chosen, in the order to try them, or the refusal that
--- says why none was.
local record Found
  addresses: {string}
  refused?: Refusal
end

--- What a lookup in a task of its own found, which it hands back in a
--- table.
local record Looked
  mut found?: {Net.Resolved}
  mut why?: string
end

--- Resolves `name` once, and every address the checks allow, in order.
local function address_of(run: Running, name: string, kind: Wire.Kind, port: integer, trusted?: boolean): Found
  local shown = target(name, port)
  if kind ~= "name" then
    return { addresses = { name } }
  end
  local answers: mut {Address.Answer} = {}
  -- An upstream without addresses is refused at start ([`checked_upstream`]), so its host is never resolved here.
  local resolved_once = if trusted == true then assert(assert(run.spec.upstream).addresses) else nil end
  if resolved_once ~= nil then
    -- The upstream's addresses, which its starter resolved: no lookup.
    for i, address in ipairs(resolved_once) do
      answers[i] = { address = address, family = if address:find(":", 1, true) then "ipv6" else "ipv4" end }
    end
  else
    local opts: Net.ResolveOptions = { timeout_ns = run.timeouts.resolve }
    local resolve = run.spec.resolve
    if resolve ~= nil then
      opts.servers, opts.hosts_file = resolve.servers, resolve.hosts_file
    end
    -- A connection between `stop` setting this and its cancellation must
    -- not start a lookup `stop` has already passed over.
    if run.stopping then
      return { addresses = {}, refused = refusal(("could not resolve %s: the relay is stopping"):format(name), 502,
        "host_unreachable") }
    end
    local looked: Looked = {}
    local lookup = Poll.spawn(function()
      local found, why = Net.resolve(name, opts)
      looked.found, looked.why = found, if found == nil then tostring(why) else nil end
    end)
    run.lookups[lookup] = true
    local joined, joined_why = lookup:join()
    run.lookups[lookup] = nil
    local found, why = looked.found, looked.why
    if not joined then
      -- This connection's task was cancelled, or the lookup was at stop.
      lookup:cancel()
      found, why = nil, joined_why.message
    elseif found == nil and why == nil then
      -- Ended without a result, which a cancel or a stop does not do.
      why = "the lookup ended without an answer"
    end
    if found == nil then
      if why == Poll.TIMEOUT then
        return { addresses = {}, refused = refusal(("resolving %s timed out after %s"):format(name,
          span(run.timeouts.resolve)), 504, "ttl_expired") }
      end
      return { addresses = {}, refused = refusal(("could not resolve %s: %s"):format(name, why), 502, "host_unreachable") }
    end
    for i, resolved in ipairs(found) do
      answers[i] = { address = resolved.address, family = resolved.family }
    end
  end
  local grants = run.spec.grants
  if trusted == true then
    -- The upstream's address is the one the caller's own https_proxy names: the
    -- relay may connect to it (a proxy on loopback or a private network is the
    -- usual one) without the program being granted it, which would let the
    -- program ask the proxy for any host. Every address of its name is trusted
    -- so, and tried in order; the decision line names the one connected to.
    -- A name that resolves to a metadata or an unspecified address is not
    -- (no proxy is named so, and the answer is the DNS's, not the caller's):
    -- https_proxy, or a grant, must give that address itself.
    local literal = Address.parse(name) ~= nil
    local widened: mut {string} = {}
    for _, grant in ipairs(run.spec.grants) do
      widened[#widened + 1] = grant
    end
    for _, answer in ipairs(answers) do
      if literal or not Address.never_a_proxy(answer.address) then
        widened[#widened + 1] = target(answer.address, port)
      end
    end
    grants = widened
  end
  local chosen, trouble = Address.permitted(answers, port, grants, run.own)
  if chosen == nil then
    return { addresses = {}, refused = refusal(("%s: %s"):format(shown, trouble), 403, "not_allowed") }
  end
  local addresses: mut {string} = {}
  for i, answer in ipairs(chosen) do
    addresses[i] = answer.address
  end
  return { addresses = addresses }
end

--- A connection made, with the address it was made to, or the refusal
--- that says why none could be.
local record Connected
  conn?: Net.Conn
  address?: string
  refused?: Refusal
end

--- Connects to the first of `addresses` on `port` that accepts, trying
--- them in order within `deadline`: each attempt is given an equal share of
--- the time left, the first of the connect timeout, so one that hangs
--- leaves the rest theirs. `label` names the destination in a failure
--- ("the upstream proxy " for one that is, else "") and `name` its host.
--- When all fail, one refusal names every address and why, with the
--- status of the last.
local function connect_any(run: Running, addresses: {string}, port: integer, deadline: integer,
                           label: string, name: string): Connected
  local failures: mut {string} = {}
  local last: Refusal?
  for i, address in ipairs(addresses) do
    local left = if i == 1 then run.timeouts.connect else deadline - Clock.monotonic_ns() end
    if left <= 0 then
      failures[#failures + 1] = ("%s: %s"):format(target(address, port), "no time left")
      last = connect_failure(label .. target(address, port), Poll.TIMEOUT)
      break
    end
    local conn, trouble = run.spec.connect(address, port, math.max(1, left // (#addresses - i + 1)))
    if conn ~= nil then return { conn = conn, address = address } end
    failures[#failures + 1] = ("%s: %s"):format(target(address, port), trouble)
    last = connect_failure(label .. target(address, port), trouble)
  end
  local refused = assert(last, "connect_any is given an address to try")
  if #addresses == 1 then return { refused = refused } end
  return { refused = refusal(("could not connect to %s%s: none of its addresses answered (%s)"):format(label,
    target(name, port), table.concat(failures, "; ")), refused.http, refused.socks) }
end

--- The part of a CONNECT through an upstream the relay reads: its status
--- line and head, cut to `most` bytes. Nil and why when it is no
--- success; else the bytes after the head.
local function upstream_connect(conn: Net.Conn, request: string, deadline: integer, ns: integer): string?, string
  if not send(conn, request, ns) then
    return nil, "the upstream proxy closed before it was asked"
  end
  local head = ""
  while true do
    local data, why = read_before(conn, deadline, CHUNK)
    if data == nil then
      if why == Poll.TIMEOUT then return nil, "the upstream proxy did not answer in time" end
      return nil, "the upstream proxy closed without answering"
    end
    head = head .. data
    local ends = head:find("\r\n\r\n", 1, true)
    if ends ~= nil then
      local code = head:match("^HTTP/1%.[01] (%d%d%d)")
      if code == nil then return nil, "the upstream proxy did not answer with an HTTP status" end
      if code:sub(1, 1) ~= "2" then
        local line = (head:match("^[^\r\n]*") or ""):gsub("[^\32-\126]", "?"):sub(1, 80)
        local hint = ""
        if code == "407" then hint = " (set https_proxy with user:password@ for it)" end
        return nil, ("the upstream proxy refused the CONNECT: %s%s"):format(line, hint)
      end
      return head:sub(ends + 4), ""
    end
    if #head > 16384 then return nil, "the upstream proxy's answer is longer than 16384 bytes" end
  end
end

--- What the relay does with the first bytes the program sends.
local record Sniff
  reader: Wire.HelloReader
  --- The requested host.
  host: string
  kind: Wire.Kind
  --- Whether a hello with no name is refused.
  strict: boolean
  --- The bytes held until the hello is decided.
  mut held: string
  --- When a hello begun must be whole, from the program's first byte; 0
  --- until it has sent one.
  mut deadline: integer
end

--- Whether the hello `seen` is allowed to the requested host, and why not.
local function judged(sniff: Sniff, seen: Wire.Hello, requested: string): boolean, string
  if seen.status == "not_tls" then return true, "" end
  if seen.status == "malformed" then
    return false, "refused a malformed TLS ClientHello: " .. assert(seen.reason)
  end
  if seen.status == "encrypted_sni" then
    return false, ("refused a ClientHello with an encrypted server name (ECH or ESNI), which the relay cannot match " ..
      "to %s: turn Encrypted Client Hello off in the client"):format(requested)
  end
  if seen.status == "no_sni" then
    if sniff.strict and sniff.kind == "name" then
      if seen.reason ~= nil then
        return false, ("refused %s on a TLS port, which carries no server name: the relay matches it to %s, so " ..
          "the client must send a TLS ClientHello with SNI"):format(seen.reason!, requested)
      end
      return false, ("refused a ClientHello with no server name on a TLS port: the relay matches it to %s, so " ..
        "the client must send SNI"):format(requested)
    end
    return true, ""
  end
  if sniff.kind ~= "name" then
    local named = assert(seen.name)
    return false, ("refused a ClientHello naming %s for a connection to the address %s: " ..
      "connect by name and grant --connect %s"):format(named, requested, named .. ":<port>")
  end
  if seen.name ~= sniff.host then
    return false, ("refused a ClientHello naming %s for a connection to %s: connect to %s by name, " ..
      "and grant --connect %s:<port>"):format(seen.name, requested, seen.name, seen.name)
  end
  return true, ""
end

--- Carries bytes between `client` and `far` until the connection ends;
--- `first` is what `far` sent already, and `sniff` the check on what
--- the client sends first. Returns why it ended.
local function tunnel(run: Running, req: Request, client: Net.Conn, far: Net.Conn, first: string,
                      sniff: Sniff?, closer?: Wire.ResponseCloser): string
  local idle = run.timeouts.idle
  local flow_ended: string = ""
  local flow_stamp: integer = Clock.monotonic_ns()
  local function end_with(why: string)
    if flow_ended == "" then
      flow_ended = why
      local _, _ = client:close()
      local _, _ = far:close()
    end
  end
  --- Pumps `from` to `to`; `check` is the sniff, for the client's side.
  local function pump(from: Net.Conn, to: Net.Conn, pending: string, check: Sniff?, name: string,
                      rewrite?: Wire.ResponseCloser)
    -- The check stands until the hello is judged.
    local sniff_pending: Sniff? = check
    local function pass(given: string): boolean
      flow_stamp = Clock.monotonic_ns()
      local data = given
      if rewrite ~= nil then
        local out, why = rewrite:feed(given)
        if out == nil then
          end_with(tostring(why))
          return false
        end
        if out == "" then return true end
        data = out
      end
      if not send(to, data, idle) then
        end_with(name .. ": the other side stopped taking bytes")
        return false
      end
      return true
    end
    --- Acts on what the reader says of the held bytes: passes them on, or
    --- ends the flow.
    local function settle(sniffing: Sniff, seen: Wire.Hello): boolean
      local ok, why = judged(sniffing, seen, target(req.host, req.port))
      if not ok then
        run.log(("#%d %s %s: %s"):format(req.id, req.protocol, target(req.host, req.port), why))
        run.refused = run.refused + 1
        local _ = send(client, TLS_ALERT, Clock.seconds(1))
        end_with("refused by the hello check")
        return false
      end
      local held = sniffing.held
      sniff_pending = nil
      return pass(held)
    end
    local function take(data: string): boolean
      local sniffing = sniff_pending
      if sniffing == nil then return pass(data) end
      -- The hello's time starts at the program's first byte: a client that
      -- waits for a server that speaks first is not on the clock.
      if sniffing.deadline == 0 then
        sniffing.deadline = Clock.monotonic_ns() + run.timeouts.head
      end
      sniffing.held = sniffing.held .. data
      local seen = sniffing.reader:feed(data)
      if seen.status == "more" then return true end
      return settle(sniffing, seen)
    end
    if pending ~= "" and not take(pending) then return end
    while flow_ended == "" do
      local left = idle - (Clock.monotonic_ns() - flow_stamp)
      local hello_late = false
      local sniffed_check = sniff_pending
      if sniffed_check ~= nil and sniffed_check.deadline ~= 0 then
        local remaining = sniffed_check.deadline - Clock.monotonic_ns()
        if remaining < left then left, hello_late = remaining, true end
      end
      if left <= 0 then
        if hello_late then
          run.log(("#%d %s %s: refused a ClientHello not complete within %s"):format(req.id, req.protocol,
            target(req.host, req.port), span(run.timeouts.head)))
          run.refused = run.refused + 1
          local _ = send(client, TLS_ALERT, Clock.seconds(1))
          end_with("hello timed out")
        else
          end_with(("idle for %s"):format(span(idle)))
        end
        return
      end
      from:set_timeout(left)
      local data, why = from:read(CHUNK)
      if flow_ended ~= "" then return end
      if data == false then
        -- Bytes still held for the hello check go first: none follow that could complete a hello.
        local ending = sniff_pending
        if ending ~= nil and ending.held ~= "" and not settle(ending, ending.reader:ended()) then
          return
        end
        -- The side has ended what it sends: the other hears it as a half-close.
        local _, _ = to:shutdown("write")
        return
      end
      if data == nil then
        if why.kind ~= "timeout" then
          end_with(name .. ": " .. tostring(why))
          return
        end
      elseif not take(data) then
        return
      end
    end
  end
  local down = Poll.spawn(function() pump(far, client, first, nil, "from the far side", closer) end)
  pump(client, far, req.leftover, sniff, "from the program")
  local _, _ = down:join()
  if flow_ended == "" then
    flow_ended = "both sides ended"
  elseif not flow_ended:find("hello", 1, true) then
    -- A refused hello has its own line; any other early end gets this one.
    run.log(("#%d %s %s: closed: %s"):format(req.id, req.protocol, target(req.host, req.port), flow_ended))
  end
  local _, _ = client:close()
  local _, _ = far:close()
  return flow_ended
end

--- Why a connection that arrives now is refused outright, or "".
local function over_cap(run: Running): string
  if run.accepted > run.limits.total then
    return ("connection budget spent: this sandbox's relay serves at most %s"):format(String.counted(run.limits.total, "connection"))
  end
  if run.open > run.limits.connections then
    return ("too many open connections: at most %d at once"):format(run.limits.connections)
  end
  return ""
end

--- Where one connection stands in the relay's counts.
local record Slot
  --- Whether it is in the count of connections not yet authenticated.
  mut pre_auth: boolean
  --- Whether it is in the counts of open and accepted connections.
  mut admitted: boolean
end

--- Moves the connection of `slot` into the counts of open and accepted
--- connections, from the pre-auth count where it was; returns why it is
--- refused outright, or "".
local function admit(run: Running, slot: Slot): string
  if slot.pre_auth then
    run.pending = run.pending - 1
    slot.pre_auth = false
  end
  slot.admitted = true
  run.open = run.open + 1
  run.accepted = run.accepted + 1
  return over_cap(run)
end

--- Names a host's resolver gives its own loopback (RFC 6761's
--- `localhost` and its subdomains, and the aliases /etc/hosts files
--- ship), which an upstream proxy would read as its own host. A name
--- that only a public resolver maps to the loopback (`127.0.0.1.nip.io`)
--- is the grant's to keep out.
local LOOPBACK_NAMES <const>: {string: boolean} = {
  ["localhost"] = true, ["localhost.localdomain"] = true, ["localhost6"] = true,
  ["localhost6.localdomain6"] = true, ["ip6-localhost"] = true, ["ip6-loopback"] = true,
  ["localhost4"] = true, ["localhost4.localdomain4"] = true,
}

--- Whether `host`, a name in any case, with a final dot or none, is one of
--- [`LOOPBACK_NAMES`] or under `localhost`.
local function loopback_name(host: string): boolean
  local name = host:lower():gsub("%.$", "")
  return LOOPBACK_NAMES[name] == true or name:sub(-10) == ".localhost"
end

--- Serves one accepted connection. `over` is why it is refused outright, or
--- "" when it is counted already; nil where it is counted once it has
--- authenticated.
local function serve_connection(run: Running, protocol: string, client: Net.Conn, id: integer, slot: Slot,
                                over: string?)
  local req: Request = { id = id, protocol = protocol, client = client, host = "", kind = "name", port = 0, leftover = "" }
  -- Why the connection is refused outright, "" when it is counted already,
  -- nil until it has authenticated.
  local admitted_over: string? = over
  local function reject(why: Refusal, replied: boolean)
    run.refused = run.refused + 1
    local at = if req.host ~= "" then (" " .. target(req.host, req.port)) else "" end
    run.log(("#%d %s%s: refused: %s"):format(id, protocol, at, why.reason))
    if replied then
      if protocol == "connect" then
        local phrase = if why.http == 407 then "Proxy Authentication Required" else why.reason end
        local _ = send(client, Wire.connect_refusal(why.http, phrase), run.timeouts.head)
      else
        local _ = send(client, Wire.socks_reply(why.socks), run.timeouts.head)
      end
    end
    close_refused(client)
  end
  local function authenticated()
    if admitted_over == nil then admitted_over = admit(run, slot) end
  end
  local reading_until = Clock.monotonic_ns() + first_wait(run)
  local sniffed = ""
  --- Whether the request is plain HTTP to an absolute URL, which is passed on with no CONNECT reply.
  local plain = false
  if protocol == "mixed" then
    local data, why = read_before(client, reading_until, 1)
    if data == nil or data == "" then
      run.refused = run.refused + 1
      run.log(("#%d mixed: refused: %s"):format(id, if why == Poll.TIMEOUT then
        ("nothing received within %s"):format(span(first_wait(run))) else
        "the program closed before its request was whole" end))
      close_refused(client)
      return
    end
    sniffed = data
    protocol = if sniffed:byte(1) == 5 then "socks5" else "connect" end
    req.protocol = protocol
  end
  if protocol == "connect" then
    local head, rest = read_connect(run, client, sniffed, reading_until)
    if head.status == "refused" then
      local status = assert(head.http_status)
      reject(refusal(assert(head.reason), if status == 0 then 400 else status end, "failure"), status ~= 0)
      return
    end
    if run.token_digest ~= nil then
      local password, why = basic_password(head.authorization)
      if password == nil or not is_token(run, password) then
        reject(refusal("not authenticated: " .. (if why ~= "" then why else "the password is not the sandbox's token" end),
          407, "failure"), true)
        return
      end
      authenticated()
    end
    local host, kind, port = head.host, head.kind, head.port
    if host == nil or kind == nil or port == nil then
      reject(refusal("the request names no target", 400, "failure"), true)
      return
    end
    req.host, req.kind, req.port, req.leftover = host, kind, port, rest
    local forward = head.forward
    if forward ~= nil then
      -- A plain request: the origin is sent its head in place of the client's, and no CONNECT reply.
      plain = true
      req.protocol = "http"
      req.leftover = forward .. rest
    end
  else
    local asked = read_socks(run, client, authenticated, sniffed, reading_until)
    if asked.status == "refused" then
      reject(refusal(asked.reason, 400, asked.reply), asked.answer)
      return
    end
    req.host, req.kind, req.port, req.leftover = asked.host, asked.kind, asked.port, asked.leftover
  end
  local shown = target(req.host, req.port)
  local admission_over = admitted_over
  if admission_over == nil then
    -- A relay with a token has admitted nothing that did not authenticate.
    reject(refusal("not authenticated", 407, "failure"), true)
    return
  end
  if admission_over ~= "" then
    reject(refusal(admission_over, 503, "failure"), true)
    return
  end
  -- Step 2: the grants, before anything is resolved.
  local through = run.spec.upstream
  if through ~= nil and (bypasses(through.no_proxy, req.host, req.port)) then through = nil end
  if req.kind == "name" then
    if not name_granted(run.names, req.host, req.port) then
      reject(refusal("not granted: --connect " .. shown, 403, "not_allowed"), true)
      return
    end
  elseif not Address.granted(req.host, req.port, run.spec.grants) then
    reject(refusal(("not granted: --connect %s (a request by IP address needs that address granted literally)"):
        format(shown), 403, "not_allowed"), true)
    return
  end
  local route = run.spec.route
  local routed = route ~= nil and (if req.kind == "name" then name_granted(run.routed_names, req.host, req.port)
    else Address.granted(req.host, req.port, run.spec.routed or {}) end)
  -- A routed name is the starter's to connect, and never reaches the upstream.
  if through ~= nil and not routed and req.kind == "name" and loopback_name(req.host) then
    reject(refusal(("%s is not relayed through the upstream proxy: it would name the proxy's own host, not the " ..
      "sandbox's"):format(shown), 403, "not_allowed"), true)
    return
  end
  -- Steps 3 and 4.
  local far: Net.Conn
  local first = ""
  local how: string
  if routed and route ~= nil then
    -- The starter connects: no lookup and no upstream, which know nothing
    -- of what it routes to (a tailnet peer, another sandbox).
    local conn, trouble = route(req.host, req.port, run.timeouts.connect)
    if conn == nil then
      reject(connect_failure(shown .. " (routed by the sandbox's starter)", trouble), true)
      return
    end
    run.live[id] = { client, conn }
    far, how = conn, "routed by the sandbox's starter"
  elseif through == nil then
    local found = address_of(run, req.host, req.kind, req.port)
    local refused = found.refused
    if refused ~= nil then
      reject(refused, true)
      return
    end
    local made = connect_any(run, found.addresses, req.port, Clock.monotonic_ns() + run.timeouts.connect, "",
      req.host)
    local made_refused = made.refused
    if made_refused ~= nil then
      reject(made_refused, true)
      return
    end
    local conn, address = assert(made.conn), assert(made.address)
    run.live[id] = { client, conn }
    far, how = conn, "via " .. target(address, req.port)
  else
    local up = through
    local found = address_of(run, up.host, "name", up.port, true)
    local refused = found.refused
    if refused ~= nil then
      reject(refused, true)
      return
    end
    local deadline = Clock.monotonic_ns() + run.timeouts.connect
    local made = connect_any(run, found.addresses, up.port, deadline, "the upstream proxy ", up.host)
    local made_refused = made.refused
    if made_refused ~= nil then
      reject(made_refused, true)
      return
    end
    local conn, address = assert(made.conn), assert(made.address)
    run.live[id] = { client, conn }
    local authorization = up.authorization
    local ask = ("CONNECT %s HTTP/1.1\r\nHost: %s\r\n%s\r\n"):format(shown, shown,
      if authorization ~= nil then ("Proxy-Authorization: " .. authorization .. "\r\n") else "" end)
    local rest, bad = upstream_connect(conn, ask, deadline, run.timeouts.connect)
    if rest == nil then
      local _, _ = conn:close()
      reject(refusal(bad, 502, "failure"), true)
      return
    end
    far, first = conn, rest
    how = ("through the upstream proxy %s, which resolves %s"):format(target(address, up.port), req.host)
  end
  -- Step 5. A connection made after `stop` is closed, not served.
  if run.stopping then
    local _, _ = far:close()
    return
  end
  if not plain then
    local ok = send(client, if protocol == "connect" then Wire.connect_ok() else Wire.socks_reply("succeeded") end,
      run.timeouts.head)
    if not ok then
      run.log(("#%d %s %s: the program went away before the reply"):format(id, protocol, shown))
      local _, _ = far:close()
      local _, _ = client:close()
      return
    end
  end
  run.log(("#%d %s %s: allowed %s"):format(id, req.protocol, shown, how))
  -- A plain request is no TLS: what it reaches is the target its URL named, which the grants judged.
  local sniff: Sniff? = if plain then nil else {
    reader = Wire.hello_reader(), host = req.host, kind = req.kind, strict = run.tls_ports[req.port] == true,
    held = "", deadline = 0,
  } end
  tunnel(run, req, client, far, first, sniff, if plain then Wire.response_closer() else nil end)
end

--- Takes the connections of `listener`, each in a task of its own.
local function accept_loop(run: Running, listener: Net.Listener, protocol: string)
  while not run.stopping do
    if run.open >= run.limits.connections + REFUSING or
        (run.token_digest ~= nil and run.pending >= run.limits.pre_auth) then
      local ok, _ = Clock.sleep(Clock.ms(20))
      if not ok then return end
    else
      local conn, why = listener:accept()
      if conn == nil then
        if run.stopping or why.kind == "cancelled" then return end
        run.log("accept failed: " .. tostring(why))
        local ok, _ = Clock.sleep(Clock.ms(50))
        if not ok then return end
      else
        run.next_id = run.next_id + 1
        local id = run.next_id
        local slot: Slot = { pre_auth = false, admitted = false }
        local over: string?
        if run.token_digest ~= nil then
          slot.pre_auth = true
          run.pending = run.pending + 1
        else
          over = admit(run, slot)
        end
        run.live[id] = { conn }
        run.tasks[id] = Poll.spawn(function()
          local ok, trouble = pcall(function(): boolean
            serve_connection(run, protocol, conn, id, slot, over)
            return true
          end)
          if not ok then
            run.log(("#%d %s: internal error: %s"):format(id, protocol, tostring(trouble)))
          end
          local _, _ = conn:close()
          local held = run.live[id]
          if held ~= nil then
            for _, c in ipairs(held) do
              local _, _ = c:close()
            end
          end
          run.live[id] = nil
          run.tasks[id] = nil
          if slot.pre_auth then
            run.pending = run.pending - 1
          elseif slot.admitted then
            run.open = run.open - 1
          end
        end)
      end
    end
  end
end

--- Raises, naming the field, where `up` is no usable upstream ([`Config.upstream_problem`]).
local function checked_upstream(up: Relay.Upstream)
  local problem = Config.upstream_problem(up)
  if problem ~= nil then
    error("relay: spec.upstream." .. problem, 3)
  end
end

--- `given`, or `default` where it is nil; raises where it is under 1.
local function chosen(given: integer?, default: integer, name: string): integer
  if given == nil then return default end
  if given < 1 then
    error(("relay: %s must be an integer from 1"):format(name), 3)
  end
  return given
end

--- Starts serving `spec`'s listeners in the calling task's run, and
--- returns once they are taken. [`Child.start`] runs it for a policy's
--- `connect`, in a process of its own ([`internal.cosmic.relay_main`]) whose
--- listeners the sandbox bound in the program's network. Raises where the spec is no spec: no
--- listener, a timeout or limit under 1, an own address that is no address.
--- @param spec Relay.Spec What to serve
--- @return Relay.Serving The running relay
function Relay.start(spec: Relay.Spec): Relay.Serving
  if spec.http == nil and spec.socks == nil and #(spec.mixed or {}) == 0 then
    error("relay: spec needs an http, a socks or a mixed listener", 2)
  end
  local upstream = spec.upstream
  if upstream ~= nil then checked_upstream(upstream) end
  if not Poll.in_task() then error("relay: start runs in a task of Poll.run", 2) end
  local token = spec.token
  if token ~= nil and (#token < 16 or #token > 255 or token:find("[%c\127]") ~= nil) then
    error("relay: spec.token must be a string of 16 to 255 bytes with no control byte (draw 128 bits or more)", 2)
  end
  local given_timeouts: Relay.Timeouts = spec.timeouts or {}
  local given_limits: Relay.Limits = spec.limits or {}
  local timeouts: HeldTimeouts = {
    resolve = chosen(given_timeouts.resolve, DEFAULT_TIMEOUTS.resolve, "timeouts.resolve"),
    connect = chosen(given_timeouts.connect, DEFAULT_TIMEOUTS.connect, "timeouts.connect"),
    idle = chosen(given_timeouts.idle, DEFAULT_TIMEOUTS.idle, "timeouts.idle"),
    head = chosen(given_timeouts.head, DEFAULT_TIMEOUTS.head, "timeouts.head"),
    auth = chosen(given_timeouts.auth, DEFAULT_TIMEOUTS.auth, "timeouts.auth"),
  }
  local limits: HeldLimits = {
    connections = chosen(given_limits.connections, DEFAULT_LIMITS.connections, "limits.connections"),
    header_bytes = chosen(given_limits.header_bytes, DEFAULT_LIMITS.header_bytes, "limits.header_bytes"),
    total = chosen(given_limits.total, DEFAULT_LIMITS.total, "limits.total"),
    pre_auth = chosen(given_limits.pre_auth, DEFAULT_LIMITS.pre_auth, "limits.pre_auth"),
  }
  local tls: mut {integer: boolean} = {}
  for _, port in ipairs(spec.tls_ports or DEFAULT_TLS_PORTS) do
    if port < 1 or port > 65535 then
      error("relay: spec.tls_ports must hold ports from 1 to 65535", 2)
    end
    tls[port] = true
  end
  local logger = Log.new("relay")
  local names, notes = name_grants(spec.grants)
  local routed = spec.routed or {}
  if #routed > 0 and spec.route == nil then error("relay: spec.routed needs spec.route", 2) end
  local routed_names, _ = name_grants(routed)
  local spec_token = spec.token
  local run: Running = {
    spec = spec, names = names, routed_names = routed_names, own = Address.own_addresses(spec.own_addresses or {}), timeouts = timeouts,
    limits = limits, tls_ports = tls, token_digest = if spec_token ~= nil then Hash.sha256(spec_token) else nil end,
    log = function(line: string)
      -- A line carries what the program chose (a refused version, a resolver's
      -- words), so it is cut to a length and its control bytes shown as "?".
      local clean = line:gsub("[%c\127-\255]", "?"):sub(1, MAX_LOG)
      local log = spec.log
      if log ~= nil then
        log(clean)
      else
        local _, _ = logger:complain(clean)
      end
    end,
    stopping = false, pending = 0, open = 0, accepted = 0, refused = 0, next_id = 0, live = {}, tasks = {}, acceptors = {}, lookups = {},
  }
  for _, note in ipairs(notes) do
    run.log(note)
  end
  local spec_upstream = spec.upstream
  if spec_upstream ~= nil then
    local up = spec_upstream
    run.log(("upstream proxy %s: it resolves the names it is asked for, so the relay's address checks do " ..
      "not apply to what it reaches; names are still matched against the grants, and the proxy's own " ..
      "address is the one the caller's https_proxy names, so the relay connects to it without the program being granted it"):format(target(up.host, up.port)))
  end
  local function listen(listener: Net.Listener?, protocol: string)
    if listener ~= nil then
      table.insert(run.acceptors, Poll.spawn(function()
        accept_loop(run, listener, protocol)
      end))
    end
  end
  listen(spec.http, "connect")
  listen(spec.socks, "socks5")
  for _, listener in ipairs(spec.mixed or {}) do
    listen(listener, "mixed")
  end
  local server: Relay.Serving = {
    stop = function(_: Relay.Serving)
      run.stopping = true
      for _, task in ipairs(run.acceptors) do
        task:cancel()
      end
      for lookup in pairs(run.lookups) do
        lookup:cancel()
      end
      for _, conns in pairs(run.live) do
        for _, conn in ipairs(conns) do
          local _, _ = conn:close()
        end
      end
    end,
    wait = function(_: Relay.Serving)
      for _, task in ipairs(run.acceptors) do
        local _, _ = task:join()
      end
      while true do
        local pending: Poll.Task? = nil
        for _, task in pairs(run.tasks) do
          pending = task
          break
        end
        if pending == nil then return end
        local _, _ = pending:join()
      end
    end,
    stats = function(_: Relay.Serving): Relay.Stats
      return { open = run.open, accepted = run.accepted, refused = run.refused }
    end,
  }
  return server
end

return Relay
