--- Accesses the machine's own Tailscale node through tailscaled's LocalAPI. It supports:
---
--- - identifying who owns a tailnet address
--- - reading the node's status and preferences
--- - requesting a TLS certificate for the node's `ts.net` name
--- - pinging across the tailnet
--- - sending and receiving files with Taildrop
--- - streaming the daemon's events
--- - publishing a site through Serve or Funnel while the program runs ([`Client.serve`])
---
---     local Tailscale = require("cosmic.tailscale")
---     local ts = assert(Tailscale.connect())
---     local who, why = ts:whois("100.101.102.103")
---     if who == nil then error(tostring(why)) end
---     if who ~= false then print(who.user.login_name, who.node.name, who.tagged) end
---     local status = assert(ts:status())
---     print(status.self!.dns_name, #status.peers)
---
--- [`Tailscale.connect`] locates the daemon without keeping a connection open. Each call sends one HTTP request, so a
--- stopped or restarting daemon fails only that call, never the client. Every response is validated against this
--- module's declared shape and returned as a record with snake_case fields. If the daemon changes a reply, the call
--- fails with the path of the mismatched field instead of a distant nil read. [`Client.get`] and [`Client.request`]
--- reach any other endpoint as raw bytes.
---
--- Calls wait for the daemon the same way [`cosmic.net`] does. Inside a [`Poll.run`] task, other tasks keep running
--- while a call waits. A whois per request stalls no other connection, and waiting for [`Client.watch`] events stalls
--- nothing either.
---
--- The daemon, not this module, decides what a call may do. On Linux, the socket is open to every local user, but
--- changing state or requesting a certificate requires root or the daemon's operator
--- (`tailscale set --operator=$USER`). Otherwise the daemon returns 403 and the call fails with its message.
---
--- On macOS, the app's daemon listens on a 127.0.0.1 port and requires a same-user proof token from an app file
--- ([`Tailscale.connect`] says where). That token grants the user's full LocalAPI access, matching the `tailscale`
--- command: changing preferences, logging out, sending and receiving files, and fetching the node's certificate and
--- key. Any program that can read the file, or receives a [`Client`] or the token, holds that power; a program kept
--- from it is granted neither the file nor the port.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Tls = require("cosmic.tls")
local Types = require("cosmic.tailscale.node")
local Url = require("cosmic.url")
local sys = require("cosmic.sys")

--- The host every request names. Without a token the daemon refuses any
--- other, so that a web page cannot reach it through a DNS name that
--- points at the loopback.
local HOST <const> = "local-tailscaled.sock"

--- The capability version the client says it speaks (`Tailscale-Cap`),
--- as the `tailscale` command sends its own. The daemon reads it to keep
--- old clients working; this module reads no field whose meaning moved.
local CAPABILITY <const> = "130"

-- The records below are the daemon's JSON as it writes it, Go's field
-- names and all, which [`Shape.record_of`] checks a reply against. The
-- public records of [`Tailscale`] are built from them.

local record WireUser
  ID: integer
  LoginName: string
  DisplayName: string
  ProfilePicURL?: string
end

local record WireHostinfo
  Hostname?: string
  OS?: string
end

local record WireNode
  ID: integer
  StableID: string
  Name: string
  User: integer
  Addresses?: {string}
  Tags?: {string}
  Hostinfo?: WireHostinfo
  Online?: boolean
  KeyExpiry?: string
end

local record WireWhoIs
  Node: WireNode
  UserProfile: WireUser
  CapMap: any
end

local record WirePeer
  ID: string
  HostName: string
  DNSName: string
  OS: string
  UserID: integer
  TailscaleIPs?: {string}
  Tags?: {string}
  Online: boolean
  Active: boolean
  ExitNode: boolean
  ExitNodeOption: boolean
  Relay: string
  CurAddr: string
  LastSeen?: string
  KeyExpiry?: string
  LastHandshake?: string
  RxBytes?: integer
  TxBytes?: integer
end

--- The part of the status [`Client.whois`] reads: which node
--- this one is. [`Client.self_key`] reads it too.
local record WireSelf
  ID: string
  PublicKey?: string
  TailscaleIPs?: {string}
end

local record WireMe
  Version?: string
  Self?: WireSelf
end

local record WireTailnet
  Name: string
  MagicDNSSuffix: string
  MagicDNSEnabled: boolean
end

local record WireStatus
  Version: string
  BackendState: string
  AuthURL?: string
  TailscaleIPs?: {string}
  Self?: WirePeer
  Health?: {string}
  MagicDNSSuffix: string
  CurrentTailnet?: WireTailnet
  CertDomains?: {string}
  Peer?: {string: WirePeer}
  User?: {string: WireUser}
end

local record WirePrefs
  ControlURL: string
  RouteAll: boolean
  ExitNodeID: string
  CorpDNS: boolean
  RunSSH: boolean
  WantRunning: boolean
  ShieldsUp: boolean
  Hostname: string
  AdvertiseTags?: {string}
  AdvertiseRoutes?: {string}
  OperatorUser?: string
end

local record WirePing
  Err?: string
  LatencySeconds?: number
  Endpoint?: string
  PeerRelay?: string
  DERPRegionID?: integer
  DERPRegionCode?: string
end

local record WireNotify
  Version?: string
  ErrMessage?: string
  State?: integer
  BrowseToURL?: string
  LoginFinished: any
  SessionID?: string
end

local record WireFileTarget
  Node: WireNode
  PeerAPIURL?: string
end

local record WireWaitingFile
  Name: string
  Size: integer
end

local WHOIS <const> = Shape.record_of("WireWhoIs")
local FILE_TARGET <const> = Shape.record_of("WireFileTarget")
local WAITING_FILE <const> = Shape.record_of("WireWaitingFile")
local STATUS <const> = Shape.record_of("WireStatus")
local ME <const> = Shape.record_of("WireMe")
local PREFS <const> = Shape.record_of("WirePrefs")
local PING <const> = Shape.record_of("WirePing")
local NOTIFY <const> = Shape.record_of("WireNotify")

--- The reason of an [`Answer`] that has a body.
local NO_FAILURE <const> = Failure.new("")

--- What a call of the LocalAPI came to: the body of a 2xx, or why not.
local record Answer
  body?: string
  --- Why there is no body; [`NO_FAILURE`] where there is one.
  reason: Failure
  --- The reply's status; 0 where there was none.
  status: integer
  --- The reply's headers; none where there was none.
  headers: {string: string}
end

--- Where the daemon listens, and what proves the caller may talk to it.
local record Endpoint
  --- The socket file, or the port of 127.0.0.1.
  via: Net.Address
  --- The same-user proof a port asks for.
  token?: string
  --- User IDs allowed to own the daemon's end of each connection, checked before sending anything; nil skips the
  --- check. [`Tailscale.connect`] checks an app's proof port and sockets under /tmp, because another local user could
  --- listen there first. On macOS 27, which reports no owner for the standalone app's port, `app` is checked instead.
  owners?: {integer}
  --- True for the port of macOS's standalone app. When the kernel names no owner for that port, the port is accepted
  --- only if the app's system extension still runs.
  app?: boolean
end

--- Opens a connection to `endpoint` within `timeout_ns` (nil for no limit), or returns nil and a failure. When
--- `endpoint` sets `owners`, a connection owned by another user is refused before anything (especially the token) is
--- sent.
local function dialed(endpoint: Endpoint, timeout_ns: integer?): (Net.Conn) | (nil, Failure)
  local conn, why = Net.connect(endpoint.via, { timeout_ns = timeout_ns })
  if conn == nil then return nil, Failure.within(why, "tailscale") end
  local owners = endpoint.owners
  if owners == nil then return conn end
  local owner, unknown = conn:peer_user()
  if owner == nil and unknown.errno == sys.ESRCH and endpoint.app == true then
    -- macOS 27 names no other process's end. Required here: it loads a child.
    local holds, doubt = require("internal.cosmic.tailscale_app").holds(endpoint.via.port or 0, timeout_ns)
    if holds then return conn end
    unknown = Failure.within(unknown, doubt)
  end
  local names: mut {string} = {}
  for _, wanted in ipairs(owners) do
    if owner == wanted then return conn end
    names[#names + 1] = if wanted == 0 then "root" else "user " .. tostring(wanted) end
  end
  local _, _ = conn:close()
  local where = tostring(endpoint.via.path or (tostring(endpoint.via.host) .. ":" .. tostring(endpoint.via.port)))
  if owner == nil then
    return nil, Failure.new("tailscale: cannot tell who listens at " .. where .. ", so nothing was sent: " .. tostring(unknown))
  end
  return nil, Failure.new("tailscale: " .. where .. " is held by user " .. tostring(owner) .. ", not " ..
      table.concat(names, " or ") .. " as the daemon there would be, so nothing was sent")
end

--- The records of a status, kept in [`cosmic.tailscale.node`], which
--- a reader of a status requires instead of this.
local type User = Types.User
local type Peer = Types.Peer
local type Status = Types.Status

--- A node of the tailnet, as the network map holds it.
local record Node
  --- The node's numeric id.
  id: integer
  --- The id the Tailscale API names the node by (`n...CNTRL`).
  stable_id: string
  --- Its MagicDNS name, fully qualified, with no final dot:
  --- `laptop.tail1234.ts.net`.
  name: string
  --- Its host name, as the machine reports it; "" where unknown.
  host_name: string
  --- Its operating system, as the machine reports it; "" where unknown.
  os: string
  --- The id of the user that owns it ([`User.id`]).
  user_id: integer
  --- Its tailnet addresses, bare (`100.101.102.103`, `fd7a:115c:a1e0::1`).
  addresses: {string}
  --- Its ACL tags (`tag:server`); none for a node a person owns.
  tags: {string}
end

--- What [`Client.whois`] returns: the node an address belongs to, the
--- user it acts for, and the capabilities the tailnet policy grants it
--- on this node.
local record WhoIs
  --- The node the address belongs to.
  node: Node
  --- The owner of `node`; for a tagged node, the tailnet's
  --- `tagged-devices` user, whom no person logs in as.
  user: User
  --- Whether `node` is tagged, so that `user` is no person.
  tagged: boolean
  --- The capabilities the policy's grants give the peer on this node. Each name (`example.com/cap/admin`) maps to the
  --- decoded JSON values the grants attach, one per grant. A name is present with an empty list when a grant gives it
  --- with no value.
  caps: {string: {Json.Value}}
  --- Whether `node` is this node itself. Any process on this machine
  --- (a proxy, or a Serve or Funnel forward to a tailnet address)
  --- connects from the node's own address, so `user`, its owner, is
  --- not who asked.
  own: boolean
  --- The public key ([`Client.self_key`]) of the queried node, read after the reply. It differs from a key read
  --- earlier if the daemon joined another tailnet in between, in which case this peer may belong to that tailnet. Nil
  --- if no daemon replied.
  self_key?: string
end

--- A subset of the node's preferences, what `tailscale set` changes.
local record Prefs
  --- The control server it logs in to.
  control_url: string
  --- Whether it takes the subnet routes peers offer (`--accept-routes`).
  accept_routes: boolean
  --- Whether it takes the tailnet's DNS settings (`--accept-dns`).
  accept_dns: boolean
  --- The stable id of the exit node it uses; "" for none.
  exit_node_id: string
  --- Whether it runs Tailscale SSH (`--ssh`).
  ssh: boolean
  --- Whether the daemon means to be connected (`tailscale up`/`down`).
  want_running: boolean
  --- Whether it refuses every incoming connection (`--shields-up`).
  shields_up: boolean
  --- The host name it asks for; "" for the machine's own.
  host_name: string
  --- The ACL tags it asks to be given (`--advertise-tags`).
  advertise_tags: {string}
  --- The subnet routes it offers (`--advertise-routes`).
  advertise_routes: {string}
  --- The local user the daemon lets act as root; "" for none.
  operator: string
end

--- A certificate and its key, PEM, as [`Client.cert`] returns them.
local record CertPair
  --- The leaf and the chain to the CA, PEM, leaf first.
  cert: string
  --- The private key, PEM.
  key: string
end

--- Which path [`Client.ping`] uses.
local enum PingKind
  --- Through the WireGuard tunnel, as a peer's traffic goes (the default).
  "disco"
  --- An ICMP echo inside the tunnel, which the peer's stack replies to.
  "ICMP"
  --- A TSMP ping, which the peer's Tailscale replies to, not its stack.
  "TSMP"
  --- Through the peer's PeerAPI, which proves its daemon serves.
  "peerapi"
end

--- What [`Client.ping`] returns when the peer replies.
local record Ping
  --- The round trip, in nanoseconds.
  latency_ns: integer
  --- The address the reply came from, when it came directly.
  endpoint?: string
  --- The DERP region that relayed it, when one did.
  derp_region?: string
  --- The peer relay that carried it, when one did.
  peer_relay?: string
end

--- What [`Client.cert`] takes; every field is optional.
local record CertOptions
  --- How long the call may take, in nanoseconds: 5 minutes by
  --- default, since the first certificate for a name waits on the CA.
  timeout_ns?: integer
  --- How long the certificate must still be valid, in nanoseconds:
  --- one the daemon holds that expires sooner is renewed first.
  min_validity_ns?: integer
end

--- A peer [`Client.send_file`] can send a file to, as
--- [`Client.file_targets`] lists it: one of the user's own nodes, or a
--- node shared to them, that is online and runs Taildrop.
local record FileTarget
  --- The node; [`send_file`] names it by its `stable_id`.
  node: Node
  --- Where the node's PeerAPI listens, as the daemon reaches it.
  peerapi_url: string
end

--- A file sent to this node with Taildrop, received whole, that waits
--- for [`Client.open_file`] and [`Client.delete_file`].
local record WaitingFile
  --- The file's name, as its sender gave it: one path element.
  name: string
  --- Its size in bytes.
  size: integer
end

--- What [`Client.waiting_files`] takes.
local record WaitingOptions
  --- How long to wait for a file when none is waiting, in nanoseconds, rounded up to whole seconds. The call returns
  --- an empty list once that time passes. Nil or 0 checks once.
  wait_ns?: integer
end

--- What [`Client.send_file`] and [`Client.open_file`] take.
local record FileOptions
  --- How long each wait for the daemon may take, in nanoseconds, to accept the next bytes or send its reply. Defaults
  --- to the client's `timeout_ns`. A transfer continues as long as bytes keep moving.
  timeout_ns?: integer
end

--- The daemon's state, as [`Notify.state`] names it.
local enum State
  "NoState"
  "InUseOtherUser"
  "NeedsLogin"
  "NeedsMachineAuth"
  "Stopped"
  "Starting"
  "Running"
end

--- One event of [`Client.watch`]. Each field is present only when the
--- event carries it; `json` is the whole event, for what else it holds.
local record Notify
  --- The daemon's version.
  version?: string
  --- The daemon's new state.
  state?: State
  --- An error the daemon reports.
  error?: string
  --- Where a person goes to log the node in.
  browse_url?: string
  --- Whether a login just finished.
  login_finished: boolean
  --- The stream's own name, in its first event: what a foreground
  --- serve configuration is filed under (see [`Client.serve`]).
  session?: string
  --- The event as the daemon sent it, one line of JSON.
  json: string
end

--- What [`Client.watch`] asks the daemon to send.
local record WatchOptions
  --- Send the daemon's state, and the login URL when there is one,
  --- first (true by default).
  initial_state?: boolean
  --- Send the node's status first (in the event's `InitialStatus`,
  --- which `json` holds).
  initial_status?: boolean
  --- Send changes to the network map, peers and engine as they happen.
  engine?: boolean
end

--- What [`Client.serve`] exposes: an HTTPS server the daemon runs on a port of the node's tailnet name using its
--- `ts.net` certificate. The daemon forwards every request to a local server.
---
--- The site is open to every peer the tailnet's policy lets reach the port, and with `funnel` to anyone on the
--- internet. Each request reaches the local server from the daemon's own machine, exposing any service that trusts
--- local callers. Check the caller in the service itself where it matters. The daemon sets `X-Forwarded-For` to the
--- request's source address, which [`Client.whois`] identifies, and sets `Tailscale-Funnel-Request: ?1` on Funnel
--- requests.
local record ServeSpec
  --- The URL of the local server: `http://127.0.0.1:8080`,
  --- `https+insecure://...` to skip checking its certificate, or
  --- `unix:/path` for a server at a unix socket, which only the users who
  --- can reach the path can send to.
  proxy: string
  --- The port of the node's name: 443 by default.
  port?: integer
  --- Open the site to the internet as well (Funnel). Only ports 443, 8443 and 10000 are allowed, and only when the
  --- tailnet's policy permits the node.
  funnel?: boolean
  --- The name the site takes requests at: the node's first certificate
  --- name by default, else its MagicDNS name.
  domain?: string
end

local DEFAULT_TIMEOUT_NS <const> = 10 * 1000000000
local CERT_TIMEOUT_NS <const> = 300 * 1000000000

--- `text`, or nil where it is nil or empty.
local function nonempty(text: string?): string?
  if text == nil or text == "" then return nil end
  return text
end

--- `list`, or an empty list where it is nil.
local function listed(list: {string}?): {string}
  if list == nil then return {} end
  return list
end

--- A DNS name without its final dot.
local function undotted(name: string): string
  return (name:gsub("%.$", ""))
end

--- `prefixes` (`100.101.102.103/32`) as bare addresses.
local function bare(prefixes: {string}?): {string}
  local out: mut {string} = {}
  for _, prefix in ipairs(listed(prefixes)) do
    out[#out + 1] = prefix:match("^([^/]+)") or prefix
  end
  return out
end

local function user_of(wire: WireUser): User
  return {
    id = wire.ID,
    login_name = wire.LoginName,
    display_name = wire.DisplayName,
    picture_url = nonempty(wire.ProfilePicURL),
  }
end

local function node_of(wire: WireNode): Node
  local info = wire.Hostinfo
  return {
    id = wire.ID,
    stable_id = wire.StableID,
    name = undotted(wire.Name),
    host_name = (info and info.Hostname) or "",
    os = (info and info.OS) or "",
    user_id = wire.User,
    addresses = bare(wire.Addresses),
    tags = listed(wire.Tags),
  }
end

--- Whether `name` is a file name the daemon may accept or return: one path element, not `.` or `..`, with no control
--- byte or backslash, and not ending in `.partial` or `.deleted`, which the daemon reserves. The daemon's own check
--- is stricter, but checking here ensures a caller writing under a directory cannot escape it.
local function file_name_ok(name: string): boolean
  if name == "" or name == "." or name == ".." then return false end
  if name:match("%.partial$") ~= nil or name:match("%.deleted$") ~= nil then return false end
  return name:find("[%c/\\\127]") == nil
end

--- Whether a daemon of `version` (`1.100.0`, `1.102.0-t1234`) scopes a
--- whois's capabilities to a Service (`svc_name`, 1.100 and later). A
--- version that cannot be read does not.
local function scopes_services(version?: string): boolean
  if version == nil then return false end
  local major, minor = version:match("^(%d+)%.(%d+)")
  if major == nil or minor == nil then return false end
  local a, b = math.tointeger(tonumber(major)), math.tointeger(tonumber(minor))
  if a == nil or b == nil then return false end
  return a > 1 or (a == 1 and b >= 100)
end

local function whois_of(wire: WireWhoIs, own: boolean, self_key?: string): WhoIs
  local caps: mut {string: {Json.Value}} = {}
  local granted, _ = Json.to_object(wire.CapMap)
  for name, values in pairs(granted or {}) do
    -- A grant with no value is Go's nil slice, which the daemon writes
    -- as null: the name is granted all the same.
    local list, _ = Json.to_array(values)
    caps[name] = list or {}
  end
  local node = node_of(wire.Node)
  return { node = node, user = user_of(wire.UserProfile), tagged = #node.tags > 0, caps = caps, own = own,
    self_key = self_key }
end

--- Go's zero time, which the daemon writes for a time it does not know.
local ZERO_TIME <const> = "0001-01-01T00:00:00Z"

local function peer_of(wire: WirePeer): Peer
  return {
    id = wire.ID,
    host_name = wire.HostName,
    dns_name = undotted(wire.DNSName),
    os = wire.OS,
    user_id = wire.UserID,
    addresses = listed(wire.TailscaleIPs),
    tags = listed(wire.Tags),
    online = wire.Online,
    active = wire.Active,
    exit_node = wire.ExitNode,
    exit_node_option = wire.ExitNodeOption,
    relay = wire.Relay,
    direct = wire.CurAddr,
    last_seen = if wire.LastSeen == ZERO_TIME then nil else nonempty(wire.LastSeen) end,
    key_expiry = nonempty(wire.KeyExpiry),
    last_handshake = if wire.LastHandshake == ZERO_TIME then nil else nonempty(wire.LastHandshake) end,
    rx_bytes = wire.RxBytes, tx_bytes = wire.TxBytes,
  }
end

local function status_of(wire: WireStatus): Status
  local peers: mut {Peer} = {}
  for _, peer in pairs(wire.Peer or {}) do
    peers[#peers + 1] = peer_of(peer)
  end
  table.sort(peers, function(a: Peer, b: Peer): boolean
    if a.dns_name ~= b.dns_name then return a.dns_name < b.dns_name end
    return a.id < b.id
  end)
  local users: mut {integer: User} = {}
  for _, user in pairs(wire.User or {}) do
    users[user.ID] = user_of(user)
  end
  local tailnet = wire.CurrentTailnet
  local self_wire = wire.Self
  local self_peer = if self_wire ~= nil then peer_of(self_wire) else nil end
  return {
    version = wire.Version,
    backend_state = wire.BackendState,
    auth_url = nonempty(wire.AuthURL),
    self = self_peer,
    addresses = listed(wire.TailscaleIPs),
    health = listed(wire.Health),
    tailnet = if tailnet ~= nil then tailnet.Name else "" end,
    magic_dns_suffix = wire.MagicDNSSuffix,
    magic_dns = tailnet ~= nil and tailnet.MagicDNSEnabled,
    cert_domains = listed(wire.CertDomains),
    peers = peers,
    users = users,
  }
end

local function prefs_of(wire: WirePrefs): Prefs
  return {
    control_url = wire.ControlURL,
    accept_routes = wire.RouteAll,
    accept_dns = wire.CorpDNS,
    exit_node_id = wire.ExitNodeID,
    ssh = wire.RunSSH,
    want_running = wire.WantRunning,
    shields_up = wire.ShieldsUp,
    host_name = wire.Hostname,
    advertise_tags = listed(wire.AdvertiseTags),
    advertise_routes = listed(wire.AdvertiseRoutes),
    operator = wire.OperatorUser or "",
  }
end

--- The key and the chain of a `type=pair` reply: the key's PEM block
--- first, then the certificates', as the daemon writes them.
local function pair_of(text: string): (CertPair) | (nil, Failure)
  local key: string? = nil
  local certs: mut {string} = {}
  for block in text:gmatch("%-%-%-%-%-BEGIN [^\n]-%-%-%-%-%-.-%-%-%-%-%-END [^\n]-%-%-%-%-%-") do
    local label = block:match("^%-%-%-%-%-BEGIN ([^\n]-)%-%-%-%-%-")
    if label == "CERTIFICATE" then
      certs[#certs + 1] = block .. "\n"
    elseif label ~= nil and label:find("PRIVATE KEY", 1, true) ~= nil and key == nil then
      key = block .. "\n"
    end
  end
  if key == nil then return nil, Failure.new("tailscale: cert: the reply holds no private key") end
  if #certs == 0 then return nil, Failure.new("tailscale: cert: the reply holds no certificate") end
  return { cert = table.concat(certs), key = key }
end

--- The daemon's states, by the number it sends (`ipn.State`).
local STATES <const>: {integer: State} = {
  [0] = "NoState",
  [1] = "InUseOtherUser",
  [2] = "NeedsLogin",
  [3] = "NeedsMachineAuth",
  [4] = "Stopped",
  [5] = "Starting",
  [6] = "Running",
}

local function notify_of(line: string): (Notify) | (nil, Failure)
  local wire, bad = NOTIFY:decode_into(line)
  if wire == nil then return nil, Failure.new("tailscale: watch-ipn-bus: " .. tostring(bad)) end
  local state = wire.State
  return {
    version = nonempty(wire.Version),
    state = if state ~= nil then STATES[state] else nil end,
    error = nonempty(wire.ErrMessage),
    browse_url = nonempty(wire.BrowseToURL),
    login_finished = wire.LoginFinished ~= nil,
    session = nonempty(wire.SessionID),
    json = line,
  }
end

--- The most bytes of a reply's body: a status of a large tailnet runs
--- to megabytes.
local REPLY_BYTES <const> = 256 * 1024 * 1024

--- A request of the LocalAPI, as [`exchange`] sends it.
local record Ask
  method: string
  path: string
  --- Headers besides those every request has.
  headers?: {string: string}
  --- The body, whole.
  body?: string
  --- The body as it is read, of `size` bytes, in place of `body`.
  file?: Stream.Reader
  size?: integer
  --- How long the next wait may take, nil for no limit: to connect or
  --- write, or with `replying`, to read the reply.
  limit: function(replying: boolean): integer?
  --- The most bytes of the reply's body; nil for no bound.
  most?: integer
end

--- The daemon's reply: its status, its headers, and its body as it arrives over the connection. Waits use
--- [`cosmic.net`], so other tasks in [`Poll.run`] run meanwhile. Reads fail with connection errors or when the reply
--- itself cannot be read.
local class Reply is Stream.Reader
  --- The status; 0 until [`head`] reads it.
  mut status: integer
  --- The headers, by name in lowercase.
  mut headers: {string: string}
  --- Internal: the connection.
  conn: Net.Conn
  --- Internal: [`Ask.limit`].
  limit: function(replying: boolean): integer?
  --- Internal: the reply, read a step at a time.
  steps: Message.StepReader
  --- Internal: the last bytes read.
  mut chunk: string
  --- Internal: where in `chunk` the bytes not yet fed start.
  mut at: integer
  --- Internal: set once the last step took every byte, so the next
  --- needs more from the connection.
  mut hungry: boolean
  --- Internal: bytes of the body decoded and not yet handed out.
  mut rest: string
  --- Internal: set at the reply's end.
  mut ended: boolean
  --- Internal: why the reply cannot be read, for every read after.
  mut refused?: Failure
  --- Internal: set by `close`.
  mut closed: boolean
  --- Not offered: the reply is read in order.
  skip?: function(Reply, integer): (true) | (nil, Failure)

  --- Internal: returns the reply's next step. Feeds from `chunk` while the previous step did not return `more`, even
  --- past the end of `chunk` (where a finished message is `done`); otherwise reads the next bytes from the
  --- connection.
  function step(self): (Message.Step) | (nil, Failure)
    local held = self.refused
    if held ~= nil then return nil, held end
    local step: Message.Step
    if self.hungry then
      self.conn:set_timeout(self.limit(true))
      local got, why = self.conn:read()
      if got == nil then return nil, why end
      if got == false then
        step = self.steps:finish()
      else
        self.chunk, self.at = got, 1
        step = self.steps:feed(got, 1)
      end
    else
      step = self.steps:feed(self.chunk, self.at)
    end
    self.at = step.next
    self.hungry = step.status == "more"
    if step.status == "refused" or step.status == "empty" then
      local why = Failure.new("the daemon's reply: " .. (if step.reason ~= "" then step.reason else step.status end))
      self.refused = why
      return nil, why
    end
    return step
  end

  --- Internal: reads the status and the headers.
  function head(self): (true) | (nil, Failure)
    while true do
      local step, why = self:step()
      if step == nil then return nil, why end
      local response = step.response
      if response ~= nil then
        -- The daemon sends no interim reply; one would not be its response.
        if response.status < 200 then return nil, Failure.new("the daemon's reply is interim") end
        self.status, self.headers = response.status, response.headers
        return true
      end
    end
  end

  --- Returns the next bytes of the body, at most `max_bytes` (what the daemon sent, by default). Returns `false` at
  --- the end of the body, or nil and a [`Failure`] on error, including when the connection ends before the body does.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.closed then return nil, Failure.new("the reply is closed") end
    if max_bytes ~= nil and max_bytes < 1 then
      error("tailscale: read's max_bytes must be positive", 2)
    end
    while self.rest == "" do
      if self.ended then return false end
      local step, why = self:step()
      if step == nil then return nil, why end
      if step.status == "data" then
        self.rest = step.piece or ""
      elseif step.status == "done" then
        self.ended = true
      end
    end
    local out = self.rest
    if max_bytes ~= nil and #out > max_bytes then
      self.rest = out:sub(max_bytes + 1)
      return out:sub(1, max_bytes)
    end
    self.rest = ""
    return out
  end

  --- Ends the reply, and the connection. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    return self.conn:close()
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- Sends `ask` to `endpoint` and returns the reply once its head is read, regardless of status, or nil and a failure.
--- Speaks HTTP/1.1 over its own connection (held by the reply) instead of [`cosmic.http`], because [`cosmic.http`]
--- cannot check who is listening before sending the token.
local function exchange(endpoint: Endpoint, ask: Ask): (Reply) | (nil, Failure)
  local headers: mut {string: string} = {
    ["Host"] = HOST,
    ["Tailscale-Cap"] = CAPABILITY,
    ["Connection"] = "close",
    ["User-Agent"] = "cosmic",
  }
  local token = endpoint.token
  if token ~= nil then headers["Authorization"] = "Basic " .. Codec.base64(":" .. token) end
  local body = ask.body
  local file, size = ask.file, ask.size or 0
  if file ~= nil then
    headers["Content-Type"] = "application/octet-stream"
    headers["Content-Length"] = tostring(size)
  elseif body ~= nil then
    headers["Content-Type"] = "application/json"
  elseif ask.method ~= "GET" then
    -- A POST with no body says so, as the daemon's own client does.
    body = ""
  end
  for name, value in pairs(ask.headers or {}) do
    headers[name] = value
  end
  local request, bad = Message.format_request({ method = ask.method, target = ask.path, headers = headers, body = body })
  if request == nil then return nil, Failure.new("tailscale: " .. tostring(bad)) end
  local conn, why = dialed(endpoint, ask.limit(false))
  if conn == nil then return nil, why end
  local reply: Reply = { status = 0, headers = {}, conn = conn, limit = ask.limit,
    steps = Message.response_steps({ body_bytes = ask.most }), chunk = "", at = 1, hungry = true, rest = "",
    ended = false, refused = nil, closed = false, skip = nil }
  local function failed(reason: string | Failure): (Reply) | (nil, Failure)
    local _, _ = reply:close()
    if reason is string then return nil, Failure.new("tailscale: " .. reason) end
    return nil, Failure.within(reason, "tailscale")
  end
  conn:set_timeout(ask.limit(false))
  local wrote, refused = conn:write(request)
  if not wrote then return failed(refused) end
  if file ~= nil then
    local sent_bytes = 0
    while true do
      local chunk, trouble = file:read(65536)
      if chunk == nil then return failed(trouble) end
      if chunk == false then
        break
      end
      sent_bytes = sent_bytes + #chunk
      if sent_bytes > size then
        return failed("the file is longer than its size, " .. tostring(size))
      end
      conn:set_timeout(ask.limit(false))
      local put, lost = conn:write(chunk)
      if not put then
        -- The daemon may have cut the write short by refusing the
        -- request: its refusal is the result, not the write's failure.
        if reply:head() and reply.status >= 300 then return reply end
        return failed(lost)
      end
    end
    if sent_bytes ~= size then
      return failed("the file is " .. String.counted(sent_bytes, "byte") .. ", not its size, " .. tostring(size))
    end
  end
  local read, trouble = reply:head()
  if not read then return failed(trouble) end
  return reply
end

--- Returns why the daemon refused `path`, from the text of its reply.
local function refusal(path: string, status: integer, text: string): string
  local said = text:gsub("%s+$", "")
  -- Some endpoints refuse with `{"error": "..."}`, others with text.
  local decoded, _ = Json.decode_object(said)
  local message = if decoded ~= nil then decoded["error"] else nil end
  if message is string then said = message end
  if said == "" then said = "status " .. tostring(status) end
  return "tailscale: " .. (path:match("^[^?]*") or path) .. ": " .. said
end

--- Sends `ask` to `endpoint` and returns the reply with its body unread. Fails if the request fails or the status is
--- not 2xx.
local function opened(endpoint: Endpoint, ask: Ask): (Reply) | (nil, Failure)
  local reply, why = exchange(endpoint, ask)
  if reply == nil then return nil, why end
  if reply.status < 300 then return reply end
  -- Keep the partial reason if the reply is cut short. A daemon that refuses an upload may close the connection.
  local said = ""
  while #said < 4096 do
    local piece, _ = reply:read(4096 - #said)
    if piece == nil or piece == false then
      break
    end
    said = said .. piece
  end
  local _, _ = reply:close()
  return nil, Failure.new(refusal(ask.path, reply.status, said))
end

--- Returns an [`Ask.limit`] that limits each wait to `wait_ns` (0 for no limit).
local function each(wait_ns: integer): function(replying: boolean): integer?
  return function(_: boolean): integer?
    return if wait_ns == 0 then nil else wait_ns end
  end
end

--- Sends `method` to `path` at `endpoint` with `extra` headers and returns the whole reply, within `timeout_ns` (0
--- for no limit) in all.
local function sent(endpoint: Endpoint, timeout_ns: integer, method: string, path: string, body?: string,
                    extra?: {string: string}): (Http.Reply) | (nil, Failure)
  local deadline = Clock.deadline(if timeout_ns == 0 then nil else timeout_ns end)
  local answered, why = exchange(endpoint, { method = method, path = path, headers = extra, body = body,
    most = REPLY_BYTES, limit = function(_: boolean): integer? return Clock.left(deadline) end })
  if answered == nil then return nil, why end
  local reply <close> = answered
  local text, trouble = Stream.read_all(reply)
  if text == nil then return nil, Failure.within(trouble, "tailscale") end
  return { status = reply.status, body = text, headers = reply.headers }
end

--- Returns `path`'s reply body via [`sent`], or the refusal reason when the status is not 2xx.
local function ok(endpoint: Endpoint, timeout_ns: integer, method: string, path: string, body?: string,
                  extra?: {string: string}): Answer
  local got, why = sent(endpoint, timeout_ns, method, path, body, extra)
  if got == nil then return { reason = why, status = 0, headers = {} } end
  if got.status >= 300 then
    return { reason = Failure.new(refusal(path, got.status, got.body)), status = got.status, headers = got.headers }
  end
  return { body = got.body, reason = NO_FAILURE, status = got.status, headers = got.headers }
end

--- Why a status that names no node of the daemon's own is refused.
local NAMELESS <const> = "tailscale: status: the daemon names no node of its own"

--- Returns the daemon's own node at `endpoint` and its version.
local function me_of(endpoint: Endpoint, timeout_ns: integer): (WireMe) | (nil, Failure)
  local mine = ok(endpoint, timeout_ns, "GET", "/localapi/v0/status?peers=false")
  local text = mine.body
  if text == nil then return nil, mine.reason end
  local status, unread = ME:decode_into(text)
  if status == nil then return nil, Failure.new("tailscale: status: " .. tostring(unread)) end
  return status
end

--- The ports Funnel opens to the internet.
local FUNNEL_PORTS <const>: {integer: boolean} = { [443] = true, [8443] = true, [10000] = true }

--- How many times [`Client.serve`] reads the configuration again after
--- another writer changed it between its read and its write.
local SERVE_TRIES <const> = 8

--- Raises, at the caller of [`Client.serve`], on a `spec` it cannot file.
local function check_spec(spec: ServeSpec)
  local port = spec.port or 443
  if math.type(port) ~= "integer" or port < 1 or port > 65535 then
    error("tailscale: serve: port must be 1 to 65535", 3)
  end
  if spec.funnel == true and FUNNEL_PORTS[port] ~= true then
    error("tailscale: serve: Funnel opens ports 443, 8443 and 10000 only, not " .. tostring(port), 3)
  end
  local proxy = tostring(spec.proxy)
  if proxy:match("^https?://.") == nil and proxy:match("^https%+insecure://.") == nil and
      proxy:match("^unix:/.") == nil then
    error("tailscale: serve: proxy must be an http://, https:// or https+insecure:// URL, or unix:/path", 3)
  end
end

--- Returns the daemon JSON configuration that [`Client.serve`] files for `spec` at `domain` and `port`.
local function foreground_of(spec: ServeSpec, domain: string, port: integer): {string: Json.Value}
  local host = domain .. ":" .. tostring(port)
  local config: mut {string: Json.Value} = {
    TCP = { [tostring(port)] = { HTTPS = true } },
    Web = { [host] = { Handlers = { ["/"] = { Proxy = spec.proxy } } } },
  }
  if spec.funnel == true then config["AllowFunnel"] = { [host] = true } end
  return config
end

--- Returns the port numbers that `config` (the daemon's JSON or one of its foreground entries) serves.
local function ports_of(config: {string: Json.Value}): {integer: boolean}
  local ports: mut {integer: boolean} = {}
  local tcp, _ = Json.to_object(config["TCP"])
  for key, _ in pairs(tcp or {}) do
    local port = math.tointeger(tonumber(key))
    if port ~= nil then ports[port] = true end
  end
  return ports
end

--- The body of a file the daemon sends, read as it arrives over the
--- connection [`Client.open_file`] holds. A class, so a `<close>` local
--- holds one.
local class FileReader is Stream.Reader
  --- The file's size, in bytes, as the daemon names it.
  size: integer
  --- Internal: the daemon's reply.
  reply: Stream.Reader
  --- Not offered: a file is read in order.
  skip?: function(FileReader, integer): (true) | (nil, Failure)

  --- Returns the next bytes of the file, at most `max_bytes` (64 KiB by default), `false` at the end, or nil and a
  --- [`Failure`]. Fails if the connection ends before `size` bytes.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes < 1 then
      error("tailscale: read's max_bytes must be positive", 2)
    end
    local got, why = self.reply:read(max_bytes or 65536)
    if got == nil then return nil, Failure.within(why, "tailscale") end
    return got
  end

  --- Ends the transfer, and the connection. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    return self.reply:close()
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- The events from [`Client.watch`], read one JSON line at a time. A class, so a `<close>` local holds one.
local class Events
  --- Internal: the reply's body. No caller reads it.
  body: Stream.Reader
  --- Internal: its lines.
  lines: Stream.Lines
  --- Internal: set by `close`.
  mut closed: boolean

  --- Returns the next event, `false` when the daemon ends the stream, or nil and a Failure. Waits until an event
  --- arrives, as [`cosmic.net`] waits.
  function next(self): (Notify | false) | (nil, Failure)
    if self.closed then return nil, Failure.new("tailscale: the events are closed") end
    while true do
      local line, why = self.lines:next()
      if line == nil then return nil, Failure.within(why, "tailscale") end
      if line == false then return false end
      if line:find("%S") ~= nil then
        local notify, bad = notify_of(line)
        if notify == nil then return nil, bad end
        return notify
      end
    end
  end

  --- Ends the stream. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    self.closed = true
    return self.body:close()
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- Returns the events at `endpoint` selected by `mask`, as [`Client.watch`] returns them. Connecting and sending the
--- request must finish within `timeout_ns`. Reading the reply and each event has no time limit.
local function bus(endpoint: Endpoint, timeout_ns: integer, mask: integer): (Events) | (nil, Failure)
  local sending = each(timeout_ns)
  local reply, why = opened(endpoint, { method = "GET", path = "/localapi/v0/watch-ipn-bus?mask=" .. tostring(mask),
    limit = function(replying: boolean): integer?
      return if replying then nil else sending(false) end
    end })
  if reply == nil then return nil, why end
  local events: Events = { body = reply, lines = Stream.lines(reply, 64 * 1024 * 1024), closed = false }
  return events
end

--- The event mask for the stream [`Client.serve`] files under: initial state (which names the stream) without private
--- keys.
local SERVE_MASK <const> = 2 | 16

--- An active Serve configuration from [`Client.serve`], kept alive while this handle holds its stream open. A class,
--- so a `<close>` local holds one.
local class Serving
  --- The stream's name, under which the configuration is filed.
  session: string
  --- The name the site takes requests at.
  domain: string
  --- The site's URL.
  url: string
  --- Internal: the stream the daemon ties the configuration to.
  events: Events

  --- Takes the configuration down: the daemon drops it once the
  --- stream ends. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    return self.events:close()
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- The client of one daemon, as [`Tailscale.connect`] returns it.
local class Client is Types.Source
  --- Internal: where the daemon is. No caller reads it.
  endpoint: Endpoint
  --- Internal: how long a call may take.
  timeout_ns: integer

  --- Sends `method` to `path` on the LocalAPI (`/localapi/v0/status`), with `body` if given, and returns the whole
  --- reply regardless of status.
  ---
  ---     local got = assert(ts:request("GET", "/localapi/v0/derpmap"))
  function request(self, method: string, path: string, body?: string): (Http.Reply) | (nil, Failure)
    if path:sub(1, 1) ~= "/" then error("tailscale: path must start with /", 2) end
    local got, why = sent(self.endpoint, self.timeout_ns, method, path, body)
    if got == nil then return nil, why end
    return got
  end

  --- Sends a GET request to `path` using [`Client.request`].
  function get(self, path: string): (Http.Reply) | (nil, Failure)
    return self:request("GET", path)
  end

  --- Returns who is at `address`: a tailnet IP address, alone or with a port (`100.101.102.103:443`,
  --- `[fd7a:115c:a1e0::1]:443`), as a server sees a connection's far end. The result's `caps` are the grants that
  --- apply to the peer on this node, so a server reads its own permissions there:
  ---
  ---     local who, why = ts:whois(peer)
  ---     if who == nil then error(tostring(why)) end
  ---     if who == false or who.caps["example.com/cap/admin"] == nil then return forbidden() end
  ---
  --- Returns false if the daemon knows no node at the address, such as an address off the tailnet. Returns nil and a
  --- Failure if the daemon cannot be reached or its response cannot be read. A result whose `own` is true identifies
  --- this node itself: a process on this machine connected, and the owner in `user` is not who asked.
  ---
  --- With `service` (`svc:hub`), `caps` are the grants for the peer at that Tailscale Service on this node, not at
  --- the node itself. A grant whose `dst` is the Service appears only there. A daemon older than 1.100 ignores
  --- `service` and returns the node's grants, so the call fails on older daemons. Raises if `service` is not `svc:`
  --- and a DNS label.
  function whois(self, address: string, service?: string): (WhoIs | false) | (nil, Failure)
    local target = "/localapi/v0/whois?addr=" .. Url.escape(address)
    if service ~= nil then
      if not Types.service_name_ok(service) then
        error("tailscale: whois: service must be svc: and a DNS label (svc:hub)", 2)
      end
      target = target .. "&svc_name=" .. Url.escape(service)
    end
    local answer = ok(self.endpoint, self.timeout_ns, "GET", target)
    local text = answer.body
    if text == nil then
      if answer.status == 404 then return false end
      return nil, answer.reason
    end
    -- Null kept as itself, so that a capability granted with no value
    -- stays a key of CapMap.
    local wire, bad = WHOIS:decode_into(text, { null_value = Json.null })
    if wire == nil then return nil, Failure.new("tailscale: whois: " .. tostring(bad)) end
    -- The daemon reports its own node for its own address; only its
    -- status tells that node from a peer's.
    local status, unread = me_of(self.endpoint, self.timeout_ns)
    if status == nil then return nil, unread end
    if service ~= nil and not scopes_services(status.Version) then
      return nil, Failure.new("tailscale: whois: the daemon (" .. (status.Version or "an unknown version") ..
          ") cannot scope capabilities to a Service: it needs 1.100 or later")
    end
    -- A node that cannot be told from this one is taken for it.
    local me = status.Self
    if me == nil or me.ID == "" or wire.Node.StableID == "" then
      return nil, Failure.new(NAMELESS)
    end
    local host = address:match("^%[(.*)%]") or address:match("^([^:]*):%d+$") or address
    local own = me.ID == wire.Node.StableID
    for _, mine_ip in ipairs(me.TailscaleIPs or {}) do
      if mine_ip == host then own = true end
    end
    return whois_of(wire, own, me.PublicKey)
  end

  --- Returns the public key this node holds on its tailnet (`nodekey:...`). The key changes if the daemon joins
  --- another tailnet or rejoins this one, which invalidates earlier [`Client.whois`] results. A node's `stable_id`
  --- does not detect that, because two self-hosted control servers can both number nodes from 1. Returns nil and a
  --- Failure if the daemon cannot be reached or has no node of its own (logged out).
  ---
  ---     local before = assert(ts:self_key())
  function self_key(self): (string) | (nil, Failure)
    local status, why = me_of(self.endpoint, self.timeout_ns)
    if status == nil then return nil, why end
    local me = status.Self
    local held = if me ~= nil and me.ID ~= "" then me.PublicKey else nil end
    if held == nil or held == "" then return nil, Failure.new(NAMELESS) end
    return held
  end

  --- Returns the node's status and its peers' status (`tailscale status`).
  function status(self): (Status) | (nil, Failure)
    local answer = ok(self.endpoint, self.timeout_ns, "GET", "/localapi/v0/status")
    local text = answer.body
    if text == nil then return nil, answer.reason end
    local wire, bad = STATUS:decode_into(text)
    if wire == nil then return nil, Failure.new("tailscale: status: " .. tostring(bad)) end
    return status_of(wire)
  end

  --- Returns the node's preferences (`tailscale debug prefs`).
  function prefs(self): (Prefs) | (nil, Failure)
    local answer = ok(self.endpoint, self.timeout_ns, "GET", "/localapi/v0/prefs")
    local text = answer.body
    if text == nil then return nil, answer.reason end
    local wire, bad = PREFS:decode_into(text)
    if wire == nil then return nil, Failure.new("tailscale: prefs: " .. tostring(bad)) end
    return prefs_of(wire)
  end

  --- Returns a certificate and key for `domain` (one of [`Status.cert_domains`]) from Let's Encrypt through the
  --- daemon. The daemon caches the pair and renews it a third of its lifetime before expiry, so a second call returns
  --- the cached pair. The first call for a name may take a minute while the CA checks it. Requires HTTPS enabled on
  --- the tailnet and a caller permitted by the daemon to fetch certificates.
  ---
  ---     local pair = assert(ts:cert(assert(status.cert_domains[1])))
  function cert(self, domain: string, opts?: CertOptions): (CertPair) | (nil, Failure)
    if domain == "" or domain:find("[/?#%%%s]") ~= nil then
      return nil, Failure.new("tailscale: cert: no such domain " .. string.format("%q", domain))
    end
    local o: CertOptions = opts or {}
    local query = "?type=pair"
    local validity = o.min_validity_ns
    if validity ~= nil then
      if math.type(validity) ~= "integer" or validity < 0 then
        error("tailscale: min_validity_ns must be an integer of at least 0", 2)
      end
      -- Go's duration, in whole seconds rounded up.
      query = query .. "&min_validity=" .. tostring((validity + 999999999) // 1000000000) .. "s"
    end
    local answer = ok(self.endpoint, o.timeout_ns or CERT_TIMEOUT_NS, "GET", "/localapi/v0/cert/" .. domain .. query)
    local text = answer.body
    if text == nil then return nil, answer.reason end
    local pair, why = pair_of(text)
    if pair == nil then return nil, why end
    return pair
  end

  --- Returns a certificate loader for `domain` (one of [`Status.cert_domains`]), kept current for a server's `tls`
  --- ([`cosmic.tls`]). Each load calls [`cert`] and asks for a leaf valid long enough for renewal, so the daemon
  --- renews early when needed. Without `domain`, each load uses the first name in [`Status.cert_domains`]. Nothing
  --- contacts the daemon until a server starts or [`Tls.Certs.load`] is called.
  ---
  ---     assert(Server.serve{ listeners = { Net.tcp(address, 443) }, tls = ts:certs(), handle = handle })
  function certs(self, domain?: string, opts?: Tls.CertsOptions): Tls.Certs
    return Tls.certs(function(min_validity_ns?: integer): ({Tls.Pair}) | (nil, Failure)
      local name = domain
      if name == nil then
        local status, why = self:status()
        if status == nil then return nil, why end
        name = status.cert_domains[1]
        if name == nil then
          return nil, Failure.new("tailscale: the node has no name to get a certificate for: is HTTPS enabled for the tailnet?")
        end
      end
      local pair, why = self:cert(name, { min_validity_ns = min_validity_ns })
      if pair == nil then return nil, why end
      return { { cert = pair.cert, key = pair.key } }
    end, opts)
  end

  --- Pings the node at `address` over the tailnet using `kind` ("disco" by default) and returns the timing. Fails
  --- with the daemon's reason if the peer does not reply.
  function ping(self, address: string, kind?: PingKind): (Ping) | (nil, Failure)
    local query = Url.encode_query({
      { name = "ip", value = address },
      { name = "type", value = kind or "disco" },
    })
    local answer = ok(self.endpoint, self.timeout_ns, "POST", "/localapi/v0/ping?" .. query)
    local text = answer.body
    if text == nil then return nil, answer.reason end
    local wire, bad = PING:decode_into(text)
    if wire == nil then return nil, Failure.new("tailscale: ping: " .. tostring(bad)) end
    local err = wire.Err
    if err ~= nil and err ~= "" then
      return nil, Failure.new("tailscale: ping " .. address .. ": " .. err)
    end
    local seconds = wire.LatencySeconds or 0
    if not (seconds >= 0 and seconds < 1e9) then
      return nil, Failure.new("tailscale: ping " .. address .. ": a latency of " .. tostring(seconds) .. " seconds")
    end
    return {
      latency_ns = math.floor(seconds * 1e9 + 0.5),
      endpoint = nonempty(wire.Endpoint),
      derp_region = nonempty(wire.DERPRegionCode),
      peer_relay = nonempty(wire.PeerRelay),
    }
  end

  --- Returns the peers that Taildrop can send a file to ([`Client.send_file`]), sorted by node name. Returns an empty
  --- list if the daemon is not allowed to send files from this node.
  function file_targets(self): ({FileTarget}) | (nil, Failure)
    local answer = ok(self.endpoint, self.timeout_ns, "GET", "/localapi/v0/file-targets")
    local text = answer.body
    if text == nil then return nil, answer.reason end
    -- Go writes a list of none as null.
    if text:match("^%s*null%s*$") ~= nil then return {} end
    local wire, bad = Shape.decode_into(text, Shape.list(FILE_TARGET.spec))
    if wire == nil then return nil, Failure.new("tailscale: file-targets: " .. tostring(bad)) end
    local targets: mut {FileTarget} = {}
    for _, target in ipairs(wire) do
      targets[#targets + 1] = { node = node_of(target.Node), peerapi_url = target.PeerAPIURL or "" }
    end
    table.sort(targets, function(a: FileTarget, b: FileTarget): boolean
      if a.node.name ~= b.node.name then return a.node.name < b.node.name end
      return a.node.stable_id < b.node.stable_id
    end)
    return targets
  end

  --- Sends `size` bytes of `body` as the file `name` to the node with stable ID `to` ([`FileTarget.node`]) using
  --- Taildrop. The peer keeps the file until its user takes it. Bytes stream from `body` so the file need not fit in
  --- memory, and `body` must provide `size` bytes exactly. Returns true once the peer receives all bytes.
  ---
  ---     local size = assert(Fs.stat("report.pdf")).size
  ---     local file = assert(Stream.open("report.pdf"))
  ---     local _ <close> = Defer.new(function() local _, _ = file:close() end)
  ---     assert(ts:send_file(target.node.stable_id, "report.pdf", file, size))
  function send_file(self, to: string, name: string, body: Stream.Reader, size: integer,
                     opts?: FileOptions): (true) | (nil, Failure)
    if to == "" or to:find("[^%w]") ~= nil then
      return nil, Failure.new("tailscale: no such target " .. string.format("%q", to))
    end
    if not file_name_ok(name) then
      return nil, Failure.new("tailscale: no file may be named " .. string.format("%q", name))
    end
    if math.type(size) ~= "integer" or size < 0 then
      error("tailscale: size must be an integer of at least 0", 2)
    end
    local o: FileOptions = opts or {}
    local reply, why = opened(self.endpoint, { method = "PUT",
      path = "/localapi/v0/file-put/" .. to .. "/" .. Url.escape(name), file = body, size = size,
      limit = each(o.timeout_ns or self.timeout_ns) })
    if reply == nil then return nil, why end
    local _, _ = reply:close()
    return true
  end

  --- Returns the complete files waiting to be taken on this node, sorted by name. With `opts.wait_ns`, waits up to
  --- that long for a file to arrive if none are waiting.
  function waiting_files(self, opts?: WaitingOptions): ({WaitingFile}) | (nil, Failure)
    local o: WaitingOptions = opts or {}
    local wait = o.wait_ns or 0
    if math.type(wait) ~= "integer" or wait < 0 then
      error("tailscale: wait_ns must be an integer of at least 0", 2)
    end
    local seconds = (wait + 999999999) // 1000000000
    local path = "/localapi/v0/files/" .. (if seconds > 0 then "?waitsec=" .. tostring(seconds) else "" end)
    local answer = ok(self.endpoint, if self.timeout_ns == 0 then 0 else self.timeout_ns + seconds * 1000000000 end, "GET", path)
    local text = answer.body
    if text == nil then return nil, answer.reason end
    if text:match("^%s*null%s*$") ~= nil then return {} end
    local wire, bad = Shape.decode_into(text, Shape.list(WAITING_FILE.spec))
    if wire == nil then return nil, Failure.new("tailscale: files: " .. tostring(bad)) end
    local files: mut {WaitingFile} = {}
    for _, file in ipairs(wire) do
      if not file_name_ok(file.Name) then
        return nil, Failure.new("tailscale: files: invalid file name from daemon: " .. string.format("%q", file.Name))
      end
      files[#files + 1] = { name = file.Name, size = file.Size }
    end
    table.sort(files, function(a: WaitingFile, b: WaitingFile): boolean return a.name < b.name end)
    return files
  end

  --- Opens the waiting file `name` and returns a reader that streams its bytes as they arrive. The reader holds a
  --- connection to the daemon until closed. The file remains on the daemon until removed with [`Client.delete_file`].
  ---
  ---     local file <close> = assert(ts:open_file("report.pdf"))
  ---     local out = assert(Stream.create("report.pdf"))
  ---     assert(Stream.copy(file, out))
  ---     assert(out:close())
  function open_file(self, name: string, opts?: FileOptions): (FileReader) | (nil, Failure)
    if not file_name_ok(name) then
      return nil, Failure.new("tailscale: no file may be named " .. string.format("%q", name))
    end
    local o: FileOptions = opts or {}
    local reply, why = opened(self.endpoint, { method = "GET", path = "/localapi/v0/files/" .. Url.escape(name),
      limit = each(o.timeout_ns or self.timeout_ns) })
    if reply == nil then return nil, why end
    local headers = reply.headers
    local length = headers["content-length"]
    if headers["transfer-encoding"] ~= nil or length == nil then
      local _, _ = reply:close()
      return nil, Failure.new("tailscale: files: the daemon sent no length for " .. name)
    end
    local size = Fields.length(length)
    if size == nil then
      local _, _ = reply:close()
      return nil, Failure.new("tailscale: files: invalid length from daemon for " .. name .. ": " .. length)
    end
    local reader: FileReader = { size = size, reply = reply, skip = nil }
    return reader
  end

  --- Removes the waiting file `name`, once it is taken.
  function delete_file(self, name: string): (true) | (nil, Failure)
    if not file_name_ok(name) then
      return nil, Failure.new("tailscale: no file may be named " .. string.format("%q", name))
    end
    local answer = ok(self.endpoint, self.timeout_ns, "DELETE", "/localapi/v0/files/" .. Url.escape(name))
    if answer.body == nil then return nil, answer.reason end
    return true
  end

  --- Streams the daemon's events (the IPN bus) as they happen, starting with any initial events requested in `opts`.
  --- An open stream holds a connection to the daemon and ends if the daemon restarts.
  ---
  ---     local events <close> = assert(ts:watch())
  ---     while true do
  ---       local event, why = events:next()
  ---       assert(event ~= nil, why)
  ---       if event == false or event.state == "Running" then break end
  ---     end
  function watch(self, opts?: WatchOptions): (Events) | (nil, Failure)
    local o: WatchOptions = opts or {}
    local mask = 0
    if o.engine == true then mask = mask | 1 end
    if o.initial_state ~= false then mask = mask | 2 end
    if o.initial_status == true then mask = mask | (1 << 14) end
    local events, why = bus(self.endpoint, self.timeout_ns, mask)
    if events == nil then return nil, why end
    return events
  end

  --- Publishes `spec` through the daemon's Serve, and Funnel if requested. The daemon terminates TLS with the node's
  --- `ts.net` certificate and forwards each request. The configuration belongs to this program and is filed in the
  --- foreground (like `tailscale serve` without `--bg`) under a [`Client.watch`] stream held by the result. The
  --- daemon drops the configuration when that stream ends, either through [`Serving.close`] or when the program exits
  --- for any reason. This call never changes what the node serves for others, and fails if another configuration
  --- already uses its port. A daemon restart also drops the configuration without notifying the program. Raises on an
  --- invalid `spec` before contacting the daemon.
  ---
  ---     local served <close> = assert(ts:serve({ proxy = "http://127.0.0.1:8080", funnel = true }))
  ---     print(served.url) -- https://box.tail1234.ts.net/
  function serve(self, spec: ServeSpec): (Serving) | (nil, Failure)
    -- The spec is checked before the daemon is asked.
    check_spec(spec)
    local port = spec.port or 443
    local domain = spec.domain
    if domain == nil then
      local status, why = self:status()
      if status == nil then return nil, why end
      local own = status.self
      domain = status.cert_domains[1] or (if own ~= nil then undotted(own.dns_name) else nil end)
      if domain == nil or domain == "" then
        return nil, Failure.new("tailscale: serve: the node has no name yet: is it logged in?")
      end
    end
    local config = foreground_of(spec, domain, port)
    local events, why = bus(self.endpoint, self.timeout_ns, SERVE_MASK)
    if events == nil then return nil, why end
    local function failed(reason: string | Failure): (Serving) | (nil, Failure)
      local _, _ = events:close()
      if reason is string then return nil, Failure.new(reason) end
      return nil, reason
    end
    local first, bad = events:next()
    if first == nil then return failed(bad) end
    if first == false then return failed("tailscale: serve: the daemon ended the stream") end
    local session = first.session
    if session == nil then
      return failed("tailscale: serve: the daemon sent no session: it predates foreground serving")
    end
    for _ = 1, SERVE_TRIES do
      local got = ok(self.endpoint, self.timeout_ns, "GET", "/localapi/v0/serve-config")
      local held = got.body
      if held == nil then return failed(got.reason) end
      local text = held:gsub("%s+$", "")
      local whole: mut {string: Json.Value} = {}
      if text ~= "null" and text ~= "" then
        local decoded, wrong = Json.decode_object(text)
        if decoded == nil then return failed("tailscale: serve-config: " .. tostring(wrong)) end
        for name, value in pairs(decoded) do
          whole[name] = value
        end
      end
      local foreground: mut {string: Json.Value} = {}
      local others, _ = Json.to_object(whole["Foreground"])
      local served: mut {{string: Json.Value}} = { whole }
      for name, other in pairs(others or {}) do
        local entry, _ = Json.to_object(other)
        if entry ~= nil then
          foreground[name] = entry
          served[#served + 1] = entry
        end
      end
      for _, taken in ipairs(served) do
        if ports_of(taken)[port] == true then
          return failed("tailscale: serve: port " .. tostring(port) .. " is already served")
        end
      end
      foreground[session] = config
      whole["Foreground"] = foreground
      local body, unencodable = Json.encode(whole)
      if body == nil then return failed("tailscale: serve-config: " .. tostring(unencodable)) end
      local etag = got.headers["etag"]
      if etag == nil then
        return failed("tailscale: serve-config: the daemon's reply holds no ETag")
      end
      local put = ok(self.endpoint, self.timeout_ns, "POST", "/localapi/v0/serve-config", body, { ["If-Match"] = etag })
      if put.body ~= nil then
        local url = "https://" .. domain .. (if port == 443 then "" else ":" .. tostring(port) end) .. "/"
        local serving: Serving = { session = session, domain = domain, url = url, events = events }
        return serving
      end
      -- 412: another writer changed it since the read.
      if put.status ~= 412 then return failed(put.reason) end
    end
    return failed("tailscale: serve-config: others changed it between each read and write")
  end
end

local record Tailscale
  --- A client of one daemon, as [`Tailscale.connect`] returns it.
  type Client = Client
  --- Where a [`Client`] reaches its daemon.
  type Endpoint = Endpoint
  type User = User
  type Node = Node
  type WhoIs = WhoIs
  type Peer = Peer
  type Status = Status
  --- What can be asked for a status, as a [`Client`] can.
  type Source = Types.Source
  type Prefs = Prefs
  type CertPair = CertPair
  type PingKind = PingKind
  type Ping = Ping
  type CertOptions = CertOptions
  type State = State
  type Notify = Notify
  type WatchOptions = WatchOptions
  type Events = Events
  type ServeSpec = ServeSpec
  type Serving = Serving
  type FileTarget = FileTarget
  type WaitingFile = WaitingFile
  type WaitingOptions = WaitingOptions
  type FileOptions = FileOptions
  type FileReader = FileReader

  --- How [`Tailscale.connect`] reaches the daemon. With none of these,
  --- it looks where the platform's daemon listens.
  record Daemon
    --- The daemon's socket file, as `tailscaled --socket` names it.
    socket?: string
    --- A port of 127.0.0.1 the daemon listens at, as macOS's app does.
    port?: integer
    --- The token that port asks for, the same-user proof.
    token?: string
    --- If true, each call refuses a daemon whose listener belongs to neither root nor this user, before sending
    --- anything. Without `socket` or `port`, [`Tailscale.connect`] checks what it finds whenever another local user
    --- could listen first. An App Store app's proof port must belong to this user, and the standalone app's must
    --- belong to root. A socket under /tmp must belong to root or this user.
    owned?: boolean
    --- How long a call may take, in nanoseconds. The default is 10 seconds. [`Client.watch`] uses it to connect and
    --- send, with no limit after.
    timeout_ns?: integer
  end
end

--- Returns whether `name` is valid for a file sent with Taildrop: one path element, not `.` or `..`, with no control
--- byte or backslash, and not ending in `.partial` or `.deleted`. [`Client.send_file`] refuses any other name, and
--- [`Client.waiting_files`] refuses any other name the daemon lists.
function Tailscale.file_name_ok(name: string): boolean
  return file_name_ok(name)
end

--- Returns `who` as one line of JSON in the daemon's format, which [`Tailscale.whois_decode`] reads back. A process
--- with tailnet access uses this to tell another process, such as a sandboxed child, who a peer is
--- ([`cosmic.net.passage`]). `own` is omitted because a whois of this node itself is not a peer, so do not send one.
--- `self_key` is also omitted because the reader does not query a daemon.
function Tailscale.whois_encode(who: WhoIs): string
  local node, user = who.node, who.user
  local caps: mut {string: Json.Value} = {}
  for name, values in pairs(who.caps) do
    caps[name] = Json.array(values)
  end
  local addresses: mut {Json.Value} = {}
  for _, address in ipairs(node.addresses) do
    addresses[#addresses + 1] = address
  end
  local tags: mut {Json.Value} = {}
  for _, tag in ipairs(node.tags) do
    tags[#tags + 1] = tag
  end
  return assert(Json.encode({
    Node = {
      ID = node.id, StableID = node.stable_id, Name = node.name, User = node.user_id, Addresses = Json.array(addresses),
      Tags = Json.array(tags), Hostinfo = { Hostname = node.host_name, OS = node.os },
    },
    UserProfile = {
      ID = user.id, LoginName = user.login_name, DisplayName = user.display_name, ProfilePicURL = user.picture_url or "",
    },
    CapMap = caps,
  }))
end

--- Returns the whois decoded from `text`, in the format [`Tailscale.whois_encode`] writes and the daemon returns,
--- with `own` set to false. Returns nil and a failure if `text` is invalid.
function Tailscale.whois_decode(text: string): (WhoIs) | (nil, Failure)
  local wire, bad = WHOIS:decode_into(text, { null_value = Json.null })
  if wire == nil then return nil, Failure.new("tailscale: whois: " .. tostring(bad)) end
  return whois_of(wire, false)
end

--- A proof's endpoint, and whether the app's user holds its port.
local record Proof
  endpoint: Endpoint
  held: boolean
end

--- Returns a proof for `port` on 127.0.0.1 if something is listening there, recording whether `owner` (the app's
--- user) holds the port. A proof file outlives the app that wrote it until the app starts again, so another local
--- user may bind the port meanwhile. Each call checks the listener again ([`dialed`]) because it may change between
--- calls.
local function listening(port: integer, token: string, owner: integer, app: boolean): Proof?
  if port < 1 or port > 65535 then return nil end
  local via = Net.tcp("127.0.0.1", port)
  local endpoint: Endpoint = { via = via, token = token, owners = { owner }, app = app }
  local probe, _ = Net.connect(via, { timeout_ns = 1000000000 })
  if probe == nil then return nil end
  local _, _ = probe:close()
  local conn, _ = dialed(endpoint, 1000000000)
  if conn ~= nil then local _, _ = conn:close() end
  return { endpoint = endpoint, held = conn ~= nil }
end

--- Returns the same-user proof for macOS's standalone app. Its system extension writes two files under
--- /Library/Tailscale: `ipnport`, a symlink whose target is the port, and `sameuserproof-<port>`, which holds the
--- token.
local function macsys_proof(): Proof?
  local port_text, _ = Fs.readlink("/Library/Tailscale/ipnport")
  local port = math.tointeger(tonumber(port_text or ""))
  if port == nil then return nil end
  local token, _ = Fs.read("/Library/Tailscale/sameuserproof-" .. tostring(port))
  if token == nil then return nil end
  token = token:gsub("%s+$", "")
  if token == "" then return nil end
  -- The standalone app's system extension runs as root.
  return listening(port, token, 0, true)
end

--- Returns the same-user proof for macOS's App Store app from a file named `sameuserproof-<port>-<token>` in the
--- app's group container, which only the user who runs the app can list. The first proof whose port is listening
--- wins.
local function app_store_proof(): Proof?
  local home = Env.get("HOME")
  if home == nil or home == "" then return nil end
  local containers = home .. "/Library/Group Containers"
  local names, _ = Fs.list(containers)
  if names == nil then return nil end
  local sorted: mut {string} = {}
  for _, name in ipairs(names) do
    sorted[#sorted + 1] = name
  end
  table.sort(sorted)
  -- A proof whose port another user holds, returned if no proof's port is held by this user.
  local refused: Proof? = nil
  for _, name in ipairs(sorted) do
    if name:sub(-#"io.tailscale.ipn.macos") == "io.tailscale.ipn.macos" then
      local files, _ = Fs.list(containers .. "/" .. name)
      for _, file in ipairs(files or {}) do
        local port_text, token = file:match("^sameuserproof%-(%d+)%-(%w+)$")
        local port = math.tointeger(tonumber(port_text or ""))
        -- The App Store app's network extension runs as its user.
        -- TODO: macOS 27 names no owner, so this refuses the App Store app there. It needs its own check, as the
        -- standalone app has, tried on a Mac that runs the App Store app.
        local found = if port ~= nil and token ~= nil then listening(port, token, sys.geteuid(), false) else nil end
        if found ~= nil and found.held then return found end
        refused = refused or found
      end
    end
  end
  return refused
end

--- Returns whether `path` is not a link and is owned by root or this process's user.
local function owned(path: string): boolean
  local st, _ = sys.lstat(path)
  if st == nil or st.kind == "link" then return false end
  return st.uid == 0 or st.uid == sys.geteuid()
end

--- Returns whether `path` is a directory, not a link, that only root or this process's user can write to. This
--- ensures a socket file under /tmp (QNAP's) belongs to the daemon and was not planted by another user.
local function owned_dir(path: string): boolean
  local st, _ = sys.lstat(path)
  if st == nil or st.kind ~= "dir" or not owned(path) then return false end
  return (st.mode & 0x12) == 0
end

--- Returns the default tailscaled socket path under `root` ("" for /), matching `paths.DefaultTailscaledSocket`. On
--- Synology (DSM 7, then DSM 6), QNAP, or gokrazy, it returns that system's socket path. Otherwise it returns the
--- first usual platform socket that exists, or the first candidate if none exists (so a later call fails and names
--- it).
local function default_socket(darwin: boolean, root: string): string
  local function there(path: string): boolean
    local status, _ = Fs.status(root .. path)
    return status ~= nil and status.exists
  end
  local function dir_there(path: string): boolean
    local status, _ = Fs.status(root .. path)
    return status ~= nil and status.is_dir
  end
  local candidates: mut {string} = {}
  if darwin then
    candidates[1] = "/var/run/tailscaled.socket"
  else
    if dir_there("/usr/syno") then
      candidates[#candidates + 1] = "/var/packages/Tailscale/var/tailscaled.sock"
      candidates[#candidates + 1] = "/var/packages/Tailscale/etc/tailscaled.sock"
    elseif there("/etc/config/uLinux.conf") then
      local qnap = "/tmp/tailscale"
      if owned_dir(root .. qnap) and owned(root .. qnap .. "/tailscaled.sock") then
        candidates[#candidates + 1] = qnap .. "/tailscaled.sock"
      end
    elseif dir_there("/gokrazy") then
      candidates[#candidates + 1] = "/perm/tailscaled/tailscaled.sock"
    end
    candidates[#candidates + 1] = "/var/run/tailscale/tailscaled.sock"
    candidates[#candidates + 1] = "/run/tailscale/tailscaled.sock"
  end
  for _, path in ipairs(candidates) do
    if there(path) then return root .. path end
  end
  return root .. assert(candidates[1])
end

--- Whether this is macOS.
local function on_darwin(): boolean
  local names, _ = sys.uname()
  return names ~= nil and names.sysname == "Darwin"
end

--- Returns the default tailscaled socket path that [`Tailscale.connect`] uses when given no socket and, on macOS,
--- when no app proof is found. On Synology or gokrazy, it returns that system's socket path. On QNAP, it returns
--- `/tmp/tailscale/tailscaled.sock` only if that directory and socket are owned by root or this user, are not links,
--- and cannot be written by anyone else. Otherwise it returns `/var/run/tailscale/tailscaled.sock`, or the path under
--- `/run/tailscale/` if only that exists. On macOS, it returns `/var/run/tailscaled.socket`. `root` searches under
--- another directory (useful in tests); the default is "" for `/`.
function Tailscale.default_socket(root?: string): string
  return default_socket(on_darwin(), root or "")
end

--- The users [`Tailscale.Daemon.owned`] takes: root, or this user.
local function root_or_me(checked: boolean): {integer}?
  if not checked then return nil end
  return { 0, sys.geteuid() }
end

local function unix_endpoint(path: string, checked: boolean): Endpoint
  return { via = Net.unix(path), owners = root_or_me(checked) }
end

--- Returns a client for the machine's tailscaled. With no `opts`, on macOS it uses the app's same-user proof (App
--- Store first, then standalone), or else the open-source daemon's socket. Elsewhere it uses the socket from
--- [`Tailscale.default_socket`].
---
--- An app proof is used only while its port is listening. A proof whose port is held by the app's own user comes
--- first (this user for the App Store app, root for the standalone app). Each call checks the owner again, as it does
--- for a socket under /tmp, and refuses another user's listener before sending anything ([`Tailscale.Daemon.owned`]).
--- Because of this, under sudo the App Store app's proof is refused. macOS 27 does not report who holds a port.
--- There, the standalone app's proof is used while the system extension that wrote it is running, and any other
--- checked port is refused.
---
--- `opts.socket` selects the socket path instead. `opts.port` selects a port on 127.0.0.1, with `opts.token` as its
--- proof. No connection is kept open, so a missing daemon fails the first call. Raises on invalid options: both
--- `socket` and `port`, a `token` without `port`, or a port or timeout out of range.
---
---     local ts = assert(Tailscale.connect({ socket = "/tmp/ts/tailscaled.sock" }))
function Tailscale.connect(opts?: Tailscale.Daemon): (Client) | (nil, Failure)
  local o: Tailscale.Daemon = opts or {}
  if o.socket ~= nil and o.port ~= nil then error("tailscale: give socket or port, not both", 2) end
  if o.token ~= nil and o.port == nil then error("tailscale: token needs port", 2) end
  local port = o.port
  if port ~= nil and (math.type(port) ~= "integer" or port < 1 or port > 65535) then
    error("tailscale: port must be from 1 to 65535", 2)
  end
  local timeout_ns = o.timeout_ns or DEFAULT_TIMEOUT_NS
  if timeout_ns < 1 then error("tailscale: timeout_ns must be at least 1", 2) end
  local endpoint: Endpoint
  local socket = o.socket
  if socket ~= nil then
    if socket == "" then return nil, Failure.new("tailscale: the socket path is empty") end
    endpoint = unix_endpoint(socket, o.owned == true)
  elseif port ~= nil then
    endpoint = { via = Net.tcp("127.0.0.1", port), token = o.token, owners = root_or_me(o.owned == true) }
  else
    local darwin = on_darwin()
    -- Prefer a proof whose port the app's user holds. Otherwise keep a proof held by another user so each call fails
    -- with that reason, or fall back to the socket.
    local store = if darwin then app_store_proof() else nil end
    local macsys = if darwin then macsys_proof() else nil end
    local proof: Proof? = store or macsys
    if store ~= nil and store.held then
      proof = store
    elseif macsys ~= nil and macsys.held then
      proof = macsys
    end
    local path = default_socket(darwin, "")
    -- A socket under /tmp (QNAP's) is in a directory another user may
    -- have made first; the others are root's to place.
    endpoint = if proof ~= nil then proof.endpoint else unix_endpoint(path, path:sub(1, 5) == "/tmp/") end
  end
  local client: Client = { endpoint = endpoint, timeout_ns = timeout_ns }
  return client
end

return Tailscale
