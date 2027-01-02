--- Finds and manages the path a Tailscale node's WireGuard datagrams take to each peer, like Tailscale's magicsock
--- (wgengine/magicsock in its tree). Datagrams start over DERP, the relay every node can reach, until disco pings
--- over UDP find a direct path. Traffic uses that direct path while pongs keep arriving, and falls back to DERP when
--- they stop.
---
---     local sock = assert(Magicsock.new{
---       node = node_key, disco = disco_key,
---       receive = function(datagram: string, endpoint: string, public?: string)
---         device:receive(datagram, endpoint)
---       end,
---     })
---     sock:set_derp_map(netmap.derp_map)
---     sock:set_peers(peers)
---     Poll.spawn(function() sock:run() end)
---
--- The socket holds a UDP socket (IPv4, and IPv6 if the machine has it) and a DERP connection to its home region,
--- whose STUN server answered first ([`Socket.home_derp`]). It connects on demand to a peer's home region to reach
--- that peer, and drops the connection after one minute without use. STUN responses show how the internet sees the
--- UDP socket. Together with the machine's interface addresses, these form the socket's endpoints
--- ([`Socket.endpoints`]), which control passes to peers.
---
--- [`Socket.send`] sends a WireGuard datagram to a peer by its node key. While the peer has a trusted UDP path (a
--- pong arrived within the last 6.5 seconds), it sends over that path; a WireGuard handshake with the retry bit also
--- goes over DERP. Otherwise it sends over both DERP and that path, and pings every endpoint the peer has to find a
--- better path.
---
--- Each arriving datagram is passed to `receive` with an endpoint string that identifies the peer, not the path (as
--- Go's magicsock gives wireguard-go one endpoint per peer): `peer:<hex of its node key>`. A UDP datagram from an
--- address not tied to a peer by disco uses `udp:<ip:port>`, which [`Socket.send`] accepts as a destination for a
--- cookie reply.
---
--- The socket monitors the machine's network by reading its interfaces every 5 seconds ([`Net.interfaces`]). When
--- interface addresses change (a Wi-Fi network joined, a cable pulled, or an address renewed), it rebinds
--- ([`Socket.rebind`]), matching Go's magicsock on a major link change:
---
--- - reopens its UDP sockets on the same port if it is free;
--- - closes each DERP connection whose local address is gone or whose server does not answer a ping (reconnecting the
---   home region immediately, and others on demand);
--- - runs a STUN round to find its new endpoints;
--- - clears trust on every peer path until a new pong arrives, so the next datagram to a peer also goes over DERP and
---   pings its paths.
---
--- Callbacks run in the socket's tasks: `receive` runs in the task that read the datagram; [`on_endpoints`],
--- [`on_home_derp`] and [`on_rebind`] run in [`Socket.run`]'s task (or the caller's task for [`Socket.rebind`]);
--- [`on_derp_up`] runs in the task that maintains that region's connection. Callbacks must not wait: a callback that
--- talks to control hands the work to its own task.
--- @public

-- TODO: what Go's magicsock does beside finding paths: port mapping
-- (UPnP, NAT-PMP, PCP) for a "portmap" endpoint, path MTU probes, and
-- the probes of how long a NAT keeps a UDP mapping; waits on a node that
-- runs behind a NAT that needs them.
-- TODO: a rebind when the machine wakes from sleep with its addresses
-- unchanged (Go's time-jump check: the wall clock ran ahead of the
-- monotonic one); waits on a node that runs on a machine that sleeps.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Cipher = require("cosmic.cipher")
local Derp = require("cosmic.tailnet.derp")
local DerpMap = require("cosmic.tailnet.derp_map")
local Disco = require("cosmic.tailnet.disco")
local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local Keys = require("cosmic.key")
local Net = require("cosmic.net")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Stun = require("cosmic.tailnet.stun")
local UdpPair = require("internal.cosmic.udp_pair")
local Wasm = require("internal.cosmic.wasm")

--- The constants of Go's magicsock (magicsock.go and tsconst).
local SESSION_ACTIVE_NS <const> = Clock.seconds(45)
local UPGRADE_INTERVAL_NS <const> = Clock.seconds(60)
local HEARTBEAT_NS <const> = Clock.seconds(3)
local TRUST_NS <const> = Clock.ms(6500)
local GOOD_ENOUGH_LATENCY_NS <const> = Clock.ms(5)
local ENDPOINTS_FRESH_NS <const> = Clock.seconds(27)
local PING_TIMEOUT_NS <const> = Clock.seconds(5)
local DISCO_PING_INTERVAL_NS <const> = Clock.seconds(5)
local DERP_INACTIVE_NS <const> = Clock.seconds(60)
local DERP_CLEAN_NS <const> = Clock.seconds(15)
--- How long netcheck keeps a round's latencies to pick a home from: its
--- full report interval and a report's timeout.
local HISTORY_NS <const> = Clock.seconds(5 * 60 + 5)
--- A DERP frame from the old home this recently keeps it home without a
--- STUN answer: Go's PreferredDERPFrameTime.
local HEARD_NS <const> = Clock.seconds(8)
--- How much faster a region must be, at least, to become home.
local HOME_DIFF_NS <const> = Clock.ms(10)
--- How long a STUN round waits for answers, and how long past the first.
local STUN_WAIT_NS <const> = Clock.seconds(3)
local STUN_AFTER_FIRST_NS <const> = Clock.seconds(1)
--- Go re-STUNs every 20 to 26 seconds.
local RESTUN_MIN_NS <const> = Clock.seconds(20)
local RESTUN_MAX_NS <const> = Clock.seconds(26)
--- How often [`Socket.run`] runs its timers.
local TICK_NS <const> = Clock.ms(200)
--- The gap between two ticks after which a socket without UDP takes its
--- connections as dead: its program was suspended, as a phone suspends an app.
local ASLEEP_NS <const> = Clock.seconds(10)
--- How often the socket reads the machine's interfaces for a change:
--- Go's polling link monitor reads them every 10 seconds where the system
--- gives no change events.
local LINK_CHECK_NS <const> = Clock.seconds(5)
--- How long a DERP connection kept across a rebind has to answer a ping,
--- as Go's maybeCloseDERPsOnRebind gives it.
local DERP_CHECK_NS <const> = Clock.seconds(3)
--- The longest a DERP connection backs off before connecting again.
local DERP_BACKOFF_MAX_NS <const> = Clock.seconds(5)
local DERP_BACKOFF_MIN_NS <const> = Clock.ms(100)
--- Maximum datagrams queued for a DERP connection; older ones are dropped when full. Go's write channel holds 32
--- because its writer drains while the stack sends. Here the writer runs only after the stack sends its whole window
--- at once, and a peer's 256 KiB receive window is about 212 datagrams. A smaller queue would drop datagrams on every
--- round trip.
local DERP_QUEUE <const> = 256
--- Queue slots [`Socket.room`] offers. Past this limit, a netstack holds its data unsent, leaving the rest of the
--- queue for ACKs, disco, and other traffic that sends regardless.
local DERP_ROOM <const> = 192
--- What a DERP connection sends in one burst, in datagrams of data. The relay queues 32 datagrams for a peer and drops
--- the rest, so a longer burst loses some, and TCP slows down for each loss. Go's client sends with no such limit.
local DERP_BURST <const> = 12
--- How much of [`DERP_BURST`] a datagram of at most [`DERP_SMALL`] bytes counts for. Most of those are ACKs, and each
--- one lets the peer send two to four datagrams of data at once.
local DERP_SMALL_COST <const> = 3
local DERP_SMALL <const> = 200
--- The time from one burst of a DERP connection to the next, in which the relay passes the first one on.
local DERP_PAUSE_NS <const> = Clock.ms(1)
--- Path limit per peer for pings from new addresses. At this limit, a ping from a new address replaces the oldest
--- ping-learned path with no pong, or is ignored if none exists. Go prunes at 100 too (addCandidateEndpoint). Paths
--- from the netmap and call-me-maybe (at most [`MAX_ENDPOINTS`] each) are always added regardless of the count.
local MAX_PATHS <const> = 100
--- Maximum endpoints taken from one call-me-maybe or from a peer's netmap entry (which repeats what the peer told
--- control). Go clients usually send fewer than 20, with local addresses last; paths past 64 are left for the peer's
--- own pings to discover. Every full ping sends to each of these paths. Kept below [`MAX_PATHS`] so a netmap alone
--- still leaves room for ping-learned paths.
local MAX_ENDPOINTS <const> = 64
--- Maximum pings per second sent to addresses learned from a peer's own pings (one ping each). Anyone who captures a
--- ping can replay it from chosen addresses, each of which triggers a ping.
local MAX_CANDIDATE_PINGS <const> = 5
--- The IP a pong over DERP uses as the ping's source, with the region as the port (Go's tailcfg.DerpMagicIP).
local DERP_MAGIC_IP <const> = "127.3.3.40"
local STUN_PORT <const> = 3478

--- True if DERP carries every datagram: WebAssembly has no UDP.
local function relayed_only(): boolean
  return Wasm.here or Pages.web_socket ~= nil
end

