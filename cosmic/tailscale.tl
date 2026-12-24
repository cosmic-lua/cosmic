--- The machine's own Tailscale node, through tailscaled's LocalAPI: who
--- a tailnet address belongs to, the node's status and preferences, a
--- TLS certificate for its `ts.net` name, a ping across the tailnet,
--- files sent and received with Taildrop, the daemon's stream of
--- events, and a site put up through Serve or Funnel for as long as
--- the program runs ([`Client.serve`]).
---
---     local Tailscale = require("cosmic.tailscale")
---     local ts = assert(Tailscale.connect())
---     local who, why = ts:whois("100.101.102.103")
---     if who == nil then error(tostring(why)) end
---     if who ~= false then print(who.user.login_name, who.node.name, who.tagged) end
---     local status = assert(ts:status())
---     print(status.self!.dns_name, #status.peers)
---
--- [`Tailscale.connect`] finds the daemon but keeps no connection open:
--- each call is one HTTP request to it, so a daemon that is down or
--- restarts fails that call, never the client. Every response is checked against the
--- shape this module declares and handed back as a record with
--- snake_case fields, so a reply the daemon changed fails with the path
--- of the field that does not fit rather than as a nil read far away.
--- [`Client.get`] and [`Client.request`] reach any other endpoint, as
--- bytes.
---
--- A call waits for the daemon as [`cosmic.net`] waits: in a task of
--- [`Poll.run`], as a server's handler runs, the other tasks go on
--- meanwhile, so a whois per request stalls no other connection, and
--- a task that waits for the next of [`Client.watch`]'s events stalls
--- none either.
---
--- What a call may do is the daemon's choice, not this module's. On
--- Linux the socket is open to every local user, and a request that
--- changes something, or asks for a certificate, needs root or the
--- daemon's operator (`tailscale set --operator=$USER`); the daemon
--- responds with 403 otherwise, and the call fails with its message.
---
--- On macOS the app's daemon listens at a port of 127.0.0.1 and takes a
--- request only with its same-user proof, a token in a file of the app's
--- that this module reads ([`Tailscale.connect`] says where). The token
--- is the user's whole LocalAPI: whatever the `tailscale` command run as
--- that user may do, such as changing preferences, logging out, sending
--- and taking files, and getting the node's certificate and its key. A
--- program that can read the file, or is handed a [`Client`] or the
--- token, holds that power; one kept from it is granted neither the
--- file nor the port.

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
  --- The users one of whom must own the daemon's end of each
  --- connection, checked before anything is sent; nil for no check. An
  --- app's proof port and a socket under /tmp, which
  --- [`Tailscale.connect`] found itself, are checked: another local user
  --- could listen there first. For the standalone app's port on macOS 27,
  --- which names no owner, `app` answers instead.
  owners?: {integer}
  --- True for the port of macOS's standalone app, whose system extension
  --- answers for it, if it still runs, where the kernel names no owner.
  app?: boolean
end

--- A connection to `endpoint` within `timeout_ns` (nil for no limit),
--- or why not: where the endpoint names its `owners`, one whose far end
--- is another user's is refused before anything is sent to it, the
--- token above all.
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
  --- The capabilities the policy's grants give the peer here, each
  --- name (`example.com/cap/admin`) to the JSON values the grants
  --- attach, one a grant, decoded. A name is present, with an empty
  --- list, when a grant names it with no value.
  caps: {string: {Json.Value}}
  --- Whether `node` is this node itself. Any process on this machine
  --- (a proxy, or a Serve or Funnel forward to a tailnet address)
  --- connects from the node's own address, so `user`, its owner, is
  --- not who asked.
  own: boolean
  --- The public key ([`Client.self_key`]) of the node that was asked, read
  --- after it answered: another than one read earlier where the daemon has
  --- joined another tailnet since, whose peer this may be. Nil for a
  --- whois that no daemon answered.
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

--- Which path [`Client.ping`] sends.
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

--- What [`Client.ping`] returns when the peer replied.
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
  --- How long to wait for a file when none waits yet, in nanoseconds,
  --- rounded up to whole seconds: an empty list once it has passed. Nil
  --- or 0 asks once.
  wait_ns?: integer
end

--- What [`Client.send_file`] and [`Client.open_file`] take.
local record FileOptions
  --- How long each wait for the daemon may take, in nanoseconds: to
  --- take the next bytes, or to send its reply; the client's
  --- `timeout_ns` by default. A transfer takes as long as it takes, so
  --- long as bytes move.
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

--- What [`Client.serve`] puts up: a web server the daemon runs on a port
--- of the node's tailnet name, over HTTPS with the node's `ts.net`
--- certificate, which passes every request on to a local server.
---
--- The site is open to every peer the tailnet's policy lets reach the
--- port, and with `funnel` to anyone on the internet. Each request
--- reaches the local server as the daemon's own machine would, so a
--- service that trusts local callers is opened to them: check who asks in
--- the service itself where it matters. The daemon sets `X-Forwarded-For`
--- to the address a request came from, which [`Client.whois`] names, and
--- `Tailscale-Funnel-Request: ?1` on one Funnel brought.
local record ServeSpec
  --- The URL of the local server: `http://127.0.0.1:8080`,
  --- `https+insecure://...` to skip checking its certificate, or
  --- `unix:/path` for a server at a unix socket, which only the users who
  --- can reach the path can send to.
  proxy: string
  --- The port of the node's name: 443 by default.
  port?: integer
  --- Open the site to the internet as well (Funnel): ports 443, 8443
  --- and 10000 only, and only where the tailnet's policy lets the
  --- node.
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

--- Whether `name` is a file name a daemon may hand out or be handed:
--- one path element, not `.` or `..`, with no control byte or backslash,
--- and not ending in `.partial` or `.deleted`, which the daemon keeps for
--- its own. The daemon's own check is stricter still; this one is made
--- here too, so that a caller that writes a name under a directory never
--- leaves it.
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

--- The daemon's reply: its status and headers, and its body as it
--- arrives over the connection it holds. A wait here is [`cosmic.net`]'s,
--- so in a task of [`Poll.run`] the other tasks run meanwhile. Its
--- failures are a read's, as the connection gives them, or the refusal of
--- a reply it cannot read.
local class Reply is Stream.Reader
  --- The status; 0 until [`head`] read it.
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

  --- Internal: the reply's next step: fed from `chunk` while the last
  --- took no `more`, even past its end (where a message that ended there
  --- is `done`), else from the connection's next bytes.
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

  --- The next bytes of the body, at most `max_bytes` (what the daemon
  --- sent, by default); `false` at its end, or nil and a [`Failure`],
  --- also where the connection ends before the body does.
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

--- Sends `ask` to `endpoint`, and returns the reply once its head is
--- read, whatever its status, or why there is none. It speaks HTTP/1.1
--- over a connection of its own, which the reply holds, rather than
--- through [`cosmic.http`], which cannot check who listens before it
--- sends the token.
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

--- Why the daemon refused `path`, from the text of its reply.
local function refusal(path: string, status: integer, text: string): string
  local said = text:gsub("%s+$", "")
  -- Some endpoints refuse with `{"error": "..."}`, others with text.
  local decoded, _ = Json.decode_object(said)
  local message = if decoded ~= nil then decoded["error"] else nil end
  if message is string then said = message end
  if said == "" then said = "status " .. tostring(status) end
  return "tailscale: " .. (path:match("^[^?]*") or path) .. ": " .. said
end

--- The reply to `ask`, its body yet to be read, or why it is no 2xx.
local function opened(endpoint: Endpoint, ask: Ask): (Reply) | (nil, Failure)
  local reply, why = exchange(endpoint, ask)
  if reply == nil then return nil, why end
  if reply.status < 300 then return reply end
  -- What came of the reason is kept where the reply is cut short: a
  -- daemon that refuses an upload may close on it.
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

--- An [`Ask.limit`] that holds each wait to `wait_ns`, 0 for no limit.
local function each(wait_ns: integer): function(replying: boolean): integer?
  return function(_: boolean): integer?
    return if wait_ns == 0 then nil else wait_ns end
  end
end

--- `method` sent to `path` at `endpoint`, with `extra` headers, and the
--- whole reply, within `timeout_ns` (0 for no limit) in all.
local function sent(endpoint: Endpoint, timeout_ns: integer, method: string, path: string, body?: string,
                    extra?: {string: string}): (Http.Reply) | (nil, Failure)
  local deadline = if timeout_ns == 0 then nil else Clock.monotonic_ns() + timeout_ns end
  local answered, why = exchange(endpoint, { method = method, path = path, headers = extra, body = body,
    most = REPLY_BYTES, limit = function(_: boolean): integer? return Clock.left(deadline) end })
  if answered == nil then return nil, why end
  local reply <close> = answered
  local text, trouble = Stream.read_all(reply)
  if text == nil then return nil, Failure.within(trouble, "tailscale") end
  return { status = reply.status, body = text, headers = reply.headers }
end

--- `path`'s body, as [`sent`] has it, or why it is not one of a 2xx.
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

--- Which node the daemon at `endpoint` is, and its version.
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

--- What [`Client.serve`] files for `spec` at `domain` and `port`, as the
--- daemon's JSON reads it.
local function foreground_of(spec: ServeSpec, domain: string, port: integer): {string: Json.Value}
  local host = domain .. ":" .. tostring(port)
  local config: mut {string: Json.Value} = {
    TCP = { [tostring(port)] = { HTTPS = true } },
    Web = { [host] = { Handlers = { ["/"] = { Proxy = spec.proxy } } } },
  }
  if spec.funnel == true then config["AllowFunnel"] = { [host] = true } end
  return config
end

--- The ports `config` (the daemon's JSON, or one of its foreground
--- entries) serves, by number.
local function ports_of(config: {string: Json.Value}): {integer: boolean}
  local ports: mut {integer: boolean} = {}
  local tcp, _ = Json.to_object(config["TCP"])
  for key, _ in pairs(tcp or {}) do
    local port = math.tointeger(tonumber(key))
    if port ~= nil then ports[port] = true end
  end
  return ports
end

--- `why`, a read's failure, as this module says it: its text after
--- "tailscale: ", and a timeout still a timeout.
local function read_failure(why: Failure): Failure
  local message = "tailscale: " .. tostring(why)
  if why.kind == "timeout" then return Failure.timeout(message) end
  return Failure.new(message)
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

  --- The next bytes of the file, at most `max_bytes` (64 KiB by
  --- default); `false` at its end, or nil and a [`Failure`]. A
  --- connection that ends before `size` bytes fails it.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes < 1 then
      error("tailscale: read's max_bytes must be positive", 2)
    end
    local got, why = self.reply:read(max_bytes or 65536)
    if got == nil then return nil, read_failure(why) end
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

--- The events of [`Client.watch`], one a read: a line of JSON an
--- event. A class, so a `<close>` local holds one.
local class Events
  --- Internal: the reply's body. No caller reads it.
  body: Stream.Reader
  --- Internal: its lines.
  lines: Stream.Lines
  --- Internal: set by `close`.
  mut closed: boolean

  --- The next event; `false` at the stream's end, which is the
  --- daemon's, or nil and a Failure. Waits until one comes, as
  --- [`cosmic.net`] waits.
  function next(self): (Notify | false) | (nil, Failure)
    if self.closed then return nil, Failure.new("tailscale: the events are closed") end
    while true do
      local line, why = self.lines:next()
      if line == nil then return nil, read_failure(why) end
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

--- The events at `endpoint` that `mask` asks for, as [`Client.watch`]
--- returns them: the connection is made, and the request sent, within
--- `timeout_ns`; the reply, and each event, may take as long as they do.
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

--- The events of the stream [`Client.serve`] files under: the daemon's
--- state first, which names the stream, and no private key in any.
local SERVE_MASK <const> = 2 | 16

--- What [`Client.serve`] put up, for as long as it holds the stream it
--- filed it under. A class, so a `<close>` local holds one.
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

  --- `method` sent to `path` of the LocalAPI (`/localapi/v0/status`),
  --- with `body` when given, and the whole reply, whatever its status.
  ---
  ---     local got = assert(ts:request("GET", "/localapi/v0/derpmap"))
  function request(self, method: string, path: string, body?: string): (Http.Reply) | (nil, Failure)
    if path:sub(1, 1) ~= "/" then error("tailscale: path must start with /", 2) end
    local got, why = sent(self.endpoint, self.timeout_ns, method, path, body)
    if got == nil then return nil, why end
    return got
  end

  --- A GET of `path`, as [`Client.request`] sends it.
  function get(self, path: string): (Http.Reply) | (nil, Failure)
    return self:request("GET", path)
  end

  --- Who `address` is: an IP address of the tailnet, alone or with a
  --- port (`100.101.102.103:443`, `[fd7a:115c:a1e0::1]:443`), as a
  --- server sees a connection's far end. The result's `caps` are the
  --- grants that apply to the peer on this node, so a server reads its
  --- own permissions there:
  ---
  ---     local who, why = ts:whois(peer)
  ---     if who == nil then error(tostring(why)) end
  ---     if who == false or who.caps["example.com/cap/admin"] == nil then return forbidden() end
  ---
  --- It is false where the daemon knows no node at the address, as for
  --- one off the tailnet, and nil and a Failure where the daemon cannot
  --- be asked or its response cannot be read. A result whose `own` is
  --- true names this node itself: some process on this machine
  --- connected, and the owner in `user` is not who asked.
  ---
  --- With `service` (`svc:hub`), `caps` are the grants that apply to the
  --- peer at that Tailscale Service this node hosts, not at the node: a
  --- grant whose `dst` is the Service shows only there. A daemon older
  --- than 1.100 ignores the ask and answers with the node's grants, so
  --- such a daemon is a Failure instead. Raises where `service` is not
  --- `svc:` and a DNS label.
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

  --- The public key this node holds on its tailnet (`nodekey:...`):
  --- another one where the daemon joins another tailnet, or this one
  --- anew, and what [`Client.whois`] said before holds no more. A node's
  --- `stable_id` does not tell that, since a control server of one's own
  --- may count from 1, as another does. Nil and a Failure where the
  --- daemon cannot be asked, or has no node of its own (logged out).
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

  --- The node's status and its peers' (`tailscale status`).
  function status(self): (Status) | (nil, Failure)
    local answer = ok(self.endpoint, self.timeout_ns, "GET", "/localapi/v0/status")
    local text = answer.body
    if text == nil then return nil, answer.reason end
    local wire, bad = STATUS:decode_into(text)
    if wire == nil then return nil, Failure.new("tailscale: status: " .. tostring(bad)) end
    return status_of(wire)
  end

  --- The node's preferences (`tailscale debug prefs`).
  function prefs(self): (Prefs) | (nil, Failure)
    local answer = ok(self.endpoint, self.timeout_ns, "GET", "/localapi/v0/prefs")
    local text = answer.body
    if text == nil then return nil, answer.reason end
    local wire, bad = PREFS:decode_into(text)
    if wire == nil then return nil, Failure.new("tailscale: prefs: " .. tostring(bad)) end
    return prefs_of(wire)
  end

  --- A certificate for `domain`, one of [`Status.cert_domains`], and its
  --- key, from Let's Encrypt through the daemon, which keeps them and
  --- renews them a third of their life before they expire: a second call
  --- returns the one it holds. The first call for a name may take a
  --- minute while the CA checks it. It needs HTTPS enabled for the
  --- tailnet, and a caller the daemon lets have certificates.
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

  --- The certificate of `domain`, one of [`Status.cert_domains`], kept
  --- current for a server's `tls` ([`cosmic.tls`]): each load is a
  --- [`cert`], asking for leaves valid as long as the renewal needs, so
  --- the daemon renews its own first where it would not have yet. With
  --- no `domain`, each load takes the node's first name of
  --- [`Status.cert_domains`]. Nothing is asked of the daemon until a
  --- server starts, or [`Tls.Certs.load`] is called.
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

  --- How long a ping to the node at `address` takes over the tailnet,
  --- by the path `kind` names ("disco" by default). A peer that does not
  --- reply fails it, with the daemon's reason.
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

  --- The peers Taildrop can send a file to ([`Client.send_file`]), by
  --- node name. A node the daemon may not send files from lists none.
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

  --- Sends `size` bytes of `body` to the node whose stable id is `to`
  --- ([`FileTarget.node`]), as the file `name`, with Taildrop: the peer
  --- keeps it until its user takes it. The bytes stream as `body` reads
  --- them, so a file need not fit in memory, and `body` must hold `size`
  --- bytes exactly. True once the peer has it all.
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

  --- The files sent to this node that wait to be taken, received whole,
  --- by name. With `opts.wait_ns`, a call that finds none waits that
  --- long for one to arrive.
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
        return nil, Failure.new("tailscale: files: the daemon names a file " .. string.format("%q", file.Name))
      end
      files[#files + 1] = { name = file.Name, size = file.Size }
    end
    table.sort(files, function(a: WaitingFile, b: WaitingFile): boolean return a.name < b.name end)
    return files
  end

  --- The bytes of the waiting file `name`, read as they arrive: the
  --- reader holds a connection to the daemon until it is closed. The
  --- file waits on until [`Client.delete_file`].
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
      return nil, Failure.new("tailscale: files: the daemon names no length for " .. name)
    end
    local size = Fields.length(length)
    if size == nil then
      local _, _ = reply:close()
      return nil, Failure.new("tailscale: files: the daemon names a length that is no size for " .. name .. ": " .. length)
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

  --- The daemon's events as they happen (the IPN bus), first those
  --- `opts` asks for. A stream that is open holds a connection to the
  --- daemon; a daemon that restarts ends it.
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

  --- Puts up `spec` through the daemon's Serve, and Funnel where it
  --- asks for that: the daemon terminates TLS with the node's `ts.net`
  --- certificate and passes each request on. The configuration is the
  --- program's own, filed in the daemon as a foreground one (as
  --- `tailscale serve` without `--bg` files its own) under a stream of
  --- [`Client.watch`] that the result holds. The daemon drops it when
  --- that stream ends, which [`Serving.close`] does, and so does the
  --- program's exit, however it ends; it never changes what the node
  --- serves for others, and fails where they already serve its port. A
  --- daemon that restarts drops it too, and the program is not told.
  --- Raises on a spec it cannot file, before it asks the daemon.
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
      return failed("tailscale: serve: the daemon names no session: it predates foreground serving")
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
    --- True to refuse, at each call, a daemon whose listener is neither
    --- root's nor this user's, before anything is sent to it. Without
    --- `socket` or `port`, [`Tailscale.connect`] checks what it finds
    --- itself where another local user could listen first: an App Store
    --- app's proof port must be this user's, the standalone app's root's,
    --- and a socket under /tmp root's or this user's.
    owned?: boolean
    --- How long a call may take, in nanoseconds; 10 seconds by default.
    --- [`Client.watch`] takes it to connect and send, and no limit after.
    timeout_ns?: integer
  end
end

--- Whether `name` may be the name of a file sent with Taildrop: one
--- path element, not `.` or `..`, with no control byte or backslash, and
--- not ending in `.partial` or `.deleted`. [`Client.send_file`] refuses
--- any other, as [`Client.waiting_files`] does one the daemon lists.
function Tailscale.file_name_ok(name: string): boolean
  return file_name_ok(name)
end

--- `who` as one line of JSON in the daemon's own form, which
--- [`Tailscale.whois_decode`] reads back: how a process that holds the
--- tailnet tells another, a sandboxed child, who a peer is
--- ([`cosmic.net.passage`]). `own` is not carried: a whois of this node
--- itself names no peer, so send none. Nor is `self_key`, since what
--- reads it asks no daemon.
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

--- The whois `text` holds, as [`Tailscale.whois_encode`] writes it and
--- the daemon answers it, its `own` false; nil and why where it holds
--- none.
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

--- `port` of 127.0.0.1 as a proof, where something listens there, and
--- whether `owner` (the app's user) listens: a proof file outlives the
--- app that wrote it, until the app starts again, and another local user
--- may bind its port meanwhile. Each call checks the listener again
--- ([`dialed`]), since it may change between calls.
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

--- The same-user proof of macOS's standalone app, which its system
--- extension writes under /Library/Tailscale: `ipnport`, a link whose
--- target is the port, and `sameuserproof-<port>`, the token.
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

--- The same-user proof of macOS's App Store app: a file named
--- `sameuserproof-<port>-<token>` in the app's group container, which
--- only the user who runs the app can list. The first whose port is
--- listening wins.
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
  -- A proof whose port another user holds, kept should none be held.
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

--- Whether `path` is no link, and owned by root or this process's user.
local function owned(path: string): boolean
  local st, _ = sys.lstat(path)
  if st == nil or st.kind == "link" then return false end
  return st.uid == 0 or st.uid == sys.geteuid()
end

--- Whether `path` is a directory, no link, that only root or this
--- process's user can write in: a socket file in one under /tmp (QNAP's)
--- is the daemon's, not one another user planted there first.
local function owned_dir(path: string): boolean
  local st, _ = sys.lstat(path)
  if st == nil or st.kind ~= "dir" or not owned(path) then return false end
  return (st.mode & 0x12) == 0
end

--- Where tailscaled listens by default under `root` ("" for /), looked
--- for as its `paths.DefaultTailscaledSocket` does: on a Synology (DSM
--- 7's, then 6's), QNAP or gokrazy, that system's socket file; then the
--- first of the platform's usual socket files that exists, else the
--- first, which a call then fails to reach, naming it.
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

--- The socket file [`Tailscale.connect`] takes where it is given none
--- and, on macOS, finds no app's proof: where tailscaled listens by
--- default here. On a Synology or gokrazy that system's; on a QNAP
--- `/tmp/tailscale/tailscaled.sock` only where that directory and socket
--- are root's (or this user's), no link, and no one else's to write in;
--- else `/var/run/tailscale/tailscaled.sock`, or `/run/tailscale/` where
--- only that exists. On macOS `/var/run/tailscaled.socket`. `root` looks
--- under another directory, as a test does: "" (the default) for `/`.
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

--- A client of the machine's tailscaled. With no `opts` it takes, on
--- macOS, the app's same-user proof (the App Store app's, then the
--- standalone app's) and else the open-source daemon's socket; elsewhere
--- the socket [`Tailscale.default_socket`] names. An app proof is taken
--- only while its port listens, one whose port the app's own user holds
--- first (this user for the App Store app, root for the standalone one);
--- each call checks that again, as it does for a socket under /tmp, and
--- refuses another user's listener before it sends anything
--- ([`Tailscale.Daemon.owned`]). So under sudo the App Store app's proof
--- is refused. macOS 27 does not say who holds a port: there the
--- standalone app's proof is taken while the system extension that wrote
--- it runs, and any other port that is checked is refused. `opts.socket` names the socket instead, and `opts.port`
--- a port of 127.0.0.1, with `opts.token` its proof. No connection is
--- kept open: a daemon that is not there fails the first call.
--- Raises on options of the wrong shape: both `socket` and `port`, a
--- `token` without `port`, or a port or timeout out of range.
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
    -- A proof whose port the app's user holds wins; else one whose port
    -- another holds, so each call fails saying so; else the socket.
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
