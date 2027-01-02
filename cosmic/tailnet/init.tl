--- A node of a tailnet in this process, like Go's `tsnet`: no tailscaled, no root, no TUN device. It registers with a
--- control server (Tailscale's or headscale) and follows the network map control streams. It carries the tailnet's
--- packets over WireGuard to a userspace TCP/IP stack ([`cosmic.netstack`]), so the program can listen, dial and
--- identify each peer.
---
---     Poll.run(function()
---       local node = assert(Tailnet.start{ hostname = "worker", state = "/var/lib/worker/tailnet" })
---       print(table.concat(node:addresses(), " "))
---       local conn <close> = assert(node:dial("db", 5432))
---       -- ... what talks over conn ...
---       node:close()
---     end)
---
--- [`Tailnet.start`] combines [`Tailnet.new`] and [`Node.up`]. `up` connects to control ([`cosmic.tailnet.control`]),
--- registers (with `auth_key`, or with a login URL passed to [`on_login_url`]), and runs the node's tasks in the
--- caller's [`Poll.run`] until
--- [`Node.close`]: the map poll, the WireGuard device's timers
--- ([`cosmic.wireguard.device`]), the stack's timers, and the socket that moves WireGuard's datagrams (magicsock:
--- direct UDP and DERP). It returns once the first network map gives the node its addresses. It then waits up to 5
--- seconds more until the node is on its home DERP region and control has accepted that region (or the node's map
--- names it), so a peer dialing at once gets through.
---
--- A server can listen before the node is up. [`Node.listen`] returns an acceptor at once, which accepts connections
--- once the node is up. A [`cosmic.web`] app, whose [`Web.serve`] runs its own [`Poll.run`], can therefore bring the
--- node up in its lifespan:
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
--- [`Web.tailnet`] with `node` identifies each request's sender from the node's own map ([`Node.whois`]). It uses the
--- connection's tailnet address, which WireGuard verifies, never a header.
---
--- The node stores its persistent state in `state` ([`cosmic.tailnet.store`]): the machine key (created once) and the
--- node key, so a restarted node stays the same node and needs no auth key. A new node key is saved twice: before
--- control hears of it (in case the node stops there), and once control registers it. The disco key is generated
--- fresh on each run, as in Go. An ephemeral node registers anew each time it starts.
---
--- Each map updates the WireGuard peers (each peer's AllowedIPs hold its own addresses and the addresses of services
--- it hosts), the socket's peers and DERP map, and the packet filter ([`cosmic.tailnet.node_filter`]) applied to
--- incoming packets.
---
--- A tagged node can host a Tailscale Service, like Go's tsnet `ListenService`. [`Node.listen_service`] advertises
--- the service and a port to control. Once an admin or auto-approver approves the service for the node, control
--- assigns the service's addresses and the listener accepts connections there:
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
--- [`Node.listen_funnel`] accepts connections from the public internet through Tailscale Funnel.
---
--- A node reaches the internet only through an exit node of the tailnet, never on its own. Name the exit node in
--- `exit_node` ([`Options.exit_node`]) or call [`Node.use_exit_node`]:
---
---     local node = assert(Tailnet.start{ hostname = "worker", state = dir, exit_node = "home" })
---     local conn <close> = assert(node:dial("example.com", 443))
---
--- [`Node.dial`] then also accepts an internet name or address. The exit node resolves the name, sees every host the
--- node reaches, and carries what is sent. TLS keeps the contents from the exit node. Without an exit node, that dial
--- fails and never uses the machine's own network.
---
--- One node can host several services: a listener for each goes in `listening`. One [`Node.certs`] with `domains`
--- certifies each name. [`Web.tailnet`] with the node gives a caller the capabilities granted at the service it
--- reached.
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
local Exit = require("cosmic.tailnet.exit")
local Dns = require("cosmic.dns")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Ingress = require("cosmic.tailnet.ingress")
local Ip = require("cosmic.net.ip")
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
local String = require("cosmic.string")
local TailKey = require("cosmic.tailnet.key")
local TsNode = require("cosmic.tailscale.node")
local Time = require("cosmic.time")
local Tsmp = require("cosmic.tailnet.tsmp")
local type Tailscale = require("cosmic.tailscale")
local type WebTailnet = require("cosmic.web.tailnet")
local Wireguard = require("cosmic.wireguard.device")
local Tickers = require("internal.cosmic.ticker")

--- Last labels of names never sent to public DNS: this machine and its link (RFC 6761, RFC 6762), and Tor (RFC 7686).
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
--- Total time a certificate load waits for a reconnecting node to reach control. This covers a failed login
--- (LOGIN_WAIT_NS), the maximum backoff (RETRY_MOST_NS), and the next login (LOGIN_WAIT_NS). A rate-limited response
--- can ask for a longer wait, which is left to the load's next attempt.
local RECONNECT_WAIT_NS <const> = Clock.minutes(3)
--- How long a set-dns whose connection failed waits for the map poll,
--- on the same connection, to end too.
local DROPPED_WAIT_NS <const> = Clock.seconds(5)
--- The capability under which control gives a service host each of its
--- services' addresses (Go's `tailcfg.NodeAttrServiceHost`).
local SERVICE_HOST <const> = "service-host"
--- ChromeOS's VM range, one of Tailscale's that Go's IsTailscaleIP leaves out.
local CHROMEOS_VM <const> = assert(Ip.prefix("100.115.92.0/23"))
--- How long [`Node.up`] waits after the first map for the node to be reachable through its home DERP region and for
--- control to know it. If DERP is unreachable, direct paths may still work.
local REACHABLE_WAIT_NS <const> = Clock.seconds(5)
--- How long looking a name up at the exit node takes at most, where the
--- dial that asks has no limit of its own.
local EXIT_DNS_NS <const> = Clock.seconds(15)
--- The names a node keeps in its store.
local MACHINE <const> = "machine"
local NODE <const> = "node"
local CONTROL_URL <const> = "control_url"
--- The last generated node key, stored after its control server and a space. It is saved before control hears of it,
--- so a node that stops between registration and writing [`NODE`] is the same node when it starts again.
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
  --- Sends `datagram` to the peer with node key `public`. If `public` is nil, sends to `endpoint`, a string from
  --- `receive` (a WireGuard cookie reply names no peer). Returns false if there is no path.
  send: function(Sock, datagram: string, public?: string, endpoint?: string): boolean
  --- The node's own endpoints as found so far.
  endpoints: function(Sock): {Magicsock.Endpoint}
  --- The node's home DERP region, 0 before one is chosen.
  home_derp: function(Sock): integer
  --- Returns true if a peer sending to the home DERP region can reach the node. This holds when the socket is
  --- connected there, when there is no DERP map yet, or when no region in the map can be home.
  home_up: function(Sock): boolean
  --- Datagrams this node dropped to keep to the rate each DERP region's
  --- server set, by region id.
  derp_drops: function(Sock): {integer: integer}
  --- Returns how many more datagrams the socket can take for the peer with node key `public` without dropping one
  --- ([`cosmic.tailnet.magicsock.Socket.room`]). Once this reaches 0, the socket calls `on_room` when room opens
  --- again.
  room: function(Sock, public: string): integer
  --- The UDP path (`ip:port`) that datagrams for the peer with node key `public` use alone now, or nil while they go
  --- over DERP.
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
  --- Pre-authorized key to register the node without a person. When nil, reads `TS_AUTHKEY` (or `TS_AUTH_KEY`) from
  --- the environment, matching tsnet. A node already registered in its store needs no key.
  auth_key?: string
  --- Returns the auth key that is stored for the control server with that URL, or false if there is none. The node asks for it
  --- only if it needs to register and has no `auth_key`. If control refuses the key, or if it cannot be read, the node logs
  --- that and a person adds the node, as with no key.
  stored_key?: function(control_url: string): (string | false) | (nil, Failure)
  --- The control server: `TS_CONTROL_URL` from the environment where
  --- nil, else `https://controlplane.tailscale.com`.
  control_url?: string
  --- The control server's Noise key, fetched from `/key` when nil. An `http` control URL to a non-loopback host (such
  --- as headscale in the clear) requires it, because a key fetched in the clear could be anyone's. A program in a web
  --- page requires it for any server except Tailscale's own, whose key is built in.
  control_key?: Key.Public
  --- Whether to fall back to cleartext on port 80 when an `https` control URL with no port fails to upgrade on port
  --- 443 ([`Control.Options.cleartext_fallback`]). This drops the post-quantum TLS wrapper. Defaults to false.
  control_cleartext_fallback?: boolean
  --- Where the node keeps its keys: a directory ([`Store.dir`]) or a [`Store.State`]. May be nil only for an
  --- ephemeral node, which then keeps keys in memory. Otherwise, nil raises.
  state?: string | Store.State
  --- Registers the node as ephemeral: control removes it once it goes
  --- offline.
  ephemeral?: boolean
  --- Called with the URL a person must visit to add the node when control returns one (with no auth key). When nil,
  --- the line goes to `log`. The URL is an https URL of printable ASCII (or http if the control server's URL is
  --- http). A login with any other URL fails.
  on_login_url?: function(url: string)
  --- Called when control registered the node, and an admin of the tailnet has to approve it ([`Node.status`] then has
  --- `NeedsMachineAuth`). [`Node.up`] waits for that.
  on_unapproved?: function()
  --- Where the node says what it does (a reconnect, a failure); to
  --- standard error where nil. Control characters in a line, which may
  --- quote what control sent, are written `\xHH`.
  log?: function(line: string)
  --- Extra fields for the Hostinfo sent to control (`OS`, `RequestTags`). Once logged in, a node that omits
  --- `RequestTags` asks for the tags from its last map. Tailscale's control expires the key of a tagged node that
  --- asks for no tags, or for tags its own tags cannot grant. A login asks only for the tags listed here, so set them
  --- when a person logs the node in, or it joins as their own device.
  hostinfo?: {string: Json.Value}
  --- The exit node to reach the internet through, as
  --- [`Node.use_exit_node`] names it: none where nil. That machine sees
  --- every host the node reaches there.
  exit_node?: string
  --- The UDP port magicsock binds: one the system picks where nil.
  port?: integer
  --- Dials DERP servers over plain HTTP at their `DERPPort`, like Go's `TS_DEBUG_USE_DERP_HTTP`, for a development
  --- server (`derper -dev`, headscale's embedded DERP). When nil, reads that variable as a boolean. Unsafe outside
  --- development: DERP frames are unencrypted and the server is unauthenticated. Anyone on the path can read the
  --- node's DERP login, see who it talks to, and drop or delay its packets (WireGuard still seals what they carry).
  --- The node logs a warning when the variable enables this.
  derp_http?: boolean
  --- Makes the socket that carries WireGuard's datagrams:
  --- [`Magicsock.new`] where nil. A test gives a stand-in that hands
  --- datagrams straight to another node, or binds magicsock on loopback.
  sock?: function(SockOptions): (Sock) | (nil, Failure)
  --- Handshake messages per second above which WireGuard replies to each with a cookie first
  --- ([`Wireguard.Options.under_load`]). Defaults to 128. A test lowers it.
  under_load?: integer
  --- How long a TCP connection over the tailnet is quiet before a
  --- keepalive probe ([`Netstack.Options.keepalive_ns`]): 60 s where
  --- nil, 0 for none.
  keepalive_ns?: integer
  --- How long one wait on control for a person's login URL approval lasts before waiting again at once on a new
  --- connection. Minimum 1 ns; 60 s when nil. Control holds the request open, so a connection that dies quietly would
  --- leave it waiting forever.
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
  --- Directory for the account key and certificate, so a restart does not ask the CA while the certificate is valid.
  --- Defaults to `certs/<domain>` in the node's `state` directory; required when the node's state is not a directory.
  --- With `domains`, each name's certificate and its own account key go in `<dir>/<domain>`.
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

--- Returns the services a node hosts as Go's `[]*tailcfg.VIPService` JSON (sorted by name, active, with ports in
--- ranges) and the hex SHA-256 of that JSON plus a newline. That hash is Go's `ServicesHash`, which tells control to
--- ask the node for the list. Returns "", "" when there are none.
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