--- One endpoint the socket may be reached at, as control takes it.
local record Endpoint
  --- `ip:port`, an IPv6 address in brackets.
  addr: string
  --- How it was found: "local" (an interface's address) or "stun".
  type: string
end

--- One peer, as [`Socket.set_peers`] takes it from the netmap.
local record Peer
  --- Its 32-byte node (WireGuard) public key.
  public: string
  --- Its 32-byte disco public key; "" if control gave none, which leaves the peer on DERP.
  disco: string
  --- Its endpoints, `ip:port`, with an IPv6 address in brackets. Endpoints past the first 64 are not read. Unusable
  --- addresses (unspecified, multicast, broadcast, IPv6 link-local, or loopback unless the socket is bound on
  --- loopback) are skipped.
  endpoints: {string}
  --- Its home DERP region; 0 for none.
  home_derp: integer
end

--- What [`Magicsock.new`] takes.
local record Options
  --- The node's X25519 key: its DERP login and WireGuard key.
  node: Keys.Secret
  --- The node's X25519 disco key, which disco messages are sealed with.
  disco: Keys.Secret
  --- Called with each arriving WireGuard datagram, the peer's endpoint string (or the UDP source if not tied to a
  --- peer), and the peer's node key if known.
  receive: function(datagram: string, endpoint: string, public?: string)
  --- Called with the socket's endpoints each time they change.
  on_endpoints?: function(endpoints: {Endpoint})
  --- Called with the home DERP region each time it changes.
  on_home_derp?: function(region: integer)
  --- Called with a DERP region each time its connection comes up.
  on_derp_up?: function(region: integer)
  --- Called each time the socket rebinds ([`Socket.rebind`]), with why:
  --- the interfaces' addresses changed, or the caller's own reason.
  on_rebind?: function(why: string)
  --- Lists the machine's interfaces, which the socket reads for a
  --- change: [`Net.interfaces`] where nil. A test gives a stand-in.
  interfaces?: function(): ({Net.Interface}) | (nil, Failure)
  --- Called when a DERP connection's writer takes queued datagrams or when a connection closes, meaning
  --- [`Socket.room`] has more space. Runs in the writer's task before the write, or in the task that closed the
  --- connection (including a [`Socket.rebind`] caller).
  on_room?: function()
  --- The UDP port to bind: 0, the default, takes one the system picks.
  port?: integer
  --- A numeric address to bind alone, in place of every address of
  --- both families: its socket's address is then the only local
  --- endpoint. For a test on loopback.
  host?: string
  --- Dials each DERP server over plain HTTP at its `derp_port` (3340 if 0), like Go's TS_DEBUG_USE_DERP_HTTP. For
  --- development servers (`derper -dev`, headscale's embedded server) and tests.
  derp_http?: boolean
  --- The time, in nanoseconds of a monotonic clock, the disco timers
  --- run on: [`Clock.monotonic_ns`] by default. A test that moves its
  --- own calls [`Socket.tick`].
  clock?: function(): integer
  --- Seeds the jitter of the STUN timer and of DERP's backoff; nil to
  --- seed it from entropy. Transaction ids and nonces always come from
  --- entropy.
  seed?: integer
end

--- A path a peer may be reached at directly, and what pinging it found
--- (Go's endpointState).
local record Path
  --- Its canonical `ip:port`.
  key: string
  --- Its numeric address.
  host: string
  --- Its port.
  port: integer
  --- Whether the netmap lists it.
  mut listed: boolean
  --- When it was last pinged.
  mut last_ping?: integer
  --- When a ping last came from it, for a path learned that way.
  mut last_got_ping?: integer
  --- The transaction id of that ping, to drop its duplicate.
  mut last_got_tx?: string
  --- When a call-me-maybe last named it.
  mut call_me_maybe_at?: integer
  --- The latency of its last pong.
  mut latency?: integer
end

--- What [`Socket.candidate`] made of a ping's source.
local enum Candidate
  "taken"
  "duplicate"
  "full"
end

--- A ping sent and not yet answered.
local record SentPing
  --- The path it went to.
  to: string
  --- When it went.
  at: integer
end

--- What the socket keeps of a peer (Go's endpoint).
local record PeerState
  --- Its node key.
  public: string
  --- `peer:` and its node key in hex: the endpoint `receive` is given
  --- for its datagrams.
  endpoint: string
  --- Its disco key; "" for none.
  mut disco: string
  --- Its home region; 0 for none.
  mut home_derp: integer
  --- Its paths by `ip:port`.
  paths: mut {string: Path}
  --- The best path found.
  mut best?: string
  --- The latency of `best`.
  mut best_latency: integer
  --- Until when `best` is used alone.
  mut trust_until: integer
  --- Pings out, by transaction id.
  sent: mut {string: SentPing}
  --- When every path was last pinged.
  mut last_full_ping?: integer
  --- When a datagram was last sent to it.
  mut last_send?: integer
  --- When the next heartbeat is due, while one is.
  mut heartbeat_at?: integer
  --- When a call-me-maybe last went with no path to ping.
  mut last_blind_call?: integer
  --- The paths its last call-me-maybe listed.
  called: mut {string: boolean}
  --- How many entries `paths` holds.
  mut count: integer
  --- When a call-me-maybe last cleared the paths' ping times.
  mut last_call_ping?: integer
  --- When the paths of a call-me-maybe that came too soon after the last
  --- are to be pinged.
  mut call_ping_due?: integer
  --- When the current one-second window for counting [`Socket.ping_candidate`]'s pings began.
  mut candidate_since: integer
  --- How many of those pings went in that window.
  mut candidate_pings: integer
end

--- A ping of a DERP server, which shows that its connection still works.
local record Check
  --- The 8 bytes the pong returns.
  data: string
  --- When the pong is late.
  due: integer
  --- Whether the writer has taken it.
  mut sent: boolean
end

--- How [`Socket.close_conn`] closes.
local record CloseOptions
  --- Leave `on_room` to the caller.
  quiet?: boolean
end

local QUIET <const>: CloseOptions = { quiet = true }

--- A DERP connection, kept up by its task, written by its writer.
local record Conn
  --- The region connected to.
  region: integer
  --- The client, while connected.
  mut client?: Derp.Client
  --- Datagrams to write: destination key, then packet.
  mut queue: mut {{string}}
  --- When a datagram was last queued.
  mut last_write: integer
  --- Whether it is closed for good.
  mut closed: boolean
  --- Whether to tell the connection's server it is home, or not, once it is up.
  mut preferred?: boolean
  --- The task that connects and reads.
  mut task?: Poll.Task
  --- The task that writes.
  mut writer?: Poll.Task
  --- Wakes the writer.
  mut notifier?: Poll.Notifier
  --- The ping out since a rebind, until its pong comes.
  mut check?: Check
  --- The key of each server of the region, by its node's name, for a
  --- fast start next time.
  server_keys: mut {string: string}
end

--- What a ping of [`Socket.ping`] found: the first pong.
local record Pong
  --- The round trip, in nanoseconds.
  latency_ns: integer
  --- The `ip:port` the pong came from, where it came directly.
  endpoint?: string
  --- The DERP region that carried it, where one did.
  derp_region?: integer
end

--- A ping that [`Socket.ping`] sent, kept by its transaction id until the call ends.
local record Asked
  --- The node key of the peer pinged.
  public: string
  --- When it went, on the monotonic clock.
  at: integer
  --- The `ip:port` it went to, or nil over DERP.
  to?: string
  --- The DERP region it went over, or 0.
  region: integer
  --- Wakes the caller.
  notifier: Poll.Notifier
  --- The pong, once it came.
  mut pong?: Pong
end

--- A STUN request out.
local record Probe
  --- The region asked.
  region: integer
  --- The `ip:port` it went to: an answer from anywhere else is dropped.
  to: string
  --- When it went.
  at: integer
end

--- A round of STUN requests, one to each region (Go's netcheck, cut to
--- what picks a home and finds the public endpoints).
local record Round
  --- When it began.
  started: integer
  --- When the first answer came.
  mut first_answer?: integer
  --- Requests out, by transaction id.
  pending: mut {string: Probe}
  --- The latency of each region that answered.
  latency: mut {integer: integer}
  --- The addresses the answers saw, `ip:port`, in the order they came.
  found: mut {string}
end

--- The latencies of a finished STUN round, kept to pick a home from.
local record Report
  --- When the round finished.
  at: integer
  --- The latency of each region that answered and is still served by the
  --- servers that did.
  latency: mut {integer: integer}
end

--- The bytes of numeric `host`, IPv4-mapped unmapped.
local function bytes_of(host: string): {integer}
  return Ip.unmapped(Ip.address(host) or {})
end

--- Whether `host` is link-local unicast: 169.254/16 or fe80::/10.
local function link_local(host: string): boolean
  local b = bytes_of(host)
  if #b == 4 then return b[1] == 169 and b[2] == 254 end
  return #b == 16 and b[1] == 0xfe and (b[2]! & 0xc0) == 0x80
end

--- Whether `host` can be no peer's path: unspecified, multicast or
--- broadcast, or loopback where `loopback` is false.
local function unroutable(host: string, loopback: boolean): boolean
  local b = bytes_of(host)
  if #b == 4 then
    if b[1] == 0 or (b[1]! & 0xf0) == 0xe0 then return true end
    if b[1] == 255 and b[2] == 255 and b[3] == 255 and b[4] == 255 then return true end
  elseif #b == 16 then
    if b[1] == 0xff then return true end
    local zero = true
    for i = 1, 16 do
      if b[i] ~= 0 then zero = false end
    end
    if zero then return true end
  else
    return true
  end
  return not loopback and Ip.loopback(host)
end

--- Whether a peer's endpoint at `host` may be pinged. Returns false for [`unroutable`] addresses and IPv6 link-local
--- addresses (which name no interface), so a peer cannot aim this socket's pings at a whole network or at loopback.
local function pingable(host: string, loopback: boolean): boolean
  if host:find(":", 1, true) ~= nil and link_local(host) then return false end
  return not unroutable(host, loopback)
end

--- Whether `host` is private: 10/8, 172.16/12, 192.168/16 or fc00::/7.
local function private(host: string): boolean
  local b = bytes_of(host)
  if #b == 4 then
    return b[1] == 10 or (b[1] == 172 and (b[2]! & 0xf0) == 16) or (b[1] == 192 and b[2] == 168)
  end
  return #b == 16 and (b[1]! & 0xfe) == 0xfc
end

--- Whether path `a` at latency `a_ns` beats `b` at `b_ns`, as Go's betterAddr scores them. Prefers lower latency,
--- then loopback, link-local, private addresses, and IPv6 over the rest.
local function better(a: string, a_ns: integer, b?: string, b_ns?: integer): boolean
  if a == b then return false end
  if b == nil then return true end
  local b_latency = b_ns or 0
  local a_points, b_points = 0, 0
  if a_ns > b_latency and a_ns > 0 then
    b_points = 100 - (b_latency * 100) // a_ns
  elseif b_latency > 0 then
    a_points = 100 - (a_ns * 100) // b_latency
  end
  local function points(key: string): integer
    local host = UdpPair.split(key)
    if host == nil then return 0 end
    local p = 0
    if Ip.loopback(host) then
      p = 50
    elseif link_local(host) then
      p = 30
    elseif private(host) then
      p = 20
    end
    if host:find(":", 1, true) then p = p + 10 end
    return p
  end
  a_points = a_points + points(a)
  b_points = b_points + points(b)
  if a_points <= 1 and b_points == 0 then return false end
  return a_points > b_points
end

--- The names that key `map`, sorted, so iteration does not depend on the hash.
local function sorted_names<V>(map: {string: V}): {string}
  local names: mut {string} = {}
  for name in pairs(map) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- The ids that key `map`, sorted.
local function sorted_ids<V>(map: {integer: V}): {integer}
  local ids: mut {integer} = {}
  for id in pairs(map) do
    ids[#ids + 1] = id
  end
  table.sort(ids)
  return ids
end

--- Whether `region` can be home: a DERP server, not to be avoided.
local function homes(region: DerpMap.Region): boolean
  if region.avoid or region.no_measure_no_home then return false end
  for _, node in ipairs(region.nodes) do
    if not node.stun_only then return true end
  end
  return false
end

--- Whether the interface `name` comes and goes without the network
--- changing: a tailscaled's own, a container bridge or veth.
local function ignored(name: string): boolean
  for _, prefix in ipairs({ "tailscale", "docker", "br-", "veth", "cni", "virbr" }) do
    if name:sub(1, #prefix) == prefix then return true end
  end
  return false
end

--- The sorted, joined addresses of up interfaces, excluding loopback, IPv6 link-local, and [`ignored`] interfaces.
--- Changes when the network changes. Returns nil if `list` is nil (the system did not report interfaces).
local function link_of(list?: {Net.Interface}): string?
  if list == nil then return nil end
  local out: mut {string} = {}
  for _, iface in ipairs(list) do
    if iface.up and not iface.loopback and not ignored(iface.name) then
      for _, a in ipairs(iface.addresses) do
        if not Ip.loopback(a.address) and not (a.family == "ipv6" and link_local(a.address)) then
          out[#out + 1] = iface.name .. " " .. a.address
        end
      end
    end
  end
  table.sort(out)
  return table.concat(out, ",")
end

--- The numeric address `host` in one spelling, for comparing.
local function numeric(host: string): string
  local bytes = Ip.address(host)
  return if bytes ~= nil then Ip.text(bytes) else host end
end

--- The addresses of the interfaces of `list` that are up, loopback too.
local function addresses_up(list?: {Net.Interface}): {string: boolean}
  local out: mut {string: boolean} = {}
  for _, iface in ipairs(list or {}) do
    if iface.up then
      for _, a in ipairs(iface.addresses) do
        out[numeric(a.address)] = true
      end
    end
  end
  return out
end

--- A socket, from [`Magicsock.new`]. A class, so a `<close>` local holds
--- one.

local class Socket
  --- Internal: the options. No caller reads or writes this or any field
  --- below.
  opts: Options
  --- Internal: the node public key.
  node_public: string
  --- Internal: the disco public key.
  disco_public: string
  --- Internal: the clock of the disco timers.
  clock: function(): integer
  --- Internal: the jitter source.
  draw: Rand.Source
  --- Internal: the UDP sockets.
  mut udp: {UdpPair.Udp}
  --- Internal: what lists the machine's interfaces.
  interfaces: function(): ({Net.Interface}) | (nil, Failure)
  --- Internal: the interfaces' addresses at the last check ([`link_of`]).
  mut link: string
  --- Internal: when the interfaces are next read.
  mut next_link: integer
  --- Internal: the date when [`tick`] last ran. The monotonic clock of a
  --- page can stand still while the device sleeps.
  mut ticked: integer
  --- Internal: how many times the socket rebound.
  mut rebound: integer
  --- Internal: the port the UDP sockets were last bound at.
  mut port: integer
  --- Internal: the DERP map.
  mut derp_map?: DerpMap.Map
  --- Internal: the home region.
  mut home: integer
  --- Internal: the DERP connections by region.
  derps: mut {integer: Conn}
  --- Internal: the peers by node key.
  mut peers: mut {string: PeerState}
  --- Peers by disco key.
  mut by_disco: mut {string: mut {PeerState}}
  --- The peer a UDP source was tied to by a disco exchange.
  by_addr: mut {string: PeerState}
  --- Box keys by disco key; false for a key of low order.
  shared: mut {string: string | boolean}
  --- The connection a peer last sent from over DERP, while it is up.
  derp_route: mut {string: Conn}
  --- When a frame last came over DERP, by region.
  derp_heard: mut {integer: integer}
  --- How many datagrams each region's server rate dropped.
  derp_dropped: mut {integer: integer}
  --- Internal: datagrams dropped, the oldest, from a full DERP queue.
  mut queue_dropped: integer
  --- The latencies of the STUN rounds of the last 5 minutes.
  mut history: mut {Report}
  --- Internal: the endpoints.
  mut current: {Endpoint}
  --- Internal: when the endpoints were last found.
  mut endpoints_at?: integer
  --- Internal: the STUN round running.
  mut round?: Round
  --- Internal: when the next STUN round is due.
  mut next_stun: integer
  --- Internal: when idle DERP connections are next closed.
  mut next_clean: integer
  --- Peers whose call-me-maybe waits for fresh endpoints.
  call_waiting: mut {string: boolean}
  --- Internal: wakes `run`.
  mut wake?: Poll.Notifier
  --- Internal: whether `run` runs.
  mut running: boolean
  --- Internal: whether it is closed.
  mut closed: boolean
  --- Internal: the pings of [`ping`] out, by transaction id.
  asked: mut {string: Asked}
  --- Internal: the tasks that read the UDP sockets.
  mut tasks: mut {Poll.Task}

  --- Internal: the box key shared with the holder of `disco`, or nil
  --- for a key of low order.
  function box(self, disco: string): string?
    local known = self.shared[disco]
    if known == nil then
      local public = Keys.public("x25519", disco)
      local key: string? = nil
      if public ~= nil then key = Cipher.box_key(self.opts.disco, public) end
      local kept: string | boolean = false
      if key ~= nil then kept = key end
      self.shared[disco] = kept
      known = kept
    end
    return if known is string then known else nil end
  end

  --- Internal: sends `data` to the UDP `key` and returns whether a socket took it.
  function send_udp(self, key: string, data: string): boolean
    return UdpPair.send(self.udp, key, data)
  end

  --- Internal: wakes [`Socket.run`].
  function poke(self)
    local wake = self.wake
    if wake ~= nil then wake:notify_all() end
  end

  --- Internal: returns the connection to `region`, creating one if none exists.
  function conn(self, region: integer): Conn
    local c = self.derps[region]
    if c == nil then
      c = { region = region, queue = {}, last_write = self.clock(), closed = false, server_keys = {} }
      self.derps[region] = c
      self:poke()
    end
    return c
  end

  --- Internal: queues `data` for `dst` on DERP `region`. Returns whether the region is in the map.
  function send_derp(self, region: integer, dst: string, data: string): boolean
    local map = self.derp_map
    if self.closed or map == nil or (map.regions or {})[region] == nil then return false end
    local c = self:conn(region)
    c.last_write = self.clock()
    if #c.queue >= DERP_QUEUE then
      table.remove(c.queue, 1)
      self.queue_dropped = self.queue_dropped + 1
    end
    c.queue[#c.queue + 1] = { dst, data }
    local n = c.notifier
    if n ~= nil then n:notify_all() end
    return true
  end

  --- Internal: seals `message` for the holder of `disco` and sends it to
  --- the UDP `key`, or over DERP `region` to `node`.
  function send_disco(self, disco: string, message: Disco.Message, key?: string, region?: integer,
                      node?: string): boolean
    local box = self:box(disco)
    if box == nil then return false end
    local packet = Disco.seal(box, self.disco_public, message)
    if key ~= nil then return self:send_udp(key, packet) end
    if region ~= nil and node ~= nil then return self:send_derp(region, node, packet) end
    return false
  end

  --- Internal: whether `path` is to be forgotten (Go's shouldDeleteLocked).
  function stale(self, path: Path, now: integer): boolean
    if path.call_me_maybe_at ~= nil then return false end
    local got = path.last_got_ping
    if got == nil then return not path.listed end
    return now - got > SESSION_ACTIVE_NS
  end

  --- Internal: keeps `path` as one of `peer`'s.
  function add_path(self, peer: PeerState, path: Path)
    if peer.paths[path.key] == nil then peer.count = peer.count + 1 end
    peer.paths[path.key] = path
  end

  --- Internal: forgets `key` of `peer`.
  function drop_path(self, peer: PeerState, key: string)
    if peer.paths[key] ~= nil then peer.count = peer.count - 1 end
    peer.paths[key] = nil
    if peer.best == key then peer.best = nil end
    if self.by_addr[key] == peer then self.by_addr[key] = nil end
  end

  --- Internal: returns the DERP region to use for `peer` alongside its best path, `peer.best`, or 0 for none. Returns
  --- the peer's home while no path is trusted. Go's addrForSendLocked.
  function derp_for_send(self, peer: PeerState, now: integer): integer
    if peer.best ~= nil and now <= peer.trust_until then return 0 end
    return peer.home_derp
  end

  --- Internal: pings `key` of `peer`.
  function ping_path(self, peer: PeerState, key: string, now: integer)
    local path = peer.paths[key]
    if path == nil or peer.disco == "" then return end
    path.last_ping = now
    local tx = assert(Rand.entropy(Stun.TX_ID_BYTES))
    peer.sent[tx] = { to = key, at = now }
    if not self:send_disco(peer.disco, { kind = "ping", tx_id = tx, node_key = self.node_public }, key) then
      peer.sent[tx] = nil
    end
  end

  --- Internal: sends `peer` the socket's endpoints over DERP once they are fresh (Go's enqueueCallMeMaybe).
  function call_me_maybe(self, peer: PeerState, now: integer)
    local at = self.endpoints_at
    if at == nil or now - at > ENDPOINTS_FRESH_NS then
      self.call_waiting[peer.public] = true
      self:restun(now)
      return
    end
    local eps: mut {string} = {}
    for _, e in ipairs(self.current) do
      eps[#eps + 1] = e.addr
    end
    local _ = self:send_disco(peer.disco, { kind = "call_me_maybe", endpoints = eps }, nil, peer.home_derp,
      peer.public)
  end

  --- Internal: pings every path of `peer` not pinged recently. If `call` is true, asks `peer` to ping back (Go's
  --- sendDiscoPingsLocked).
  function ping_all(self, peer: PeerState, now: integer, call: boolean)
    if peer.disco == "" then return end
    peer.last_full_ping = now
    local sent = false
    for _, key in ipairs(sorted_names(peer.paths)) do
      local path = peer.paths[key]!
      if self:stale(path, now) then
        self:drop_path(peer, key)
      elseif path.last_ping == nil or now - path.last_ping! >= DISCO_PING_INTERVAL_NS then
        sent = true
        self:ping_path(peer, key, now)
      end
    end
    if not call or peer.home_derp == 0 then return end
    if sent then
      self:call_me_maybe(peer, now)
    elseif next(peer.paths) == nil and (peer.last_blind_call == nil or
        now - peer.last_blind_call! >= DISCO_PING_INTERVAL_NS) then
      -- With no endpoints known for the peer, ask it to ping this socket. Its pings reveal its endpoints.
      peer.last_blind_call = now
      self:call_me_maybe(peer, now)
    end
  end

  --- Internal: whether `peer` is due a ping of every path: Go's
  --- wantFullPingLocked.
  function want_full_ping(self, peer: PeerState, now: integer): boolean
    if peer.best == nil or peer.last_full_ping == nil then return true end
    if now > peer.trust_until then return true end
    if peer.best_latency <= GOOD_ENOUGH_LATENCY_NS then return false end
    return now - peer.last_full_ping! >= UPGRADE_INTERVAL_NS
  end

  --- Internal: keeps the best path of an active peer alive, and looks for
  --- a better one: Go's heartbeat.
  function heartbeat(self, peer: PeerState, now: integer)
    peer.heartbeat_at = nil
    local last = peer.last_send
    if last == nil or now - last > SESSION_ACTIVE_NS then return end
    local udp = peer.best
    if udp ~= nil then self:ping_path(peer, udp, now) end
    if self:want_full_ping(peer, now) then self:ping_all(peer, now, true) end
    peer.heartbeat_at = now + HEARTBEAT_NS
  end

  --- Internal: handles a pong for ping `tx` of `peer` from UDP `source` (nil over DERP). Returns whether the ping was
  --- `peer`'s. Go's handlePongConnLocked.
  function pong(self, peer: PeerState, tx: string, source?: string): boolean
    local sp = peer.sent[tx]
    if sp == nil then return false end
    peer.sent[tx] = nil
    if source == nil then return true end
    local path = peer.paths[sp.to]
    if path == nil then return true end
    local now = self.clock()
    local latency = now - sp.at
    -- A pong from an address that is not a path of the peer ties no address. Otherwise a peer could reply to each
    -- ping from a new address, and nothing would forget those addresses.
    if peer.paths[source] ~= nil then self.by_addr[source] = peer end
    path.latency = latency
    if better(sp.to, latency, peer.best, peer.best_latency) or now > peer.trust_until then
      peer.best = sp.to
      peer.best_latency = latency
    end
    if peer.best == sp.to then
      peer.best_latency = latency
      peer.trust_until = now + TRUST_NS
    end
    return true
  end

  --- Internal: forgets the oldest path of `peer` learned from a ping that has no pong, is not listed, and was not
  --- named by a call-me-maybe. Returns whether such a path existed. A replayed ping creates only paths of this kind,
  --- because the replayer cannot answer a ping.
  function evict(self, peer: PeerState): boolean
    local oldest: string? = nil
    local at = 0
    for key, path in pairs(peer.paths) do
      local got = path.last_got_ping
      if got ~= nil and path.latency == nil and not path.listed and path.call_me_maybe_at == nil and
          (oldest == nil or got < at or (got == at and key < oldest!)) then
        oldest, at = key, got
      end
    end
    if oldest == nil then return false end
    self:drop_path(peer, oldest!)
    return true
  end

  --- Internal: records a ping `tx` from `key` as a path of `peer`. Returns "duplicate" if `tx` repeats the last ping
  --- from `key`, "full" if `key` is not a valid address or a new path exceeds [`MAX_PATHS`] with none to evict, and
  --- "taken" otherwise. Go's addCandidateEndpoint has no "full" and counts and prunes stale paths on each ping.
  --- Instead, [`Socket.tick`] prunes them, so a flood of pings from new ports costs each ping at most one scan of
  --- `peer`'s paths.
  function candidate(self, peer: PeerState, key: string, tx: string, now: integer): Candidate
    local path = peer.paths[key]
    if path ~= nil then
      if path.last_got_tx == tx then return "duplicate" end
      path.last_got_tx = tx
      -- Only a path that a pong has answered is kept alive by pings. Otherwise captured pings, replayed in turn,
      -- would hold their paths past their time.
      if path.last_got_ping ~= nil and path.latency ~= nil then path.last_got_ping = now end
      return "taken"
    end
    local host, port = UdpPair.split(key)
    if host == nil then return "full" end
    if peer.count >= MAX_PATHS and not self:evict(peer) then return "full" end
    self:add_path(peer, { key = key, host = host, port = port, listed = false, last_got_ping = now, last_got_tx = tx })
    return "taken"
  end

  --- Internal: pings `key`, a path of `peer` learned from an incoming ping when nothing else confirms it belongs to
  --- `peer`. The pong ties `key` to `peer` one round trip later, even if this socket sends `peer` no data. Go ties on
  --- the ping alone, which a replayed ping also triggers. Sends at most [`MAX_CANDIDATE_PINGS`] per second. Any path
  --- past that limit is pinged after `peer`'s next ping from `key`, or by [`Socket.ping_all`].
  function ping_candidate(self, peer: PeerState, key: string, now: integer)
    local path = peer.paths[key]
    if path == nil or path.listed or path.latency ~= nil then return end
    local last = path.last_ping
    if last ~= nil and now - last < DISCO_PING_INTERVAL_NS then return end
    if now - peer.candidate_since >= Clock.seconds(1) then
      peer.candidate_since, peer.candidate_pings = now, 0
    end
    if peer.candidate_pings >= MAX_CANDIDATE_PINGS then return end
    peer.candidate_pings = peer.candidate_pings + 1
    self:ping_path(peer, key, now)
  end

  --- Internal: handles a disco ping from UDP `source`, or over DERP `region` from `node` (Go's handlePingLocked).
  function on_ping(self, m: Disco.Message, sender: string, source?: string, region?: integer, node?: string)
    local tx = m.tx_id!
    local now = self.clock()
    local of_disco = self.by_disco[sender] or {}
    if source ~= nil then
      -- Tie the source to the peer when the ping identifies the peer and the netmap lists the source. A ping has no
      -- freshness, so a replayed ping can come from anywhere. Any other source is tied below by the pong to a ping
      -- this socket sends there.
      local said = m.node_key
      local tied: PeerState? = nil
      if said ~= nil and self.peers[said] ~= nil and self.peers[said]!.disco == sender then
        tied = self.peers[said]
      elseif #of_disco == 1 then
        tied = of_disco[1]
      end
      if tied ~= nil then
        local listed = tied.paths[source]
        if listed ~= nil and listed.listed then self.by_addr[source] = tied end
      end
      -- Send a pong if any peer with this disco key accepts the path. Control gives each peer the disco key it
      -- claims, so one peer may claim another's key, and a full peer must not block the other's pongs.
      local taken = false
      for _, peer in ipairs(of_disco) do
        local found = self:candidate(peer, source, tx, now)
        if found == "duplicate" then return end
        if found == "taken" then taken = true end
      end
      if not taken then return end
      local _ = self:send_disco(sender, { kind = "pong", tx_id = tx, source = source }, source)
      for _, peer in ipairs(of_disco) do
        self:ping_candidate(peer, source, now)
      end
    elseif region ~= nil and node ~= nil then
      if self.peers[node] == nil then return end
      -- The port is 16 bits, so Go truncates a region id past them.
      local source_text = DERP_MAGIC_IP .. ":" .. tostring(region & 0xffff)
      local _ = self:send_disco(sender, { kind = "pong", tx_id = tx, source = source_text }, nil, region, node)
    end
  end

  --- Internal: handles a call-me-maybe from `peer` by pinging the endpoints it lists. Unlike Go's handleCallMeMaybe,
  --- which takes every endpoint and pings all of them on each message, this takes the first [`MAX_ENDPOINTS`] usable
  --- addresses (not unspecified, multicast, broadcast, IPv6 link-local, or loopback unless the socket is bound on
  --- loopback). It pings them at most once per `DISCO_PING_INTERVAL_NS`. Otherwise a peer could direct this socket's
  --- pings at arbitrary addresses as fast as it sends. Paths named within that interval are pinged by [`Socket.tick`]
  --- once the interval ends.
  function on_call(self, peer: PeerState, m: Disco.Message)
    local now = self.clock()
    for k in pairs(peer.called) do
      peer.called[k] = false
    end
    local loopback = self.opts.host ~= nil and Ip.loopback(self.opts.host!)
    local taken = 0
    for _, text in ipairs(m.endpoints or {}) do
      if taken >= MAX_ENDPOINTS then break end
      local host, port = UdpPair.split(text)
      if host ~= nil and pingable(host, loopback) then
        local key = UdpPair.key(host, port)!
        if peer.called[key] ~= true then taken = taken + 1 end
        peer.called[key] = true
        local path = peer.paths[key]
        if path ~= nil then
          path.call_me_maybe_at = now
        else
          self:add_path(peer, { key = key, host = host, port = port, listed = false, call_me_maybe_at = now })
        end
      end
    end
    for _, k in ipairs(sorted_names(peer.called)) do
      if peer.called[k] == false then
        peer.called[k] = nil
        self:drop_path(peer, k)
      end
    end
    local last = peer.last_call_ping
    if last ~= nil and now - last < DISCO_PING_INTERVAL_NS then
      peer.call_ping_due = last + DISCO_PING_INTERVAL_NS
      return
    end
    self:call_pings(peer, now)
  end

  --- Internal: pings every path of `peer` for a call-me-maybe.
  function call_pings(self, peer: PeerState, now: integer)
    peer.call_ping_due = nil
    peer.last_call_ping = now
    for _, path in pairs(peer.paths) do
      path.last_ping = nil
    end
    self:ping_all(peer, now, false)
  end

  --- Internal: handles a disco message from UDP `source` or over DERP `region` from `node`. Drops any message from an
  --- unknown disco key or one that fails to open.
  function on_disco(self, packet: string, source?: string, region?: integer, node?: string)
    local sender = Disco.sender(packet)
    local of_disco = self.by_disco[sender]
    if of_disco == nil or #of_disco == 0 then return end
    local box = self:box(sender)
    if box == nil then return end
    local m = Disco.open(box, packet)
    if m == nil then return end
    if m.kind == "ping" then
      self:on_ping(m, sender, source, region, node)
    elseif m.kind == "pong" then
      local asked = self.asked[m.tx_id!]
      if asked ~= nil and asked.pong == nil then
        local peer = self.peers[asked.public]
        -- Only from the peer pinged, and from where the ping went.
        if peer ~= nil and peer.disco == sender and
            (if asked.to ~= nil then source == asked.to else region == asked.region end) then
          asked.pong = {
            latency_ns = Clock.monotonic_ns() - asked.at, endpoint = source,
            derp_region = if source == nil then region else nil end,
          }
          asked.notifier:notify_all()
        end
      end
      for _, peer in ipairs(of_disco) do
        if self:pong(peer, m.tx_id!, source) then break end
      end
    elseif m.kind == "call_me_maybe" then
      -- Only over DERP, from the node whose disco key sealed it.
      if node == nil then return end
      local peer = self.peers[node]
      if peer == nil or peer.disco ~= sender then return end
      self:on_call(peer, m)
    end
  end

  --- Internal: a datagram that came over UDP from `key`.
  function on_udp(self, data: string, key: string)
    if Stun.is_binding(data) then
      self:on_stun(data, key)
      return
    end
    -- Drop packets with a Geneve header (from a peer relay), matched as in Go's packetLooksLike. This socket does not
    -- speak to relays. TODO: peer relays (Geneve, CallMeMaybeVia, the UDP relay handshake); waits on a peer relay to
    -- test against.
    if #data >= 8 and (data:byte(1)! & 0xc0) == 0 and (data:byte(2)! & 0x3f) == 0 and data:byte(8) == 0 then
      local protocol: integer = string.unpack(">I2", data, 3)
      if protocol == 0x7a11 then
        if Disco.looks_like(data:sub(9)) then return end
      elseif protocol == 0x7a12 then
        return
      end
    end
    if Disco.looks_like(data) then
      self:on_disco(data, key)
      return
    end
    local peer = self.by_addr[key]
    if peer ~= nil then
      self.opts.receive(data, peer.endpoint, peer.public)
    else
      self.opts.receive(data, "udp:" .. key)
    end
  end

  --- Internal: handles a message from DERP connection `c`. A packet from a known peer routes that peer's datagrams
  --- over `c` while `c` is up, as Go's peerPresent does. A packet from an unknown key creates no route.
  function on_derp(self, c: Conn, m: Derp.Received)
    local region = c.region
    self.derp_heard[region] = self.clock()
    if m.kind == "packet" then
      local source, data = m.source!, m.data!
      local peer = self.peers[source]
      if peer ~= nil then self.derp_route[source] = c end
      if Disco.looks_like(data) then
        self:on_disco(data, nil, region, source)
        return
      end
      if peer == nil then return end
      self.opts.receive(data, "peer:" .. Codec.hex(source), source)
    elseif m.kind == "pong" then
      local check = c.check
      if check ~= nil and check.data == m.data then c.check = nil end
    elseif m.kind == "peer_gone" then
      if self.derp_route[m.peer!] == c then self.derp_route[m.peer!] = nil end
    end
  end

  --- Internal: forgets the routes over `c` after its reader ends (Go's removeDerpPeerRoute for each peer present).
  function forget_routes(self, c: Conn)
    for public, route in pairs(self.derp_route) do
      if route == c then self.derp_route[public] = nil end
    end
  end

  --- Internal: handles a STUN response from UDP `source`, dropping it unless it came from the request's target.
  --- Ignores the reported address if it cannot be a path (unspecified, multicast, or loopback from a non-loopback
  --- server).
  function on_stun(self, data: string, source: string)
    local round = self.round
    if round == nil then return end
    local answer = Stun.parse_response(data)
    if answer == nil then return end
    local probe = round.pending[answer.tx_id]
    if probe == nil or probe.to ~= source then return end
    round.pending[answer.tx_id] = nil
    local now = self.clock()
    if round.first_answer == nil then round.first_answer = now end
    local latency = now - probe.at
    local had = round.latency[probe.region]
    if had == nil or latency < had then round.latency[probe.region] = latency end
    local key = UdpPair.key(answer.host, answer.port)
    local to_host = UdpPair.split(probe.to)
    if key ~= nil and not unroutable(answer.host, to_host ~= nil and Ip.loopback(to_host)) then
      for _, f in ipairs(round.found) do
        if f == key then return end
      end
      round.found[#round.found + 1] = key
    end
  end

  --- Internal: starts a round of STUN requests, unless one is running.
  function restun(self, now: integer)
    if self.round ~= nil or self.closed then return end
    local map = self.derp_map
    if map == nil then
      self.next_stun = now + self.draw:int(RESTUN_MIN_NS, RESTUN_MAX_NS)
      self:refresh({})
      return
    end
    local round: Round = { started = now, pending = {}, latency = {}, found = {} }
    self.round = round
    local regions = map.regions or {}
    for _, id in ipairs(sorted_ids(regions)) do
      local region = regions[id]!
      if not region.no_measure_no_home then
        for _, node in ipairs(region.nodes) do
          if node.stun_port >= 0 then
            local port = if node.stun_port == 0 then STUN_PORT else node.stun_port end
            -- TODO: resolve a node's host name for STUN where the map
            -- gives no address, as netcheck does; waits on a resolver
            -- that does not hold the run's task.
            local targets: mut {string} = {}
            local test_ip = node.stun_test_ip
            if test_ip ~= nil and test_ip ~= "" then
              targets[1] = test_ip
            else
              if node.ipv4 ~= nil and Ip.ipv4(node.ipv4!) ~= nil then
                targets[#targets + 1] = node.ipv4!
              end
              if node.ipv6 ~= nil and Ip.ipv6(node.ipv6!) ~= nil then
                targets[#targets + 1] = node.ipv6!
              end
            end
            for _, host in ipairs(targets) do
              local tx = assert(Rand.entropy(Stun.TX_ID_BYTES))
              local key = UdpPair.key(host, port)
              if key ~= nil then
                round.pending[tx] = { region = id, at = now, to = key }
                if not self:send_udp(key, Stun.request(tx)) then round.pending[tx] = nil end
              end
            end
            break
          end
        end
      end
    end
  end

  --- Internal: finishes the STUN round once it is done, picking the home region and refreshing the endpoints.
  function finish_round(self, now: integer)
    local round = self.round
    if round == nil then return end
    local first = round.first_answer
    if next(round.pending) ~= nil and now - round.started < STUN_WAIT_NS and
        (first == nil or now - first < STUN_AFTER_FIRST_NS) then
      return
    end
    self.round = nil
    self.next_stun = now + self.draw:int(RESTUN_MIN_NS, RESTUN_MAX_NS)
    self:pick_home(round.latency, round.started, now)
    self:refresh(round.found)
  end

  --- Internal: picks the home region from a round's `latency` (started at `started`), as netcheck's
  --- addReportHistoryAndSetPreferredDERP does. Of the regions that answered in this round, it chooses the one with
  --- the best latency of the last 5 minutes, each weighted by its score in the map's home params. Keeps the old home
  --- unless the new region is both a third faster and 10 ms faster than the old home's latency in this round. If the
  --- old home did not answer, keeps it when a DERP frame arrived from it since the round started or in the last 8
  --- seconds.
  function pick_home(self, latency: mut {integer: integer}, started: integer, now: integer)
    local map = self.derp_map
    if map == nil then return end
    local regions = map.regions or {}
    local scores = (map.home_params or {}).region_score or {}
    local function scored(id: integer, d: integer): integer
      local score = scores[id]
      if score ~= nil and score > 0 then return math.floor(math.min(d * score, 2.0 ^ 62)) end
      return d
    end
    local history: mut {Report} = {}
    for _, report in ipairs(self.history) do
      if now - report.at <= HISTORY_NS then history[#history + 1] = report end
    end
    history[#history + 1] = { at = now, latency = latency }
    self.history = history
    local best_recent: mut {integer: integer} = {}
    for _, report in ipairs(history) do
      for id, d in pairs(report.latency) do
        local had = best_recent[id]
        if had == nil or d < had then best_recent[id] = d end
      end
    end
    local ids = sorted_ids(regions)
    local old = if regions[self.home] ~= nil then self.home else 0 end
    local best, best_any, old_latency = 0, 0, 0
    for _, id in ipairs(ids) do
      local l = latency[id]
      if l ~= nil and homes(regions[id]!) then
        if id == old then old_latency = scored(id, l) end
        local recent = scored(id, best_recent[id]!)
        if best == 0 or recent < best_any then best, best_any = id, recent end
      end
    end
    if old ~= 0 and best ~= old then
      local heard = self.derp_heard[old]
      local heard_recently = heard ~= nil and (heard > started or now - heard < HEARD_NS)
      if (old_latency ~= 0 or heard_recently) and
          (old_latency - best_any < HOME_DIFF_NS or best_any > (old_latency // 3) * 2) then
        best = old
      end
    end
    if best == 0 then
      -- When no region answers, Go keeps the old home if its connection was heard from in the last two minutes and
      -- otherwise goes homeless. This keeps the old home, or picks the first region, so peers can still reach the
      -- node over DERP when UDP is blocked. TODO: netcheck's HTTPS latency probes where UDP is blocked, and dropping
      -- a home not heard from in two minutes with them; waits on a facade that runs a node where UDP is blocked.
      if old ~= 0 then return end
      for _, id in ipairs(ids) do
        if homes(regions[id]!) then
          best = id
          break
        end
      end
      if best == 0 then return end
    end
    self:set_home(best)
  end

  --- Internal: makes `region` home, connecting there.
  function set_home(self, region: integer)
    if region == self.home then return end
    self.home = region
    for id, c in pairs(self.derps) do
      c.preferred = id == region
      local n = c.notifier
      if n ~= nil then n:notify_all() end
    end
    if region ~= 0 then self:conn(region).preferred = true end
    local on = self.opts.on_home_derp
    if on ~= nil then on(region) end
  end

  --- Internal: rebuilds the socket's endpoint list with the STUN endpoints `found` first, calling [`on_endpoints`] if
  --- the list changed.
  function refresh(self, found: {string})
    local list: mut {Endpoint} = {}
    local seen: mut {string: boolean} = {}
    for _, key in ipairs(found) do
      if seen[key] == nil then
        seen[key] = true
        list[#list + 1] = { addr = key, type = "stun" }
      end
    end
    for _, key in ipairs(self:local_endpoints()) do
      if seen[key] == nil then
        seen[key] = true
        list[#list + 1] = { addr = key, type = "local" }
      end
    end
    self.endpoints_at = self.clock()
    local same = #list == #self.current
    for i, e in ipairs(list) do
      local c = self.current[i]
      if c == nil or c.addr ~= e.addr or c.type ~= e.type then same = false end
    end
    if not same then
      self.current = list
      local on = self.opts.on_endpoints
      if on ~= nil then on(self:endpoints()) end
    end
    local now = self.clock()
    for _, public in ipairs(sorted_names(self.call_waiting)) do
      self.call_waiting[public] = nil
      local peer = self.peers[public]
      if peer ~= nil then self:call_me_maybe(peer, now) end
    end
  end

  --- Internal: returns the machine's interface addresses at the sockets' ports, as Go's localEndpointAddrPorts lists
  --- them. Includes loopback only when no other address exists, and never includes IPv6 link-local.
  function local_endpoints(self): {string}
    local ports: mut {string: integer} = {}
    local bound: string? = nil
    for _, u in ipairs(self.udp) do
      ports[u.family] = u.port
      local host = u.socket.address.host
      if host ~= nil and host ~= "0.0.0.0" and host ~= "::" then
        bound = UdpPair.key(host, u.port)
      end
    end
    if bound ~= nil then return { bound } end
    local out: mut {string} = {}
    local loop: mut {string} = {}
    local listed = self.interfaces()
    for _, iface in ipairs(listed or {}) do
      if iface.up then
        for _, a in ipairs(iface.addresses) do
          local port = ports[a.family]
          if port ~= nil and not (a.family == "ipv6" and link_local(a.address)) then
            local key = UdpPair.key(a.address, port)
            if key ~= nil then
              if iface.loopback or Ip.loopback(a.address) then
                loop[#loop + 1] = key
              else
                out[#out + 1] = key
              end
            end
          end
        end
      end
    end
    if #out == 0 then return loop end
    return out
  end

  --- Internal: dials each node of `region` in turn and returns the DERP client, or nil and a failure.
  function dial(self, c: Conn): (Derp.Client) | (nil, Failure)
    local map = self.derp_map
    local region = if map ~= nil then (map.regions or {})[c.region] else nil end
    if region == nil then
      return nil, Failure.new("magicsock: no DERP region " .. tostring(c.region))
    end
    local last: Failure = Failure.new("magicsock: DERP region " .. tostring(c.region) .. " has no node")
    for _, node in ipairs(region.nodes) do
      if not node.stun_only then
        local client, why = Derp.connect(node, self.opts.node, {
          preferred = c.region == self.home, server_key = c.server_keys[node.name], http = self.opts.derp_http == true,
        })
        if client ~= nil then
          c.server_keys[node.name] = client.server_key
          return client
        end
        -- The key may be what failed: the next dial asks for it.
        c.server_keys[node.name] = nil
        last = why
      end
    end
    return nil, last
  end

  --- Internal: keeps the connection `c` up, reading it, until it is
  --- closed: Go's runDerpReader, with its backoff.
  function keep(self, c: Conn)
    local backoff = 0
    while not c.closed and not self.closed do
      local client = self:dial(c)
      if client ~= nil then
        c.client = client
        c.check = nil
        local n = c.notifier
        if n ~= nil then n:notify_all() end
        local on = self.opts.on_derp_up
        if on ~= nil then on(c.region) end
        while true do
          local m, why = client:receive()
          if m == nil then
            if why.kind == "cancelled" then
              self:lost(c, client)
              self:forget_routes(c)
              local _, _ = client:close()
              return
            end
            break
          end
          backoff = 0
          self:on_derp(c, m)
        end
        self:lost(c, client)
        self:forget_routes(c)
        local _, _ = client:close()
      end
      if c.closed or self.closed then return end
      -- A connection that broke may mean the network changed: Go's
      -- ReSTUN("derp-recv-error").
      self:restun(self.clock())
      backoff = if backoff == 0 then DERP_BACKOFF_MIN_NS else math.min(backoff * 2, DERP_BACKOFF_MAX_NS) end
      local slept, _ = Clock.sleep(backoff + self.draw:int(0, backoff // 4))
      if not slept then return end
    end
  end

  --- Internal: prepends `items` from a failed write back onto `c`'s queue, keeping the newest [`DERP_QUEUE`] items.
  function requeue(self, c: Conn, items: {{string}})
    local queue: mut {{string}} = {}
    for _, item in ipairs(items) do
      queue[#queue + 1] = item
    end
    for _, item in ipairs(c.queue) do
      queue[#queue + 1] = item
    end
    local extra = #queue - DERP_QUEUE
    if extra > 0 then
      local kept: mut {{string}} = {}
      for i = extra + 1, #queue do
        kept[#kept + 1] = queue[i]!
      end
      queue = kept
    end
    c.queue = queue
  end

  --- Internal: clears `client` and any pending server ping on `c`, so the next connection `keep` dials is not judged
  --- by the old ping.
  function lost(self, c: Conn, client: Derp.Client)
    local _ = self
    if c.client ~= client then return end
    c.client, c.check = nil, nil
  end

  --- Internal: closes `client` on `c` after a failed write. Closing it wakes the reader so `keep` reconnects, while
  --- the writer waits and sends queued items to the next client instead of `client`.
  function drop_client(self, c: Conn, client: Derp.Client)
    self:lost(c, client)
    self:forget_routes(c)
    local _, _ = client:close()
  end

  --- Internal: takes the first datagrams of `c`'s queue, at least one and at most what `left` of a burst
  --- ([`DERP_BURST`]) allows. Returns them and what they cost.
  function take_burst(self, c: Conn, left: integer): {{string}}, integer
    local _ = self
    local burst, rest: mut {{string}}, mut {{string}} = {}, {}
    local cost = 0
    for _, item in ipairs(c.queue) do
      local more = if #item[2]! <= DERP_SMALL then DERP_SMALL_COST else 1 end
      if #burst == 0 or (#rest == 0 and cost + more <= left) then
        burst[#burst + 1] = item
        cost = cost + more
      else
        rest[#rest + 1] = item
      end
    end
    c.queue = rest
    return burst, cost
  end

  --- Internal: writes what is queued for `c`, while it is up: Go's
  --- runDerpWriter.
  function write(self, c: Conn)
    local n = c.notifier!
    -- When the current burst began, and what of it is spent.
    local began, spent = Clock.monotonic_ns(), 0
    while not c.closed and not self.closed do
      local client = c.client
      local check = c.check
      if client == nil or (#c.queue == 0 and c.preferred == nil and (check == nil or check.sent)) then
        local ok, _ = n:wait()
        if not ok then return end
      elseif check ~= nil and not check.sent then
        check.sent = true
        local ok, why = client:ping(check.data)
        if not ok then
          if why.kind == "cancelled" then return end
          self:drop_client(c, client)
        end
      elseif c.preferred ~= nil then
        local preferred = c.preferred!
        c.preferred = nil
        local ok, why = client:note_preferred(preferred)
        if not ok then
          if why.kind == "cancelled" then return end
          self:drop_client(c, client)
        end
      elseif spent >= DERP_BURST and Clock.monotonic_ns() < began + DERP_PAUSE_NS then
        local slept, _ = Clock.sleep(math.max(began + DERP_PAUSE_NS - Clock.monotonic_ns(), 0))
        if not slept then return end
      else
        local now = Clock.monotonic_ns()
        if now >= began + DERP_PAUSE_NS then
          -- A wait ends late, by a timer's grain: the next burst counts from when it was due, half a pause back at most.
          began = math.max(began + DERP_PAUSE_NS, now - DERP_PAUSE_NS // 2)
          spent = 0
        end
        local items, cost = self:take_burst(c, DERP_BURST - spent)
        spent = spent + cost
        local on_room = self.opts.on_room
        if on_room ~= nil then on_room() end
        local before = client:drops()
        local ok, why = client:send_all(items)
        local dropped = client:drops() - before
        if dropped > 0 then
          self.derp_dropped[c.region] = (self.derp_dropped[c.region] or 0) + dropped
        end
        if not ok then
          self:requeue(c, items)
          if why.kind == "cancelled" then return end
          self:drop_client(c, client)
        end
      end
    end
  end

  --- Internal: closes `c` and ends its tasks; `opts.quiet` leaves
  --- [`on_room`] to the caller.
  function close_conn(self, c: Conn, opts?: CloseOptions)
    c.closed = true
    if self.derps[c.region] == c then self.derps[c.region] = nil end
    self:forget_routes(c)
    local client = c.client
    if client ~= nil then local _, _ = client:close() end
    if c.task ~= nil then c.task!:cancel() end
    if c.writer ~= nil then c.writer!:cancel() end
    -- Peers whose datagrams it carried go another way now.
    local on_room = self.opts.on_room
    if on_room ~= nil and #c.queue > 0 and (opts == nil or opts.quiet ~= true) then on_room() end
  end

  --- Internal: starts the tasks of connections that have none.
  function start_conns(self)
    for _, region in ipairs(sorted_ids(self.derps)) do
      local c = self.derps[region]!
      if c.task == nil then
        c.notifier = Poll.notifier()
        c.task = Poll.spawn(function() self:keep(c) end)
        c.writer = Poll.spawn(function() self:write(c) end)
      end
    end
  end

  --- Sends the WireGuard `datagram` to the peer whose 32-byte node key is `public`. When `public` is nil, sends to
  --- `endpoint`, a string given to `receive` (`peer:<hex>` for that peer, `udp:<ip:port>` for that address). Returns
  --- true once a socket or a DERP connection's queue accepts the datagram, which says nothing about arrival. Returns
  --- false if the peer is unknown or has no path.
  function send(self, datagram: string, public?: string, endpoint?: string): boolean
    if self.closed then return false end
    local peer: PeerState? = nil
    if public ~= nil then
      peer = self.peers[public]
    elseif endpoint ~= nil then
      local hex = endpoint:match("^peer:(%x+)$")
      if hex ~= nil then
        local raw = Codec.unhex(hex)
        if raw ~= nil then peer = self.peers[raw] end
      else
        local key = endpoint:match("^udp:(.+)$")
        if key == nil then return false end
        return self:send_udp(key, datagram)
      end
    end
    if peer == nil then return false end
    local now = self.clock()
    local udp, region = peer.best, self:derp_for_send(peer, now)
    -- A handshake resent with the retry bit also goes over DERP, matching Go. A hybrid handshake (1,348 bytes) may be
    -- larger than the UDP path can carry.
    if region == 0 and #datagram >= 4 and (string.byte(datagram, 4)! & 0x80) ~= 0 then
      region = peer.home_derp
    end
    if udp == nil or now > peer.trust_until then self:ping_all(peer, now, true) end
    peer.last_send = now
    if peer.heartbeat_at == nil then peer.heartbeat_at = now + HEARTBEAT_NS end
    if udp == nil and region == 0 then
      region = self:heard_from(peer.public)
    end
    local sent = false
    if udp ~= nil then sent = self:send_udp(udp, datagram) end
    if region ~= 0 then sent = self:send_derp(region, peer.public, datagram) or sent end
    return sent
  end

  --- Internal: returns the DERP region where the peer with node key `public` was last heard from while that
  --- connection is up, or 0 for none.
  function heard_from(self, public: string): integer
    local route = self.derp_route[public]
    if route == nil or route.closed then return 0 end
    return route.region
  end

  --- Returns how many more datagrams for the peer with node key `public` [`send`] can take now without dropping one.
  --- For a peer using DERP, this is the space left under [`DERP_ROOM`] in that DERP connection's queue. [`DERP_ROOM`]
  --- is less than the full queue so ACKs and disco can still pass while data waits. Returns `math.maxinteger` when
  --- datagrams go over UDP alone or nowhere. [`Options.on_room`] notifies when more room is available.
  function room(self, public: string): integer
    local peer = self.peers[public]
    if self.closed or peer == nil then return math.maxinteger end
    local region = self:derp_for_send(peer, self.clock())
    if peer.best == nil and region == 0 then
      region = self:heard_from(public)
    end
    if region == 0 then return math.maxinteger end
    local c = self.derps[region]
    if c == nil then return DERP_ROOM end
    return math.max(DERP_ROOM - #c.queue, 0)
  end

  --- Replaces the DERP map with `map` (the whole map from a netmap). Closes connections to regions missing from `map`
  --- or given different servers, and forgets their measurements. Reconnects the home region if it changed (Go's
  --- derp-region-redefined), and starts a STUN round to pick a home.
  function set_derp_map(self, map: DerpMap.Map)
    local last = self.derp_map
    local before: {integer: DerpMap.Region} = if last ~= nil then last.regions or {} else {} end
    self.derp_map = map
    local regions = map.regions or {}
    local function gone(id: integer): boolean
      local old, new = before[id], regions[id]
      return new == nil or (old ~= nil and old.nodes_text ~= new.nodes_text)
    end
    -- Closed over a snapshot, and quietly, as [`rebind`] does.
    local queued = false
    for _, id in ipairs(sorted_ids(self.derps)) do
      if gone(id) then
        local c = self.derps[id]!
        if #c.queue > 0 then queued = true end
        self:close_conn(c, QUIET)
      end
    end
    for id in pairs(before) do
      if gone(id) then
        self.derp_heard[id] = nil
        for _, report in ipairs(self.history) do
          report.latency[id] = nil
        end
      end
    end
    if self.home ~= 0 then
      if regions[self.home] == nil then
        self:set_home(0)
      else
        self:conn(self.home).preferred = true
      end
    end
    self.round = nil
    self.next_stun = self.clock()
    local on_room = self.opts.on_room
    if on_room ~= nil and queued then on_room() end
    self:poke()
  end

  --- Replaces the socket's peers with `peers` from the netmap. Forgets a peer's paths that the netmap omits, unless a
  --- disco ping or call-me-maybe found them. A peer whose disco key changed starts over on DERP.
  function set_peers(self, peers: {Peer})
    local now = self.clock()
    local loopback = self.opts.host ~= nil and Ip.loopback(self.opts.host!)
    local next_peers: mut {string: PeerState} = {}
    for _, p in ipairs(peers) do
      local state = self.peers[p.public]
      if state == nil or state.disco ~= p.disco then
        state = {
          public = p.public, endpoint = "peer:" .. Codec.hex(p.public), disco = p.disco, home_derp = p.home_derp,
          paths = {}, best_latency = 0, trust_until = 0, sent = {}, called = {}, count = 0, candidate_since = 0, candidate_pings = 0,
        }
      end
      state.home_derp = p.home_derp
      for _, path in pairs(state.paths) do
        path.listed = false
      end
      for i = 1, math.min(#p.endpoints, MAX_ENDPOINTS) do
        local host, port = UdpPair.split(p.endpoints[i]!)
        if host ~= nil and pingable(host, loopback) then
          local key = UdpPair.key(host, port)!
          local path = state.paths[key]
          if path ~= nil then
            path.listed = true
          else
            self:add_path(state, { key = key, host = host, port = port, listed = true })
          end
        end
      end
      for _, key in ipairs(sorted_names(state.paths)) do
        if self:stale(state.paths[key]!, now) then self:drop_path(state, key) end
      end
      next_peers[p.public] = state
    end
    self.peers = next_peers
    self.by_disco = {}
    for _, public in ipairs(sorted_names(next_peers)) do
      local state = next_peers[public]!
      if state.disco ~= "" then
        local list = self.by_disco[state.disco] or {}
        self.by_disco[state.disco] = list
        list[#list + 1] = state
      end
    end
    for key, peer in pairs(self.by_addr) do
      if next_peers[peer.public] ~= peer then self.by_addr[key] = nil end
    end
    for public in pairs(self.derp_route) do
      if next_peers[public] == nil then self.derp_route[public] = nil end
    end
    for disco in pairs(self.shared) do
      if self.by_disco[disco] == nil then self.shared[disco] = nil end
    end
  end

  --- Returns the socket's endpoints, with STUN endpoints first, as control takes them.
  function endpoints(self): {Endpoint}
    local copy: mut {Endpoint} = {}
    for i, e in ipairs(self.current) do
      copy[i] = { addr = e.addr, type = e.type }
    end
    return copy
  end

  --- Returns the home DERP region, or 0 until a STUN round picks one.
  function home_derp(self): integer
    return self.home
  end

  --- Returns whether the socket holds a connection to its home DERP region, so a peer sending there reaches it.
  --- Before a home is picked, returns false if the DERP map has a region that can be a home. If there is no map yet
  --- or no such region, returns true because there is no DERP to wait for.
  function home_up(self): boolean
    if self.home == 0 then
      local map = self.derp_map
      local regions: {integer: DerpMap.Region} = if map ~= nil then map.regions or {} else {} end
      for _, region in pairs(regions) do
        if homes(region) then return false end
      end
      return true
    end
    local c = self.derps[self.home]
    return c ~= nil and c.client ~= nil
  end

  --- Returns how many datagrams this socket dropped from full DERP queues since creation. A full queue drops its
  --- oldest datagram. Drops happen when a sender keeps sending past [`room`] (with no netstack to hold its data), or
  --- when ACKs and disco traffic exceed the space [`room`] reserves for them.
  function queue_drops(self): integer
    return self.queue_dropped
  end

  --- Returns, by region id, how many unsent datagrams this socket dropped since creation to stay within each DERP
  --- server's rate limit ([`cosmic.tailnet.derp.Client.drops`]). Magicsock does not fail over from a region because
  --- of these drops. A growing count indicates a server that throttles this node.
  function derp_drops(self): {integer: integer}
    local copy: mut {integer: integer} = {}
    for region, n in pairs(self.derp_dropped) do
      copy[region] = n
    end
    return copy
  end

  --- Pings the peer with node key `public` by disco, as `tailscale ping` does. Sends over DERP (the peer's home
  --- region, or the one it last sent from) and to each direct path at once. Waits at most `timeout_ns` (5 s if nil)
  --- for the first pong, which reports how the peer was reached. A pong also counts as the socket's own ping of that
  --- path, so the socket adopts a direct path that replies. Returns nil and a [`Failure`] if the peer is unknown, has
  --- no disco key, has no way to send, or sends no pong in time. Runs in a task of [`Poll.run`].
  function ping(self, public: string, timeout_ns?: integer): (Pong) | (nil, Failure)
    if self.closed then return nil, Failure.new("magicsock: the socket is closed") end
    local peer = self.peers[public]
    if peer == nil then return nil, Failure.new("magicsock: ping: no such peer") end
    if peer.disco == "" then
      return nil, Failure.new("magicsock: ping: the peer has no disco key")
    end
    if not self.running then
      return nil, Failure.new("magicsock: ping: the socket is not running")
    end
    local now = self.clock()
    local region = peer.home_derp
    if region == 0 then
      region = self:heard_from(public)
    end
    -- Only probe paths listed by the netmap, given by a call-me-maybe, or confirmed by a pong. Skip paths created by
    -- a ping alone, which anyone may have replayed from an address of their choice.
    local targets: mut {string} = {}
    for _, key in ipairs(sorted_names(peer.paths)) do
      local path = peer.paths[key]!
      if not self:stale(path, now) and (path.listed or path.call_me_maybe_at ~= nil or path.latency ~= nil) then
        targets[#targets + 1] = key
      end
    end
    local count = #targets + (if region ~= 0 then 1 else 0 end)
    if count == 0 then return nil, Failure.new("magicsock: ping: no way to reach the peer") end
    local ids = assert(Rand.entropy(Stun.TX_ID_BYTES * count))
    local notifier = Poll.notifier()
    local started = Clock.monotonic_ns()
    local mine: mut {string} = {}
    local function ask(i: integer, to?: string)
      local tx = ids:sub((i - 1) * Stun.TX_ID_BYTES + 1, i * Stun.TX_ID_BYTES)
      local sent: boolean
      local message: Disco.Message = { kind = "ping", tx_id = tx, node_key = self.node_public }
      if to ~= nil then
        peer.sent[tx] = { to = to, at = now }
        peer.paths[to]!.last_ping = now
        sent = self:send_disco(peer.disco, message, to)
        if not sent then peer.sent[tx] = nil end
      else
        sent = self:send_disco(peer.disco, message, nil, region, public)
      end
      if sent then
        self.asked[tx] = { public = public, at = started, to = to, region = if to == nil then region else 0 end,
          notifier = notifier }
        mine[#mine + 1] = tx
      end
    end
    if region ~= 0 then ask(count) end
    for i, key in ipairs(targets) do
      ask(i, key)
    end
    if #mine == 0 then return nil, Failure.new("magicsock: ping: no way to reach the peer") end
    local deadline = Clock.monotonic_ns() + (timeout_ns or PING_TIMEOUT_NS)
    local pong: Pong? = nil
    while pong == nil do
      for _, tx in ipairs(mine) do
        local got = self.asked[tx]!.pong
        if got ~= nil and (pong == nil or got.latency_ns < pong!.latency_ns) then pong = got end
      end
      if pong ~= nil then break end
      local left = deadline - Clock.monotonic_ns()
      if left <= 0 or self.closed then break end
      local ok, why = notifier:wait(left)
      if ok == nil and why.kind == "cancelled" then
        for _, tx in ipairs(mine) do
          self.asked[tx] = nil
        end
        return nil, why
      end
    end
    for _, tx in ipairs(mine) do
      self.asked[tx] = nil
    end
    if pong == nil then return nil, Failure.timeout("magicsock: ping: no pong") end
    return pong
  end

  --- Returns the `ip:port` UDP path used alone for `public`'s datagrams, or nil while they go over DERP.
  function path(self, public: string): string?
    local peer = self.peers[public]
    if peer == nil then return nil end
    local udp, region = peer.best, self:derp_for_send(peer, self.clock())
    if region ~= 0 then return nil end
    return udp
  end

  --- Internal: returns whether `u` is still one of the socket's UDP sockets.
  function holds(self, u: UdpPair.Udp): boolean
    for _, held in ipairs(self.udp) do
      if held == u then return true end
    end
    return false
  end

  --- Internal: starts a task reading each UDP socket.
  function start_readers(self)
    for _, u in ipairs(self.udp) do
      local task = Poll.spawn(function()
        UdpPair.read(u, function(): boolean return not self.closed and self:holds(u) end,
          function(data: string, key: string) self:on_udp(data, key) end)
      end)
      self.tasks[#self.tasks + 1] = task
    end
  end

  --- Internal: reads the machine's interfaces, and rebinds where their
  --- addresses changed since the last read. A read that fails changes
  --- nothing.
  function check_link(self, now: integer)
    self.next_link = now + LINK_CHECK_NS
    if relayed_only() then return end
    if #self.udp == 0 then
      local _ = self:bind_again()
      if #self.udp > 0 then
        self.endpoints_at = nil
        self.round = nil
        self.next_stun = now
      end
    end
    local list, _ = self.interfaces()
    local link = link_of(list)
    if link == nil or link == self.link then return end
    self.link = link
    self:rebind("the network changed")
  end

  --- Rebinds to the current network, as Go's magicsock does on a major link change (`Rebind` and `ReSTUN`):
  ---
  --- - Rebinds the UDP sockets, reusing their port if free.
  --- - Closes each DERP connection whose local address is not on any up interface, or all of them if the system does
  ---   not report interfaces. (Go also closes connections not on the default route's interface.)
  --- - Pings the remaining DERP connections and closes any that sends no pong within 3 seconds.
  --- - Reconnects to the home region if its connection closed.
  --- - Starts a STUN round to find new endpoints and call [`on_endpoints`].
  --- - Drops trust in each peer's best path, so the next datagram to it also goes over DERP and pings every path.
  ---
  --- The socket calls this itself when interface addresses change. Call it with `why` when the program detects
  --- another network change (such as wake from sleep). `why` is passed to [`on_rebind`], along with the failure if no
  --- UDP socket bound (DERP alone carries datagrams then). Does nothing once closed.
  function rebind(self, why?: string)
    if self.closed then return end
    local now = self.clock()
    self.rebound = self.rebound + 1
    local bound = self:bind_again()
    for _, peer in pairs(self.peers) do
      peer.trust_until = 0
      peer.last_full_ping = nil
      for tx in pairs(peer.sent) do
        peer.sent[tx] = nil
      end
      for _, path in pairs(peer.paths) do
        path.last_ping = nil
      end
    end
    -- Closed over a snapshot, and quietly: `on_room` may send, which
    -- may make a connection anew.
    local queued = false
    local listed, _ = self.interfaces()
    local held = addresses_up(listed)
    for _, region in ipairs(sorted_ids(self.derps)) do
      local c = self.derps[region]!
      local client = c.client
      local host = if client ~= nil then client.local_host else nil end
      if host ~= nil and held[numeric(host)] ~= nil then
        c.check = { data = self.draw:bytes(8), due = now + DERP_CHECK_NS, sent = false }
        local n = c.notifier
        if n ~= nil then n:notify_all() end
      else
        if #c.queue > 0 then queued = true end
        self:close_conn(c, QUIET)
      end
    end
    if self.home ~= 0 and self.derps[self.home] == nil then
      self:conn(self.home).preferred = true
    end
    self.endpoints_at = nil
    self.round = nil
    self.next_stun = now
    local on = self.opts.on_rebind
    local said = why or "asked"
    if bound ~= nil then said = said .. " (" .. bound.message .. "; retrying every 5 s)" end
    if on ~= nil then on(said) end
    local on_room = self.opts.on_room
    if on_room ~= nil and queued then on_room() end
    self:poke()
  end

  --- Internal: closes and rebinds the UDP sockets, reusing their port if free, and starts their readers if the socket
  --- is running. Returns nil, or a failure if no socket bound; the socket then has no UDP sockets, and [`tick`]
  --- retries on each interface check.
  function bind_again(self): Failure?
    for _, u in ipairs(self.udp) do
      local _, _ = u.socket:close()
    end
    local old_tasks = self.tasks
    self.tasks = {}
    if relayed_only() then return nil end
    local port = self.port
    local udp, why = UdpPair.bind(port, self.opts.host)
    if udp == nil and port ~= 0 then udp, why = UdpPair.bind(0, self.opts.host) end
    self.udp = udp or {}
    if udp ~= nil then self.port = udp[1]!.port end
    -- A cancelled reader may be the caller's own task, which exits at its next wait because this socket does not hold
    -- its UDP socket.
    for _, t in ipairs(old_tasks) do
      t:cancel()
    end
    if self.running then self:start_readers() end
    if udp == nil then return Failure.within(why!, "magicsock: cannot bind a UDP socket") end
    return nil
  end

  --- Returns how many times the socket rebound ([`rebind`]) since creation.
  function rebinds(self): integer
    return self.rebound
  end

  --- Runs the socket's timers once: heartbeats and timeouts of disco
  --- pings, STUN rounds, and closing DERP connections that are idle or
  --- answered no ping since a rebind.
  --- [`Socket.run`] calls it every 200 ms; a test with its own clock
  --- calls it after moving the clock.
  function tick(self)
    if self.closed then return end
    local now = self.clock()
    local date = Clock.now_ns()
    local gap = date - self.ticked
    self.ticked = date
    -- It may have woken on another network, and has no interfaces to read.
    if gap >= ASLEEP_NS and relayed_only() then self:rebind("the program was suspended") end
    if now >= self.next_link then self:check_link(now) end
    for _, region in ipairs(sorted_ids(self.derps)) do
      local c = self.derps[region]!
      local check = c.check
      if check ~= nil and now >= check.due then
        self:close_conn(c)
        if region == self.home then self:conn(region).preferred = true end
      end
    end
    for _, public in ipairs(sorted_names(self.peers)) do
      local peer = self.peers[public]!
      for _, tx in ipairs(sorted_names(peer.sent)) do
        local sp = peer.sent[tx]!
        if now - sp.at >= PING_TIMEOUT_NS then
          peer.sent[tx] = nil
          if sp.to == peer.best and now > peer.trust_until then
            peer.best = nil
            peer.trust_until = 0
          end
        end
      end
      if peer.count >= MAX_PATHS then
        for _, key in ipairs(sorted_names(peer.paths)) do
          if self:stale(peer.paths[key]!, now) then self:drop_path(peer, key) end
        end
      end
      local call_due = peer.call_ping_due
      if call_due ~= nil and now >= call_due then self:call_pings(peer, now) end
      local due = peer.heartbeat_at
      if due ~= nil and now >= due then self:heartbeat(peer, now) end
    end
    if self.round ~= nil then self:finish_round(now) end
    if self.round == nil and now >= self.next_stun then self:restun(now) end
    if self.round ~= nil then self:finish_round(now) end
    if now >= self.next_clean then
      self.next_clean = now + DERP_CLEAN_NS
      for _, c in pairs(self.derps) do
        if c.region ~= self.home and now - c.last_write > DERP_INACTIVE_NS then
          self:close_conn(c)
        end
      end
    end
  end

  --- Reads the UDP sockets and DERP connections, and runs the timers, until the socket closes or the task is
  --- cancelled (which closes the socket). Call in a task of [`Poll.run`]. Raises if the socket is already running.
  function run(self)
    if self.running then error("magicsock: the socket is already running", 2) end
    self.running = true
    local wake = Poll.notifier()
    self.wake = wake
    self:start_readers()
    while not self.closed do
      self:tick()
      self:start_conns()
      local ok, why = wake:wait(TICK_NS)
      if not ok and why.kind == "cancelled" then break end
    end
    self:close()
  end

  --- Closes the sockets and the DERP connections, and ends the tasks of
  --- [`Socket.run`]. Safe to call more than once.
  function close(self)
    if self.closed then return end
    self.closed = true
    for _, asked in pairs(self.asked) do
      asked.notifier:notify_all()
    end
    for _, u in ipairs(self.udp) do
      local _, _ = u.socket:close()
    end
    for _, c in pairs(self.derps) do
      self:close_conn(c)
    end
    for _, t in ipairs(self.tasks) do
      t:cancel()
    end
    self:poke()
  end

  function __close(self)
    self:close()
  end
end

local record Magicsock
  --- One endpoint the socket may be reached at.
  type Endpoint = Endpoint
  --- One peer, as [`Socket.set_peers`] takes it.
  type Peer = Peer
  --- What [`Magicsock.new`] takes.
  type Options = Options
  --- A socket, from [`Magicsock.new`].
  type Socket = Socket
  --- Internal: a peer's direct path, as a socket keeps it.
  type Path = Path
  --- Internal: what a socket made of a ping's source.
  type Candidate = Candidate
  --- Internal: a disco ping not yet answered.
  type SentPing = SentPing
  --- Internal: what a socket keeps of a peer.
  type PeerState = PeerState
  --- Internal: a DERP connection a socket keeps.
  type Conn = Conn
  --- Internal: how a socket closes a DERP connection.
  type CloseOptions = CloseOptions
  --- Internal: a ping of a DERP connection's server.
  type Check = Check
  --- What [`Socket.ping`] found.
  type Pong = Pong
  --- Internal: a ping of [`Socket.ping`] out.
  type Asked = Asked
  --- Internal: a STUN request out.
  type Probe = Probe
  --- Internal: a round of STUN requests.
  type Round = Round
  --- Internal: the latencies of a finished round.
  type Report = Report
end

--- Binds the socket's UDP sockets: one on all IPv4 addresses at `opts.port`, and one on all IPv6 addresses at the
--- same port or another if that port is taken (an IPv6 socket that also accepts IPv4). If `opts.host` is set, binds
--- only one socket on that host. In WebAssembly, which has no UDP, binds no UDP socket and DERP carries every
--- datagram. Returns nil and a [`Failure`] if no socket binds. Raises on keys that are not X25519.
function Magicsock.new(opts: Options): (Socket) | (nil, Failure)
  if opts.node.alg ~= "x25519" or opts.disco.alg ~= "x25519" then
    error("magicsock: node and disco must be X25519 keys", 2)
  end
  local relayed = relayed_only()
  local udp: {UdpPair.Udp} = {}
  if not relayed then
    local bound, last = UdpPair.bind(opts.port or 0, opts.host)
    if bound == nil then return nil, Failure.within(last, "magicsock: cannot bind a UDP socket") end
    udp = bound
  end
  local interfaces = opts.interfaces or (if relayed then function(): {Net.Interface} return {} end else Net.interfaces end)
  local listed, _ = interfaces()
  local seed = opts.seed
  if seed == nil then seed = (string.unpack("<i8", assert(Rand.entropy(8)))) end
  local clock = opts.clock or Clock.monotonic_ns
  local s: Socket = {
    opts = opts, node_public = opts.node.public.bytes, disco_public = opts.disco.public.bytes, clock = clock,
    draw = Rand.new(seed), udp = udp, home = 0, derps = {}, peers = {}, by_disco = {}, by_addr = {}, shared = {},
    derp_route = {}, derp_heard = {}, derp_dropped = {}, queue_dropped = 0, history = {}, current = {}, next_stun = clock(), next_clean = clock() + DERP_CLEAN_NS, call_waiting = {},
    interfaces = interfaces, link = link_of(listed) or "", next_link = clock() + LINK_CHECK_NS, ticked = Clock.now_ns(), rebound = 0,
    port = if relayed then 0 else udp[1]!.port end,
    running = false, closed = false, tasks = {}, asked = {}, derp_map = nil, endpoints_at = nil, round = nil, wake = nil,
  }
  return s
end

return Magicsock
