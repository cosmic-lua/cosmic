--- A node of a tailnet in this process, as Go's `tsnet` runs one: no
--- tailscaled, no root, no TUN device. It registers with a control
--- server (Tailscale's, or headscale), follows the network map control
--- streams, and carries the tailnet's packets over WireGuard to a
--- userspace TCP/IP stack ([`cosmic.netstack`]), so the program listens,
--- dials and knows who each peer is.
---
---     Poll.run(function()
---       local node = assert(Tailnet.start{ hostname = "worker", state = "/var/lib/worker/tailnet" })
---       print(table.concat(node:addresses(), " "))
---       local conn <close> = assert(node:dial("db", 5432))
---       -- ... what talks over conn ...
---       node:close()
---     end)
---
--- [`Tailnet.start`] is [`Tailnet.new`] and [`Node.up`]: `up` connects
--- to control ([`cosmic.tailnet.control`]), registers (with `auth_key`,
--- or by a URL a person visits, given to [`on_login_url`]), and runs the
--- node's tasks in the caller's run of [`Poll.run`] until
--- [`Node.close`]: the map poll, the WireGuard device's timers
--- ([`cosmic.tailnet.wireguard`]), the stack's, and the socket that
--- moves WireGuard's datagrams (magicsock: direct UDP and DERP). It
--- returns once the first network map has given the node its addresses
--- and, waiting at most 5 seconds more, the node is on its home DERP
--- region and control has taken that region (or the node's map names
--- it), so a peer dialing at once gets through.
---
--- A server listens before the node is up: [`Node.listen`] returns an
--- acceptor at once, which takes connections once the node is up, so a
--- [`cosmic.web`] app, whose [`Web.serve`] runs a [`Poll.run`] of its
--- own, brings the node up in its lifespan:
---
---     local node = Tailnet.new{ hostname = "wiki", state = "/var/lib/wiki/tailnet" }
---     local app = Web.app{
---       routes = routes,
---       middleware = { Web.tailnet{ node = node } },
---       lifespan = function(): function()
---         assert(node:up())
---         return function() node:close() end
---       end,
---     }
---     assert(Web.serve(app, { server = { listening = { assert(node:listen(80)) } } }))
---
--- [`Web.tailnet`] with `node` names who each request comes from by the
--- node's own map ([`Node.whois`]): the connection's address on the
--- tailnet, which WireGuard vouches for, never a header.
---
--- What the node keeps between runs is in `state` ([`cosmic.tailnet.store`]):
--- the machine key, made once, and the node key, so a node that starts
--- again is the same node and needs no auth key. A new node key is kept
--- twice: before control hears of it, for a node that stops there, and
--- once control has registered it. The disco key is drawn afresh each run, as Go draws it.
--- An ephemeral node registers anew each time it starts.
---
--- Each map sets the WireGuard peers (a peer's AllowedIPs are its own
--- addresses and the services' it hosts), the socket's peers and DERP map, and the packet filter
--- ([`cosmic.tailnet.node_filter`]) incoming packets are held to.
---
--- A tagged node hosts a Tailscale Service, as Go's tsnet `ListenService`
--- does: [`Node.listen_service`] advertises the service and a port to
--- control, which once the service is approved for the node (by an admin
--- or an auto-approver) gives it the service's addresses, and the
--- listener takes connections there:
---
---     local node = Tailnet.new{ hostname = "wiki-1", state = "/var/lib/wiki/tailnet",
---       hostinfo = { RequestTags = { "tag:wiki" } } }
---     local app = Web.app{
---       routes = routes,
---       lifespan = function(): function()
---         assert(node:up())
---         return function() node:close() end
---       end,
---     }
---     assert(Web.serve(app, { server = { listening = { assert(node:listen_service("svc:wiki", 80)) } } }))
---
--- [`Node.listen_funnel`] takes connections of the public internet,
--- through Tailscale Funnel.
---
--- A node reaches the internet through an exit node of the tailnet once
--- the program names one, as `exit_node` ([`Options.exit_node`]) or by
--- [`Node.use_exit_node`], and never of itself:
---
---     local node = assert(Tailnet.start{ hostname = "worker", state = dir, exit_node = "home" })
---     local conn <close> = assert(node:dial("example.com", 443))
---
--- [`Node.dial`] then takes a name or an address of the internet too. The
--- exit node looks the name up, sees every host reached and carries what
--- is sent: TLS keeps the contents from it. With no exit node such a dial
--- fails, and it never goes out by the machine's own network.
---
--- One node hosts several: a listener for each goes in `listening`, one
--- [`Node.certs`] with `domains` certifies each name, and
--- [`Web.tailnet`] with the node gives a caller the capabilities granted
--- at the service it reached.
--- @public

-- TODO: a self address that changes under a running node (control
-- renumbering it) needs a new stack; waits on a control that does so,
-- which neither Tailscale's nor headscale's does for a live node.
-- TODO: subnet routes (a peer's routes past its own addresses in its
-- AllowedIPs, as Go's RouteAll takes them); waits on a program that asks
-- for them.
-- TODO: an exit node reached by plain WireGuard, with no disco or DERP
-- (Mullvad's, Go's IsWireGuardOnly), to which a dial times out; waits on
-- a tailnet that has one.
-- TODO: renewing a node key control expires while the node runs is
-- tested only against a stand-in for control, and not where a map says
-- the key expired and the register does not (the poll then ends at each
-- map, in backoff); waits on the interop test (todo
-- http-tailnet-interop-headscale).
-- TODO: Go's other c2n requests (/update, /debug/..., /logtail/flush,
-- /posture/identity, ...), which are answered 400; waits on a control
-- that relies on one.
-- TODO: a service's modes past plain TCP at a port (Go's ServiceModeTCP
-- TerminateTLS and PROXY protocol, ServiceModeHTTP); waits on HTTPS at
-- the node's ts.net name.
-- TODO: MagicDNS beyond the map's own names and the DNS configuration's
-- A and AAAA extra records (its resolvers, other record types); waits
-- on a program that dials such names.

local Acme = require("cosmic.acme")
local Address = require("cosmic.relay.address")
local Cert = require("cosmic.tailnet.cert")
local Clock = require("cosmic.clock")
local Control = require("cosmic.tailnet.control")
local type ControlMap = require("cosmic.tailnet.control_map")
local DerpMap = require("cosmic.tailnet.derp_map")
local Env = require("cosmic.env")
local type Exchange = require("cosmic.tailnet.exchange")
local Exit = require("cosmic.tailnet.exit")
local Dns = require("cosmic.dns")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Ingress = require("cosmic.tailnet.ingress")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local type Key = require("cosmic.key")
local type Message = require("cosmic.http.message")
local Tls = require("cosmic.tls")
local Magicsock = require("cosmic.tailnet.magicsock")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local NodeFilter = require("cosmic.tailnet.node_filter")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Store = require("cosmic.tailnet.store")
local type Stream = require("cosmic.stream")
local TailKey = require("cosmic.tailnet.key")
local TsNode = require("cosmic.tailscale.node")
local Time = require("cosmic.time")
local Tsmp = require("cosmic.tailnet.tsmp")
local type Tailscale = require("cosmic.tailscale")
local type WebTailnet = require("cosmic.web.tailnet")
local Wireguard = require("cosmic.tailnet.wireguard")
local Tickers = require("internal.cosmic.ticker")

--- The last labels of names that no public DNS server is to be asked:
--- this machine's, its link's (RFC 6761, RFC 6762), Tor's (RFC 7686).
local NOT_PUBLIC <const>: {string: boolean} = { localhost = true, ["local"] = true, onion = true }

--- The control server of a node that names none: Tailscale's.
local DEFAULT_CONTROL <const> = "https://controlplane.tailscale.com"
--- The capability version from which a peer takes hybrid post-quantum
--- WireGuard handshakes, and the capability that turns them off.
local HYBRID_VERSION <const> = 152
local DISABLE_HYBRID <const> = "https://tailscale.com/cap/disable-hybrid-handshakes"
--- How long the map poll waits before it connects again after a
--- failure, at first and at most, doubling between.
local RETRY_FIRST_NS <const> = Clock.seconds(1)
local RETRY_MOST_NS <const> = Clock.seconds(60)
--- How long a TSMP ping waits for its pong, where the caller does not say.
local TSMP_PING_NS <const> = Clock.seconds(5)
--- How long the map poll's login waits on control, before a person.
local LOGIN_WAIT_NS <const> = Clock.seconds(30)
--- How long one followup waits on a person by default ([`Options.followup_ns`]).
local FOLLOWUP_WAIT_NS <const> = Clock.seconds(60)
--- How long a set-dns request for a certificate may take. Control
--- answers once the record is published, which on Tailscale's control
--- takes about 30 s. Go gives the whole issuance 10
--- minutes (issuanceTimeout in tailscale's feature/acme).
local SET_DNS_NS <const> = Clock.minutes(5)
--- How long one load of certificates waits, in all, for a node that is
--- reconnecting to control to have a connection: past a login that
--- fails, the longest wait after it (RETRY_MOST_NS) and the login that
--- follows, each of LOGIN_WAIT_NS. The wait a rate-limited answer asks
--- for may be longer, and is then left to the load's own next try.
local RECONNECT_WAIT_NS <const> = Clock.minutes(3)
--- How long a set-dns whose connection failed waits for the map poll,
--- on the same connection, to end too.
local DROPPED_WAIT_NS <const> = Clock.seconds(5)
--- The capability under which control gives a service host each of its
--- services' addresses (Go's `tailcfg.NodeAttrServiceHost`).
local SERVICE_HOST <const> = "service-host"
--- The ranges of Tailscale's addresses: an address of one alone in a
--- peer's AllowedIPs, past its own, is a service's it hosts, and is
--- reached through it, as Go routes it without RouteAll.
local TAILSCALE_V4 <const> = assert(Ip.prefix("100.64.0.0/10"))
--- Of those, ChromeOS's VM range, which Go's IsTailscaleIP leaves out.
local CHROMEOS_VM <const> = assert(Ip.prefix("100.115.92.0/23"))
local TAILSCALE_V6 <const> = assert(Ip.prefix("fd7a:115c:a1e0::/48"))
--- How long [`Node.up`] waits, past the first map, for the node to be
--- reachable through its home DERP region and for control to know it:
--- where DERP is out of reach, direct paths may still serve.
local REACHABLE_WAIT_NS <const> = Clock.seconds(5)
--- How long looking a name up at the exit node takes at most, where the
--- dial that asks has no limit of its own.
local EXIT_DNS_NS <const> = Clock.seconds(15)
--- The names a node keeps in its store.
local MACHINE <const> = "machine"
local NODE <const> = "node"
local CONTROL_URL <const> = "control_url"
--- The node key last made, after its control server and a space: kept before control hears of it, so that a node that
--- stops between its registration and the write of [`NODE`] is the same node when it starts again.
local MADE <const> = "made_node"

--- One peer as the socket is told of it ([`Sock.set_peers`]):
--- [`cosmic.tailnet.magicsock.Peer`].
local type SockPeer = Magicsock.Peer

--- What a socket factory ([`Options.sock`]) is given:
--- [`cosmic.tailnet.magicsock.Options`].
local type SockOptions = Magicsock.Options

--- What carries a node's WireGuard datagrams to its peers: magicsock
--- ([`cosmic.tailnet.magicsock.Socket`]), or a stand-in of a test.
local interface Sock
  --- Takes the DERP map control sent.
  set_derp_map: function(Sock, map: DerpMap.Map)
  --- Takes the peers, all of them each time.
  set_peers: function(Sock, peers: {SockPeer})
  --- Sends `datagram` to the peer whose node key is `public`, or with
  --- `public` nil to `endpoint`, a string `receive` was given (a
  --- WireGuard cookie reply names no peer): false where it has no path.
  send: function(Sock, datagram: string, public?: string, endpoint?: string): boolean
  --- The node's own endpoints as found so far.
  endpoints: function(Sock): {Magicsock.Endpoint}
  --- The node's home DERP region, 0 before one is chosen.
  home_derp: function(Sock): integer
  --- Whether a peer sending to the home DERP region reaches the node:
  --- the socket is connected there, or there is no DERP map yet or no
  --- region in it can be home.
  home_up: function(Sock): boolean
  --- Datagrams this node dropped to keep to the rate each DERP region's
  --- server set, by region id.
  derp_drops: function(Sock): {integer: integer}
  --- How many more datagrams to the peer whose node key is `public` it
  --- takes now without dropping one ([`cosmic.tailnet.magicsock.Socket.room`]);
  --- once 0, the socket calls `on_room` when there is room again.
  room: function(Sock, public: string): integer
  --- The UDP path, `ip:port`, the peer whose node key is `public` is
  --- sent to alone now; nil while its datagrams go over DERP.
  path: function(Sock, public: string): string?
  --- Pings the peer whose node key is `public` by disco
  --- ([`cosmic.tailnet.magicsock.Socket.ping`]).
  ping: function(Sock, public: string, timeout_ns?: integer): (Magicsock.Pong) | (nil, Failure)
  --- Runs the socket, in a task of [`Poll.run`], until it is closed.
  run: function(Sock)
  --- Closes the socket; `run` ends.
  close: function(Sock)
end

--- What [`Tailnet.new`] and [`Tailnet.start`] take.
local record Options
  --- The host name the node asks control for: `cosmic` where nil.
  hostname?: string
  --- A pre-authorized key, which registers the node with no person:
  --- `TS_AUTHKEY` (or `TS_AUTH_KEY`) from the environment where nil,
  --- as tsnet reads it. A node its store holds as registered needs none.
  auth_key?: string
  --- The control server: `TS_CONTROL_URL` from the environment where
  --- nil, else `https://controlplane.tailscale.com`.
  control_url?: string
  --- The control server's Noise key, from its `/key` where nil. An
  --- `http` control URL to a host that is not loopback needs it (headscale
  --- run in the clear): a key fetched in the clear could be anyone's.
  control_key?: Key.Public
  --- Whether control at an `https` URL with no port is tried in the
  --- clear at port 80 where the upgrade at 443 fails
  --- ([`Control.Options.cleartext_fallback`]), which drops the
  --- post-quantum TLS around it: false where nil.
  control_cleartext_fallback?: boolean
  --- Where the node keeps its keys: a directory ([`Store.dir`]) or a
  --- [`Store.State`]. Nil only for an ephemeral node, which then keeps
  --- them in memory; otherwise it raises.
  state?: string | Store.State
  --- Registers the node as ephemeral: control removes it once it goes
  --- offline.
  ephemeral?: boolean
  --- Called with the URL a person must visit to add the node, where
  --- control returns one (no auth key); the line goes to `log` where nil.
  --- It is an https URL of printable ASCII (http where the control
  --- server's own is): a login with any other fails.
  on_login_url?: function(url: string)
  --- Where the node says what it does (a reconnect, a failure); to
  --- standard error where nil. Control characters in a line, which may
  --- quote what control sent, are written `\xHH`.
  log?: function(line: string)
  --- More fields of the Hostinfo sent to control (`OS`, `RequestTags`).
  --- A node that names no `RequestTags` asks, once logged in, for the tags
  --- its last map gave it: Tailscale's control expires the key of a tagged
  --- node that asks for none, or for tags its own may not give. A login
  --- asks only for the tags named here, so name them where a person logs
  --- the node in, or it joins as their own device.
  hostinfo?: {string: Json.Value}
  --- The exit node to reach the internet through, as
  --- [`Node.use_exit_node`] names it: none where nil. That machine sees
  --- every host the node reaches there.
  exit_node?: string
  --- The UDP port magicsock binds: one the system picks where nil.
  port?: integer
  --- Dials DERP servers over plain HTTP at their `DERPPort`, as Go's
  --- `TS_DEBUG_USE_DERP_HTTP` does: for a development server (`derper
  --- -dev`, headscale's embedded DERP). That variable, read as a
  --- boolean, where nil. Unsafe past a development setup: DERP frames
  --- go unencrypted and the server unauthenticated, so anyone on the
  --- path can read the node's DERP login, see who it talks to, and drop
  --- or delay its packets (WireGuard still seals what they carry). The
  --- node logs a warning when the variable turns it on.
  derp_http?: boolean
  --- Opens a WebSocket that carries bytes, by its URL and the
  --- subprotocols to offer: control and DERP are then reached by it
  --- alone, and no UDP socket is bound. For a program in a browser.
  --- `control_key` has to be given with it: [`Tailnet.new`] raises.
  web_socket?: Exchange.WebSocketDial
  --- Makes the socket that carries WireGuard's datagrams:
  --- [`Magicsock.new`] where nil. A test gives a stand-in that hands
  --- datagrams straight to another node, or binds magicsock on loopback.
  sock?: function(SockOptions): (Sock) | (nil, Failure)
  --- Handshake messages a second past which WireGuard answers each with
  --- a cookie reply first ([`Wireguard.Options.under_load`]): 128 where
  --- nil. A test lowers it.
  under_load?: integer
  --- How long a TCP connection over the tailnet is quiet before a
  --- keepalive probe ([`Netstack.Options.keepalive_ns`]): 60 s where
  --- nil, 0 for none.
  keepalive_ns?: integer
  --- How long one wait on control for a person's approval of a login
  --- URL lasts, from 1 ns, before the login waits again at once on a new
  --- connection: 60 s where nil. The wait is a request control holds
  --- open; a connection that dies quietly meanwhile would leave it
  --- waiting with no end.
  followup_ns?: integer
  --- Connects to control: [`Control.connect`] where nil. A test gives
  --- a stand-in.
  control?: function(Control.Options): (Control.Client) | (nil, Failure)
end
--- Which ping [`Node.ping`] sends, named as [`cosmic.tailscale`]'s.
local enum PingKind
  --- A disco message, outside the tunnel, over each path to the peer.
  "disco"
  --- A TSMP message inside the tunnel, which the peer's Tailscale
  --- answers, not its stack: its pong shows that WireGuard works between
  --- the two.
  "TSMP"
end

--- A TSMP ping out.
local record TsmpAsked
  --- The bytes of the address pinged, where the pong must come from.
  address: string
  --- When it went, on the monotonic clock.
  at: integer
  --- Wakes the caller.
  notifier: Poll.Notifier
  --- The round trip, once the pong came.
  mut latency_ns?: integer
end

--- What [`Node.ping`] found, shaped as [`cosmic.tailscale`]'s ping.
local record Ping
  --- The round trip, in nanoseconds.
  latency_ns: integer
  --- The address the pong came from, where it came directly; nil for a
  --- TSMP ping, whose path the pong does not say.
  endpoint?: string
  --- The code of the DERP region that carried it, where one did; nil for
  --- a TSMP ping.
  derp_region?: string
end

--- What [`Node.certs`] takes.
local record CertOptions
  --- Which of the node's ts.net names ([`Node.cert_domains`]) the
  --- certificate is for: the first where nil.
  domain?: string
  --- Several of the node's names, each with a certificate of its own,
  --- served by the name a client asks for: a node hosting more than one
  --- Service. In place of `domain`; raises with both.
  domains?: {string}
  --- Where the account key and the certificate are kept, so a restart
  --- asks the CA for nothing while it is valid: `certs/<domain>` in the
  --- node's `state` directory where nil, which a node whose state is
  --- no directory needs. With `domains`, each name's, an account of its
  --- own among them, are kept in `<dir>/<domain>`.
  dir?: string
  --- True to reach a CA that offers no hybrid ML-KEM key exchange, as
  --- [`Acme.AutoOptions.classical`] says. Let's Encrypt, the CA of
  --- ts.net names, offers none yet, so certs raises without it where
  --- `directory` is Let's Encrypt's (or nil). Only the request for the
  --- certificate goes over that connection; what the server serves
  --- keeps to `classical`.
  ca_classical?: boolean
  --- True to serve a client that offers no hybrid ML-KEM key exchange,
  --- as [`Tls.CertsOptions.classical`] says.
  classical?: boolean
  --- As [`Tls.CertsOptions.alpn`].
  alpn?: {string}
  --- As [`Tls.CertsOptions.clients`].
  clients?: Tls.Clients
  --- The ACME directory: Let's Encrypt's where nil. A test gives
  --- another.
  directory?: string
  --- How long an issue waits after control publishes the record before
  --- the CA checks it, in nanoseconds: 30 s where nil, as tailscaled.
  settle_ns?: integer
  --- As [`Acme.AutoOptions.key`].
  key?: Key.Secret
  --- As [`Acme.AutoOptions.request`]: a test's stand-in CA.
  request?: Acme.Request
  --- As [`Acme.AutoOptions.pause`].
  pause?: function(ns: integer): (true) | (nil, Failure)
end

--- The services a node hosts as Go's `[]*tailcfg.VIPService` encodes,
--- sorted by name, each with its ports in ranges, active; and the hex
--- SHA-256 of that JSON and a newline, Go's `ServicesHash`, which
--- tells control to ask the node for the list. Both "" for none.
local function services_json(services: {string: {integer: boolean}}): string, string
  local names: mut {string} = {}
  for name in pairs(services) do
    names[#names + 1] = name
  end
  if #names == 0 then return "", "" end
  table.sort(names)
  local items: mut {string} = {}
  for _, name in ipairs(names) do
    local ports: mut {integer} = {}
    for port in pairs(services[name]!) do
      ports[#ports + 1] = port
    end
    table.sort(ports)
    local ranges: mut {string} = {}
    local i = 1
    while i <= #ports do
      local first = ports[i]!
      local last = first
      while i < #ports and ports[i + 1] == last + 1 do
        i = i + 1
        last = ports[i]!
      end
      local span = if first == last then tostring(first) else tostring(first) .. "-" .. tostring(last) end
      ranges[#ranges + 1] = '"tcp:' .. span .. '"'
      i = i + 1
    end
    items[#items + 1] = ('{"Name":"%s","Ports":[%s],"Active":true}'):format(name, table.concat(ranges, ","))
  end
  local text = "[" .. table.concat(items, ",") .. "]"
  return text, Hash.hex_sha256(text .. "\n")
end

--- Whether the address `bytes` is one of Tailscale's, as Go's
--- IsTailscaleIP says.
local function tailscale_address(bytes: string): boolean
  return (Ip.contains(TAILSCALE_V4, bytes) and not Ip.contains(CHROMEOS_VM, bytes)) or Ip.contains(TAILSCALE_V6, bytes)
end

--- The prefixes WireGuard routes to `p`: its addresses, and each single
--- Tailscale address of its AllowedIPs (a service it hosts).
local function routable(p: ControlMap.Node): mut {string}
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, prefix in ipairs(p.addresses) do
    out[#out + 1] = prefix
    seen[prefix] = true
  end
  for _, prefix in ipairs(p.allowed_ips) do
    local parsed = Ip.prefix(prefix)
    if parsed ~= nil and seen[prefix] == nil and parsed.bits == #parsed.bytes * 8 and
        tailscale_address(parsed.bytes) then
      out[#out + 1] = prefix
      seen[prefix] = true
    end
  end
  return out
end

--- What a login's failure says of a login URL that is not [`visitable`],
--- before the URL.
local BAD_LOGIN_URL <const> = "tailnet: control's login URL is neither https nor printable ASCII; " ..
  "check the server's own URL setting: "

--- Whether a login's register failed in a way worth asking again:
--- anything but a cancel or control's refusal, a code of 400 to 499
--- other than 408, 410 and 429 ([`Control.REFUSED`] is one).
local function lapsed(why: Failure): boolean
  if why.kind == "cancelled" then return false end
  local code = why.code
  if why.kind == "library" and code ~= nil and code >= 400 and code < 500 then
    return code == 408 or code == 410 or code == 429
  end
  return true
end

--- The numeric host of `address`: `ip`, `ip:port` or `[ip]:port`, an
--- IPv4-mapped IPv6 address as IPv4; nil where it is none.
local function host_of(address: string): string?
  local bytes = Ip.address(address:match("^%[([^%]]+)%]$") or address) or Ip.endpoint(address)
  if bytes == nil then return nil end
  return Ip.text(bytes)
end

--- `text` with each control character (C0, DEL and C1, which a terminal
--- may act on) as `\xHH`, a byte each; in text that is no UTF-8, each
--- byte past ASCII too, as a lone C1 byte is one.
local function shown(text: string): string
  local function hex(bytes: string): string
    return (bytes:gsub(".", function(c: string): string return ("\\x%02X"):format(c:byte()!) end))
  end
  if utf8.len(text) == nil then return (text:gsub("[%z\1-\31\127-\255]", hex)) end
  return (text:gsub("[%z\1-\31\127]", hex):gsub("\194[\128-\159]", hex))
end

--- Whether `url`, which control sent, is one to have a person visit:
--- https, or http where `control` is, with a host, and of printable
--- ASCII, so that it can act on no terminal.
local function visitable(url: string, control: string): boolean
  if url:find("[^\33-\126]") ~= nil then return false end
  local scheme = url:match("^(%a+)://[^/?#]")
  if scheme == nil then return false end
  scheme = scheme:lower()
  return scheme == "https" or (scheme == "http" and control:sub(1, 7):lower() == "http://")
end

--- Writes `line` to standard error.
local function to_stderr(line: string)
  local _, _ = Fs.stderr:write("tailnet: " .. line .. "\n")
end

--- The socket of a node that gives none: magicsock's.
local function new_magicsock(o: SockOptions): (Sock) | (nil, Failure)
  return Magicsock.new(o)
end

--- Whether the environment's `name` is set to true, as Go's envknob
--- reads a boolean.
local function env_bool(name: string): boolean
  local v = Env.get(name)
  return v == "1" or v == "t" or v == "T" or v == "true" or v == "TRUE" or v == "True"
end

--- A listener of a node, from [`Node.listen`] or [`Node.listen_service`]:
--- it takes connections once the node is up, and a service's once
--- control has given the node its addresses.
local class Listener is Net.Acceptor
  --- Where it listens: `0.0.0.0` and the port, for every address of the
  --- node (or of the service), which a listener made before the node is
  --- up cannot name. A connection it takes names the address it came to
  --- in its `listener`.
  address: Net.Address
  --- The Tailscale Service it listens for (`svc:wiki`); nil for the node's own addresses.
  service?: string
  --- Internal: the service's addresses it is bound at, joined; "" for none.
  mut bound_at: string
  --- Internal: what the node does once it closes.
  mut on_close?: function()
  --- Internal: what wakes a wait for the node to come up.
  ready: Poll.Waiters
  --- Internal: whether the node has closed.
  gone: function(): boolean
  --- Internal: the node's open listeners, which it leaves once closed.
  open_set: mut {Listener: boolean}
  --- Internal: the port.
  port: integer
  --- Internal: what the stack's listener is made with.
  options?: Netstack.ListenOptions
  --- Internal: the stack's listener, once the node is up.
  mut inner?: Netstack.Listener
  --- Internal: why it can take no connection, ever.
  mut failure?: Failure
  --- Internal: why the stack refused to listen at a service's addresses,
  --- where it did: the node tries again, and `accept` waits.
  mut refused?: Failure
  --- Internal: whether it still listens.
  mut open: boolean

  --- Internal: listens on `stack`, at the node's addresses, or with
  --- `addresses` at those alone, in place of where it listened (none
  --- leaves it listening nowhere).
  function bind(self, stack: Netstack.Stack, addresses?: {string})
    if not self.open then return end
    local inner = self.inner
    if inner ~= nil then
      if addresses == nil then return end
      self.inner = nil
      local _, _ = inner:close()
    end
    self.failure, self.refused = nil, nil
    if addresses ~= nil and #addresses == 0 then return end
    local o = self.options
    if addresses ~= nil then
      local given: Netstack.ListenOptions = o or {}
      o = { backlog = given.backlog, timeout_ns = given.timeout_ns, addresses = addresses }
    end
    local made, why = stack:listen(self.port, o)
    if made == nil then
      if addresses ~= nil then self.refused = why else self.failure = why end
      return
    end
    self.inner = made
  end

  --- The next connection, waiting as long as `wait_ns` (nil for the
  --- listener's own limit, of [`Netstack.ListenOptions.timeout_ns`]),
  --- the wait for the node to come up included.
  function accept(self, wait_ns?: integer): (Net.Conn) | (nil, Failure)
    Poll.checked_ns(wait_ns, "tailnet", "wait_ns", 2)
    local limit = wait_ns
    if limit == nil and self.options ~= nil then limit = self.options.timeout_ns end
    local deadline = Clock.deadline(limit)
    while true do
      if not self.open then return nil, Failure.closed("tailnet: the listener is closed") end
      local inner = self.inner
      if inner ~= nil then
        local conn, why = inner:accept(Clock.left(deadline))
        if conn ~= nil then return conn end
        -- A service's listener moved to new addresses: the wait goes on there.
        if not self.open then return nil, Failure.closed("tailnet: the listener is closed") end
        if self.inner == inner then return nil, why end
      else
        local failure = self.failure
        if failure ~= nil then return nil, failure end
        if self.gone() then return nil, Failure.new("tailnet: the node is closed") end
        local ok, why = self.ready:wait(Clock.left(deadline))
        if ok == nil then return nil, why end
      end
    end
  end

  --- Stops listening. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    if not self.open then return true end
    self.open = false
    local inner = self.inner
    if inner ~= nil then
      local _, _ = inner:close()
    end
    self.open_set[self] = nil
    local on_close = self.on_close
    if on_close ~= nil then on_close() end
    self.ready:wake()
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- A node of a tailnet, from [`Tailnet.new`] or [`Tailnet.start`].
local class Node is WebTailnet.Node
  --- Internal: what it was made with.
  options: Options
  --- Internal: where its keys are kept.
  store: Store.State
  --- Internal: its host name.
  hostname: string
  --- Internal: its control server's URL.
  control_url: string
  --- Internal: the auth key a first registration takes.
  auth_key?: string
  --- Internal: where it logs.
  log: function(line: string)
  --- Internal: what connects to control.
  connect: function(Control.Options): (Control.Client) | (nil, Failure)
  --- Internal: what makes the socket.
  make_sock: function(SockOptions): (Sock) | (nil, Failure)
  --- Internal: its machine key, once `up` has read or made it.
  mut machine?: Key.Secret
  --- Internal: its node key, likewise.
  mut node_key?: Key.Secret
  --- Internal: its disco key, drawn by `up`.
  mut disco?: Key.Secret
  --- Internal: whether control registered the node key (it is in the store).
  mut enrolled: boolean
  --- Internal: the public node key control expired, while the key that
  --- replaces it is not yet registered; each register names it.
  mut renew_from?: Key.Public
  --- Internal: a key made for control to register by a run that stopped before it knew it registered.
  mut made_key?: Key.Secret
  --- Internal: the public node key the device and the socket run under.
  mut plane_key: string
  --- Internal: the key expiry a task is armed for, as the map gave it;
  --- "" for none.
  mut expiry_text: string
  --- Internal: how far control's clock is ahead of this one's, as the
  --- last map that gave a `ControlTime` said. Go's expiry manager keeps
  --- it as its clock delta.
  mut skew_ns: integer
  --- Internal: how far this one's wall clock was ahead of its monotonic
  --- clock when `skew_ns` was taken.
  mut wall_ahead_ns: integer
  --- Internal: the task that ends the map poll at the key expiry.
  mut expiry_task?: Poll.Task
  --- Internal: counts the expiry watches armed; a task whose count is no
  --- longer the last does nothing, as a cancel may come after it woke.
  mut expiry_armed: integer
  --- Internal: when the next key expiry among the last map's peers
  --- passes on control's clock, as this one's time; nil for none.
  mut peer_expiry?: integer
  --- Internal: the loop that drops a peer once its key expires.
  peer_ticker: Tickers.Ticker
  --- Internal: when the stack's last error was logged, on the monotonic
  --- clock; nil before one.
  mut stack_error_at?: integer
  --- Internal: the capability version of the connection to control that
  --- gave the last map.
  mut version: integer
  --- Internal: the connection to control, while there is one.
  mut client?: Control.Client
  --- Internal: the last network map.
  mut map?: ControlMap.NetMap
  --- Internal: the stack, once the first map gave the addresses.
  mut stack?: Netstack.Stack
  --- Internal: the WireGuard device, made with the stack.
  mut device?: Wireguard.Device
  --- Internal: the socket, made with the stack.
  mut sock?: Sock
  --- Internal: the packet filter.
  mut filter: NodeFilter.Filter
  --- Internal: `filter` with no rules, for a packet from past the
  --- tailnet's addresses: only an answer to the node's own comes in.
  answers: NodeFilter.Filter
  --- Internal: the exit node chosen, as the program named it; "" for none.
  mut exit_name: string
  --- Internal: its stable id, once a map had a peer of that name: the
  --- choice stays with that machine, whoever has the name later.
  mut exit_id: string
  --- Internal: the exit node now carrying traffic, by its stable id, or
  --- its node key where it has none; "" for none.
  mut carrier: string
  --- Internal: whether [`drop_peers`] has run since the last map.
  mut peerless: boolean
  --- Internal: the WireGuard configuration of each peer set, by node key.
  configured: mut {string: string}
  --- Internal: the peers of the last map left out for a key expiry
  --- that passed with no `Expired` flag, by node key.
  mut lapsed: {string: boolean}
  --- Internal: the disco key of each peer set, by node key: a new one
  --- means the peer restarted.
  discos: mut {string: string}
  --- Internal: the listeners of [`listen_funnel`], by port.
  by_port: mut {integer: Ingress.Listener}
  --- Internal: the address of each listener of [`listen_funnel`], while a
  --- connection names it.
  funnel_addresses: mut {Net.Address: boolean}
  --- Internal: what listens for Tailscale's ingress servers, while one of
  --- `by_port` may take connections.
  mut peerapi?: Netstack.Listener
  --- Internal: how many requests to it are being read.
  mut peerapi_reads: integer
  --- Internal: the TSMP pings out, by their data.
  tsmp_asked: mut {string: TsmpAsked}
  --- Internal: the nodes by the bytes of each address, self included.
  mut by_address: {string: ControlMap.Node}
  --- Internal: the DERP map last given the socket.
  mut derp_map?: DerpMap.Map
  --- Internal: the login URL a person is to visit, while the node waits
  --- on them; "" else.
  mut auth_url: string
  --- Internal: the endpoints the socket last reported.
  mut endpoints: {Control.Endpoint}
  --- Internal: the home DERP region the socket last reported, 0 for none.
  mut home_derp: integer
  --- Internal: the home DERP region of the last report control took, 0
  --- for none.
  mut reported_home: integer
  --- Internal: whether control has yet to take a report of what the
  --- node now is.
  mut report_owed: boolean
  --- Internal: what wakes [`reporter`], once it runs.
  mut report_notifier?: Poll.Notifier
  --- Internal: the node's tags, as the last map gave them.
  mut tags: {string}
  --- Internal: whether a map has come since the last login. A report
  --- waits for it, as the tags may have changed with the login.
  mut mapped: boolean
  --- Internal: that the node key expired, and why, until the node is
  --- logged in again; "" else.
  mut expired_why: string
  --- Internal: listeners made by [`listen`] and [`listen_service`], and open.
  listeners: mut {Listener: boolean}
  --- Internal: the services it hosts: by name, the ports a listener is open at.
  services: mut {string: mut {integer: boolean}}
  --- Internal: the addresses the stack's listeners name each connection
  --- they take by ([`Net.Conn`]'s listener), the tables themselves:
  --- what [`owns`] knows a connection of the node's by. Weak keys.
  owned: mut {Net.Address: boolean}
  --- Internal: the tasks it runs that have not ended.
  tasks: mut {Poll.Task: boolean}
  --- Internal: tasks waiting for the node to come up or close.
  ready: Poll.Waiters
  --- Internal: why the node stopped, if it did on its own.
  mut failure?: Failure
  --- Internal: whether [`close`] ran.
  mut closed: boolean
  --- Internal: whether [`up`] ran.
  mut started: boolean

  --- Internal: runs `fn` as a task of the node's, which [`close`]
  --- cancels; it forgets the task once it ends. Returns the task, nil
  --- when it ended at once.
  function spawn(self, fn: function()): Poll.Task?
    local task: Poll.Task? = nil
    local ended = false
    task = Poll.spawn(function()
      fn()
      ended = true
      local t = task
      if t ~= nil then self.tasks[t] = nil end
    end)
    if ended then return nil end
    self.tasks[task!] = true
    return task
  end

  --- Internal: the Hostinfo fields sent beside the host name.
  function hostinfo(self): mut {string: Json.Value}
    local out: mut {string: Json.Value} = {}
    for k, v in pairs(self.options.hostinfo or {}) do
      out[k] = v
    end
    if self.home_derp > 0 then out["NetInfo"] = { PreferredDERP = self.home_derp } end
    local _, hash = services_json(self:advertised())
    if hash ~= "" then out["ServicesHash"] = hash end
    local peerapi = self.peerapi
    if peerapi ~= nil then
      out["IngressEnabled"] = true
      local listed: mut {Json.Value} = {}
      for _, v in ipairs(Json.array_of(out["Services"]) or {}) do
        listed[#listed + 1] = v
      end
      for length, proto in pairs({ [4] = "peerapi4", [16] = "peerapi6" }) do
        if self:own_address(length) ~= nil then
          listed[#listed + 1] = { Proto = proto, Port = peerapi.port }
        end
      end
      out["Services"] = listed
    end
    return out
  end

  --- Internal: the services the node tells control it hosts: none
  --- until its map says it is tagged, as Go refuses one before it is told.
  function advertised(self): {string: {integer: boolean}}
    if #self.tags == 0 then return {} end
    return self.services
  end

  --- Internal: answers control's request to the node (c2n), as Go
  --- answers it: `GET /vip-services`, the services it hosts; `/echo`,
  --- its body; 400 else.
  function c2n(self, request: Message.Request): Message.ResponseParts
    local path = request.target:match("^[^?]*")
    -- Control's own check that c2n works, as Go answers it.
    if path == "/echo" then
      return { status = 200, body = request.body }
    end
    if request.method ~= "GET" or path ~= "/vip-services" then
      return { status = 400, headers = { ["Content-Type"] = "text/plain; charset=utf-8" }, body = "unknown c2n path\n" }
    end
    local list, hash = services_json(self:advertised())
    local body = if list == "" then '{"ServicesHash":""}'
      else ('{"VIPServices":%s,"ServicesHash":"%s"}'):format(list, hash) end
    return { status = 200, headers = { ["Content-Type"] = "application/json" }, body = body }
  end

  --- Internal: the map options of a poll or an update.
  function map_options(self, timeout_ns?: integer, on_netmap?: function(ControlMap.NetMap)): Control.MapOptions
    local hostinfo: mut {string: Json.Value} = self:hostinfo()
    -- Control takes other tags than the node has, or last asked for, as a
    -- wish to change them, and expires the key where it may not.
    if hostinfo["RequestTags"] == nil and #self.tags > 0 then
      hostinfo["RequestTags"] = Json.array(self.tags)
    end
    return {
      node = self.node_key!, disco = self.disco!.public, hostname = self.hostname, hostinfo = hostinfo,
      endpoints = self.endpoints, timeout_ns = timeout_ns, on_netmap = on_netmap,
      on_c2n = function(request: Message.Request): Message.ResponseParts
        return self:c2n(request)
      end,
    }
  end

  --- Internal: reads the keys from the store, making those it lacks.
  function load(self): (true) | (nil, Failure)
    local text, why = self.store:read(MACHINE)
    if text == nil then return nil, why end
    if text == false then
      local made = TailKey.generate()
      local ok, why2 = self.store:write(MACHINE, TailKey.private_text(made))
      if ok == nil then return nil, why2 end
      self.machine = made
    else
      local parsed, why2 = TailKey.parse_private(text)
      if parsed == nil then return nil, Failure.within(why2, "tailnet: the stored machine key") end
      self.machine = parsed
    end
    local node_text, why3 = self.store:read(NODE)
    if node_text == nil then return nil, why3 end
    local url, why4 = self.store:read(CONTROL_URL)
    if url == nil then return nil, why4 end
    -- A node key is the registration of one control server: another
    -- server, or an ephemeral node, which control forgets, starts anew.
    if node_text ~= false and url == self.control_url and self.options.ephemeral ~= true then
      local parsed, why5 = TailKey.parse_private(node_text)
      if parsed == nil then return nil, Failure.within(why5, "tailnet: the stored node key") end
      self.node_key = parsed
      self.enrolled = true
    end
    local made, why6 = self.store:read(MADE)
    if made == nil then return nil, why6 end
    local server, made_text: string?, string? = nil, nil
    if made ~= false then server, made_text = made:match("^(%S+) (%S+)$") end
    if made_text ~= nil and server == self.control_url and self.options.ephemeral ~= true then
      local parsed, why7 = TailKey.parse_private(made_text)
      if parsed == nil then return nil, Failure.within(why7, "tailnet: the stored node key") end
      -- The node may have stopped as it registered this key, perhaps in place of an expired one: control may know it.
      local registered = self.node_key
      if registered == nil or registered.public.bytes ~= parsed.public.bytes then
        self.made_key = parsed
      end
    end
    if self.node_key == nil then
      local ok, why8 = self:make_key()
      if ok == nil then return nil, why8 end
    end
    self.disco = TailKey.generate()
    return true
  end

  --- Internal: gives the node a new key for control to register, kept first: the one it stopped with, where there is
  --- one.
  function make_key(self): (true) | (nil, Failure)
    local waiting = self.made_key
    local made = waiting or TailKey.generate()
    self.made_key = nil
    if waiting == nil and self.options.ephemeral ~= true then
      local ok, why = self.store:write(MADE, self.control_url .. " " .. TailKey.private_text(made))
      if ok == nil then return nil, why end
    end
    self.node_key = made
    self.enrolled = false
    return true
  end

  --- Internal: what [`Control.connect`] takes for this node, each
  --- attempt limited to `timeout_ns` (nil for the default).
  function control_options(self, timeout_ns?: integer): Control.Options
    return { url = self.control_url, machine = self.machine!, control_key = self.options.control_key, web_socket = self.options.web_socket,
      cleartext_fallback = self.options.control_cleartext_fallback, timeout_ns = timeout_ns }
  end

  --- Internal: connects to control and registers the node key, by
  --- `deadline` (nil for none). Where a person must visit a login URL,
  --- the login waits on them until `person_deadline`, asking control
  --- again with backoff, on a new connection, while its answers lapse.
  ---
  --- Before a URL, a failure ends the login. After one, only a refusal,
  --- a cancel, a close or `person_deadline` does: Tailscale's control can
  --- end a followup's wait with an error as the person approves (410
  --- "auth path not found"), or answer it with the same login URL. A
  --- plain register with the same key then has control answer the node
  --- registered, or a login URL to wait on.
  function login(self, deadline?: integer, person_deadline?: integer): (true) | (nil, Failure)
    local conn: Control.Client? = nil
    -- The login URL last told, "" before one, and the one the next
    -- register waits on, nil for a plain register.
    local told = ""
    local followup: string? = nil
    local renewed = false
    -- Whether the key in use is the one a run that stopped had made.
    local leftover = false
    local wait = RETRY_FIRST_NS
    -- When the register under way must end, and whether the next goes on
    -- with it, a rate-limited answer's wait being over.
    local until_ns: integer? = nil
    local resumed = false
    local function bounded(ns: integer): integer
      return math.min(ns, Clock.left(person_deadline) or ns)
    end
    local function ended(why: Failure): (nil, Failure)
      self.auth_url = ""
      local open = conn
      if open ~= nil then
        local _, _ = open:close()
      end
      return nil, why
    end
    while true do
      local reg: Control.Registration? = nil
      local why: Failure? = nil
      if conn == nil then
        local limit = if told == "" then Clock.left(deadline) else bounded(LOGIN_WAIT_NS) end
        conn, why = self.connect(self:control_options(limit))
      end
      if conn ~= nil then
        if not resumed then
          -- A followup has its own limit: control's answer comes on a
          -- connection silent until then, which may have died. So has a
          -- plain register after a URL, as `deadline` may have passed
          -- while the person took their time.
          local limit = if followup ~= nil then bounded(self.options.followup_ns or FOLLOWUP_WAIT_NS)
            elseif told ~= "" then bounded(LOGIN_WAIT_NS) else Clock.left(deadline) end
          until_ns = Clock.deadline(limit)
        end
        resumed = false
        reg, why = conn:register({
          node = self.node_key!, old_node = self.renew_from, hostname = self.hostname, hostinfo = self:hostinfo(),
          followup = followup, ephemeral = self.options.ephemeral,
          auth_key = if self.enrolled then nil else self.auth_key end,
          timeout_ns = if until_ns ~= nil then math.max(until_ns - Clock.monotonic_ns(), 1) else nil end,
        })
      end
      if reg ~= nil then
        local url = reg.auth_url
        if url ~= "" and not visitable(url, self.control_url) then
          return ended(Failure.new(BAD_LOGIN_URL .. shown(url)))
        elseif told == "" and not renewed and (reg.node_key_expired or (url ~= "" and self.made_key ~= nil)) then
          -- As Go does, a key control expired is replaced by a new one, which
          -- names the first expired key until control registers one; a
          -- running node's device and socket take it then. Control that asks
          -- for a login may know the key made for that by a run that stopped.
          -- That key may have expired since, and then a new one replaces it.
          if reg.node_key_expired and self.expired_why == "" then
            self.expired_why = self:why_expired()
          end
          if self.renew_from == nil or leftover then self.renew_from = self.node_key!.public end
          leftover = self.made_key ~= nil
          renewed = not leftover
          local made, unkept = self:make_key()
          if made == nil then return ended(unkept) end
          self:drop_peers()
        elseif url == "" then
          if reg.node_key_expired then
            return ended(Failure.new("tailnet: control says the node key has expired"))
          end
          break
        elseif url == followup then
          why = Failure.new("tailnet: control answered the login's wait with its login URL")
        else
          followup = url
          if url ~= told then
            told = url
            self.auth_url = url
            wait = RETRY_FIRST_NS
            self:drop_peers()
            local tell = self.options.on_login_url
            if tell ~= nil then
              tell(url)
            else
              self.log("to add this node to the tailnet, visit " .. url)
            end
          end
        end
      end
      if why ~= nil then
        local limited = Control.retry_after(why)
        local person_left = Clock.left(person_deadline)
        if conn ~= nil and limited > 0 and not self.closed and
            (until_ns == nil or Clock.monotonic_ns() + limited < until_ns) then
          -- A rate-limited answer is asked again once its wait is out, as
          -- Go does, while the wait ends before the register's own limit.
          self.log(why.message)
          if not self:pause(limited) then
            return ended(Failure.cancelled("tailnet: the node closed"))
          end
          resumed = true
        elseif told == "" or self.closed or not lapsed(why) then
          return ended(why)
        elseif conn ~= nil and followup ~= nil and why.kind == "timeout" and person_left ~= 0 then
          -- The followup's own limit, no failure: the same one again at
          -- once, on a new connection, the person perhaps mid-approval.
          local _, _ = conn:close()
          conn = nil
        else
          local pause = math.max(wait, limited)
          if person_left ~= nil and person_left <= pause then
            return ended(Failure.timeout("tailnet: the login's wait for a person ran out (" .. tostring(why) .. ")"))
          end
          -- A 410 is how Tailscale's control ends the wait as the person
          -- approves (above): no news.
          if why.code ~= 410 then
            self.log("the login's wait ended (" .. tostring(why) .. "); asking control again")
          end
          if not self:pause(pause) then
            return ended(Failure.cancelled("tailnet: the node closed"))
          end
          if pause == wait then wait = math.min(wait * 2, RETRY_MOST_NS) end
          if conn ~= nil then
            local _, _ = conn:close()
          end
          conn, followup = nil, nil
        end
      end
    end
    self.auth_url = ""
    if not self.enrolled and self.options.ephemeral ~= true then
      local ok, why3 = self.store:write(NODE, TailKey.private_text(self.node_key!))
      if ok ~= nil then ok, why3 = self.store:write(CONTROL_URL, self.control_url) end
      if ok == nil then return ended(why3!) end
    end
    self.enrolled = true
    self.expired_why = ""
    self.mapped = false
    self.renew_from = nil
    if self.stack ~= nil and self.plane_key ~= self.node_key!.public.bytes then
      local ok, why3 = self:rekey()
      if ok == nil then return ended(why3) end
    end
    self.client = conn
    self.ready:wake()
    return true
  end

  --- Internal: remakes the WireGuard device and the socket under the
  --- node key that replaced an expired one. The stack stays, and with it
  --- the connections, whose peers handshake again with the new key; the
  --- next map configures the peers. The old socket closes first, so that
  --- the new one may take its port.
  function rekey(self): (true) | (nil, Failure)
    local old_device, old_sock = self.device, self.sock
    self.device, self.sock = nil, nil
    if old_device ~= nil then old_device:close() end
    if old_sock ~= nil then old_sock:close() end
    for public in pairs(self.configured) do
      self.configured[public] = nil
    end
    self.derp_map = nil
    self:watch_expiry("")
    -- The new device has no peers until the next map.
    self.peer_expiry = nil
    self.endpoints = {}
    self.home_derp = 0
    self.reported_home = 0
    local ok, why = self:plane()
    if ok == nil then return nil, why end
    self.log("renewed the expired node key")
    return true
  end

  --- Internal: the moment the key expiry `text` (RFC 3339) names; nil
  --- for "" and Go's zero time, which are none, and for text it cannot
  --- read.
  function expiry_of(self, text: string): integer?
    local _ = self
    if text == "" or text:sub(1, 5) == "0001-" then return nil end
    local at, _ = Time.parse_rfc3339(text)
    return at
  end

  --- Internal: the time on control's clock: this one's moved by the
  --- skew the last `ControlTime` showed.
  function control_now(self): integer
    return Clock.now_ns() + self.skew_ns
  end

  --- Internal: takes the skew of control's clock from `map`'s
  --- `ControlTime`, where it gives one.
  function take_control_time(self, map: ControlMap.NetMap)
    if map.control_time == "" then return end
    local at, _ = Time.parse_rfc3339(map.control_time)
    -- A time before 1970 or past 2116 is no clock's, and its skew would not add up to an integer.
    if at == nil or at < 0 or at > math.maxinteger // 2 then return end
    local skew = at - Clock.now_ns()
    -- A skew that moved arms the expiry watch again, at the new moment.
    if math.abs(skew - self.skew_ns) > Clock.seconds(1) then self.expiry_text = "" end
    self.skew_ns = skew
    self.wall_ahead_ns = Clock.now_ns() - Clock.monotonic_ns()
  end

  --- Internal: whether `map`'s KeyExpiry has passed on control's clock.
  --- Control may say a node's own key expired by this alone, without
  --- the `Expired` flag.
  function expiry_passed(self, map: ControlMap.NetMap): boolean
    self:take_control_time(map)
    local at = self:expiry_of(map.self.key_expiry)
    return at ~= nil and at <= self:control_now()
  end

  --- Internal: ends the map poll when the key expiry `text` the map
  --- gives passes on control's clock, so that the login that follows
  --- renews the key. Once it has, the next map arms it again, so that
  --- each map past the expiry ends the poll until control expires the
  --- key.
  function watch_expiry(self, text: string)
    if text == self.expiry_text then return end
    self.expiry_text = text
    self.expiry_armed = self.expiry_armed + 1
    local armed = self.expiry_armed
    local task = self.expiry_task
    if task ~= nil then
      self.expiry_task = nil
      task:cancel()
    end
    local at = self:expiry_of(text)
    if at == nil then
      if text ~= "" and text:sub(1, 5) ~= "0001-" then
        self.log("the map's key expiry is not RFC 3339: " .. text)
      end
      return
    end
    self.expiry_task = self:spawn(function()
      local now = self:control_now()
      if at > now then
        local slept, _ = Clock.sleep(at - now)
        if slept == nil then return end
      end
      if self.expiry_armed ~= armed then return end
      self.expiry_task = nil
      self.expiry_text = ""
      self.expired_why = self:why_expired()
      local client = self.client
      if client ~= nil and not self.closed then
        self.log(self.expired_why)
        local _, _ = client:close()
      end
    end)
  end

  --- Internal: drops every peer of a running node whose key control
  --- expired, or whose login waits on a person, as Go does: no map comes
  --- until control registers the node again, so none would say that it
  --- has removed a peer, or cut it off. The next map puts the peers back.
  function drop_peers(self)
    local device, sock = self.device, self.sock
    if device == nil or sock == nil then return end
    for public in pairs(self.configured) do
      device:remove_peer(public)
      self.configured[public] = nil
    end
    sock:set_peers({})
    self.peer_expiry = nil
    self.peerless = true
  end

  --- Internal: drops the peers whose key expired since the last map.
  function expire_peers(self)
    local at, map = self.peer_expiry, self.map
    if self.closed or at == nil or map == nil then return end
    local ahead = Clock.now_ns() - Clock.monotonic_ns()
    if math.abs(ahead - self.wall_ahead_ns) > Clock.seconds(60) then
      -- The wall clock was set, or the machine slept: the skew of
      -- control's clock is known no more, and may be off by as much. A
      -- new poll's map gives it; without one in a minute, the clock as
      -- it now stands decides.
      self.wall_ahead_ns = ahead
      self.peer_expiry = Clock.now_ns() + Clock.seconds(60)
      local client = self.client
      if client ~= nil then
        self.log("this machine's clock moved: asking control for a new map")
        local _, _ = client:close()
      end
      return
    end
    if at > Clock.now_ns() then return end
    self:configure(map)
  end

  --- Internal: logs an error the stack raised, at most one a minute: a
  --- peer may be able to cause each.
  function stack_error(self, message: string)
    local now = Clock.monotonic_ns()
    local last = self.stack_error_at
    if last ~= nil and now - last < Clock.seconds(60) then return end
    self.stack_error_at = now
    self.log("the network stack dropped a packet or a connection on an error: " .. message)
  end

  --- Internal: waits `ns`, unless the node closes or the wait is
  --- cancelled first: then false.
  function pause(self, ns: integer): boolean
    local until_ns = Clock.monotonic_ns() + ns
    while not self.closed do
      local left_ns = until_ns - Clock.monotonic_ns()
      if left_ns <= 0 then return true end
      local ok, why = self.ready:wait(left_ns)
      if ok == nil and why.kind ~= "timeout" then return false end
    end
    return false
  end

  --- Internal: polls the map until the node closes, connecting again
  --- after each failure.
  function polling(self)
    local wait = RETRY_FIRST_NS
    while not self.closed do
      local client = self.client
      -- The wait a rate-limited answer asked for, which the backoff
      -- leaves alone, as Go's.
      local limited = 0
      if client == nil then
        -- Control that never answers is left at LOGIN_WAIT_NS, and tried
        -- again; a person who must visit a login URL is waited for.
        local ok, why = self:login(Clock.monotonic_ns() + LOGIN_WAIT_NS)
        if ok == nil then
          if why.kind == "cancelled" or self.closed then return end
          self.log("connecting to control: " .. why.message)
          limited = Control.retry_after(why)
        end
        client = self.client
      end
      if client ~= nil then
        local opts = self:map_options(nil, function(map: ControlMap.NetMap)
          if not map.self.expired and not self:expiry_passed(map) then wait = RETRY_FIRST_NS end
          self:apply(map)
        end)
        local ok, why = client:poll(opts)
        local _, _ = client:close()
        self.client = nil
        self.ready:wake()
        if self.closed then return end
        if ok == nil then
          if why.kind == "cancelled" then return end
          self.log("the map poll ended: " .. why.message)
          limited = Control.retry_after(why)
        else
          self.log("the map poll ended: control ended it, or takes no more requests on its connection")
        end
      end
      if limited > 0 then
        if not self:pause(limited) then return end
      else
        local slept, _ = Clock.sleep(wait)
        if slept == nil then return end
        wait = math.min(wait * 2, RETRY_MOST_NS)
      end
    end
  end

  --- Internal: the connection to control, waited for at most `most_ns`
  --- while [`polling`] makes a new one; nil and a [`Failure`] where none
  --- comes, or the node closes.
  function connected(self, most_ns: integer): (Control.Client) | (nil, Failure)
    local deadline = Clock.monotonic_ns() + most_ns
    while not self.closed do
      local client = self.client
      if client ~= nil then return client end
      local ok, why = self.ready:wait(Clock.left(deadline))
      if ok == nil then
        return nil, Failure.within(why, "tailnet: waiting to reconnect to control")
      end
    end
    return nil, self.failure or Failure.new("tailnet: the node is closed")
  end

  --- Internal: whether `client`, on which a request failed as `why`
  --- says, is no longer the node's connection: a request on a connection
  --- that broke fails a little before the map poll does. A failure whose
  --- code is an HTTP status is control's answer, so the connection held;
  --- HTTP/2's own codes, all under 100, may be of a connection that ended.
  function dropped(self, client: Control.Client, why: Failure): boolean
    if (why.code or 0) >= 100 or why.kind == "cancelled" then return false end
    local deadline = Clock.monotonic_ns() + DROPPED_WAIT_NS
    while self.client == client and not self.closed do
      if self.ready:wait(Clock.left(deadline)) == nil then return false end
    end
    return not self.closed
  end

  --- Internal: owes control a report of the endpoints, home region and
  --- services, which [`reporter`] sends. It needs no task, so a listener
  --- closed anywhere (outside a task, or in the `<close>` of one being
  --- killed) is told.
  function report(self)
    self.report_owed = true
    self:wake_reporter()
  end

  --- Internal: has [`reporter`], once it runs, look again.
  function wake_reporter(self)
    local notifier = self.report_notifier
    if notifier ~= nil then notifier:notify_all() end
  end

  --- Internal: the task that sends control each report owed, one update
  --- at a time. One that fails is tried again with backoff, or at once
  --- where what it reports changes. With no connection to control, the
  --- report stays owed until [`polling`] has connected and a map has
  --- come. Control reads none of these from the poll itself.
  function reporter(self)
    local notifier = Poll.notifier()
    self.report_notifier = notifier
    local wait = RETRY_FIRST_NS
    while not self.closed do
      local client = self.client
      if client == nil or not self.mapped or not self.report_owed then
        wait = RETRY_FIRST_NS
        local ok, _ = notifier:wait()
        if ok == nil then return end
      else
        self.report_owed = false
        local home = self.home_derp
        local ok, why = client:update(self:map_options(Clock.seconds(30)))
        if ok ~= nil then
          wait = RETRY_FIRST_NS
          -- A client replaced meanwhile spoke for an old key or session.
          if self.client == client then
            self.reported_home = home
            self.ready:wake()
          end
        else
          self.report_owed = true
          if why.kind == "cancelled" then return end
          self.log("telling control the endpoints: " .. why.message)
          -- A rate-limited answer's wait holds against a change, as Go's.
          local limited = Control.retry_after(why)
          if limited > 0 then
            if not self:pause(limited) then return end
          else
            local slept, why2 = notifier:wait(wait)
            if slept == nil and why2.kind == "cancelled" then return end
            wait = math.min(wait * 2, RETRY_MOST_NS)
          end
        end
      end
    end
  end

  --- Internal: a packet the stack sends, in two parts: its head, and the
  --- bytes `first` to `last` of `rest`, which WireGuard seals after it
  --- with no join (a TCP segment's data). Only UDP flows are noted, and
  --- those come whole.
  function outbound(self, head: string, rest: string, first: integer, last: integer)
    if last < first then NodeFilter.note_out(self.filter, head) end
    local device = self.device
    if device ~= nil then device:send(head, rest, first, last) end
  end

  --- Internal: how many more packets to `destination` the socket takes
  --- now, on the path to the peer WireGuard sends them to.
  function room(self, destination: string): integer
    local device, sock = self.device, self.sock
    if device == nil or sock == nil then return math.maxinteger end
    local public = device:route(destination)
    if public == nil then return math.maxinteger end
    return sock:room(public)
  end

  --- Internal: a packet a peer sent, which WireGuard has already
  --- matched to the peer's AllowedIPs.
  function inbound(self, packet: string)
    local header = Packet.parse(packet)
    if header == nil then return end
    -- What the exit node carries in from the internet opens nothing here, whatever the rules say of "*".
    if self.by_address[header.source] == nil and not tailscale_address(header.source) then
      local stack = self.stack
      if stack ~= nil and NodeFilter.allows_in(self.answers, header) then
        stack:input(packet, header)
      end
      return
    end
    -- Before the filter, as in Go: no rule names Tailscale's own messages.
    if header.protocol == Tsmp.PROTOCOL then
      self:on_tsmp(header)
      return
    end
    local allowed: boolean
    if self:for_peerapi(header) then
      allowed = self:is_ingress(header.source)
    else
      allowed = NodeFilter.allows_in(self.filter, header)
    end
    if not allowed then return end
    local stack = self.stack
    if stack ~= nil then stack:input(packet, header) end
  end

  --- Internal: whether `header` is of a segment that opens a connection
  --- to the node's peerapi. An ingress server's comes in whatever the
  --- filter's rules say, and no other peer's does, so that none can fill
  --- the listener's backlog; Go lets in any peer, to refuse its request.
  function for_peerapi(self, header: Packet.Header): boolean
    local peerapi = self.peerapi
    if peerapi == nil or header.protocol ~= Packet.TCP or header.last - header.first < 13 then
      return false
    end
    -- SYN without ACK. The rest rides on a connection, which may be one
    -- the node itself made from this port.
    if (header.packet:byte(header.first + 13)! & 0x12) ~= 0x02 then return false end
    return string.unpack(">I2", header.packet, header.first + 2) == peerapi.port and
      self:own_address(#header.destination) == header.destination
  end

  --- Internal: whether the policy makes the peer at `source`, an
  --- address's bytes, an ingress server for this node.
  function is_ingress(self, source: string): boolean
    local here = self:own_address(#source)
    return here ~= nil and NodeFilter.caps(self.filter, source, here)[Ingress.CAPABILITY] ~= nil
  end

  --- Internal: a TSMP message a peer sent: a ping is answered, and a
  --- pong wakes the ping it answers.
  function on_tsmp(self, header: Packet.Header)
    local message = Tsmp.parse(Packet.payload(header))
    if message == nil then return end
    if message.kind == "ping" then
      local device = self.device
      if device ~= nil then
        local peerapi = self.peerapi
        local pong = Tsmp.pong(message.data, if peerapi ~= nil then peerapi.port else 0 end)
        local _ = device:send(Packet.ip(header.destination, header.source, Tsmp.PROTOCOL, pong))
      end
      return
    end
    local asked = self.tsmp_asked[message.data]
    if asked == nil or asked.latency_ns ~= nil or asked.address ~= header.source then return end
    asked.latency_ns = Clock.monotonic_ns() - asked.at
    asked.notifier:notify_all()
  end

  --- Internal: has `listener` listen on `stack`, and notes the addresses
  --- its connections name. A service's listener listens at the addresses
  --- the last map gives the service, moving where they change; it fails
  --- on a node that is not tagged, as Go's does.
  function bind(self, listener: Listener, stack: Netstack.Stack)
    local name = listener.service
    if name == nil then
      listener:bind(stack)
    else
      local map = self.map
      if map == nil then return end
      if #map.self.tags == 0 then
        listener:bind(stack, {})
        listener.bound_at = ""
        listener.failure = Failure.new("tailnet: " .. name .. ": only a tagged node hosts a Tailscale Service: " ..
            "give the node a tag (hostinfo RequestTags, or a tagged auth key)")
        return
      end
      local addresses = self:service_addresses(name)
      local sorted: mut {string} = { table.unpack(addresses) }
      table.sort(sorted)
      local at = table.concat(sorted, ",")
      local before = listener.refused
      if at == listener.bound_at and listener.failure == nil and before == nil then return end
      listener.bound_at = at
      listener:bind(stack, addresses)
      local refused = listener.refused
      if refused ~= nil and (before == nil or before.message ~= refused.message) then
        self.log(("%s at port %d: %s: trying again as the addresses change"):format(name, listener.port, refused.message))
      end
    end
    local inner = listener.inner
    if inner ~= nil then
      for _, address in ipairs(inner.all) do
        self.owned[address] = true
      end
    end
  end

  --- Internal: has each open listener listen on `stack`. One the stack
  --- refused is tried again once the rest have moved, as two services may
  --- trade addresses in one map.
  function bind_all(self, stack: Netstack.Stack)
    for listener in pairs(self.listeners) do
      self:bind(listener, stack)
    end
    self:bind_refused(stack)
  end

  --- Internal: judges each Funnel listener by the last map, and has the
  --- peerapi listen while one may take connections, telling control as
  --- that changes.
  function check_funnels(self)
    local map, stack = self.map, self.stack
    if map == nil or stack == nil then return end
    local wanted = false
    for port, listener in pairs(self.by_port) do
      local ok, why = Ingress.access(map.self.cap_map, port)
      if ok ~= nil and self:cert_domains()[1] == nil then
        why = Failure.new("tailnet: Funnel needs a ts.net name for the node, and control gives it none")
      end
      listener.failure = why
      if why == nil then wanted = true end
      listener.waiters:wake()
    end
    local peerapi = self.peerapi
    if wanted and peerapi == nil then
      self:open_peerapi(stack)
    elseif not wanted and peerapi ~= nil then
      self.peerapi = nil
      local _, _ = peerapi:close()
      self:report()
    end
  end

  --- Internal: listens on `stack` for ingress servers.
  function open_peerapi(self, stack: Netstack.Stack)
    local own = self:own_address(4) or self:own_address(16)
    if own == nil then return end
    local peerapi, _ = stack:listen(Ingress.port_of(own))
    if peerapi == nil then
      local other, why = stack:listen(0)
      if other == nil then
        self.log("the peerapi: " .. why.message)
        return
      end
      peerapi = other
    end
    self.peerapi = peerapi
    self:spawn(function()
      while true do
        local conn = peerapi:accept()
        if conn == nil then return end
        if self.peerapi_reads >= Ingress.MOST then
          local _, _ = conn:close()
        else
          self.peerapi_reads = self.peerapi_reads + 1
          self:spawn(function()
            self:on_peerapi(conn)
            self.peerapi_reads = self.peerapi_reads - 1
          end)
        end
      end
    end)
    self:report()
  end

  --- Internal: serves `conn`, a connection a peer made to the peerapi.
  function on_peerapi(self, conn: Net.Conn)
    local peer, _ = conn:peer()
    local from = if peer ~= nil and peer.host ~= nil then Packet.address(peer.host) else nil end
    local why = Ingress.serve(conn, {
      granted = from ~= nil and self:is_ingress(from),
      owns = function(bytes: string): boolean return self:own_address(#bytes) == bytes end,
      tailnet = tailscale_address, domain = self:cert_domains()[1],
      listener = function(port: integer): Ingress.Listener? return self.by_port[port] end,
    })
    if why ~= "" then self.log("Funnel: a connection from " .. peer!.host! .. ": " .. why) end
  end

  --- Internal: tries again each listener the stack refused.
  function bind_refused(self, stack: Netstack.Stack)
    for listener in pairs(self.listeners) do
      if listener.refused ~= nil then self:bind(listener, stack) end
    end
  end

  --- Internal: the addresses the last map gives the service `name`
  --- (the self node's `service-host` capability; a later value wins).
  function service_addresses(self, name: string): {string}
    local map = self.map
    if map == nil then return {} end
    local values = Json.array_of(map.self.cap_map[SERVICE_HOST]) or {}
    local found: {Json.Value} = {}
    for _, v in ipairs(values) do
      local o = Json.object_of(v)
      local listed = if o ~= nil then o[name] else nil end
      if listed ~= nil then found = Json.array_of(listed) or {} end
    end
    local out: mut {string} = {}
    for _, v in ipairs(found) do
      if v is string and Packet.address(v) ~= nil then out[#out + 1] = v end
    end
    return out
  end

  --- Internal: notes that a listener of `name` at `port` opened (or,
  --- with `open` false, closed), for control to be told.
  function advertise(self, name: string, port: integer, open: boolean)
    local ports: mut {integer: boolean} = self.services[name] or {}
    if open then ports[port] = true else ports[port] = nil end
    if next(ports) ~= nil then self.services[name] = ports else self.services[name] = nil end
    self:report()
  end

  --- Internal: makes the stack, the device and the socket, and runs them.
  function build(self, addresses: {string}): (true) | (nil, Failure)
    local stack, why = Netstack.new({
      addresses = addresses, keepalive_ns = self.options.keepalive_ns,
      output_parts = function(head: string, rest: string, first: integer, last: integer)
        self:outbound(head, rest, first, last)
      end,
      room = function(destination: string): integer return self:room(destination) end,
      on_error = function(message: string) self:stack_error(message) end,
    })
    if stack == nil then return nil, why end
    local ok, why2 = self:plane()
    if ok == nil then
      stack:close()
      return nil, why2
    end
    self.stack = stack
    self:spawn(function() stack:run() end)
    self:spawn(function() self:reporter() end)
    self:spawn(function()
      -- The key expiries are wall-clock times, which a sleep of the
      -- machine or a step of its clock brings nearer: looked at again
      -- each minute at least.
      self.peer_ticker:run(Clock.now_ns, function(): integer?
        local at = self.peer_expiry
        if at == nil then return nil end
        return math.min(at, Clock.now_ns() + Clock.seconds(60))
      end, function() self:expire_peers() end)
    end)
    self:bind_all(stack)
    return true
  end

  --- Internal: makes the WireGuard device and the socket under the node
  --- key, and runs them.
  function plane(self): (true) | (nil, Failure)
    local device = Wireguard.new({
      secret = self.node_key!, under_load = self.options.under_load,
      send = function(datagram: string, public?: string, endpoint?: string)
        local sock = self.sock
        -- A cookie reply names no peer, only where the handshake came from.
        if sock ~= nil then local _ = sock:send(datagram, public, endpoint) end
      end,
      deliver = function(packet: string, _public: string) self:inbound(packet) end,
      closed = Exit.closed(),
    })
    local derp_http = self.options.derp_http
    if derp_http == nil then
      derp_http = env_bool("TS_DEBUG_USE_DERP_HTTP")
      if derp_http then
        self.log("WARNING: TS_DEBUG_USE_DERP_HTTP is set: DERP goes over plain HTTP, unencrypted and " ..
            "unauthenticated; unset it outside a development setup")
      end
    end
    local sock, why2 = self.make_sock({
      node = self.node_key!, disco = self.disco!, port = self.options.port, derp_http = derp_http, web_socket = self.options.web_socket,
      receive = function(datagram: string, endpoint: string, _public?: string)
        device:receive(datagram, endpoint)
      end,
      on_endpoints = function(endpoints: {Magicsock.Endpoint})
        local copy: mut {Control.Endpoint} = {}
        for i, e in ipairs(endpoints) do
          copy[i] = { addr = e.addr, type = e.type }
        end
        self.endpoints = copy
        self:report()
      end,
      on_home_derp = function(region: integer)
        self.home_derp = region
        self:report()
      end,
      on_derp_up = function(_region: integer)
        self.ready:wake()
      end,
      on_rebind = function(why: string)
        self.log("the socket rebinds: " .. why)
      end,
      on_room = function()
        local stack = self.stack
        if stack ~= nil then stack:writable() end
      end,
    })
    if sock == nil then
      device:close()
      return nil, Failure.within(why2, "tailnet: the socket")
    end
    self.device, self.sock = device, sock
    self.plane_key = self.node_key!.public.bytes
    self:spawn(function() device:run() end)
    self:spawn(function() sock:run() end)
    return true
  end

  --- Internal: says that the node key expired, and names the tags the
  --- program asked for where the node is known to have others, a likely
  --- cause.
  function why_expired(self): string
    local told = "the node key expired"
    local named = (self.options.hostinfo or {})["RequestTags"]
    if named == nil or #self.tags == 0 then return told end
    local asked = Json.array_of(named) or {}
    local wanted: mut {string} = {}
    for _, tag in ipairs(asked) do
      wanted[#wanted + 1] = tostring(tag)
    end
    local has: mut {string} = { table.unpack(self.tags) }
    table.sort(wanted)
    table.sort(has)
    local want_text, has_text = table.concat(wanted, ", "), table.concat(has, ", ")
    if want_text == has_text then return told end
    return ("%s: the node has the tags %s and asked for %s"):format(told, has_text,
      if want_text == "" then "none" else want_text end)
  end

  --- Internal: takes a network map.
  function apply(self, map: ControlMap.NetMap)
    if self.closed then return end
    if map.self.expired then
      -- The poll ends, and the login that follows registers a new key.
      self:watch_expiry("")
      if #map.self.tags > 0 then self.tags = map.self.tags end
      self.expired_why = self:why_expired()
      local client = self.client
      if client ~= nil then
        self.log(self.expired_why)
        local _, _ = client:close()
      end
      self:drop_peers()
      return
    end
    self:take_control_time(map)
    self:watch_expiry(map.self.key_expiry)
    -- Before the first report to control, which asks for them.
    local before = table.concat(self.tags, ",")
    self.tags = map.self.tags
    local first = not self.mapped
    self.mapped = true
    if table.concat(self.tags, ",") ~= before then
      self:report()
    elseif first then
      -- Not for each map: a wake ends the wait after a report that failed.
      self:wake_reporter()
    end
    if self.stack == nil then
      local addresses = map.self.ips
      -- A map before control has numbered the node (awaiting approval) waits.
      if #addresses == 0 then return end
      local ok, why = self:build(addresses)
      if ok == nil then
        self.failure = why
        self.log("starting the data plane: " .. why.message)
        self:close()
        return
      end
    end
    self.map = map
    self:bind_all(assert(self.stack))
    self:check_funnels()
    self.filter = NodeFilter.renew(self.filter, map.packet_filter)
    local by_address: mut {string: ControlMap.Node} = {}
    for _, n in ipairs({ map.self, table.unpack(map.peers) }) do
      for _, bytes in ipairs(n.ip_bytes) do
        by_address[bytes] = n
      end
    end
    self.by_address = by_address
    local sock = assert(self.sock)
    local derp_map = map.derp_map
    local had = self.derp_map
    if derp_map ~= nil and (had == nil or not DerpMap.equal(derp_map, had)) then
      self.derp_map = derp_map
      sock:set_derp_map(derp_map)
    end
    local client = self.client
    self.version = if client ~= nil then client.version else Control.CAPABILITY_VERSION end
    self.peerless = false
    self:configure(map)
    self.ready:wake()
  end

  --- Internal: gives the device and the socket the peers of `map`, the
  --- last, whose keys hold, and removes the others. A key holds until
  --- control flags it expired or its KeyExpiry passes on control's
  --- clock, whichever is first, as in Go's expiry manager: control may
  --- leave the second to the node, which may be cut off from it.
  function configure(self, map: ControlMap.NetMap)
    local device, sock = self.device, self.sock
    if device == nil or sock == nil then return end
    local version = self.version
    local out = if self.exit_name ~= "" then self:exit_peer() else nil end
    local carrier = if out == nil then "" elseif out.stable_id ~= "" then out.stable_id else out.key end
    -- Before the peers change, so that the next exit node hears nothing
    -- of what went through the last.
    if self.carrier ~= carrier then self:reset_carried() end
    local carries = false
    local wanted: mut {string: boolean} = {}
    local peers: mut {SockPeer} = {}
    local past: mut {string: boolean} = {}
    local restarted: mut {string} = {}
    local now = self:control_now()
    -- How long the first expiry to come has left.
    local soonest: integer? = nil
    for _, p in ipairs(map.peers) do
      local expiry = self:expiry_of(p.key_expiry)
      local left_ns = if expiry == nil then math.maxinteger elseif expiry <= now then 0 else expiry - now end
      -- One left out stays out while its expiry is under a minute off: the
      -- skew of control's clock moves by how late each map comes.
      local was_out = self.lapsed[p.key] == true
      if p.key ~= "" and not p.expired and (left_ns <= 0 or (was_out and left_ns < Clock.seconds(60))) then
        past[p.key] = true
        if not was_out then
          self.log("peer " .. p.name .. ": its node key expired at " .. p.key_expiry)
        end
      elseif p.key ~= "" and not p.expired then
        if expiry ~= nil and (soonest == nil or left_ns < soonest) then soonest = left_ns end
        -- Hybrid handshakes take both sides at 152 or past: control
        -- tells each side the other's version.
        local hybrid = version >= HYBRID_VERSION and p.cap >= HYBRID_VERSION and p.cap_map[DISABLE_HYBRID] == nil
        local allowed: mut {string} = routable(p)
        if out ~= nil and p.key == out.key then
          table.move(Exit.PREFIXES, 1, #Exit.PREFIXES, #allowed + 1, allowed)
          carries = true
        end
        local signature = table.concat(allowed, ",") .. (if hybrid then " hybrid" else "" end)
        wanted[p.key] = true
        -- A peer whose disco key changed has restarted, and forgotten its
        -- WireGuard sessions, but for one it made before this map came.
        local was = self.discos[p.key]
        if was ~= nil and was ~= p.disco_key and p.disco_key ~= "" then
          restarted[#restarted + 1] = p.key
        end
        -- A map that leaves the key out keeps the last: a peer that comes
        -- back with another restarted all the same.
        if p.disco_key ~= "" then self.discos[p.key] = p.disco_key end
        if self.configured[p.key] ~= signature then
          local ok, why = device:set_peer(p.key, { allowed_ips = allowed, hybrid = hybrid })
          if ok ~= nil then
            self.configured[p.key] = signature
          else
            self.log("peer " .. p.name .. ": " .. why.message)
          end
        end
        peers[#peers + 1] = { public = p.key, disco = p.disco_key, endpoints = p.endpoints, home_derp = p.home_derp }
      end
    end
    for public in pairs(self.configured) do
      if wanted[public] == nil then
        device:remove_peer(public)
        self.configured[public] = nil
      end
    end
    for public in pairs(self.discos) do
      if wanted[public] == nil then self.discos[public] = nil end
    end
    sock:set_peers(peers)
    -- Once the socket has the new disco keys: a handshake begun here
    -- takes no path to the process before.
    for _, public in ipairs(restarted) do
      device:restarted(public)
    end
    self.lapsed = past
    if carries then self.carrier = carrier else self:reset_carried() end
    if soonest == nil then
      self.peer_expiry = nil
    else
      -- At most a day on, which no expiry control may send overflows.
      local at = Clock.now_ns() + math.min(soonest, Clock.hours(24))
      self.peer_expiry = at
      self.peer_ticker:armed(at)
    end
  end

  --- Connects to control, registers, and runs the node's tasks in the
  --- caller's run, returning once the first network map has given the
  --- node its addresses and peers can reach it: the socket is on its
  --- home DERP region and control has taken that region, or the node's
  --- map names it. That last
  --- wait ends after 5 seconds or at `timeout_ns`, logged, and `up` then
  --- returns true, since direct paths may serve where DERP cannot.
  ---
  --- True, or nil and a [`Failure`] where control cannot be reached,
  --- refuses the registration, or `timeout_ns` passes before the first
  --- map (no limit where nil: a login URL waits on a person), or the
  --- node is closed or the task cancelled meanwhile. Runs in a task of
  --- [`Poll.run`]; the run goes on until [`close`]. Where it fails
  --- before control has registered the node, `up` may be called again;
  --- where it fails after, the node is closed.
  function up(self, timeout_ns?: integer): (true) | (nil, Failure)
    if not Poll.in_task() then error("tailnet: up runs in a task of Poll.run", 2) end
    Poll.checked_ns(timeout_ns, "tailnet", "timeout_ns", 2)
    if self.closed then return nil, Failure.new("tailnet: the node is closed") end
    if self.started then return nil, Failure.new("tailnet: the node is already up") end
    self.started = true
    local deadline = Clock.deadline(timeout_ns)
    local loaded, why = self:load()
    if loaded == nil then
      self.started = false
      return nil, why
    end
    local ok, why2 = self:login(deadline, deadline)
    if ok == nil then
      self.started = false
      return nil, why2
    end
    self:spawn(function() self:polling() end)
    while self.stack == nil do
      if self.closed then return nil, self.failure or Failure.new("tailnet: the node is closed") end
      local waited, why3 = self.ready:wait(Clock.left(deadline))
      if waited == nil then
        -- Half up is no state to leave: the map poll would go on.
        self:close()
        return nil, why3
      end
    end
    local reached, why4 = self:reachable(deadline)
    if reached == nil then
      self:close()
      return nil, why4
    end
    return true
  end

  -- TODO: a peer learns the node's home region from its own next map,
  -- which may come a little after this node's; a handshake it sends
  -- before waits wireguard-go's 5 s retry. If a live test against real
  -- control (todo http-tailnet-interop-headscale) shows that delay,
  -- have the peer send a pending handshake again once a path appears.

  --- Internal: waits, at most REACHABLE_WAIT_NS and to `deadline`, until
  --- a peer can reach the node: the socket is on its home DERP region,
  --- and control has taken a report of that region, or the node's own
  --- map names it. Tailscale's control names a node's home only in its
  --- peers' maps; a peer may get its map with the home a little after
  --- control takes it (see the TODO below). A peer that sends before
  --- loses its first handshake.
  --- True once reached or past the wait (logged); nil and a [`Failure`]
  --- where the node closes or the task is cancelled meanwhile.
  function reachable(self, deadline?: integer): (true) | (nil, Failure)
    local until_ns = Clock.monotonic_ns() + REACHABLE_WAIT_NS
    if deadline ~= nil and deadline < until_ns then until_ns = deadline end
    while true do
      if self.closed then return nil, self.failure or Failure.new("tailnet: the node is closed") end
      local sock, map = self.sock, self.map
      if sock ~= nil and sock:home_up() then
        local home = sock:home_derp()
        if home == 0 or self.reported_home == home or (map ~= nil and map.self.home_derp == home) then
          return true
        end
      end
      local waited, why = self.ready:wait(Clock.left(until_ns))
      if waited == nil then
        if why.kind == "cancelled" then return nil, why end
        local sock_now, map_now = self.sock, self.map
        local home = if sock_now ~= nil then sock_now:home_derp() else 0 end
        local home_up = sock_now ~= nil and sock_now:home_up()
        local named = if map_now ~= nil then map_now.self.home_derp else 0 end
        self.log(("up: going on before peers can reach the node through its home DERP region " ..
          "(the socket's home region %d, %s; control took region %d; the node's map names region %d)"):format(
            home, if home_up then "connected" else "not connected" end, self.reported_home, named))
        return true
      end
    end
  end

  --- The node's tailnet addresses, IPv4 first as control lists them
  --- (`100.101.102.103`, `fd7a:115c:a1e0::1`); none before it is up.
  function addresses(self): {string}
    local map = self.map
    return if map ~= nil then map.self.ips else {} end
  end

  --- The last network map control sent; nil before the first.
  function netmap(self): ControlMap.NetMap?
    return self.map
  end

  --- The ts.net names control lets this node get certificates for (the
  --- map's `CertDomains`, `host.tailnet.ts.net`): none before the node
  --- is up, or where the tailnet has HTTPS certificates off.
  function cert_domains(self): {string}
    local map = self.map
    if map == nil then return {} end
    return Cert.domains(map.dns)
  end

  --- The certificate of one of the node's ts.net names, for
  --- [`Net.ServeSpec.tls`] (or [`Web.serve`]'s `server.tls`) beside a
  --- listener of [`listen`] in `listening`, as tsnet's ListenTLS. The
  --- name is the map's, so the node is up before the server's first
  --- load: in the app's lifespan, which runs first.
  ---
  ---     local node = Tailnet.new{ hostname = "wiki", state = "/var/lib/wiki/tailnet" }
  ---     local app = Web.app{
  ---       routes = routes,
  ---       lifespan = function(): function()
  ---         assert(node:up())
  ---         return function() node:close() end
  ---       end,
  ---     }
  ---     assert(Web.serve(app, { server = { listening = { assert(node:listen(443)) }, tls = node:certs({ ca_classical = true }) } }))
  ---
  --- Each load serves the one kept in `opts.dir` while it is valid, and
  --- otherwise has Let's Encrypt issue one by dns-01, whose TXT record
  --- control publishes for the node; the server that holds it renews
  --- it. A first load is tried again where control did not publish the
  --- record, the CA did not answer or its check failed
  --- ([`Acme.Auto.again`]), or `opts.domain` is not yet among the map's
  --- names, as a Service's is until control lists the node as its host.
  --- A load that must issue while the node has lost its connection to
  --- control waits up to 3 minutes, for all its names together, for the
  --- node to reconnect.
  --- With `opts.domains`, a load gets each name's in turn (an issue
  --- waits about a minute on control and the CA), and serves the names it
  --- got: one that fails keeps the certificate last served for it until
  --- that expires, and is reported and asked for again as
  --- [`Tls.CertsOptions.lacking`] says, while the others are served and
  --- renewed. A load that gets none fails.
  --- A first load fails for good, saying what to do, where the node is
  --- not up, the tailnet gives it no name to certify (HTTPS certificates off),
  --- or there is no directory to keep it in.
  -- TODO: a wildcard certificate (`*.<name>`), which tailscaled gets
  -- where the map grants the dns-subdomain-resolve capability; waits on
  -- a caller that serves a node's subdomains.
  function certs(self, opts?: CertOptions): Tls.Certs
    local o: CertOptions = opts or {}
    Poll.checked_ns(o.settle_ns, "tailnet", "opts.settle_ns", 2)
    local many = o.domains
    if many ~= nil then
      if o.domain ~= nil then
        error("tailnet: certs takes opts.domain or opts.domains, not both", 2)
      end
      if #many == 0 then error("tailnet: opts.domains names no name", 2) end
      local seen: mut {string: boolean} = {}
      for _, name in ipairs(many) do
        if seen[name] == true then error("tailnet: opts.domains names " .. name .. " twice", 2) end
        seen[name] = true
      end
    end
    local lets_encrypt = o.directory == nil or o.directory == Acme.LETS_ENCRYPT or
      o.directory == Acme.LETS_ENCRYPT_STAGING
    if lets_encrypt and o.ca_classical ~= true then
      error("tailnet: Let's Encrypt offers no hybrid ML-KEM key exchange yet, so certs reaches it " ..
          "only with opts.ca_classical = true (the request for the certificate goes classical; " ..
          "what the server serves keeps to opts.classical)", 2)
    end
    -- One issuer per name: a renamed node (another CertDomains) gets
    -- another, kept in its own directory.
    local issuers: mut {string: Acme.Auto} = {}
    -- Whether a name the last load failed to get may come at a later one:
    -- its issuer says so ([`Acme.Auto.again`]), or it is not yet among
    -- the map's names, as a Service's is until control lists the node as
    -- its host, which a map after the first may do.
    local passing = false
    -- How long the load under way may still wait for the node to
    -- reconnect to control, for all its names together.
    local reconnect_left = 0
    local function again(): boolean return passing end
    -- The pairs of `wanted` (the first of the node's names where nil),
    -- kept in `kept` (the node's state's certs/<domain> where nil).
    local function pairs_of(wanted: string?, kept: string?, min_validity_ns?: integer): ({Tls.Pair}) | (nil, Failure)
      if self.map == nil then
        return nil, Failure.new("tailnet: the node is not up: certs reads its name from the map, so bring it up " ..
            "first (node:up() in the app's lifespan)")
      end
      local domains = self:cert_domains()
      if #domains == 0 then
        return nil, Failure.new("tailnet: control gives this node no name to certify: turn on MagicDNS and " ..
            "HTTPS Certificates in the tailnet's DNS settings")
      end
      local domain = wanted or domains[1]!
      local listed = false
      for _, d in ipairs(domains) do
        if d == domain then listed = true end
      end
      if not listed then
        passing = true
        return nil, Failure.new(("tailnet: %s is none of the node's names to certify: %s"):format(domain,
          table.concat(domains, ", ")))
      end
      local auto = issuers[domain]
      if auto == nil then
        local dir = kept
        local state = self.options.state
        if dir == nil and state is string then dir = state .. "/certs/" .. domain end
        if dir == nil then
          return nil, Failure.new("tailnet: certs needs opts.dir to keep the certificate in: the node's state is no directory")
        end
        auto = Cert.auto({
          domain = domain, dir = dir, settle_ns = o.settle_ns, directory = o.directory, classical = o.ca_classical,
          key = o.key, request = o.request, pause = o.pause,
          set_dns = function(name: string, value: string): (true) | (nil, Failure)
            local retried = false
            while true do
              local began = Clock.monotonic_ns()
              local client, unconnected = self:connected(reconnect_left)
              reconnect_left = math.max(reconnect_left - (Clock.monotonic_ns() - began), 0)
              if client == nil then return nil, unconnected end
              -- Read after the wait: a login may have renewed the key.
              local node = assert(self.node_key)
              self.log("certs: publishing " .. name)
              local set, why = client:set_dns(node.public, name, "TXT", value, SET_DNS_NS)
              if set ~= nil then
                self.log("certs: published " .. name)
                return true
              end
              if retried or not self:dropped(client, why) then return nil, why end
              retried = true
            end
          end,
        })
        issuers[domain] = auto
      end
      local got, why = auto.source(min_validity_ns)
      if got ~= nil then return got end
      if auto.again() then passing = true end
      return nil, why
    end
    -- The pairs each name of `many` was last given.
    local last: mut {string: {Tls.Pair}} = {}
    -- Why the last load lacks a new certificate for some of `many`.
    local lacks: string? = nil
    return Tls.certs(function(min_validity_ns?: integer): ({Tls.Pair}) | (nil, Failure)
      passing = false
      reconnect_left = RECONNECT_WAIT_NS
      if many == nil then return pairs_of(o.domain, o.dir, min_validity_ns) end
      -- One name after another, as tailscaled issues them.
      local all: mut {Tls.Pair} = {}
      local given: mut {string: {Tls.Pair}} = {}
      local lacking: mut {string} = {}
      for _, name in ipairs(many) do
        local dir = o.dir
        -- Loaded on its own first, so a name whose issuer raises or
        -- whose pair is refused fails alone.
        local ok, why = Tls.certs(function(least?: integer): ({Tls.Pair}) | (nil, Failure)
          local pairs_got, trouble = pairs_of(name, if dir ~= nil then dir .. "/" .. name else nil end, least)
          if pairs_got == nil then return nil, trouble end
          given[name] = pairs_got
          return pairs_got
        end):load(min_validity_ns)
        local pairs_given = given[name]
        if ok and pairs_given ~= nil then
          last[name] = pairs_given
        else
          lacking[#lacking + 1] = name .. ": " .. tostring(why)
        end
      end
      for _, name in ipairs(many) do
        local held = last[name]
        -- One kept past its expiry would fail the load of the others.
        if held ~= nil then
          local usable, _ = Tls.certs(Tls.static(held)):load()
          if usable then table.move(held, 1, #held, #all + 1, all) end
        end
      end
      local why = table.concat(lacking, "; ")
      if #all == 0 then return nil, Failure.new(why) end
      lacks = if #lacking > 0 then why else nil end
      return all
    end, { again = again, lacking = function(): string? return lacks end, alpn = o.alpn, classical = o.classical, clients = o.clients })
  end

  --- Internal: the code of DERP region `id`; "" for 0.
  function derp_code(self, id: integer): string
    if id == 0 then return "" end
    local map = self.map
    local derp_map = if map ~= nil then map.derp_map else nil end
    local region = if derp_map ~= nil then (derp_map.regions or {})[id] else nil end
    local code = if region ~= nil then region.region_code else "" end
    return if code ~= "" then code else tostring(id) end
  end

  --- Internal: `n` of the map as a status lists it; `out_key` is the
  --- node key of the exit node in use.
  function status_peer(self, n: ControlMap.Node, own: boolean, out_key?: string): TsNode.Peer
    local sock, device = self.sock, self.device
    local os = n.hostinfo["OS"]
    local online = if own then self.client ~= nil else n.online == true end
    local relay, direct, active = "", "", false
    local handshake: string? = nil
    local rx, tx: integer?, integer? = nil, nil
    if own then
      if sock ~= nil then relay = self:derp_code(sock:home_derp()) end
    else
      relay = self:derp_code(n.home_derp)
      if sock ~= nil then direct = sock:path(n.key) or "" end
      local wg = if device ~= nil then device:peer(n.key) else nil end
      if wg ~= nil then
        active = wg.established
        rx, tx = wg.received_bytes, wg.sent_bytes
        local at = wg.last_handshake_ns
        if at ~= nil then handshake = Time.format_rfc3339(at) end
      end
    end
    return {
      id = n.stable_id, host_name = n.hostname, dns_name = (n.name:gsub("%.$", "")), os = if os is string then os else "" end,
      user_id = n.user, addresses = n.ips, tags = { table.unpack(n.tags) }, online = online, active = active, exit_node = n.key == out_key,
      exit_node_option = Exit.offers(n), relay = relay, direct = direct,
      last_seen = if not online and n.last_seen ~= "" then n.last_seen else nil end,
      key_expiry = if n.key_expiry ~= "" and n.key_expiry:sub(1, 5) ~= "0001-" then n.key_expiry else nil end,
      last_handshake = handshake,
      rx_bytes = rx, tx_bytes = tx,
    }
  end

  --- The node's status, shaped as tailscaled's ([`cosmic.tailscale.Status`]),
  --- so a reader of a [`TsNode.Source`] takes either: its state
  --- (`NoState` before [`up`], `NeedsLogin` while a person is to visit
  --- `auth_url`, `Starting` until the first map, `Running`, `Stopped`
  --- once closed), itself, and each peer with the DERP region it is
  --- homed at (`relay`), the direct path its datagrams take where they
  --- do (`direct`), whether WireGuard holds a session with it now
  --- (`active`: a session lives up to 3 minutes past its handshake, where
  --- tailscaled's Active means traffic in about the last 2), its last
  --- handshake and whether control says it is
  --- online. `health` names what keeps peers from reaching the node: a
  --- node key control expired, no connection to control, or to its home
  --- DERP region, or a service's or Funnel listener that may take no
  --- connection; and why the exit node chosen carries nothing. Never fails.
  function status(self): (TsNode.Status) | (nil, Failure)
    local map = self.map
    local state = "NoState"
    if self.closed then
      state = "Stopped"
    elseif self.auth_url ~= "" then
      state = "NeedsLogin"
    elseif map ~= nil and self.stack ~= nil then
      state = "Running"
    elseif self.started then
      state = "Starting"
    end
    local health: mut {string} = {}
    local out: ControlMap.Node? = nil
    local failure = self.failure
    if failure ~= nil then health[#health + 1] = failure.message end
    if self.started and not self.closed then
      if self.expired_why ~= "" then health[#health + 1] = self.expired_why end
      if self.client == nil then health[#health + 1] = "not connected to control" end
      local sock = self.sock
      if sock ~= nil and not sock:home_up() then
        local home = sock:home_derp()
        health[#health + 1] = if home == 0 then "no home DERP region yet"
          else "not connected to the home DERP region " .. self:derp_code(home) end
      end
      if map ~= nil and self.exit_name ~= "" then
        local chosen, unchosen = self:exit_node()
        out = chosen
        if chosen == nil then
          health[#health + 1] = unchosen.message
        elseif chosen.online == false then
          health[#health + 1] = "the exit node " .. self.exit_name .. " is offline"
        end
      end
      local refused: mut {string} = {}
      for listener in pairs(self.listeners) do
        local why = listener.failure or listener.refused
        if why ~= nil then refused[#refused + 1] = why.message end
      end
      for port, listener in pairs(self.by_port) do
        local why = listener.failure
        if why ~= nil then refused[#refused + 1] = ("port %d: %s"):format(port, why.message) end
      end
      table.sort(refused)
      table.move(refused, 1, #refused, #health + 1, health)
    end
    local peers: mut {TsNode.Peer} = {}
    local own: TsNode.Peer? = nil
    if map ~= nil then
      own = self:status_peer(map.self, true)
      for _, n in ipairs(map.peers) do
        peers[#peers + 1] = self:status_peer(n, false, if out ~= nil then out.key else nil end)
      end
    end
    table.sort(peers, function(a: TsNode.Peer, b: TsNode.Peer): boolean
      if a.dns_name ~= b.dns_name then return a.dns_name < b.dns_name end
      return a.id < b.id
    end)
    local suffix = self:suffix()
    return {
      version = ("cosmic.tailnet (capability version %d)"):format(Control.CAPABILITY_VERSION),
      backend_state = state, auth_url = if self.auth_url ~= "" then self.auth_url else nil end, self = own,
      addresses = self:addresses(), health = health, tailnet = if map ~= nil then map.domain else "" end,
      magic_dns_suffix = suffix, magic_dns = suffix ~= "", cert_domains = self:cert_domains(), peers = peers,
      users = if map ~= nil then map.user_profiles else {} end,
    }
  end

  --- Pings the peer at `target`, a tailnet address (a service's too) or
  --- a MagicDNS name ([`lookup`]), as `kind` says. "disco", where nil, is
  --- what `tailscale ping` does by default: over DERP and to each direct
  --- path at once, returning the first pong, which says whether the peer
  --- answered directly (`endpoint`) or through a DERP region
  --- (`derp_region`). A pong over a direct path makes it the one traffic
  --- takes, so pinging again until `endpoint` is set is how `tailscale
  --- ping` waits for a direct path. "TSMP" is `tailscale ping --tsmp`:
  --- through the WireGuard tunnel, with a handshake first where there is no
  --- session, and the pong says only how long it took. Waits at most
  --- `timeout_ns`, 5 s where nil. Nil and a [`Failure`]
  --- before the node is up, for a target no peer is, a peer with no disco
  --- key (for "disco"), or where no pong came. Runs in a task of
  --- [`Poll.run`].
  function ping(self, target: string, kind?: PingKind, timeout_ns?: integer): (Ping) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "tailnet", "timeout_ns", 2)
    local sock, device = self.sock, self.device
    if sock == nil or device == nil then
      return nil, Failure.new("tailnet: ping: the node is not up")
    end
    local address = self:lookup(target)
    local bytes = if address ~= nil then Packet.address(address) else nil end
    local public = if bytes ~= nil then device:route(bytes) else nil end
    if bytes == nil or public == nil then
      return nil, Failure.new("tailnet: ping: no peer is " .. target)
    end
    if kind == "TSMP" then
      local latency_ns, why = self:tsmp_ping(device, bytes, timeout_ns or TSMP_PING_NS)
      if latency_ns == nil then return nil, Failure.within(why, "tailnet: ping " .. target) end
      return { latency_ns = latency_ns }
    end
    local pong, why = sock:ping(public, timeout_ns)
    if pong == nil then return nil, Failure.within(why, "tailnet: ping " .. target) end
    local region = pong.derp_region
    return {
      latency_ns = pong.latency_ns, endpoint = pong.endpoint,
      derp_region = if region ~= nil then self:derp_code(region) else nil end,
    }
  end

  --- Internal: how long a TSMP ping of the peer at `address`, its bytes,
  --- takes, waiting as long as `timeout_ns`.
  function tsmp_ping(self, device: Wireguard.Device, address: string, timeout_ns: integer): (integer) | (nil, Failure)
    local own = self:own_address(#address)
    if own == nil then return nil, Failure.new("the node has no address of its family") end
    local data = assert(Rand.entropy(Tsmp.DATA_BYTES))
    local at = Clock.monotonic_ns()
    local asked: TsmpAsked = { address = address, at = at, notifier = Poll.notifier(), latency_ns = nil }
    self.tsmp_asked[data] = asked
    local _ = device:send(Packet.ip(own, address, Tsmp.PROTOCOL, Tsmp.ping(data)))
    local failed: Failure? = nil
    while asked.latency_ns == nil and failed == nil do
      if self.closed then
        failed = Failure.new("the node is closed")
      else
        local ok, why = asked.notifier:wait(Clock.left(at + timeout_ns))
        if ok == nil then
          failed = if why.kind == "timeout" then Failure.timeout("no pong") else why end
        end
      end
    end
    self.tsmp_asked[data] = nil
    local latency_ns = asked.latency_ns
    if latency_ns == nil then return nil, failed! end
    return latency_ns
  end

  --- Internal: the bytes of the node's own address of `length` bytes, 4
  --- or 16; nil before the first map, or where it has none.
  function own_address(self, length: integer): string?
    local map = self.map
    if map == nil then return nil end
    for _, own in ipairs(map.self.ip_bytes) do
      if #own == length then return own end
    end
    return nil
  end

  --- Datagrams this node dropped, unsent, to keep to the rate each DERP
  --- region's server set, by region id ([`cosmic.tailnet.magicsock.Socket.derp_drops`]); none
  --- before the node is up.
  function derp_drops(self): {integer: integer}
    local sock = self.sock
    if sock == nil then return {} end
    return sock:derp_drops()
  end

  --- Listens for TCP connections at `port` (1 to 65535) on each of the
  --- node's addresses: an acceptor for [`Net.ServeSpec.listening`], usable
  --- before the node is up (it takes connections from then). Nil and a
  --- [`Failure`] where the node is up and the port is taken; raises for
  --- a port out of range or `opts.addresses` ([`listen_service`]
  --- listens at a service's).
  function listen(self, port: integer, opts?: Netstack.ListenOptions): (Listener) | (nil, Failure)
    if math.type(port) ~= "integer" or port < 1 or port > 65535 then
      error("tailnet: a port to listen at is from 1 to 65535", 2)
    end
    if opts ~= nil and opts.addresses ~= nil then
      error("tailnet: a node listens at its own addresses: listen_service listens at a service's", 2)
    end
    if self.closed then return nil, Failure.new("tailnet: the node is closed") end
    local listener: Listener = {
      address = Net.tcp("0.0.0.0", port), service = nil, bound_at = "", on_close = nil, ready = self.ready,
      gone = function(): boolean return self.closed end,
      open_set = self.listeners, port = port, options = opts, inner = nil,
      failure = nil, refused = nil, open = true,
    }
    local stack = self.stack
    if stack ~= nil then
      self:bind(listener, stack)
      local failure = listener.failure
      if failure ~= nil then return nil, failure end
    end
    self.listeners[listener] = true
    return listener
  end

  --- Hosts the Tailscale Service `name` (`svc:wiki`) at `port` (1 to
  --- 65535), as Go's tsnet `ListenService` does: tells control the node
  --- serves it there (Hostinfo `ServicesHash`, and the list control asks
  --- for), and returns an acceptor for [`Net.ServeSpec.listening`] that
  --- takes TCP connections to the service's addresses at `port` once
  --- control has approved the node as the service's host and given them;
  --- until then `accept` waits. Usable before the node is up; where the
  --- node's map then says it is not tagged, `accept` fails. A service of
  --- several ports takes a listener of each, and closing one withdraws
  --- its port. Nil and a [`Failure`] for a name that is not `svc:` and
  --- a DNS label, a port of the service a listener already holds, a
  --- node that is closed, or one whose map says it is not tagged (only
  --- tagged nodes host services); raises for a port out of range or
  --- `opts.addresses`, which the service's are.
  --- The service is reached at `<label>.<tailnet's domain>` ([`service_fqdn`]).
  function listen_service(self, name: string, port: integer, opts?: Netstack.ListenOptions):
      (Listener) | (nil, Failure)
    if math.type(port) ~= "integer" or port < 1 or port > 65535 then
      error("tailnet: a port to listen at is from 1 to 65535", 2)
    end
    if opts ~= nil and opts.addresses ~= nil then
      error("tailnet: a service's listener listens at the addresses control gives the service", 2)
    end
    if not TsNode.service_name_ok(name) then
      return nil, Failure.new("tailnet: " .. name .. " is no Tailscale Service name: `svc:` and a DNS label, " ..
          "as svc:wiki")
    end
    if self.closed then return nil, Failure.new("tailnet: the node is closed") end
    local ports = self.services[name]
    if ports ~= nil and ports[port] ~= nil then
      return nil, Failure.new(("tailnet: %s is already hosted at port %d: close that listener first"):format(name, port))
    end
    local listener: Listener = {
      address = Net.tcp("0.0.0.0", port), service = name, bound_at = "", on_close = nil, ready = self.ready,
      gone = function(): boolean return self.closed end,
      open_set = self.listeners, port = port, options = opts, inner = nil,
      failure = nil, refused = nil, open = true,
    }
    local stack = self.stack
    if stack ~= nil then
      self:bind(listener, stack)
      local failure = listener.failure or listener.refused
      if failure ~= nil then return nil, failure end
    end
    self.listeners[listener] = true
    listener.on_close = function()
      self:advertise(name, port, false)
      -- The address and port it held may be what another was refused for.
      local on = self.stack
      if on ~= nil and not self.closed then self:bind_refused(on) end
    end
    self:advertise(name, port, true)
    return listener
  end

  --- Listens for connections of the public internet at `port` through
  --- Tailscale Funnel, as Go's tsnet `ListenFunnel` with `FunnelOnly`: an
  --- acceptor for [`Net.ServeSpec.listening`], usable before the node is
  --- up. Funnel opens ports 443, 8443 and 10000, and carries TLS alone, to
  --- the node's first name of [`cert_domains`], so the server presents its
  --- certificate ([`certs`]); it stands beside a listener of [`listen`]
  --- where the tailnet is to reach the site too:
  ---
  ---     assert(Web.serve(app, { server = {
  ---       listening = { assert(node:listen(443)), assert(node:listen_funnel(443)) },
  ---       tls = node:certs({ ca_classical = true }),
  ---     } }))
  ---
  --- The peer of a connection is the client's own address on the
  --- internet, as Tailscale's ingress server names it. It is no node, so
  --- [`Web.tailnet`] gives its requests no identity, and refuses them
  --- but with `required = false`; [`Web.tailnet_funnel`] tells them apart.
  ---
  --- The tailnet must have HTTPS certificates on, and its policy give the
  --- node the `funnel` attribute with the port. Nil and a [`Failure`]
  --- where the node is up and its map says otherwise, where a Funnel
  --- listener already holds the port, or where the node is closed; where
  --- the map comes later and says so, `accept` fails. Raises for a port
  --- out of range or `opts.addresses`.
  function listen_funnel(self, port: integer, opts?: Netstack.ListenOptions): (Ingress.Listener) | (nil, Failure)
    if math.type(port) ~= "integer" or port < 1 or port > 65535 then
      error("tailnet: a port to listen at is from 1 to 65535", 2)
    end
    local o: Netstack.ListenOptions = opts or {}
    if o.addresses ~= nil then
      error("tailnet: a Funnel listener has no addresses of its own", 2)
    end
    Poll.checked_ns(o.timeout_ns, "tailnet", "opts.timeout_ns", 2)
    if self.closed then return nil, Failure.new("tailnet: the node is closed") end
    if self.by_port[port] ~= nil then
      return nil, Failure.new(("tailnet: port %d has a Funnel listener already: close that one first"):format(port))
    end
    local listener = Ingress.listener(port, o.timeout_ns, o.backlog, function()
      self.by_port[port] = nil
      if not self.closed then self:check_funnels() end
    end)
    self.by_port[port] = listener
    self.funnel_addresses[listener.address] = true
    self:check_funnels()
    local failure = listener.failure
    if failure ~= nil then
      local _, _ = listener:close()
      return nil, failure
    end
    return listener
  end

  --- Internal: the node's MagicDNS suffix, its own name past the first
  --- label (Go's MagicDNSSuffix); "" before the first map.
  function suffix(self): string
    local map = self.map
    if map == nil then return "" end
    local own = map.self.name:lower():gsub("^%.+", ""):gsub("%.+$", "")
    return own:match("^[^.]+%.(.+)$") or own
  end

  --- The name the Tailscale Service `name` is reached at, as Go's tsnet
  --- names it: `wiki.example.ts.net` for `svc:wiki`. Nil before the
  --- node's first map, or for a name that is no service's.
  function service_fqdn(self, name: string): string?
    if not TsNode.service_name_ok(name) then return nil end
    local suffix = self:suffix()
    if suffix == "" then return nil end
    return name:sub(5) .. "." .. suffix
  end

  --- The address of `name`, a MagicDNS name of the map (`db.example.ts.net`,
  --- a final dot or not, any case, or `db`, a name of one label, under
  --- the node's own MagicDNS suffix alone, as Go resolves it), or of a
  --- numeric address as it is: IPv4 where the node has an IPv4 address.
  --- A name no node has is looked up in the DNS configuration's A and
  --- AAAA extra records, where a Tailscale Service's name is. Nil where
  --- the map names none.
  function lookup(self, name: string): string?
    if host_of(name) ~= nil and name:find("]", 1, true) == nil then return name end
    local map = self.map
    if map == nil then return nil end
    local wanted = name:lower():gsub("%.$", "")
    if wanted == "" then return nil end
    if wanted:find(".", 1, true) == nil then
      local suffix = self:suffix()
      if suffix == "" then return nil end
      wanted = wanted .. "." .. suffix
    end
    for _, n in ipairs({ map.self, table.unpack(map.peers) }) do
      local full = n.name:lower():gsub("%.$", "")
      if wanted == full then
        for at, bytes in ipairs(n.ip_bytes) do
          if #bytes == 4 then return n.ips[at] end
        end
        return n.ips[1]
      end
    end
    -- The DNS configuration's own records: a Tailscale Service's name.
    local dns = map.dns
    local records = if dns ~= nil then Json.array_of(dns["ExtraRecords"]) else nil end
    local fallback: string? = nil
    for _, v in ipairs(records or {}) do
      local r = Json.object_of(v)
      if r ~= nil then
        local rname, value, kind = r["Name"], r["Value"], r["Type"]
        local bytes = if value is string then Packet.address(value) else nil end
        local fits = bytes ~= nil and (kind == nil or kind == "" or (kind == "A" and #bytes == 4) or
          (kind == "AAAA" and #bytes == 16))
        if rname is string and value is string and fits and rname:lower():gsub("%.$", "") == wanted then
          if bytes ~= nil and #bytes == 4 then return value end
          if bytes ~= nil then fallback = fallback or value end
        end
      end
    end
    return fallback
  end

  --- Internal: the peer chosen to carry traffic to the internet; nil and
  --- a [`Failure`] where the last map has no such peer, or it may not.
  function exit_peer(self): (ControlMap.Node) | (nil, Failure)
    local name = self.exit_name
    local map = self.map
    local n: ControlMap.Node? = nil
    if map ~= nil and self.exit_id ~= "" then
      for _, p in ipairs(map.peers) do
        if p.stable_id == self.exit_id then n = p end
      end
      if n == nil then
        return nil, Failure.new("tailnet: the exit node " .. name .. " is gone from the tailnet: choose one again")
      end
    else
      local address = self:lookup(name)
      local bytes = if address ~= nil then Packet.address(address) else nil end
      n = if bytes ~= nil then self.by_address[bytes] else nil end
    end
    if n == nil or map == nil or n.id == map.self.id then
      return nil, Failure.new("tailnet: no peer is named " .. name .. ", the exit node")
    end
    if not Exit.offers(n) then
      return nil, Failure.new("tailnet: " .. name .. " is no exit node: run `tailscale set --advertise-exit-node` " ..
          "on it, then allow it in the tailnet's admin console")
    end
    self.exit_id = n.stable_id
    return n
  end

  --- Internal: [`exit_peer`], or nil and a [`Failure`] too where its node
  --- key has expired, so that it carries nothing.
  function exit_node(self): (ControlMap.Node) | (nil, Failure)
    local n, why = self:exit_peer()
    if n == nil then return nil, why end
    if n.expired or self.lapsed[n.key] == true then
      return nil, Failure.new("tailnet: the node key of the exit node " .. self.exit_name .. " has expired")
    end
    return n
  end

  --- Internal: resets each connection that the exit node carried.
  function reset_carried(self)
    local stack = self.stack
    if self.carrier == "" or stack == nil then return end
    self.carrier = ""
    stack:reset_to(function(address: string): boolean
      return self.by_address[address] == nil and not tailscale_address(address)
    end, "tailnet: the exit node it went through carries it no more")
  end

  --- Reaches the internet through the peer `name`, an exit node of the
  --- tailnet: its MagicDNS name, that name's first label, or an address of
  --- it. In place of any chosen before; nil for none, the start's state
  --- unless [`Options.exit_node`] names one. [`dial`] then takes public
  --- names and addresses. The exit node sees each host reached, so it is
  --- one the program's user chose. Before the node is up, and while the
  --- peer is away or not allowed to be one, the choice stands and such a
  --- dial fails. The choice is of that machine, not of its name: renamed
  --- it serves on, and another that takes the name does not serve. A
  --- connection through the exit node is reset once another carries the
  --- traffic, or none.
  ---
  --- True, or nil and a [`Failure`] where the last map has no such peer or
  --- control does not let it be one; what was chosen before then stands.
  function use_exit_node(self, name?: string): (true) | (nil, Failure)
    local before, before_id = self.exit_name, self.exit_id
    self.exit_name, self.exit_id = name or "", ""
    local map = self.map
    if map == nil then return true end
    if self.exit_name ~= "" then
      local found, why = self:exit_node()
      if found == nil then
        self.exit_name, self.exit_id = before, before_id
        return nil, why
      end
    end
    -- Not while this node may have no peers: the next map puts them back.
    if not self.peerless then self:configure(map) end
    return true
  end

  --- Connects to `host` at `port` over the tailnet: `host` is a numeric
  --- address or a MagicDNS name of the map ([`lookup`]). With an exit node
  --- chosen ([`use_exit_node`]), a public address is reached through it,
  --- and so is a name of two labels or more that is not under the
  --- tailnet's own suffix, which the exit node looks up. Waits for the
  --- handshake, and that lookup, as long as `opts.timeout_ns`. Nil and a
  --- [`Failure`] where the node is not up, the name is no node's, the
  --- address is neither the tailnet's nor public, or the connection fails.
  function dial(self, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local stack = self.stack
    if stack == nil or self.closed then return nil, Failure.new("tailnet: the node is not up") end
    local address = self:lookup(host)
    if address == nil then
      local name = host:lower():gsub("%.$", "")
      local suffix = self:suffix()
      -- A name under the tailnet's suffix is no one else's to answer, or to hear of.
      if self.exit_name == "" or name:find(".", 1, true) == nil or name == suffix or
          name:sub(-#suffix - 1) == "." .. suffix then
        return nil, Failure.new("tailnet: no node of the tailnet is named " .. host)
      end
      if NOT_PUBLIC[name:match("[^.]+$") or ""] == true then
        return nil, Failure.new("tailnet: " .. host .. " is no name of the internet's")
      end
      return self:dial_out(stack, name, port, opts)
    end
    local bytes = Packet.address(address)
    if bytes ~= nil and self.by_address[bytes] == nil and not tailscale_address(bytes) then
      local kind = Address.refused(address, {})
      if kind ~= "" then
        return nil, Failure.new("tailnet: " .. address .. " is " .. kind .. ", which the tailnet does not reach")
      end
      if self.exit_name == "" then
        return nil, Failure.new("tailnet: " .. address .. " is on the internet, which takes an exit node")
      end
      local out, why = self:exit_node()
      if out == nil then return nil, why end
    end
    return stack:dial(address, port, opts)
  end

  --- Internal: connects to `name`, a host of the internet, through the
  --- exit node: to each of its public addresses in turn until one answers.
  function dial_out(self, stack: Netstack.Stack, name: string, port: integer,
                    opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local limit = if opts ~= nil then opts.timeout_ns else nil end
    local deadline = Clock.deadline(limit)
    local addresses, unknown = self:lookup_out(stack, name, limit or EXIT_DNS_NS)
    if addresses == nil then return nil, unknown end
    local last = Failure.new("tailnet: no address of " .. name)
    for i, address in ipairs(addresses) do
      local left = Clock.left(deadline)
      local share = if left ~= nil then left // (#addresses - i + 1) else nil end
      local conn, why = stack:dial(address, port, { timeout_ns = share })
      if conn ~= nil then
        conn:set_timeout(limit)
        return conn
      end
      last = why
      if why.kind == "cancelled" then break end
    end
    return nil, last
  end

  --- Internal: the public addresses of `name`, as the exit node looks it
  --- up: its IPv4 ones, or where it has none the IPv6 ones, of the
  --- families this node has.
  function lookup_out(self, stack: Netstack.Stack, name: string, timeout_ns: integer): ({string}) | (nil, Failure)
    local out, why = self:exit_node()
    if out == nil then return nil, why end
    local deadline = Clock.monotonic_ns() + timeout_ns
    local host, api_port: string?, integer? = nil, nil
    for _, length in ipairs({ 16, 4 }) do
      if self:own_address(length) ~= nil then
        local at, at_port = Exit.peerapi(out, length)
        if at ~= nil then host, api_port = at, at_port end
      end
    end
    if host == nil or api_port == nil then
      return nil, Failure.new("tailnet: the exit node " .. self.exit_name .. " looks up no names (it names no peerapi)")
    end
    local found: {string} = {}
    for _, record_type in ipairs({ Dns.A, Dns.AAAA }) do
      if #found > 0 or self:own_address(if record_type == Dns.A then 4 else 16 end) == nil then
        continue
      end
      local conn, unreached = stack:dial(host, api_port, { timeout_ns = Clock.left(deadline)! })
      if conn == nil then return nil, Failure.within(unreached, "tailnet: the exit node's DNS") end
      local held <close> = conn
      local got, failed = Exit.ask(held, host, api_port, name, record_type, Clock.left(deadline)!)
      if got == nil then return nil, Failure.within(failed, "tailnet: the exit node's DNS") end
      found = got
    end
    local public, none = Exit.public(name, found)
    if public == nil then return nil, Failure.within(none, "tailnet") end
    return public
  end

  --- [`dial`] with a plain timeout, for a sandbox's relay: the
  --- connection as a [`Stream.Duplex`] ([`TsNode.Dialer`]).
  function dial_duplex(self, host: string, port: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    local conn, failure = self:dial(host, port, { timeout_ns = timeout_ns })
    if conn == nil then return nil, failure end
    local duplex: Stream.Duplex = conn
    return duplex
  end

  --- Binds a UDP socket at `port` (0 for one the stack chooses) on the
  --- node's addresses. Nil and a [`Failure`] where the node is not up or
  --- the port is taken.
  function datagram(self, port: integer): (Netstack.Datagram) | (nil, Failure)
    local stack = self.stack
    if stack == nil or self.closed then return nil, Failure.new("tailnet: the node is not up") end
    return stack:datagram(port)
  end

  --- Who `address` is on the tailnet (`100.101.102.103`, with a port or
  --- not, IPv6 in brackets with one), by the node's own map: the node,
  --- its user (`tagged-devices` for a tagged node), and the capabilities
  --- the policy grants it on this node. With `at`, the address here
  --- the peer reached (a connection's `listener`, as a Tailscale
  --- Service's address), the capabilities are those granted at that
  --- address, as Go's `PeerCapsForIP`: a grant whose `dst` is the
  --- Service (`svc:wiki`) gives them there, and one whose `dst` names the
  --- node or its tag does not. An `at` that is no address of the peer's
  --- family has no capabilities. False where no node of the map has it;
  --- nil and a [`Failure`] where the map has no profile of the user of
  --- a node that is not tagged, as Go's WhoIs fails.
  function whois(self, address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    local host = host_of(address)
    local map = self.map
    if host == nil or map == nil then return false end
    local bytes = assert(Packet.address(host))
    local n = self.by_address[bytes]
    if n == nil then return false end
    local here: string? = nil
    if at ~= nil then
      -- No address, or one of the other family, reaches nothing here:
      -- no grants, never the node's in place of a Service's.
      local reached = host_of(at)
      local reached_bytes = if reached ~= nil then Packet.address(reached) else nil end
      if reached_bytes ~= nil and #reached_bytes == #bytes then here = reached_bytes end
    else
      here = self:own_address(#bytes)
    end
    local os = n.hostinfo["OS"]
    local tagged = #n.tags > 0
    local user = map.user_profiles[n.user]
    if tagged then
      user = { id = n.user, login_name = "tagged-devices", display_name = "Tagged Devices" }
    elseif user == nil then
      return nil, Failure.new("tailnet: no user profile of user " .. tostring(n.user) .. ", of node " .. n.name)
    end
    return {
      node = {
        id = n.id, stable_id = n.stable_id, name = (n.name:gsub("%.$", "")), host_name = n.hostname,
        os = if os is string then os else "" end, user_id = n.user, addresses = n.ips, tags = n.tags,
      },
      user = user, tagged = tagged,
      caps = if here ~= nil then NodeFilter.caps(self.filter, bytes, here) else {} end,
      own = n.id == map.self.id,
    }
  end

  --- Whether `address`, a connection's listener ([`Net.Conn`]'s,
  --- [`Web.Request`]'s `raw.listener`), says one of the node's own
  --- listeners took it: what [`Web.tailnet`] asks before it asks
  --- [`whois`]. The table itself counts, not the address it names: a
  --- socket of the system's listening at the same address (a tailscaled
  --- of another tailnet numbered alike) is not the node's.
  function owns(self, address: Net.Address): boolean
    return self.owned[address] == true
  end

  --- Whether `address`, a connection's listener as [`owns`] takes it, is a
  --- listener of [`listen_funnel`]: what [`Web.tailnet_funnel`] says of a
  --- request.
  function funnels(self, address: Net.Address): boolean
    return self.funnel_addresses[address] == true
  end

  --- Leaves the tailnet: ends the node's tasks, closes its listeners and
  --- connections and the connection to control. Safe to call more than
  --- once. An ephemeral node is removed by control once it sees it gone.
  function close(self)
    if self.closed then return end
    self.closed = true
    local open: mut {Listener} = {}
    for listener in pairs(self.listeners) do
      open[#open + 1] = listener
    end
    for _, listener in ipairs(open) do
      local _, _ = listener:close()
    end
    local funnels: mut {Ingress.Listener} = {}
    for _, listener in pairs(self.by_port) do
      funnels[#funnels + 1] = listener
    end
    for _, listener in ipairs(funnels) do
      local _, _ = listener:close()
    end
    local client = self.client
    if client ~= nil then
      local _, _ = client:close()
    end
    local stack, device, sock = self.stack, self.device, self.sock
    if stack ~= nil then stack:close() end
    if device ~= nil then device:close() end
    if sock ~= nil then sock:close() end
    local running: mut {Poll.Task} = {}
    for task in pairs(self.tasks) do
      running[#running + 1] = task
    end
    for _, task in ipairs(running) do
      task:cancel()
    end
    self.ready:wake()
    for _, asked in pairs(self.tsmp_asked) do
      asked.notifier:notify_all()
    end
  end

  function __close(self)
    self:close()
  end
end

local record Tailnet
  --- What a node keeps between runs: see [`cosmic.tailnet.store`].
  type State = Store.State
  --- Who an address of the tailnet is: [`cosmic.tailscale.WhoIs`], the
  --- shape tailscaled's whois has, so [`Web.tailnet`] reads either.
  type WhoIs = Tailscale.WhoIs
  --- What [`Sock`] carries datagrams by: see [`cosmic.tailnet.magicsock`].
  type SockPeer = SockPeer
  type SockEndpoint = Magicsock.Endpoint
  type SockOptions = SockOptions
  type Sock = Sock
  type Options = Options
  type CertOptions = CertOptions
  type Ping = Ping
  type PingKind = PingKind
  --- Internal: a TSMP ping out.
  type TsmpAsked = TsmpAsked
  type Node = Node
  type Listener = Listener
  --- A listener of [`Node.listen_funnel`].
  type FunnelListener = Ingress.Listener
end

--- A node as `opts` says, which does nothing until [`Node.up`]: it may
--- be made outside a run. Raises for a node with no `state` that is not
--- ephemeral, or a `followup_ns` out of range.
function Tailnet.new(opts: Options): Node
  Poll.checked_ns(opts.followup_ns, "tailnet", "opts.followup_ns", 2)
  if opts.followup_ns == 0 then error("tailnet: opts.followup_ns must be at least 1", 2) end
  if opts.web_socket ~= nil and opts.control_key == nil then
    error("tailnet: opts.web_socket needs opts.control_key", 2)
  end
  local state = opts.state
  local store: Store.State
  if state == nil then
    if opts.ephemeral ~= true then
      error("tailnet: a node that is not ephemeral needs state to keep its keys in", 2)
    end
    store = Store.memory()
  elseif state is string then
    store = Store.dir(state)
  else
    store = state
  end
  local auth_key = opts.auth_key or Env.get("TS_AUTHKEY") or Env.get("TS_AUTH_KEY")
  if auth_key == "" then auth_key = nil end
  local log = opts.log or to_stderr
  local url = opts.control_url or Env.get("TS_CONTROL_URL") or ""
  if url == "" then url = DEFAULT_CONTROL end
  local filter = NodeFilter.new({})
  return {
    options = opts, store = store, hostname = opts.hostname or "cosmic", control_url = url, auth_key = auth_key,
    log = function(line: string) log(shown(line)) end, connect = opts.control or Control.connect, make_sock = opts.sock or new_magicsock,
    machine = nil, node_key = nil, disco = nil, enrolled = false, client = nil, map = nil, stack = nil,
    device = nil, sock = nil, filter = filter, answers = NodeFilter.renew(filter, {}), exit_name = opts.exit_node or "", exit_id = "", carrier = "", peerless = false, configured = {}, lapsed = {}, discos = {}, by_port = {}, funnel_addresses = setmetatable({}, { __mode = "k" }), peerapi = nil, peerapi_reads = 0, tsmp_asked = {}, by_address = {}, derp_map = nil, auth_url = "",
    endpoints = {}, home_derp = 0, reported_home = 0, renew_from = nil, made_key = nil, plane_key = "", expiry_text = "", skew_ns = 0, wall_ahead_ns = Clock.now_ns() - Clock.monotonic_ns(),
    expiry_task = nil, expiry_armed = 0, peer_expiry = nil, peer_ticker = Tickers.new(), stack_error_at = nil, version = Control.CAPABILITY_VERSION, report_owed = false, report_notifier = nil, listeners = {}, services = {},
    tags = {}, mapped = false, expired_why = "",
    owned = setmetatable({}, { __mode = "k" }), tasks = {},
    ready = Poll.waiters("tailnet: a wait on a node runs only in a task of Poll.run"), failure = nil, closed = false, started = false,
  }
end

--- A node as `opts` says, brought up ([`Node.up`]) in the caller's run,
--- waiting at most `timeout_ns` (no limit where nil): nil and a
--- [`Failure`] where it does not come up, the node closed. Runs in a
--- task of [`Poll.run`].
function Tailnet.start(opts: Options, timeout_ns?: integer): (Node) | (nil, Failure)
  if not Poll.in_task() then error("tailnet: start runs in a task of Poll.run", 2) end
  local node = Tailnet.new(opts)
  local ok, why = node:up(timeout_ns)
  if ok == nil then
    node:close()
    return nil, why
  end
  return node
end

return Tailnet