--- Raises, at the caller of a method that listens, for a `port` out of range.
local function checked_port(port: integer)
  if math.type(port) ~= "integer" or port < 1 or port > 65535 then
    error("tailnet: a port to listen at is from 1 to 65535", 3)
  end
end

--- Whether `bytes` is a Tailscale address, as Go's IsTailscaleIP defines it. A single Tailscale address in a peer's
--- AllowedIPs beyond the peer's own addresses belongs to a service that peer hosts, and is reached through that peer
--- (matching Go without RouteAll).
local function tailscale_address(bytes: string): boolean
  return Ip.tailscale(bytes) and not Ip.contains(CHROMEOS_VM, bytes)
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

--- Whether a login registration failed in a way worth retrying: anything except a cancel or control's refusal (a 400
--- to 499 code other than 408, 410 and 429; [`Control.REFUSED`] is one).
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

--- Returns `text` with each control character (C0, DEL and C1, which a terminal may act on) escaped as `\xHH` per
--- byte. In invalid UTF-8, each non-ASCII byte is escaped too, since a lone C1 byte is non-ASCII.
local function shown(text: string): string
  local function hex(bytes: string): string
    return (bytes:gsub(".", function(c: string): string return ("\\x%02X"):format(c:byte()!) end))
  end
  if utf8.len(text) == nil then return (text:gsub("[%z\1-\31\127-\255]", hex)) end
  return (text:gsub("[%z\1-\31\127]", hex):gsub("\194[\128-\159]", hex))
end

