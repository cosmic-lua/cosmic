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
--- 1. The request is read by [`internal.cosmic.proxy_front`]. Within the
---    `head` timeout and `header_bytes`, or it is refused saying so.
--- 2. A host that is a name must be named by a grant of `host:port`, or of
---    `*:port`, `host:*` or `*:*`; the host matches exactly, as the reader
---    wrote it (lower case, no trailing dot): a grant opens no subdomain,
---    for the policy's grammar has no wildcard but a whole host or port.
---    A host that is an IP address is refused unless a grant names that
---    address and port literally ([`cosmic.relay.address`]'s `granted`),
---    whatever the address is. Nothing is resolved before this passes.
---    Where the spec has an `ask`, a target no grant matches is asked of the
---    sandbox's starter first, and a yes ("once", or "run" for every later
---    connection to that host and port) passes this step alone: it is no
---    literal grant, so step 3's address checks hold as for a name granted.
---    No loopback name, and no address of a class those checks refuse, is
---    asked about: a yes would open nothing. A question ends when
---    the program ends its side of the connection it is about, whether or
---    not it still reads: a close and a half-close look the same here.
--- 3. A target the spec's `routed` matches is handed to its `route`, which
---    the sandbox's starter answers ([`internal.cosmic.relay_route`]): no
---    lookup, no upstream, and steps 3 and 4 are its. Any other
---    name is resolved once, right now, with no cache, within the
---    `resolve` timeout, as written: the sandbox's relay asks the name
---    servers its starter read, under no `search` domain, so a grant
---    names the fully qualified host. The addresses
---    [`cosmic.relay.address`]'s `permitted` allows are the only ones
---    connected to (step 4): never another.
---    A loopback, private or metadata address is allowed only by a literal
---    grant of that address.
--- 4. The `connect` is given all of them and the one `connect` timeout,
---    and races them ([`Relay.dial`]), so one that does not answer costs an
---    attempt delay; the program is told of one failure, only when none
---    was reached, naming the addresses that failed, and as a timeout
---    where any did not answer in time.
--- 5. The program is told it has succeeded, and the first bytes it sends
---    are read as a TLS ClientHello when they are one: a hello that
---    carries Encrypted Client Hello or encrypted SNI, one whose server
---    name differs from the requested host, one that is malformed (off a TLS
---    port, only where a server may still read it), and one
---    with no server name on a TLS port (443 and 853, or `tls_ports`)
---    close the connection, with a TLS alert, and log why. So does a TLS
---    record that holds no hello, where one that may hold it follows: a server
---    may skip the first (a warning alert) and read a hello the relay would not. So does a
---    hello the program ends its side before finishing. Bytes that
---    are not TLS pass: ssh on port 22 and every other protocol, on any port.
---    A client that does not send first (a server that speaks first, like
---    ssh and SMTP) is not waited for. A protocol that upgrades to TLS
---    after its own greeting (STARTTLS) is not seen. After a hello that is
---    let through, the program may send another (after a server's
---    HelloRetryRequest): it closes the connection unless it names the same
---    server. A hello inside an encrypted record is not read.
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
---       connect = Relay.dial,
---     })
---     server:wait()

local Clock = require("cosmic.clock")
local Hash = require("cosmic.hash")
local Ip = require("cosmic.net.ip")
local Log = require("cosmic.log")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Front = require("internal.cosmic.proxy_front")
local Tunnel = require("internal.cosmic.tunnel")
local Config = require("internal.cosmic.relay_config")
local type Credential = require("internal.cosmic.relay_credential")
local Failure = require("cosmic.failure")
local type Tls = require("cosmic.tls")
local type RelayRoute = require("internal.cosmic.relay_route")
local Wire = require("internal.cosmic.relay_wire")
local Address = require("cosmic.relay.address")
local Grant = require("cosmic.relay.grant")
local String = require("cosmic.string")