--- Whether `url` from control is safe for a person to visit: https (or http when `control` is http), with a host, and
--- printable ASCII only so it cannot act on a terminal.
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
  --- Where it listens: `0.0.0.0` and the port, for every address of the node or service (which a listener made before
  --- the node is up cannot name). Each accepted connection holds the address it arrived on in its `listener`.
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

  --- Internal: listens on `stack` at the node's addresses, or only at `addresses` when given, replacing the previous
  --- binding. An empty `addresses` leaves it listening nowhere.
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

  --- Returns the next connection, waiting up to `wait_ns` (or [`Netstack.ListenOptions.timeout_ns`] when nil),
  --- including the wait for the node to come up.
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
  --- Internal: a key made for registration by a run that stopped before learning whether control registered it.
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
  --- Internal: counts the expiry watches armed; a task whose count is not the latest does nothing, since a cancel may
  --- arrive after it wakes.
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
  --- Internal: `filter` with no rules, for packets from outside the tailnet's addresses; only replies to the node's
  --- own packets come in.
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
  --- Internal: how many peerapi requests are being read.
  mut peerapi_reads: integer
  --- Internal: in-flight TSMP pings, keyed by their data.
  tsmp_asked: mut {string: TsmpAsked}
  --- Internal: the nodes by the bytes of each address, self included.
  mut by_address: {string: ControlMap.Node}
  --- Internal: the DERP map last given to the socket.
  mut derp_map?: DerpMap.Map
  --- Internal: the login URL a person must visit while the node waits on them, or "" otherwise.
  mut auth_url: string
  --- Internal: the endpoints the socket last reported.
  mut endpoints: {Control.Endpoint}
  --- Internal: the home DERP region the socket last reported, 0 for none.
  mut home_derp: integer
  --- Internal: the home DERP region of the last report control took, 0
  --- for none.
  mut reported_home: integer
  --- Internal: whether control still needs a report of the node's current state.
  mut report_owed: boolean
  --- Internal: what wakes [`reporter`], once it runs.
  mut report_notifier?: Poll.Notifier
  --- Internal: the node's tags, as the last map gave them.
  mut tags: {string}
  --- Internal: whether a map has come since the last login. A report
  --- waits for it, as the tags may have changed with the login.
  mut mapped: boolean
  --- Internal: the reason the node key expired, until the node logs in again, or "" otherwise.
  mut expired_why: string
  --- Internal: whether an admin of the tailnet has to approve the node, which has no network until then.
  mut unapproved: boolean
  --- Internal: open listeners created by [`listen`] and [`listen_service`].
  listeners: mut {Listener: boolean}
  --- Internal: services hosted by this node, mapping each service name to its open listener ports.
  services: mut {string: mut {integer: boolean}}
  --- Internal: the address tables the stack's listeners set as [`Net.Conn`]'s listener, stored by table identity.
  --- [`owns`] checks this set to identify the node's connections. Weak keys.
  owned: mut {Net.Address: boolean}
  --- Internal: the node's tasks that have not ended.
  tasks: mut {Poll.Task: boolean}
  --- Internal: how long a certificate load waits for control in all ([`RECONNECT_WAIT_NS`]); a test shortens it.
  mut reconnect_wait_ns: integer
  --- Internal: tasks waiting for the node to come up or close.
  ready: Poll.Waiters
  --- Internal: why the node stopped, if it did on its own.
  mut failure?: Failure
  --- Internal: whether [`close`] ran.
  mut closed: boolean
  --- Internal: whether [`up`] ran.
  mut started: boolean

  --- Internal: runs `fn` as a node task that [`close`] cancels, and removes the task once it ends. Returns the task,
  --- or nil if it ended at once.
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

  --- Internal: returns the Hostinfo fields sent beside the host name.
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

  --- Internal: returns the services the node advertises to control. Returns an empty table until the map reports that
  --- the node is tagged. Go also refuses to host a service before then.
  function advertised(self): {string: {integer: boolean}}
    if #self.tags == 0 then return {} end
    return self.services
  end

  --- Internal: handles a control-to-node (c2n) request, matching Go. Returns the hosted services for
  --- `GET /vip-services`, the request body for `/echo`, and 400 otherwise.
  function c2n(self, request: Message.Request): Message.ResponseParts
    local path = request.target:match("^[^?]*")
    -- Control's own check that c2n works, matching Go.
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

  --- Internal: returns the map options for a poll or an update.
  function map_options(self, timeout_ns?: integer, on_netmap?: function(ControlMap.NetMap)): Control.MapOptions
    local hostinfo: mut {string: Json.Value} = self:hostinfo()
    -- Control treats any difference from the node's current or last-requested tags as a request to change them, and
    -- expires the key if the change is not allowed.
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

  --- Internal: reads the keys from the store and generates any that are missing.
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
    -- A node key belongs to one control server. A different server, or an ephemeral node that control forgets, starts
    -- with a new key.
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
      -- The node may have stopped while registering this key (perhaps to replace an expired one), so control may
      -- already know it.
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

  --- Internal: sets a new node key for control to register, reusing a saved key from a stopped run if one exists, or
  --- generating and saving one first.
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

  --- Internal: returns [`Control.connect`] options for this node, with each attempt limited to `timeout_ns` (or the
  --- default when nil).
  function control_options(self, timeout_ns?: integer): Control.Options
    return { url = self.control_url, machine = self.machine!, control_key = self.options.control_key,
      cleartext_fallback = self.options.control_cleartext_fallback, timeout_ns = timeout_ns }
  end

  --- Internal: connects to control and registers the node key before `deadline` (or with no deadline when nil). If a
  --- person must visit a login URL, waits until `person_deadline`, retrying on a new connection with backoff while
  --- responses lapse. Before a URL arrives, any failure ends the login, except that control refuses the stored key; after one, only a refusal, cancellation,
  --- close, or `person_deadline` does. Tailscale's control can end a followup wait with 410 "auth path not found" as
  --- the person approves, or return the same login URL; a plain register with the same key then returns either a
  --- registered node or a login URL.
  function login(self, deadline?: integer, person_deadline?: integer): (true) | (nil, Failure)
    local conn: Control.Client? = nil
    -- The last login URL reported ("" if none), and the URL the next register waits on (nil for a plain register).
    local told = ""
    local followup: string? = nil
    local renewed = false
    -- Whether the current key was generated by a previous run that stopped.
    local leftover = false
    -- The stored auth key, if there is one that control did not refuse, and whether it was asked for.
    local stored: string? = nil
    local asked = false
    local function auth_key(): string?
      if self.enrolled then return nil end
      if self.auth_key ~= nil then return self.auth_key end
      local read = self.options.stored_key
      if not asked and read ~= nil then
        asked = true
        local key, unread = read(self.control_url)
        if key == nil then
          self.log("the stored auth key cannot be read: " .. unread.message)
        elseif key ~= false then
          stored = key
        end
      end
      return stored
    end
    local wait = RETRY_FIRST_NS
    -- Deadline for the current register attempt, and whether the next iteration resumes it after a rate-limit wait.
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
          -- A followup has its own timeout because control's response arrives on an otherwise silent connection that
          -- may have died. A plain register after a login URL also has its own timeout, because `deadline` may have
          -- passed while waiting for the person.
          local limit = if followup ~= nil then bounded(self.options.followup_ns or FOLLOWUP_WAIT_NS)
            elseif told ~= "" then bounded(LOGIN_WAIT_NS) else Clock.left(deadline) end
          until_ns = Clock.deadline(limit)
        end
        resumed = false
        reg, why = conn:register({
          node = self.node_key!, old_node = self.renew_from, hostname = self.hostname, hostinfo = self:hostinfo(),
          followup = followup, ephemeral = self.options.ephemeral,
          auth_key = auth_key(),
          timeout_ns = if until_ns ~= nil then math.max(until_ns - Clock.monotonic_ns(), 1) else nil end,
        })
      end
      if reg ~= nil then
        local url = reg.auth_url
        if url ~= "" and not visitable(url, self.control_url) then
          return ended(Failure.new(BAD_LOGIN_URL .. shown(url)))
        elseif told == "" and not renewed and (reg.node_key_expired or (url ~= "" and self.made_key ~= nil)) then
          -- Matches Go: an expired key is replaced by a new one that references the first expired key until control
          -- registers a key, at which point a running node's device and socket switch to it. If control asks for a
          -- login, it may already know a key saved by an earlier stopped run; if that key has expired too, a new one
          -- replaces it.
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
          why = Failure.new("tailnet: control returned the same login URL while waiting for login")
        else
          followup = url
          if url ~= told then
            told = url
            self.auth_url = url
            -- The admin may have to approve the new key too.
            self.unapproved = false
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
          -- Matches Go: retries a rate-limited response after its wait, as long as the wait ends before the
          -- register's own timeout.
          self.log(why.message)
          if not self:pause(limited) then
            return ended(Failure.cancelled("tailnet: the node closed"))
          end
          resumed = true
        elseif stored ~= nil and not self.closed and why.kind == "library" and not lapsed(why) then
          -- Control could repeat the key.
          self.log("the stored auth key is refused, so a person adds this node: " .. table.concat(String.split(why.message, stored!), "KEY"))
          stored = nil
        elseif told == "" or self.closed or not lapsed(why) then
          return ended(why)
        elseif conn ~= nil and followup ~= nil and why.kind == "timeout" and person_left ~= 0 then
          -- The followup timed out on its own limit, not a failure. Retry the same followup immediately on a new
          -- connection in case the person is mid-approval.
          local _, _ = conn:close()
          conn = nil
        else
          local pause = math.max(wait, limited)
          if person_left ~= nil and person_left <= pause then
            return ended(Failure.timeout("tailnet: timed out waiting for a person to log in (" .. tostring(why) .. ")"))
          end
          -- Tailscale's control uses 410 to end the wait as the person approves (see above), so do not log it.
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

  --- Internal: recreates the WireGuard device and socket under the node key that replaced an expired one. The network
  --- stack and its connections stay up, and peers handshake again with the new key once the next map configures them.
  --- Closes the old socket first so the new socket can reuse its port.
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

  --- Internal: parses an RFC 3339 key expiry `text` into a timestamp. Returns nil for "", Go's zero time, or
  --- unparseable text.
  function expiry_of(self, text: string): integer?
    local _ = self
    if text == "" or text:sub(1, 5) == "0001-" then return nil end
    local at, _ = Time.parse_rfc3339(text)
    return at
  end

  --- Internal: returns the current time on control's clock, adjusted by the skew from the last `ControlTime`.
  function control_now(self): integer
    return Clock.now_ns() + self.skew_ns
  end

  --- Internal: updates the clock skew against control from `map`'s `ControlTime`, if present.
  function take_control_time(self, map: ControlMap.NetMap)
    if map.control_time == "" then return end
    local at, _ = Time.parse_rfc3339(map.control_time)
    -- Ignore times before 1970 or after 2116, as they are not valid clock times and their skew could overflow an
    -- integer.
    if at == nil or at < 0 or at > math.maxinteger // 2 then return end
    local skew = at - Clock.now_ns()
    -- If the skew shifted, re-arm the expiry watch at the new time.
    if math.abs(skew - self.skew_ns) > Clock.seconds(1) then self.expiry_text = "" end
    self.skew_ns = skew
    self.wall_ahead_ns = Clock.now_ns() - Clock.monotonic_ns()
  end

  --- Internal: returns whether `map`'s KeyExpiry has passed on control's clock. Control may signal that a node's own
  --- key expired through KeyExpiry alone, without setting `Expired`.
  function expiry_passed(self, map: ControlMap.NetMap): boolean
    self:take_control_time(map)
    local at = self:expiry_of(map.self.key_expiry)
    return at ~= nil and at <= self:control_now()
  end

  --- Internal: schedules ending the map poll when the key expiry `text` passes on control's clock, so the next login
  --- renews the key. Once triggered, each subsequent map past the expiry re-arms the watch and ends the poll until
  --- control expires the key.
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

  --- Internal: drops all peers of a running node when control expires its key or its login waits on a person,
  --- matching Go. No map arrives until control registers the node again, so the node would not learn of removed or
  --- cut-off peers. The next map restores the peers.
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
      -- The wall clock jumped or the machine slept, so the skew against control's clock is unknown and may be off by
      -- as much. Start a new map poll to refresh it. If no map arrives within a minute, use the current clock.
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

  --- Internal: logs an error raised by the stack, rate-limited to once a minute because a peer may be able to trigger
  --- it.
  function stack_error(self, message: string)
    local now = Clock.monotonic_ns()
    local last = self.stack_error_at
    if last ~= nil and now - last < Clock.seconds(60) then return end
    self.stack_error_at = now
    self.log("the network stack dropped a packet or a connection on an error: " .. message)
  end

  --- Internal: waits `ns` nanoseconds and returns true, or returns false if the node closes or the wait is cancelled
  --- first.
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
      -- The wait requested by a rate-limited response, which backoff does not change (matching Go).
      local limited = 0
      if client == nil then
        -- Time out an unresponsive control server after LOGIN_WAIT_NS and retry, while still waiting for a person who
        -- must visit a login URL.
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
          self.log("the map poll ended: control closed it or accepts no more requests on the connection")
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

  --- Internal: returns the connection to control, waiting at most `most_ns` for [`polling`] to establish one. Returns
  --- nil and a [`Failure`] if none arrives in time or the node closes.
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

  --- Internal: returns whether `client`, on which a request failed with `why`, is no longer the node's connection.
  --- A request on a broken connection fails slightly before the map poll does. An HTTP status code (100 or above)
  --- came from control, so the connection held; HTTP/2 codes under 100 may indicate a dropped connection.
  function dropped(self, client: Control.Client, why: Failure): boolean
    if (why.code or 0) >= 100 or why.kind == "cancelled" then return false end
    local deadline = Clock.monotonic_ns() + DROPPED_WAIT_NS
    while self.client == client and not self.closed do
      if self.ready:wait(Clock.left(deadline)) == nil then return false end
    end
    return not self.closed
  end

  --- Internal: marks a report of endpoints, home region, and services as owed to control so [`reporter`] sends it.
  --- Needs no task, so a listener closed anywhere (outside a task or in `<close>` of a cancelled task) is reported.
  function report(self)
    self.report_owed = true
    self:wake_reporter()
  end

  --- Internal: wakes [`reporter`] if it is running.
  function wake_reporter(self)
    local notifier = self.report_notifier
    if notifier ~= nil then notifier:notify_all() end
  end

  --- Internal: sends owed reports to control, one update at a time. Failed updates retry with backoff, or immediately
  --- if the reported data changes. Without a connection, reports stay owed until [`polling`] connects and a map
  --- arrives, because control does not read these fields from the poll itself.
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
          -- A client replaced in the meantime spoke for an old key or session.
          if self.client == client then
            self.reported_home = home
            self.ready:wake()
          end
        else
          self.report_owed = true
          if why.kind == "cancelled" then return end
          self.log("telling control the endpoints: " .. why.message)
          -- A rate-limit wait is not cut short by a data change, matching Go.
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

  --- Internal: sends an outbound packet from the stack in two parts: `head`, and bytes `first` to `last` of `rest`
  --- (such as TCP segment data), which WireGuard seals without copying. Only UDP flows are noted in the filter, and
  --- those arrive whole.
  function outbound(self, head: string, rest: string, first: integer, last: integer)
    if last < first then NodeFilter.note_out(self.filter, head) end
    local device = self.device
    if device ~= nil then device:send(head, rest, first, last) end
  end

  --- Internal: returns how many more packets to `destination` the socket can accept now on the path to its WireGuard
  --- peer.
  function room(self, destination: string): integer
    local device, sock = self.device, self.sock
    if device == nil or sock == nil then return math.maxinteger end
    local public = device:route(destination)
    if public == nil then return math.maxinteger end
    return sock:room(public)
  end

  --- Internal: handles an inbound packet from a peer, already matched to the peer's AllowedIPs by WireGuard.
  function inbound(self, packet: string)
    local header = Packet.parse(packet)
    if header == nil then return end
    -- Traffic forwarded from the internet by an exit node cannot open inbound connections here, regardless of "*"
    -- rules.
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

  --- Internal: returns whether `header` is a segment that opens a connection to the node's peerapi. An ingress server
  --- can connect regardless of the filter rules. No other peer can, so other peers cannot fill the listener's
  --- backlog. Go lets in any peer and refuses its request.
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

  --- Internal: handles a TSMP message from a peer. Sends a pong for a ping, and wakes the waiting ping for a pong.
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

  --- Internal: has `listener` listen on `stack` and notes the addresses its connections name. A service listener
  --- listens on the addresses the last map gives the service, moving when they change. It fails on an untagged node,
  --- as in Go.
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

  --- Internal: has each open listener listen on `stack`. Retries any listener the stack refused once the rest have
  --- moved, because two services can trade addresses in one map.
  function bind_all(self, stack: Netstack.Stack)
    for listener in pairs(self.listeners) do
      self:bind(listener, stack)
    end
    self:bind_refused(stack)
  end

  --- Internal: checks each Funnel listener against the last map. Keeps the peerapi listening while at least one
  --- Funnel listener can take connections, and reports changes to control.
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

  --- Internal: records that a listener for `name` on `port` opened (or closed when `open` is false) and reports the
  --- change to control.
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
      output = function(head: string, rest: string, first: integer, last: integer)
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
      -- Key expiries are wall-clock times, so machine sleep or a clock step can bring them nearer. Check again at
      -- least once a minute.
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
      node = self.node_key!, disco = self.disco!, port = self.options.port, derp_http = derp_http,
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

  --- Internal: returns a message that the node key expired. When the node is known to have other tags, it also lists
  --- the tags the program requested as a likely cause.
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
      -- An admin has not approved the node yet, so wait for a later map.
      if #addresses == 0 or not map.self.machine_authorized then
        if not self.unapproved then
          self.unapproved = true
          local tell = self.options.on_unapproved
          if tell ~= nil then
            tell()
          else
            self.log("an admin of the tailnet has to approve this node")
          end
        end
        return
      end
      self.unapproved = false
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

  --- Internal: configures the device and socket with the peers from `map` (the latest map) whose keys are still
  --- valid, and removes the others. A key stays valid until control flags it expired or its KeyExpiry passes on
  --- control's clock, whichever comes first, as in Go's expiry manager. Control may leave the clock check to the
  --- node, which can be cut off from control.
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
    -- Time left until the soonest peer key expires.
    local soonest: integer? = nil
    for _, p in ipairs(map.peers) do
      local expiry = self:expiry_of(p.key_expiry)
      local left_ns = if expiry == nil then math.maxinteger elseif expiry <= now then 0 else expiry - now end
      -- A peer already dropped stays dropped while its expiry is less than a minute away, because control's clock
      -- skew shifts with map latency.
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
        -- A peer whose disco key changed has restarted and forgotten its WireGuard sessions, except for any session
        -- it made before this map arrived.
        local was = self.discos[p.key]
        if was ~= nil and was ~= p.disco_key and p.disco_key ~= "" then
          restarted[#restarted + 1] = p.key
        end
        -- Keep the previous disco key when a map omits it, so a peer that returns with a new key is still detected as
        -- restarted.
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
    -- Once the socket has the new disco keys, so a handshake started here does not use paths from the previous
    -- process.
    for _, public in ipairs(restarted) do
      device:restarted(public)
    end
    self.lapsed = past
    if carries then self.carrier = carrier else self:reset_carried() end
    if soonest == nil then
      self.peer_expiry = nil
    else
      -- Cap at one day so no expiry from control can overflow.
      local at = Clock.now_ns() + math.min(soonest, Clock.hours(24))
      self.peer_expiry = at
      self.peer_ticker:armed(at)
    end
  end

  --- Connects to control, registers, and runs the node's tasks in the caller's run. Returns once the first network
  --- map gives the node its addresses and peers can reach it: the socket is on its home DERP region, and either
  --- control has accepted that region or the node's map names it. That reachability wait ends after 5 seconds or at
  --- `timeout_ns`. It logs a message and `up` still returns true, because direct paths may work where DERP cannot.
  ---
  --- Returns true, or nil and a [`Failure`] if control cannot be reached, control refuses registration, `timeout_ns`
  --- passes before the first map, the node closes, or the task is cancelled. A nil `timeout_ns` sets no limit,
  --- because a login URL waits on a person. Runs in a task of [`Poll.run`], and the run continues until [`close`]. If
  --- `up` fails before control registers the node, you can call `up` again. If it fails after, the node is closed.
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

  --- Internal: waits at most REACHABLE_WAIT_NS (and not past `deadline`) until a peer can reach the node. A peer can
  --- reach it once the socket is on its home DERP region and either control has accepted a report of that region or
  --- the node's own map names it. Tailscale's control names a node's home only in its peers' maps, so a peer may get
  --- that map slightly after control accepts it (see the TODO below). A peer that sends before then loses its first
  --- handshake. Returns true once reached or after the wait expires (logged), or nil and a [`Failure`] if the node
  --- closes or the task is cancelled.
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

  --- Returns certificates for one of the node's ts.net names, for [`Net.ServeSpec.tls`] (or [`Web.serve`]'s
  --- `server.tls`) beside a [`listen`] listener in `listening`, like tsnet's ListenTLS. The name comes from the map,
  --- so bring the node up before the server's first load, such as in the app's lifespan, which runs first.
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
  --- Each load serves the certificate stored in `opts.dir` while it is valid. Otherwise, it has Let's Encrypt issue
  --- one via dns-01, with control publishing the TXT record for the node, and the server renews it. A first load
  --- retries if control did not publish the record, the CA did not respond or its check failed ([`Acme.Auto.again`]),
  --- or `opts.domain` is not yet in the map's names (as with a Service until control lists the node as its host). If
  --- a load must issue while the node has lost its connection to control, it waits up to 3 minutes total across all
  --- names for the node to reconnect. With `opts.domains`, a load fetches each name's certificate in turn (issuing
  --- waits about a minute on control and the CA) and serves the names it got. A name that fails keeps its last served
  --- certificate until that expires, and is reported and retried as [`Tls.CertsOptions.lacking`] describes, while the
  --- other names are served and renewed. A load that gets no certificates fails. A first load fails permanently,
  --- saying what to do, if the node is not up, the tailnet gives it no name to certify (HTTPS certificates off), or
  --- there is no directory to store the certificate.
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
      if #many == 0 then error("tailnet: opts.domains is empty", 2) end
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
    -- Whether a failed name may succeed on a later load: its issuer says so ([`Acme.Auto.again`]), or the name is not
    -- yet in the map (as with a Service until a later map lists the node as its host).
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
        return nil, Failure.new(("tailnet: %s is not one of the node's names to certify: %s"):format(domain,
          table.concat(domains, ", ")))
      end
      local auto = issuers[domain]
      if auto == nil then
        local dir = kept
        local state = self.options.state
        if dir == nil and state is string then dir = state .. "/certs/" .. domain end
        if dir == nil then
          return nil, Failure.new("tailnet: certs needs opts.dir to store the certificate: the node's state is not a directory")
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
      reconnect_left = self.reconnect_wait_ns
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

  --- Returns the node's status in the same shape as tailscaled ([`cosmic.tailscale.Status`]), so a [`TsNode.Source`]
  --- reader accepts either. Includes the node's state (`NoState` before [`up`], `NeedsLogin` while waiting for a
  --- person to visit `auth_url`, `NeedsMachineAuth` while an admin has to approve the node, `Starting` until the first map, `Running`, or `Stopped` once closed), the node
  --- itself, and each peer. For each peer, includes its home DERP region (`relay`), its direct datagram path when
  --- used (`direct`), whether WireGuard currently holds a session (`active`), its last handshake, and whether control
  --- reports it online. Here `active` means a session within 3 minutes of its handshake, whereas tailscaled's Active
  --- means traffic in about the last 2 minutes.
  ---
  --- `health` lists what keeps peers from reaching the node: a node key expired by control, no connection to control
  --- or to the home DERP region, or a service or Funnel listener that cannot take connections. It also lists why the
  --- chosen exit node carries nothing. Never fails.
  function status(self): (TsNode.Status) | (nil, Failure)
    local map = self.map
    local state = "NoState"
    if self.closed then
      state = "Stopped"
    elseif self.auth_url ~= "" then
      state = "NeedsLogin"
    elseif map ~= nil and self.stack ~= nil then
      state = "Running"
    elseif self.unapproved then
      state = "NeedsMachineAuth"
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

  --- Pings the peer at `target`, a tailnet address (including a service address) or a MagicDNS name ([`lookup`]),
  --- using `kind`.
  ---
  --- "disco" (the default when `kind` is nil) matches `tailscale ping`. It probes over DERP and each direct path at
  --- once, returning the first pong. The pong sets `endpoint` for a direct reply or `derp_region` for a DERP reply. A
  --- direct pong switches traffic to that path, so pinging until `endpoint` is set is how `tailscale ping` waits for
  --- a direct path.
  ---
  --- "TSMP" matches `tailscale ping --tsmp`. It pings through the WireGuard tunnel, completing a handshake first if
  --- there is no session, and the pong reports only how long it took.
  ---
  --- Waits at most `timeout_ns` (5 s when nil). Returns nil and a [`Failure`] if the node is not up, no peer matches
  --- `target`, the peer has no disco key (for "disco"), or no pong arrives. Runs in a task of [`Poll.run`].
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
      return nil, Failure.new("tailnet: ping: unknown peer " .. target)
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

  --- Internal: returns the latency of a TSMP ping to the peer at `address` (raw IP bytes), waiting at most
  --- `timeout_ns`.
  function tsmp_ping(self, device: Wireguard.Device, address: string, timeout_ns: integer): (integer) | (nil, Failure)
    local own = self:own_address(#address)
    if own == nil then return nil, Failure.new("the node has no address of the same family") end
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

  --- Internal: returns the raw bytes of the node's own address of `length` bytes (4 or 16), or nil before the first
  --- map or if it has none.
  function own_address(self, length: integer): string?
    local map = self.map
    if map == nil then return nil end
    for _, own in ipairs(map.self.ip_bytes) do
      if #own == length then return own end
    end
    return nil
  end

  --- Returns the count of unsent datagrams this node dropped to match each DERP region's rate limit, keyed by region
  --- id ([`cosmic.tailnet.magicsock.Socket.derp_drops`]). Returns an empty table before the node is up.
  function derp_drops(self): {integer: integer}
    local sock = self.sock
    if sock == nil then return {} end
    return sock:derp_drops()
  end

  --- Listens for TCP connections at `port` (1 to 65535) on each of the node's addresses. Returns an acceptor for
  --- [`Net.ServeSpec.listening`]. Usable before the node is up, taking connections once the node is up. Returns nil
  --- and a [`Failure`] if the node is up and the port is taken. Raises if `port` is out of range or `opts.addresses`
  --- is set (use [`listen_service`] for a service's addresses).
  function listen(self, port: integer, opts?: Netstack.ListenOptions): (Listener) | (nil, Failure)
    checked_port(port)
    if opts ~= nil and opts.addresses ~= nil then
      error("tailnet: a node listens at its own addresses: listen_service listens at a service's", 2)
    end
    if self.closed then return nil, Failure.new("tailnet: the node is closed") end
    return self:listener(port, opts)
  end

  --- Internal: creates a listener at `port` (for service `name` when given) and binds it immediately if the node is
  --- up.
  function listener(self, port: integer, opts?: Netstack.ListenOptions, name?: string): (Listener) | (nil, Failure)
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
    return listener
  end

  --- Hosts the Tailscale Service `name` (such as `svc:wiki`) at `port` (1 to 65535), like Go's tsnet `ListenService`.
  --- It advertises the service to control (via Hostinfo `ServicesHash` and the list control requests) and returns an
  --- acceptor for [`Net.ServeSpec.listening`]. Once control approves the node as host and assigns the service's
  --- addresses, the acceptor takes TCP connections at `port`; until then, `accept` waits.
  ---
  --- Usable before the node is up; if the map then shows the node is not tagged, `accept` fails. A service with
  --- several ports needs one listener per port, and closing a listener withdraws its port. The service is reached at
  --- `<label>.<tailnet's domain>` ([`service_fqdn`]).
  ---
  --- Returns nil and a [`Failure`] if `name` is not `svc:` followed by a DNS label, another listener already holds
  --- that port for the service, the node is closed, or the map shows the node is not tagged (only tagged nodes host
  --- services). Raises if `port` is out of range or `opts.addresses` is set, since the service provides its own
  --- addresses.
  function listen_service(self, name: string, port: integer, opts?: Netstack.ListenOptions):
      (Listener) | (nil, Failure)
    checked_port(port)
    if opts ~= nil and opts.addresses ~= nil then
      error("tailnet: a service's listener listens at the addresses control gives the service", 2)
    end
    if not TsNode.service_name_ok(name) then
      return nil, Failure.new("tailnet: " .. name .. " is not a Tailscale Service name: use `svc:` and a DNS label, " ..
          "such as svc:wiki")
    end
    if self.closed then return nil, Failure.new("tailnet: the node is closed") end
    local ports = self.services[name]
    if ports ~= nil and ports[port] ~= nil then
      return nil, Failure.new(("tailnet: %s is already hosted at port %d: close that listener first"):format(name, port))
    end
    local listener, why = self:listener(port, opts, name)
    if listener == nil then return nil, why end
    listener.on_close = function()
      self:advertise(name, port, false)
      -- Another listener may have been refused for the address and port this one held.
      local on = self.stack
      if on ~= nil and not self.closed then self:bind_refused(on) end
    end
    self:advertise(name, port, true)
    return listener
  end

  --- Listens for public internet connections at `port` through Tailscale Funnel, like Go's tsnet `ListenFunnel` with
  --- `FunnelOnly`. Returns an acceptor for [`Net.ServeSpec.listening`], usable before the node is up.
  ---
  --- Funnel opens ports 443, 8443 and 10000 and carries TLS only, for the first name in [`cert_domains`], so the
  --- server must present its certificate ([`certs`]). Pair it with [`listen`] to serve the tailnet too:
  ---
  ---     assert(Web.serve(app, { server = {
  ---       listening = { assert(node:listen(443)), assert(node:listen_funnel(443)) },
  ---       tls = node:certs({ ca_classical = true }),
  ---     } }))
  ---
  --- A connection's peer is the client's public internet address, as reported by Tailscale's ingress server. Because
  --- the client is not a tailnet node, [`Web.tailnet`] gives these requests no identity and refuses them unless
  --- `required = false`. Use [`Web.tailnet_funnel`] to tell them apart.
  ---
  --- The tailnet must enable HTTPS certificates and grant this node the `funnel` attribute for the port. Returns nil
  --- and a [`Failure`] if the node is up and its map lacks permission, a Funnel listener already holds the port, or
  --- the node is closed. If the map arrives later and lacks permission, `accept` fails. Raises if the port is out of
  --- range or `opts.addresses` is set.
  function listen_funnel(self, port: integer, opts?: Netstack.ListenOptions): (Ingress.Listener) | (nil, Failure)
    checked_port(port)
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

  --- Returns the MagicDNS suffix of the node's tailnet (`example.ts.net`): the node's own name after the first label,
  --- or the whole name if it has only one label (like Go's MagicDNSSuffix). Returns "" before the first map.
  function suffix(self): string
    local map = self.map
    if map == nil then return "" end
    local own = map.self.name:lower():gsub("^%.+", ""):gsub("%.+$", "")
    return own:match("^[^.]+%.(.+)$") or own
  end

  --- Returns the DNS name for the Tailscale Service `name`, matching Go's tsnet (for example, `wiki.example.ts.net`
  --- for `svc:wiki`). Returns nil before the node's first map or if `name` is not a valid service name.
  function service_fqdn(self, name: string): string?
    if not TsNode.service_name_ok(name) then return nil end
    local suffix = self:suffix()
    if suffix == "" then return nil end
    return name:sub(5) .. "." .. suffix
  end

  --- Returns the address of `name`, or returns `name` as-is if it is already a numeric address. `name` can be a full
  --- MagicDNS name (`db.example.ts.net`, with or without a trailing dot, in any case) or a single label (`db`) under
  --- the node's own MagicDNS suffix only, as Go resolves it. Prefers IPv4 when the node has an IPv4 address.
  ---
  --- If no node matches, checks the DNS configuration's A and AAAA extra records, where Tailscale Service names
  --- appear. Returns nil if the map has no match.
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
    -- Check DNS ExtraRecords, which hold Tailscale Service names.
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

  --- Internal: returns the peer chosen as the exit node, or nil and a [`Failure`] if the last map has no such peer or
  --- does not allow it to be an exit node.
  function exit_peer(self): (ControlMap.Node) | (nil, Failure)
    local name = self.exit_name
    local map = self.map
    local n: ControlMap.Node? = nil
    if map ~= nil and self.exit_id ~= "" then
      for _, p in ipairs(map.peers) do
        if p.stable_id == self.exit_id then n = p end
      end
      if n == nil then
        return nil, Failure.new("tailnet: the exit node " .. name .. " is gone from the tailnet: choose another")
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
      return nil, Failure.new("tailnet: " .. name .. " is not an exit node: run `tailscale set --advertise-exit-node` " ..
          "on it, then allow it in the tailnet's admin console")
    end
    self.exit_id = n.stable_id
    return n
  end

  --- Internal: like [`exit_peer`], but also returns nil and a [`Failure`] if the peer's node key has expired.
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
    end, "tailnet: the exit node stopped carrying this connection")
  end

  --- Routes internet traffic through the exit node `name`, replacing any previous choice. `name` can be the peer's
  --- MagicDNS name, its first label, or one of its addresses. Pass nil to clear the exit node (the initial state
  --- unless [`Options.exit_node`] sets one).
  ---
  --- With an exit node set, [`dial`] accepts public names and addresses. The exit node sees every host reached, so
  --- use a peer the user chose. If called before the node is up, or while the peer is absent or not allowed as an
  --- exit node, the choice stays set and internet dials fail. The choice pins the machine rather than its name: if
  --- that peer is renamed it still serves, and a different peer taking the old name does not. Switching or clearing
  --- the exit node resets existing connections carried through the old one.
  ---
  --- Returns true, or nil and a [`Failure`] if the last map has no such peer or control does not allow it as an exit
  --- node; on failure, the previous choice stands.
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
    -- Skip configuring while peerless; the next map restores peers.
    if not self.peerless then self:configure(map) end
    return true
  end

  --- Connects to `host` at `port` over the tailnet. `host` is a numeric address or a MagicDNS name from the map
  --- ([`lookup`]).
  ---
  --- With an exit node set ([`use_exit_node`]), public addresses route through it. Names with two or more labels
  --- outside the tailnet's own suffix also route through the exit node, which resolves them. Waits at most
  --- `opts.timeout_ns` for both the lookup and the handshake.
  ---
  --- Returns nil and a [`Failure`] if the node is not up, no node matches the name, the address is neither a tailnet
  --- nor a public address, or the connection fails.
  function dial(self, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local stack = self.stack
    if stack == nil or self.closed then return nil, Failure.new("tailnet: the node is not up") end
    local address = self:lookup(host)
    if address == nil then
      local name = host:lower():gsub("%.$", "")
      local suffix = self:suffix()
      -- Never forward a name under the tailnet's suffix to an exit node.
      if self.exit_name == "" or name:find(".", 1, true) == nil or name == suffix or
          name:sub(-#suffix - 1) == "." .. suffix then
        return nil, Failure.new("tailnet: no node of the tailnet is named " .. host)
      end
      if NOT_PUBLIC[name:match("[^.]+$") or ""] == true then
        return nil, Failure.new("tailnet: " .. host .. " is not a public internet name")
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
        return nil, Failure.new("tailnet: " .. address .. " is on the internet and requires an exit node")
      end
      local out, why = self:exit_node()
      if out == nil then return nil, why end
    end
    return stack:dial(address, port, opts)
  end

  --- Internal: connects to internet host `name` through the exit node, trying each of its public addresses in turn
  --- until one connects.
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

  --- Internal: resolves the public addresses of `name` through the exit node. Returns IPv4 addresses if available,
  --- otherwise IPv6, limited to the address families this node has.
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
      return nil, Failure.new("tailnet: the exit node " .. self.exit_name .. " cannot resolve names (it has no peerapi)")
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

  --- Calls [`dial`] with a plain timeout for a sandbox relay, returning the connection as a [`Stream.Duplex`]
  --- ([`TsNode.Dialer`]).
  function dial_duplex(self, host: string, port: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    local conn, failure = self:dial(host, port, { timeout_ns = timeout_ns })
    if conn == nil then return nil, failure end
    local duplex: Stream.Duplex = conn
    return duplex
  end

  --- Binds a UDP socket at `port` (0 to let the stack choose) on the node's addresses. Returns nil and a [`Failure`]
  --- if the node is not up or the port is taken.
  function datagram(self, port: integer): (Netstack.Datagram) | (nil, Failure)
    local stack = self.stack
    if stack == nil or self.closed then return nil, Failure.new("tailnet: the node is not up") end
    return stack:datagram(port)
  end

  --- Identifies the tailnet peer at `address` from the node's map. `address` is an IP such as `100.101.102.103`, with
  --- or without a port (IPv6 with a port must be in brackets). Returns the peer node, its user (`tagged-devices` for
  --- a tagged node), and the capabilities the policy grants it on this node.
  ---
  --- When `at` gives the local address the peer reached (such as a connection's `listener` for a Tailscale Service),
  --- capabilities are those granted at `at`, matching Go's `PeerCapsForIP`. A grant whose `dst` is the Service
  --- (`svc:wiki`) applies there, while one whose `dst` names the node or its tag does not. An `at` that is not a
  --- valid address of the peer's family grants no capabilities.
  ---
  --- Returns false if no node in the map owns `address`. Returns nil and a [`Failure`] if an untagged node's user has
  --- no profile in the map, matching Go's WhoIs.
  function whois(self, address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    local host = host_of(address)
    local map = self.map
    if host == nil or map == nil then return false end
    local bytes = assert(Packet.address(host))
    local n = self.by_address[bytes]
    if n == nil then return false end
    local here: string? = nil
    if at ~= nil then
      -- An invalid address, or one from the other family, grants nothing: never fall back to the node's own address
      -- in place of a Service's.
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
      return nil, Failure.new("tailnet: no user profile for user " .. tostring(n.user) .. ", of node " .. n.name)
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

  --- Reports whether `address` (a connection's listener from [`Net.Conn`] or [`Web.Request`]'s `raw.listener`)
  --- belongs to one of this node's own listeners. [`Web.tailnet`] checks this before calling [`whois`].
  ---
  --- Matches by table identity rather than the address value, so a system socket on the same address (such as
  --- tailscaled on another tailnet with overlapping IPs) is not treated as this node's.
  function owns(self, address: Net.Address): boolean
    return self.owned[address] == true
  end

  --- Reports whether `address` (a connection's listener, as in [`owns`]) belongs to a [`listen_funnel`] listener.
  --- Used by [`Web.tailnet_funnel`].
  function funnels(self, address: Net.Address): boolean
    return self.funnel_addresses[address] == true
  end

  --- Leaves the tailnet: ends the node's tasks, and closes its listeners, connections and connection to control. Safe
  --- to call more than once. Control removes an ephemeral node once it sees the node is gone.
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
  --- The identity of a tailnet address: [`cosmic.tailscale.WhoIs`]. It matches tailscaled's whois shape, so
  --- [`Web.tailnet`] reads either.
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

--- Creates a node from `opts`. The node does nothing until [`Node.up`], so you can create it outside a run. Raises if
--- `state` is nil on a non-ephemeral node, or if `followup_ns` is out of range.
function Tailnet.new(opts: Options): Node
  Poll.checked_ns(opts.followup_ns, "tailnet", "opts.followup_ns", 2)
  if opts.followup_ns == 0 then error("tailnet: opts.followup_ns must be at least 1", 2) end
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
    tags = {}, mapped = false, expired_why = "", unapproved = false,
    owned = setmetatable({}, { __mode = "k" }), tasks = {},
    reconnect_wait_ns = RECONNECT_WAIT_NS,
    ready = Poll.waiters("tailnet: a wait on a node runs only in a task of Poll.run"), failure = nil, closed = false, started = false,
  }
end

--- Creates a node from `opts` and brings it up ([`Node.up`]) in the caller's run, waiting at most `timeout_ns`
--- (unlimited if nil). Returns nil and a [`Failure`] if the node does not come up, and closes the node. Must run in a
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