local record Relay
  --- Connects to `port` at one of the numeric `addresses`, all of which the
  --- relay has checked, and none but them, waiting at most `timeout_ns`
  --- for all of them: the connection, or nil and why. `host` is the name
  --- they are of, for that why alone. The sandbox's is [`Relay.dial`].
  type Connect = function(host: string, addresses: {string}, port: integer, timeout_ns: integer): Net.Conn?, string

  --- Connects to a routed target the relay has checked, `host` as the
  --- request named it (a name, or a numeric address without brackets),
  --- waiting at most `timeout_ns`: the connection, or nil and why. The
  --- sandbox's asks its starter ([`internal.cosmic.relay_route`]).
  type Route = function(host: string, port: integer, timeout_ns: integer): Net.Conn?, string

  --- Asks whether the program may connect to `host` (as [`Route`] has it)
  --- at `port`, which no grant matches: what the yes opens, or nil and why
  --- not. It ends its own wait, and `stop` cancels it. The sandbox's asks
  --- its starter ([`internal.cosmic.relay_route`]'s `approval`).
  type Ask = function(host: string, port: integer): RelayRoute.Approval?, string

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
    --- What is asked about a target no grant matches; nil to refuse it.
    ask?: Ask
    --- The secrets of the policy's `credential` grants: a request to port
    --- 80 or 443 of the host of one is `exchange`'s, at its port 443,
    --- whatever `grants` say. Nil for none.
    credentials?: {Config.Credential}
    --- The PEM such a host is verified against; needed with `credentials`.
    trust?: string
    --- The certificate of the credentials' hosts, and its key, by which `exchange` ends the program's TLS to
    --- them; needed with `credentials`.
    pair?: Tls.Pair
    --- [`internal.cosmic.relay_credential`]'s, needed with `credentials`: given, so that a relay with none does
    --- not carry an HTTP client.
    exchange?: function(client: Net.Conn, first: string, to: Credential.To, secure: boolean): string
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
local span <const> = Front.span
local target <const> = Ip.authority
local read_before <const> = Front.read_before
local send <const> = Front.send
local refusal <const> = Front.refusal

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
  --- Where a request to each host of a credential grant goes, by the host.
  mut credentials: {string: Credential.To}
  --- The routed targets that match names.
  routed_names: {NameGrant}
  own: {{integer}}
  timeouts: HeldTimeouts
  limits: HeldLimits
  tls_ports: {integer: boolean}
  log: function(line: string)
  --- What a request is held to, the spec's token among it.
  terms: Front.Terms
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
  --- The lookups and questions in progress, each a task of its own that
  --- `stop` cancels, so a connection waiting for a name or an answer does
  --- not hold the stop back, by the target asked about ("" for a lookup).
  waits: mut {Poll.Task: string}
  --- The targets, `host:port`, an answer of "run" opened.
  approved: mut {string: boolean}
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

--- How a failure of connecting to `address` is told to the program, `why`
--- naming it already or not. The status is read from the rest of `why`,
--- since the program chooses the name.
local function connect_failure(address: string, why: string, label: string): Front.Refusal
  local prefix = address .. ": "
  local reason = if why:sub(1, #prefix) == prefix then why:sub(#prefix + 1) else why end
  local text = ("could not connect to %s%s: %s"):format(label, address, reason)
  return Front.unreached(text, reason)
end

--- The addresses chosen, in the order to try them, or the refusal that
--- says why none was.
local record Found
  addresses: {string}
  refused?: Front.Refusal
end

--- Runs `work` in a task of its own that `stop` cancels, and waits for its
--- end; why, where this connection's task was cancelled first. A question
--- about `asked` is cancelled once its `client` has gone too.
local function waited(run: Running, work: function(), asked?: string, client?: Net.Conn): string?
  local task = Poll.spawn(work)
  run.waits[task] = asked or ""
  local watch: Poll.Task? = nil
  if client ~= nil then
    watch = Poll.spawn(function()
      if client:wait_gone() then task:cancel() end
    end)
  end
  local joined, why = task:join()
  run.waits[task] = nil
  if watch ~= nil then watch:cancel() end
  if joined then return nil end
  task:cancel()
  return why.message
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
    local cut = waited(run, function()
      local found, why = Net.resolve(name, opts)
      looked.found, looked.why = found, if found == nil then tostring(why) else nil end
    end)
    local found, why = looked.found, looked.why
    if cut ~= nil then
      found, why = nil, cut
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
    -- so, and raced; the decision line names the one reached.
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
    return { addresses = {}, refused = refusal(("%s: %s"):format(shown, tostring(trouble)), 403, "not_allowed") }
  end
  local addresses: mut {string} = {}
  for i, answer in ipairs(chosen) do
    addresses[i] = answer.address
  end
  return { addresses = addresses }
end

--- The sandbox's [`Connect`]: [`Net.dial`] of `addresses` alone, with no
--- lookup. The relay goes through a proxy itself ([`upstream_connect`]), where its policy lets it.
function Relay.dial(host: string, addresses: {string}, port: integer, timeout_ns: integer): Net.Conn?, string
  local conn, why = Net.dial(host, port, { addresses = addresses, timeout_ns = timeout_ns, proxy = false })
  if conn == nil then return nil, why.message end
  return conn, ""
end

--- Where `conn` leads, for the log: the one of `addresses` it reached, or
--- all of them where its peer reset it since, which leaves none to tell.
local function reached(conn: Net.Conn, addresses: {string}, port: integer): string
  local peer, _ = conn:peer()
  local host = if peer ~= nil then peer.host else nil end
  if host ~= nil then return target(host, port) end
  local all: mut {string} = {}
  for _, address in ipairs(addresses) do
    all[#all + 1] = target(address, port)
  end
  return table.concat(all, " or ")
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

--- What the program sends, held until `sniff` lets its hello through. A
--- hello refused is logged and counted, and the program sent an alert.
local function hello_filter(run: Running, req: Request, client: Net.Conn, sniff: Sniff): Tunnel.Filter
  local settled = false
  --- Reads what follows a hello, is none, or is a broken one, for a hello
  --- that a server would find; nil once none can come.
  local watch: Wire.HelloWatch? = nil
  local requested = target(req.host, req.port)
  local function refused(why: string, ending: string): string
    run.log(("#%d %s %s: %s"):format(req.id, req.protocol, requested, why))
    run.refused = run.refused + 1
    local _ = send(client, TLS_ALERT, Clock.seconds(1))
    return ending
  end
  --- Whether a hello was let through, so that the watch looks for a second.
  local later = false
  --- `data` to pass on, unless it shows a hello behind other records, or a
  --- second one that differs from the first.
  local function watched(data: string): string?, string
    local reader = watch
    if reader == nil then return data, "" end
    local why = reader:feed(data)
    if why ~= nil then
      local what = if later then "refused what follows the first TLS ClientHello: " else "refused a hidden TLS ClientHello: " end
      return nil, refused(what .. why, "refused by the hello check")
    end
    if reader:over() then watch = nil end
    return data, ""
  end
  --- What to pass on, once the reader has decided on the held bytes.
  local function settle(seen: Wire.Hello): string?, string
    local data = sniff.held
    local begun = Wire.hello_watch()
    -- Another protocol's first bytes may look like a hello's record and then
    -- break its lengths (a MongoDB message does). Off a TLS port the watch,
    -- which knows what servers take for a hello, has the last word on them.
    if seen.status == "malformed" and not sniff.strict and begun:feed(data) == nil then
      settled, watch = true, begun
      sniff.held = ""
      return data, ""
    end
    local ok, why = judged(sniff, seen, requested)
    if not ok then return nil, refused(why, "refused by the hello check") end
    settled = true
    sniff.held = ""
    if seen.status == "not_tls" then
      watch = begun
      return watched(data)
    end
    -- An SSLv2-format hello, which has a reason, offers no TLS 1.3, and so
    -- is answered with no HelloRetryRequest.
    if seen.reason ~= nil then return data, "" end
    later, watch = true, Wire.hello_watch(seen)
    local rest, late = watched(data:sub(seen.consumed + 1))
    if rest == nil then return nil, late end
    return data, ""
  end
  return {
    feed = function(data: string): string?, string
      if settled then return watched(data) end
      -- The hello's time starts at the program's first byte: a client that
      -- waits for a server that speaks first is not on the clock.
      if sniff.deadline == 0 then
        sniff.deadline = Clock.monotonic_ns() + run.timeouts.head
      end
      sniff.held = sniff.held .. data
      local seen = sniff.reader:feed(data)
      if seen.status == "more" then return "", "" end
      return settle(seen)
    end,
    ended = function(): string?, string
      if settled or sniff.held == "" then return "", "" end
      -- No bytes follow that could complete a hello.
      return settle(sniff.reader:ended())
    end,
    deadline = function(): integer
      return if settled then 0 else sniff.deadline end
    end,
    late = function(): string
      return refused("refused a ClientHello not complete within " .. span(run.timeouts.head), "hello timed out")
    end,
  }
end

--- Carries bytes between `client` and `far` until the connection ends;
--- `first` is what `far` sent already, and `sniff` the check on what
--- the client sends first.
local function tunnel(run: Running, req: Request, client: Net.Conn, far: Net.Conn, first: string,
                      sniff: Sniff?, closer?: Wire.ResponseCloser)
  local why = Tunnel.run({
    conn = client, name = "from the program", first = req.leftover,
    filter = if sniff ~= nil then hello_filter(run, req, client, sniff) else nil end,
  }, {
    conn = far, name = "from the far side", first = first,
    filter = Tunnel.through(closer),
  }, run.timeouts.idle)
  -- A refused hello has its own line; any other early end gets this one.
  if why ~= Tunnel.ENDED and not why:find("hello", 1, true) then
    run.log(("#%d %s %s: closed: %s"):format(req.id, req.protocol, target(req.host, req.port), why))
  end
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

--- How the target of `req`, which no grant matches, was approved, for the
--- log; or nil and why it is refused, past naming its remedy.
local function approved(run: Running, req: Request): string?, string
  local ask = run.spec.ask
  local shown = target(req.host, req.port)
  if ask == nil then return nil, "" end
  -- What the address checks refuse whatever is said is no question.
  if req.kind == "name" then
    if loopback_name(req.host) then return nil, "" end
  elseif Address.refused(req.host, run.own) ~= "" then
    return nil, ""
  end
  if run.approved[shown] == true then return " (approved for this run)", "" end
  if run.stopping then return nil, "" end
  local answer: RelayRoute.Approval? = nil
  local why = "no answer"
  local cut = waited(run, function()
    answer, why = ask(req.host, req.port)
  end, shown, req.client)
  if run.stopping then return nil, "asked: the relay is stopping" end
  if answer == "run" and run.approved[shown] ~= true then
    run.approved[shown] = true
    -- The same question, asked by another connection meanwhile, is answered.
    for task, asked in pairs(run.waits) do
      if asked == shown then task:cancel() end
    end
  end
  if run.approved[shown] == true then return " (approved for this run)", "" end
  if answer == nil then return nil, "asked: " .. (cut or why) end
  return " (approved once)", ""
end

--- What [`reach`] made: a connection, or why there is none.
local record Reach
  conn?: Net.Conn
  --- What an upstream proxy sent after its answer.
  first: string
  --- How it was reached, for the log.
  how: string
  refused?: Front.Refusal
end

--- Connects to `host` at `port`, granted already, as steps 3 and 4 say: at
--- its own addresses, or through the upstream `through`. `hold` is given
--- the connection as soon as there is one, so that `stop` closes it.
local function reach(run: Running, host: string, kind: Wire.Kind, port: integer, through: Relay.Upstream?,
                     hold: function(conn: Net.Conn)): Reach
  local function no(why: Front.Refusal): Reach
    return { first = "", how = "", refused = why }
  end
  local shown = target(host, port)
  if through == nil then
    local found = address_of(run, host, kind, port)
    local refused = found.refused
    if refused ~= nil then return no(refused) end
    local conn, trouble = run.spec.connect(host, found.addresses, port, run.timeouts.connect)
    if conn == nil then return no(connect_failure(shown, trouble, "")) end
    hold(conn)
    return { conn = conn, first = "", how = "via " .. reached(conn, found.addresses, port) }
  end
  local up = through
  local found = address_of(run, up.host, "name", up.port, true)
  local refused = found.refused
  if refused ~= nil then return no(refused) end
  local deadline = Clock.monotonic_ns() + run.timeouts.connect
  local conn, trouble = run.spec.connect(up.host, found.addresses, up.port, run.timeouts.connect)
  if conn == nil then
    return no(connect_failure(target(up.host, up.port), trouble, "the upstream proxy "))
  end
  hold(conn)
  local authorization = up.authorization
  local ask = ("CONNECT %s HTTP/1.1\r\nHost: %s\r\n%s\r\n"):format(shown, shown,
    if authorization ~= nil then ("Proxy-Authorization: " .. authorization .. "\r\n") else "" end)
  local rest, bad = upstream_connect(conn, ask, deadline, run.timeouts.connect)
  if rest == nil then
    local _, _ = conn:close()
    return no(refusal(bad, 502, "failure"))
  end
  return { conn = conn, first = rest,
    how = ("through the upstream proxy %s, which resolves %s"):format(reached(conn, found.addresses, up.port), host) }
end

--- What the relay holds for each host of a credential grant, by the host.
local function credential_hosts(run: Running): {string: Credential.To}
  local out: mut {string: Credential.To} = {}
  for _, one in ipairs(run.spec.credentials or {}) do
    local to = out[one.host]
    if to ~= nil then
      to.held[#to.held + 1] = one
    else
      out[one.host] = { host = one.host, held = { one }, trust = assert(run.spec.trust), pair = assert(run.spec.pair),
        head_ns = run.timeouts.head, idle_ns = run.timeouts.idle,
        dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)
          local through = run.spec.upstream
          if through ~= nil and bypasses(through.no_proxy, host, port) then through = nil end
          if through ~= nil and loopback_name(host) then
            return nil, Failure.new(host .. " would name the upstream proxy's own host")
          end
          local got = reach(run, host, "name", port, through, function(_: Net.Conn) end)
          local conn = got.conn
          if conn == nil then return nil, Failure.new(assert(got.refused).reason) end
          if got.first ~= "" then
            local _, _ = conn:close()
            return nil, Failure.new("the upstream proxy sent bytes before the TLS handshake")
          end
          return conn
        end }
    end
  end
  return out
end

--- Serves one accepted connection. `over` is why it is refused outright, or
--- "" when it is counted already; nil where it is counted once it has
--- authenticated.
local function serve_connection(run: Running, protocol: string, client: Net.Conn, id: integer, slot: Slot,
                                over: string?)
  local req: Request = { id = id, protocol = protocol, client = client, host = "", kind = "name", port = 0, leftover = "" }
  -- How the program speaks: of a mixed listener, as its first byte says, below.
  local spoken: Front.Protocol = if protocol == "socks5" then "socks5" else "connect" end
  -- Why the connection is refused outright, "" when it is counted already,
  -- nil until it has authenticated.
  local admitted_over: string? = over
  --- Whether the request is plain HTTP to an absolute URL, which is passed on with no CONNECT reply.
  local plain = false
  -- Whether it gets the reason of a refusal as a text too. A reply to HEAD has none.
  local told = false
  local function reject(why: Front.Refusal)
    run.refused = run.refused + 1
    local at = if req.host ~= "" then (" " .. target(req.host, req.port)) else "" end
    run.log(("#%d %s%s: refused: %s"):format(id, spoken, at, why.reason))
    Front.refuse(client, spoken, why, run.terms, told)
  end
  local function authenticated()
    if admitted_over == nil then admitted_over = admit(run, slot) end
  end
  local reading_until = Clock.monotonic_ns() + run.terms.first_ns
  local sniffed = ""
  if protocol == "mixed" then
    local data, why = read_before(client, reading_until, 1)
    if data == nil or data == "" then
      run.refused = run.refused + 1
      run.log(("#%d mixed: refused: %s"):format(id, if why == Poll.TIMEOUT then
        ("nothing received within %s"):format(span(run.terms.first_ns)) else
        "the program closed before its request was complete" end))
      Front.close_refused(client)
      return
    end
    sniffed = data
    spoken = Front.protocol(sniffed)
    req.protocol = spoken
  end
  local asked = Front.read(client, spoken, sniffed, reading_until, run.terms, authenticated)
  local unread = asked.refused
  if unread ~= nil then
    reject(unread)
    return
  end
  req.host, req.kind, req.port, req.leftover = asked.host, asked.kind, asked.port, asked.rest
  local forward = asked.forward
  if forward ~= nil then
    -- A plain request: the origin is sent its head in place of the client's, and no CONNECT reply.
    plain, told = true, forward:sub(1, 5) ~= "HEAD "
    req.protocol = "http"
    req.leftover = forward .. asked.rest
  end
  local shown = target(req.host, req.port)
  local admission_over = admitted_over
  if admission_over == nil then
    -- A relay with a token has admitted nothing that did not authenticate.
    reject(refusal("not authenticated", 407, "failure"))
    return
  end
  if admission_over ~= "" then
    reject(refusal(admission_over, 503, "failure"))
    return
  end
  -- A credential's host at http's port or https's: the relay makes the request itself, whatever `grants` say of it.
  local secure = req.port == 443
  local to = if req.kind == "name" and (req.port == 80 or secure) then run.credentials[req.host] else nil end
  local exchange = run.spec.exchange
  if to ~= nil and exchange ~= nil and plain and secure then
    reject(refusal("a plain request to " .. shown .. ", a port that speaks TLS: ask for https://" .. req.host, 400, "failure"))
    return
  end
  if to ~= nil and exchange ~= nil then
    if not plain and not Front.accept(client, spoken, run.timeouts.head) then return end
    local line = "ended with the program"
    -- `stop`, and the program's going, end it.
    local _ = waited(run, function()
      -- A raise would end the relay, and with it the program. Its text may hold what was sent, so it is not told.
      local fine, _ = pcall(function() line = exchange(client, req.leftover, to, secure) end)
      if not fine then line = "refused: a fault in the relay ended the request" end
    end, nil, client)
    run.log(("#%d %s %s: %s"):format(id, req.protocol, shown, line))
    Front.close_refused(client)
    return
  end
  -- Step 2: the grants, before anything is resolved.
  local through = run.spec.upstream
  if through ~= nil and (bypasses(through.no_proxy, req.host, req.port)) then through = nil end
  local granted = if req.kind == "name" then name_granted(run.names, req.host, req.port)
    else Address.granted(req.host, req.port, run.spec.grants) end
  local approval = ""
  if not granted then
    local yes, no = approved(run, req)
    if yes == nil then
      local note = if no ~= "" then no elseif req.kind ~= "name" then
        "a request by IP address needs that address granted literally" else "" end
      reject(refusal("not granted: --connect " .. shown .. (if note ~= "" then " (" .. note .. ")" else "" end),
        403, "not_allowed"))
      return
    end
    approval = yes
  end
  local route = run.spec.route
  local routed = route ~= nil and (if req.kind == "name" then name_granted(run.routed_names, req.host, req.port)
    else Address.granted(req.host, req.port, run.spec.routed or {}) end)
  -- A routed name is the starter's to connect, and never reaches the upstream.
  if through ~= nil and not routed and req.kind == "name" and loopback_name(req.host) then
    reject(refusal(("%s is not relayed through the upstream proxy: it would name the proxy's own host, not the " ..
      "sandbox's"):format(shown), 403, "not_allowed"))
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
      reject(connect_failure(shown .. " (routed by the sandbox's starter)", trouble, ""))
      return
    end
    run.live[id] = { client, conn }
    far, how = conn, "routed by the sandbox's starter"
  else
    local got = reach(run, req.host, req.kind, req.port, through, function(conn: Net.Conn)
      run.live[id] = { client, conn }
    end)
    local conn = got.conn
    if conn == nil then
      reject(assert(got.refused))
      return
    end
    far, first, how = conn, got.first, got.how
  end
  -- Step 5. A connection made after `stop` is closed, not served.
  if run.stopping then
    local _, _ = far:close()
    return
  end
  if not plain then
    if not Front.accept(client, spoken, run.timeouts.head) then
      run.log(("#%d %s %s: the program went away before the reply"):format(id, spoken, shown))
      local _, _ = far:close()
      local _, _ = client:close()
      return
    end
  end
  run.log(("#%d %s %s: allowed %s%s"):format(id, req.protocol, shown, how, approval))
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
        (run.terms.digest ~= nil and run.pending >= run.limits.pre_auth) then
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
        if run.terms.digest ~= nil then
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
    error(("relay: %s must be an integer of at least 1"):format(name), 3)
  end
  return given
end

--- Starts serving `spec`'s listeners in the calling task's run, and
--- returns once they are taken. [`Child.start`] runs it for a policy's
--- `connect`, in a process of its own ([`internal.cosmic.relay_main`]) whose
--- listeners the sandbox bound in the program's network. Raises where the spec is no spec: no
--- listener, a timeout or limit under 1, an own address that is no address.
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
  if spec.credentials ~= nil and (spec.trust == nil or spec.pair == nil or spec.exchange == nil) then
    error("relay: spec.credentials needs spec.trust, spec.pair and spec.exchange", 2)
  end
  local routed = spec.routed or {}
  if #routed > 0 and spec.route == nil then error("relay: spec.routed needs spec.route", 2) end
  local routed_names, _ = name_grants(routed)
  local spec_token = spec.token
  local run: Running = {
    spec = spec, names = names, credentials = {}, routed_names = routed_names, own = Address.own_addresses(spec.own_addresses or {}), timeouts = timeouts,
    limits = limits, tls_ports = tls, terms = {
      digest = if spec_token ~= nil then Hash.sha256(spec_token) else nil end, secret = "the sandbox's token",
      realm = "cosmic sandbox", server = "the relay",
      -- With a token, a request and its credential are one wait, the auth timeout's.
      first_ns = if spec_token ~= nil then timeouts.auth else timeouts.head end, head_ns = timeouts.head,
      cap = limits.header_bytes,
    },
    log = function(line: string)
      -- A line carries what the program chose (a refused version, a resolver's
      -- words), so it is cut to a length and its control bytes shown as "?".
      local clean = line:gsub("[%c\127-\255]", "?"):sub(1, MAX_LOG)
      local log = spec.log
      if log ~= nil then
        log(clean)
      else
        logger:complain(clean)
      end
    end,
    stopping = false, pending = 0, open = 0, accepted = 0, refused = 0, next_id = 0, live = {}, tasks = {}, acceptors = {}, waits = {}, approved = {},
  }
  run.credentials = credential_hosts(run)
  for _, note in ipairs(notes) do
    run.log(note)
  end
  local spec_upstream = spec.upstream
  if spec_upstream ~= nil then
    local up = spec_upstream
    run.log(("upstream proxy %s: the proxy resolves names itself, so the relay's address checks do not " ..
      "apply to what it reaches. Names are still checked against grants. The relay connects to " ..
      "the proxy address from https_proxy without a separate grant for it"):format(target(up.host, up.port)))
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
      for wait in pairs(run.waits) do
        wait:cancel()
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
