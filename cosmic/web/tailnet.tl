--- Identifies who a request comes from on the tailnet for an app served there. The machine's tailscaled reports the
--- user and node behind the connection, and the capabilities the tailnet policy grants them on this node. The policy
--- is the app's permission system, with no login. A person on the tailnet is already known.
---
---     local Web = require("cosmic.web")
---
---     local app = Web.app{
---       routes = {
---         Web.get("/", function(req: Web.Request): Web.Response
---           local who = assert(Web.who(req).tailnet)
---           return Web.text("hello " .. who.display_name)
---         end),
---         Web.get("/admin", function(_: Web.Request): Web.Response
---           return Web.text("the switches")
---         end, { middleware = { Web.require_cap("example.com/cap/admin") } }),
---       },
---       middleware = { Web.tailnet() },
---     }
---
--- [`Web.tailnet`] asks the daemon who is at the far end of the connection ([`cosmic.tailscale.Client.whois`]) and
--- stores the result on the request. [`Web.who`] reads that result and [`Web.require_cap`] tests it. [`Web.tailnet`]
--- responds directly in two cases:
---
--- - 403 if the request is not from a tailnet node, unless `required` is false. When `required` is false, the request
---   continues with no identity.
--- - 503 if the daemon cannot be reached or refuses the app (with a 403 of its own). It writes the reason to the
---   app's sink, because an app that cannot tell who is asking admits nobody.
---
--- The lookup uses the connection's own address, never an address from a header. `trusted_proxy` changes
--- [`Web.Request.client`], not the address looked up here. A whois waits as a task of the server's run, so other
--- connections continue in the meantime. Each reply is cached for `cache_ns` per address. A connection from this
--- node's own address has no identity. Any local process can make one, including a proxy or a Serve or Funnel
--- forward.
---
--- Behind `tailscale serve`, the daemon makes the connection and puts the caller's address last in `X-Forwarded-For`.
--- [`Web.tailnet`] asks the daemon to look up that address, so a tagged node gets an identity like a person does,
--- with the capabilities the policy grants it. This header is trusted only on a unix socket, because any local
--- process can connect to a loopback port and set it. It is trusted on two kinds of unix socket:
---
--- - The socket [`Web.serve`]'s `tailnet = { via = "serve" }` listens on, in a private directory that only root and
---   the program's own user can enter. [`Web.serve`] registers the daemon's Serve configuration itself and removes it
---   when the server stops.
--- - The socket `socket` names, which receives requests from a Serve configuration set up outside the app (such as a
---   Tailscale Service). A connection on this socket counts only when the kernel reports that root or the program's
---   own user made it ([`cosmic.http.server.Request.peer_user`]). A connection from any other user has no identity,
---   and the app's sink records this once per user. A daemon running as its own user, or seen from a user namespace
---   that does not map root, is treated as another user too. If the program itself runs as 65534 (`nobody`), only
---   root counts.
---
--- On either socket, a request has no identity if it has no `X-Forwarded-For` header (a local process), comes from
--- this node's own address, or arrives through Funnel. If the daemon cannot be reached, the response is 503. The
--- identity headers the daemon sends (`Tailscale-User-Login` and the rest) are never read.
---
--- With `service` (such as `svc:hub`), capabilities on `socket` come from policy grants whose `dst` is that Service,
--- not the node:
---
---     { "src": ["group:admins"], "dst": ["svc:hub"],
---       "app": { "example.com/cap/admin": [{}] } }
---
--- Without `service`, capabilities come from the node, so anyone granted admin on the node or its tag is an admin of
--- the app. Set `service` unless the policy grants are written for the node. `service` is optional because a
--- node-based policy is valid and a daemon before 1.100 reports only node capabilities.
---
--- Daemon replies are cached for `cache_ns` (60 seconds), so a revoked capability still counts for up to that long.
--- Cached replies are dropped sooner if the daemon joins another tailnet (`tailscale switch` or a new login), where
--- the same address may belong to a different node. When a request arrives at least 1 second after the last check (or
--- one-sixtieth of `cache_ns`, if less), the middleware asks the daemon which node this machine is and drops all
--- cached replies if that changed. If the daemon cannot be reached during that check, the response is 503 even if a
--- cached reply exists. A custom `whois` function is not asked this.
---
--- A request with an identity must target a tailnet host name (an address, "localhost", a single label, a `.ts.net`
--- name, or a name in `hosts`; or, if the app sets `trusted_hosts`, only one of those). Otherwise the response is
--- 403. This prevents DNS rebinding, where another site uses a name it controls that resolves to this node to act
--- with the visitor's identity.
---
--- An unsafe request with an identity must come from the same origin, checked through `Origin`, `Referer`, and
--- `Sec-Fetch-Site` as in [`cosmic.web.csrf`]'s Origin layer (`same-site` counts as cross-site, because tailnet nodes
--- share a site). No CSRF token is needed, because the identity is not a cookie.
---
--- A safe request with an identity also returns 403 if another site sent it without navigating (such as an
--- EventSource, a fetch, or an embed). This is checked with `Sec-Fetch-Site` and `Sec-Fetch-Mode`, or with a
--- cross-host `Origin` when those headers are absent. Because the identity accompanies every request from the
--- visitor's machine, another site must not open an event stream as the visitor. A link from another site still opens
--- the page.
---
--- Browsers send `Sec-Fetch-` headers only over https and to loopback addresses. Over plain http, a cross-site frame,
--- image, or other plain GET cannot be told apart from a link and still runs, so safe requests must not change state.
--- To prevent other sites from framing the app, a response to an identified request gets
--- `X-Frame-Options: SAMEORIGIN` if it does not already have that header. If [`cosmic.web.headers`]'s middleware
--- wraps this one, its `frame_options` decides instead.
---
--- When a sandboxed child accepts a connection from [`cosmic.net.passage`] that its starter served with `whois`, the
--- connection carries the peer's identity itself. That whois is used directly without asking a daemon or node. It
--- lasts for the life of the connection and is never refreshed, so a revoked capability remains valid on an open
--- connection until the starter closes it. For such a connection, the starter controls what `node`, `whois`,
--- `client`, `socket`, `service`, and `cache_ns` control elsewhere, so those options have no effect and
--- [`Web.tailnet_funnel`] does not report on it. `required` and `hosts` still apply.
---
--- `via = "funnel"`, or a node's Funnel listener, also opens the site to the internet. A request through Funnel has
--- no identity. [`Web.tailnet_funnel`] identifies Funnel requests, so a public app can set `required = false` and
--- still identify tailnet callers.
--- @public

local Failure = require("cosmic.failure")
local Clock = require("cosmic.clock")
local Csrf = require("cosmic.web.csrf")
local Origin = require("cosmic.web.origin")
local Fs = require("cosmic.fs")
local Headers = require("cosmic.web.headers")
local Ip = require("cosmic.net.ip")
local Net = require("cosmic.net")
local type TsStatus = require("cosmic.tailscale.node")
local Identities = require("cosmic.web.identity")
local Request = require("cosmic.web.request")
local Poll = require("cosmic.poll")
local Waits = require("internal.cosmic.waits")
local String = require("cosmic.string")
local Response = require("cosmic.web.response")
local Tailscale = require("cosmic.tailscale")
local TsNode = require("cosmic.tailscale.node")
local sys = require("cosmic.sys")
local type Tls = require("cosmic.tls")
local Types = require("cosmic.web.types")

--- Where [`Tailnet.serving`] serves an app, and what it presents.
local record Reached
  --- Each of the node's tailnet addresses, at the port; or, through
  --- the daemon's Serve, the one unix socket it passes requests to.
  listeners: {Net.Address}
  --- The node's certificate, from its daemon, kept current; nil
  --- through Serve, where the daemon presents it.
  certs?: Tls.Certs
  --- Through Serve: files the daemon's configuration, once the
  --- listener is open. The result takes it down when closed.
  put_up?: function(): (Tailscale.Serving) | (nil, Failure)
  --- Through Serve: removes the socket and its directory.
  cleanup?: function()
  --- Through Serve: the socket's path.
  socket?: string
end

local record Tailnet
  --- Where [`serving`] serves an app, and what it presents.
  type Reached = Reached
  --- Who a request comes from: see [`cosmic.web.identity.Tailnet`].
  type Identity = Identities.Tailnet

  --- A tailnet node of this process ([`cosmic.tailnet.Node`]), as
  --- [`cosmic.web.tailnet.Options.node`] takes it: one that also reports
  --- its status and connects over the tailnet ([`TsStatus.Dialer`]).
  interface Node is TsStatus.Dialer
    --- Returns who `address` is according to the node's own map, with the capabilities granted at `at`. `at` is the
    --- local address the connection reached (a Tailscale Service's address, if it arrived at one).
    whois: function(Node, address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    --- Returns whether `address` (the listener a connection names) is one of the node's own listeners. Compares the
    --- table itself, not the address it names, because a system socket may share that address.
    owns: function(Node, address: Net.Address): boolean
    --- Returns whether `address`, likewise, is a listener of the node that receives internet traffic through
    --- Tailscale Funnel.
    funnels: function(Node, address: Net.Address): boolean
  end

  --- What [`Web.tailnet`] takes; every field is optional.
  record Options
    --- A [`cosmic.tailnet`] node the app is served on (`listening = { node:listen(80) }`). For a request arriving at
    --- one of the node's listeners, the identity comes from the node's own map for the connection's address, vouched
    --- for by WireGuard. A request arriving anywhere else has no identity.
    ---
    --- Capabilities are those granted at the listener where the request arrived. At a Service's listener
    --- ([`cosmic.tailnet.Node.listen_service`]), only grants whose `dst` is the Service (`svc:hub`) apply, not grants
    --- that name the node or its tag.
    ---
    --- Lookups against `node` are not cached unless `cache_ns` is set, because the map is already local. A request
    --- forwarded by the machine's daemon on `socket` or on [`Web.serve`]'s own socket still uses the daemon (`whois`,
    --- `client`), so one app can be served both ways. Without `node`, a request arriving at a stack listener in
    --- [`Web.serve`]'s `listening` has no identity, because the machine's daemon knows nothing about a stack's
    --- addresses.
    ---
    --- A connection passed with a whois ([`cosmic.net.passage`]) uses that whois (or has no identity) with the
    --- capabilities it carries, regardless of `node`.
    node?: Tailnet.Node
    --- Looks up who an address is, with the capabilities granted at `service` when `service` is given. Defaults to
    --- [`cosmic.tailscale.Client.whois`] on `client` or on the daemon from [`Tailscale.connect`]. Use this to stand
    --- in for the daemon in tests or to put your own cache in front. When `service` is set, this function must pass
    --- it on, or the node's capabilities are used instead of the Service's.
    whois?: function(address: string, service?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    --- The daemon to ask (`Tailscale.connect({ socket = path })`) instead of the default from [`Tailscale.connect`].
    --- Cannot be used with `whois`.
    client?: Tailscale.Client
    --- When true (the default), responds 403 to a request with no identity. When false, lets the request through
    --- without an identity.
    required?: boolean
    --- The path of a unix socket that an external Serve configuration (such as a Tailscale Service's) forwards
    --- requests to. Use the exact path as the listener names it. For a request on this socket, the middleware looks
    --- up the last `X-Forwarded-For` entry with the daemon's whois. If a user other than root or this program's user
    --- connected, the request gets no identity. See the module's description.
    socket?: string
    --- The Tailscale Service (`svc:hub`) that `socket` belongs to. Requests on `socket` get the capabilities granted
    --- by policy to the Service instead of to the node (which apply without `service`). Requires `socket` and a
    --- daemon running 1.100 or later. An older daemon causes a 503 response.
    service?: string
    --- How long to cache a reply for an address, in nanoseconds. Defaults to 60 seconds for daemon replies and 0 for
    --- `node` replies. Set to 0 to disable caching. Failures are never cached.
    cache_ns?: integer
    --- Extra host names, in lowercase, allowed for requests with an identity. IP addresses, "localhost", single-label
    --- names (MagicDNS short names), and `.ts.net` names are allowed by default. Any other host gets 403. If the app
    --- sets `trusted_hosts`, only those hosts are allowed and `hosts` is ignored.
    hosts?: {string}
  end
end

--- The key a request's identity is kept under.
local IDENTITY: Types.Key<Tailnet.Identity> = Identities.TAILNET

--- The key that marks a request Funnel brought from the internet.
local FUNNEL: Types.Key<boolean> = Request.key("tailnet.funnel")

--- Maximum number of addresses a cache holds. When full, the cache drops expired entries. If that frees less than a
--- quarter of the cache, it clears the whole cache so it is not swept on every reply.
local CACHE_ENTRIES <const> = 4096

--- A cached reply and when it expires.
local record Kept
  who: Tailscale.WhoIs | false
  until_ns: integer
end

--- Cached replies by address and their count.
local record Cache
  mut entries: mut {string: Kept}
  mut held: integer
end

--- A passed connection's whois: the text its starter wrote and the decoded result.
local record Told
  text: string
  who: Tailscale.WhoIs
end

--- Returns a decoder for the whois `text` passed with a connection ([`Tailscale.whois_decode`]). Caches the decoded
--- result in a weak-key table keyed by `peer`, which the server reuses for every request on the same connection, so
--- the entry is dropped when the connection ends. Compares `text` as well so a `peer` table shared by two connections
--- still decodes each separately. Failed decodes are not cached.
local function decoding(): function(text: string, peer: Net.Address?): (Tailscale.WhoIs) | (nil, Failure)
  local told: mut {Net.Address: Told} = setmetatable({}, { __mode = "k" })
  return function(text: string, peer: Net.Address?): (Tailscale.WhoIs) | (nil, Failure)
    local kept = if peer ~= nil then told[peer] else nil end
    if kept ~= nil and kept.text == text then return kept.who end
    local who, why = Tailscale.whois_decode(text)
    if who == nil then return nil, why end
    if peer ~= nil then told[peer] = { text = text, who = who } end
    return who
  end
end

--- Makes room in `cache` for one more address at `now`.
local function room(cache: Cache, now: integer)
  if cache.held < CACHE_ENTRIES then return end
  local live: mut {string: Kept} = {}
  local held = 0
  for host, kept in pairs(cache.entries) do
    if kept.until_ns > now then
      live[host] = kept
      held = held + 1
    end
  end
  if held > (CACHE_ENTRIES * 3) // 4 then live, held = {}, 0 end
  cache.entries, cache.held = live, held
end

--- Returns the identity from a whois reply.
local function of_whois(who: Tailscale.WhoIs): Tailnet.Identity
  return {
    login_name = who.user.login_name,
    display_name = who.user.display_name,
    picture_url = who.user.picture_url,
    node = who.node,
    tagged = who.tagged,
    caps = who.caps,
  }
end

--- A lookup function for the daemon or a stand-in: returns who an address is, with the capabilities granted at an
--- optional target name.
local type Whois = function(address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)

--- Which node the daemon is ([`Tailscale.Client.self_key`]).
local type SelfKey = function(): (string) | (nil, Failure)

--- Returns whois and self-key functions backed by `given`, or by [`Tailscale.connect`] on first call so an app that
--- receives no requests never connects to the daemon.
local function daemon_asks(given?: Tailscale.Client): Whois, SelfKey
  local client: Tailscale.Client? = given
  local function connected(): (Tailscale.Client) | (nil, Failure)
    local c = client
    if c ~= nil then return c end
    local made, why = Tailscale.connect()
    if made == nil then return nil, why end
    client = made
    return made
  end
  return function(address: string, service?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    local c, why = connected()
    if c == nil then return nil, why end
    return c:whois(address, service)
  end, function(): (string) | (nil, Failure)
    local c, why = connected()
    if c == nil then return nil, why end
    return c:self_key()
  end
end

--- An in-flight check of which node the daemon is. Requests arriving while it runs wait on it and read its outcome.
local class Looking
  done: Poll.Notifier
  began_ns: integer
  --- True when the daemon reported its node.
  mut settled: boolean
  --- The failure when the check failed. Nil if the checking request ended or was cancelled first.
  mut failure?: Failure
  mut over: boolean

  function __close(self)
    self.over = true
    self.done:notify_all()
  end
end

--- Wraps `whois` to cache each reply for `cache_ns` under its address and `at` (a Service name or the local address
--- reached, as each has its own capabilities). With `self_key`, cached replies are dropped when the daemon switches
--- nodes. The first request `look_ns` after the last check re-checks the node, and concurrent requests share that
--- check. A reply is not cached if the daemon is on a different node than at the last check. This does not catch a
--- daemon that switched away since the last check and back between the reply and its key check.
local function keeping(whois: Whois, cache_ns: integer, self_key?: SelfKey): Whois
  if cache_ns == 0 then return whois end
  -- Keep peers and strangers separate so off-tailnet addresses cannot evict a peer's cached reply.
  local peers: Cache = { entries = {}, held = 0 }
  local strangers: Cache = { entries = {}, held = 0 }
  local look_ns = math.min(cache_ns // 60, Clock.seconds(1))
  local node_key = ""
  local seen_ns: integer? = nil
  -- Increments each time the daemon switches nodes, so a reply fetched under one node is not cached under the next.
  local turn = 0
  -- Counts replies from a different node than the last check saw.
  local doubts = 0
  -- Checks which node the daemon is and clears the caches if it changed. Returns false if `doubts` changed during the
  -- check, since the daemon may have been queried before that mismatch.
  local function looked(look: SelfKey): (boolean) | (nil, Failure)
    local now, doubted = Clock.monotonic_ns(), doubts
    local found, why = look()
    if found == nil then return nil, why end
    if doubted ~= doubts then return false end
    -- A later check finished first.
    local last = seen_ns
    if last ~= nil and last > now then return true end
    if found ~= node_key then
      node_key, turn = found, turn + 1
      peers.entries, peers.held = {}, 0
      strangers.entries, strangers.held = {}, 0
    end
    seen_ns = now
    return true
  end
  local looking: Looking? = nil
  -- Runs [`looked`] when the last check is at least `look_ns` old. One request runs the check and any others arriving
  -- within `look_ns` of its start wait for it.
  local function settle(look: SelfKey): (true) | (nil, Failure)
    while true do
      local now = Clock.monotonic_ns()
      local last = seen_ns
      if last ~= nil and now - last < look_ns then return true end
      local under_way = looking
      if under_way ~= nil and not under_way.over and now - under_way.began_ns < look_ns and Poll.in_task() then
        local waited, cut = under_way.done:wait()
        if not waited then return nil, cut end
        if under_way.settled and seen_ns ~= nil then return true end
        local failure = under_way.failure
        if failure ~= nil then return nil, failure end
      else
        local mine <close>: Looking = { done = Poll.notifier(), began_ns = now, settled = false, failure = nil,
          over = false }
        looking = mine
        local ok, why = looked(look)
        if ok == nil then
          -- Cancellation belongs to this request, not the daemon, so waiting requests re-check themselves.
          local cancelled = Waits.cancelled
          if cancelled == nil or not cancelled() then mine.failure = why end
          return nil, why
        end
        if ok then
          mine.settled = true
          return true
        end
      end
    end
  end
  return function(address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    if self_key ~= nil then
      local settled, why = settle(self_key)
      if not settled then return nil, why end
    end
    local host = if at ~= nil then address .. " " .. at else address end
    local now = Clock.monotonic_ns()
    local kept = peers.entries[host] or strangers.entries[host]
    if kept ~= nil and kept.until_ns > now then return kept.who end
    local asked_in = turn
    local who, why = whois(address, at)
    if who == nil then return nil, why end
    if self_key ~= nil then
      -- A stranger's reply carries no key, so query `self_key` directly.
      local key = if who ~= false then who.self_key else self_key() end
      if key ~= node_key then
        -- The daemon switched nodes since the last check; force the next request to re-check.
        seen_ns, doubts = nil, doubts + 1
        return who
      end
    end
    -- The key is read after the reply, so a reply from before a switch may have the key from after it.
    if asked_in ~= turn then return who end
    local into = if who ~= false then peers else strangers end
    local other = if who ~= false then strangers else peers end
    if other.entries[host] ~= nil then
      other.entries[host] = nil
      other.held = other.held - 1
    end
    local later = Clock.monotonic_ns()
    if into.entries[host] == nil then
      room(into, later)
      into.held = into.held + 1
    end
    into.entries[host] = { who = who, until_ns = later + cache_ns }
    return who
  end
end

--- Returns middleware that identifies the sender of each request. See the module's description.
---
---     local app = Web.app{ routes = routes, middleware = { Web.tailnet() } }
function Tailnet.middleware(opts?: Tailnet.Options): Types.Middleware
  local o: Tailnet.Options = opts or {}
  local cache_ns = o.cache_ns or Clock.seconds(60)
  if math.type(cache_ns) ~= "integer" or cache_ns < 0 then
    error("web: tailnet: cache_ns must be an integer of at least 0", 2)
  end
  local node, client = o.node, o.client
  if o.whois ~= nil and client ~= nil then
    error("web: tailnet takes whois or client, not both", 2)
  end
  local daemon_whois, self_key = daemon_asks(client)
  local by_daemon = if o.whois ~= nil then keeping(o.whois, cache_ns) else keeping(daemon_whois, cache_ns, self_key) end
  -- Lookup for direct connections: uses `node`'s map when `node` is set, passing the local address the peer reached
  -- as the second argument. Kept separate from daemon replies, which may belong to another tailnet.
  local by_peer = by_daemon
  if node ~= nil then
    by_peer = keeping(function(address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
      return node:whois(address, at)
    end, o.cache_ns or 0)
  end
  local decoded = decoding()
  local required = o.required ~= false
  local named = o.socket
  if named ~= nil and (type(named) ~= "string" or named == "") then
    error("web: tailnet: socket must be a socket's path", 2)
  end
  local service = o.service
  if service ~= nil then
    if named == nil then error("web: tailnet: service needs socket", 2) end
    if not TsNode.service_name_ok(service) then
      error("web: tailnet: service must be a Service's name (svc:hub)", 2)
    end
  end
  local names: mut {string:boolean} = {}
  for _, each in ipairs(o.hosts or {}) do
    if type(each) ~= "string" or each == "" then
      error("web: tailnet: hosts holds host names", 2)
    end
    names[(each:lower():gsub("(.)%.$", "%1"))] = true
  end
  -- Returns whether the Host header of an identified request names this node. DNS rebinding can make another site's
  -- name reach it.
  local function host_ok(req: Types.Request): boolean
    -- The app's own refusal of a host comes after its middleware, which must not run with the identity.
    local trusted = req.app.spec.trusted_hosts
    if trusted ~= nil then return Request.trusts_host(trusted, req.host) end
    local sent = req.host
    if sent == nil then return false end
    local parsed = Request.parse_host(sent)
    if parsed == nil then return false end
    -- A name may end in the root's dot (`laptop.ts.net.`), which names the same host.
    local host = parsed.host:gsub("(.)%.$", "%1")
    if host:sub(1, 1) == "[" or Ip.ipv4(host) ~= nil then return true end
    return host == "localhost" or names[host] == true or host:find(".", 1, true) == nil or
      host:find("%.ts%.net$") ~= nil
  end
  -- Logs `why` to the app's sink and returns 503 when the daemon could not be queried for the sender.
  local function unasked(req: Types.Request, why: Failure): Types.Response
    local sink = req.app.spec.sink
    if sink ~= nil then sink:line("tailnet: " .. tostring(why)) end
    return Response.problem(503, "cannot determine who sent this request")
  end
  -- Checks whether root (as the daemon runs) or this program's user connected to `path`. Logs any other user to the
  -- sink once, regardless of how often they try.
  local told: mut {string: boolean} = {}
  local me: integer? = sys.geteuid()
  -- In a user namespace, every unmapped user reads as 65534 (including this program if unmapped), so that id cannot
  -- distinguish users.
  if me == 65534 then me = nil end
  local function from_daemon(req: Types.Request, path: string): boolean
    local uid = req.raw.peer_user
    if uid ~= nil and (uid == 0 or uid == me) then return true end
    local whom = if uid ~= nil then "user " .. tostring(uid) else "an unknown user" end
    local sink = req.app.spec.sink
    if sink ~= nil and told[whom] ~= true then
      told[whom] = true
      sink:line("tailnet: " .. whom .. " connected to " .. path ..
          ", neither root nor this program's user, so its requests have no identity: tailscaled must run as one of them")
    end
    return false
  end
  -- Returns the client address from the last X-Forwarded-For entry set by the daemon's Serve, or nil if missing or
  -- not an IP address. The daemon sets one bare address, so anything else is not a peer's.
  local function forwarded_from(req: Types.Request): string?
    local list = req.headers["x-forwarded-for"]
    if list == nil then return nil end
    local last = String.trim(list:match("^.*,(.*)$") or list)
    return if Ip.address(last) ~= nil then Ip.unmap_text(last) else nil end
  end
  -- Returns the identity for `who`, or nil for no peer or for this node's own address (which any local process can
  -- use, not just its owner).
  local function peer_of(who: Tailscale.WhoIs | false): Tailnet.Identity?
    if who == false or who.own then return nil end
    return of_whois(who)
  end
  -- Returns `reply` restricted to framing by this origin, unless it already sets who may frame it.
  local function unframed(reply: Types.Response): Types.Response
    if Response.header(reply, "X-Frame-Options") ~= nil then return reply end
    local out = Response.copy(reply)
    Response.set_header(out, "X-Frame-Options", "SAMEORIGIN")
    return out
  end
  return function(plain: Types.Handler): Types.Handler
    -- Through Serve the app sees http when the browser used https, so Origin is compared by host regardless of
    -- scheme. If Sec-Fetch-Site is set, it still must be same-origin.
    local function same_host(req: Types.Request): boolean
      local from = req.headers["origin"]
      local site = req.headers["sec-fetch-site"]
      if from == nil or (site ~= nil and site:lower() ~= "same-origin") then return false end
      local normal = Origin.normalize(from)
      local here = Origin.of_request(req)
      if normal == nil or here == nil then return false end
      return normal:gsub("^https?://", "") == here:gsub("^https?://", "")
    end
    -- Returns whether another site sent `req` other than by top-level navigation (a fetch, EventSource, frame, or
    -- embed). Such requests still carry the visitor's identity because it comes from the source address, not a cookie
    -- the browser can withhold. Fetch metadata marks them with a `Sec-Fetch-Site` of another site (including
    -- `same-site`, as tailnet nodes share a site) that is not a `navigate` of a `document`. Browsers without Fetch
    -- metadata send `Origin` on a GET only from script, so an `Origin` from another host means the same. Their frames
    -- and images send neither header (`unframed`).
    local function cross_site(req: Types.Request): boolean
      local site = req.headers["sec-fetch-site"]
      if site == nil then return req.headers["origin"] ~= nil and not same_host(req) end
      site = site:lower()
      if site ~= "cross-site" and site ~= "same-site" then return false end
      local mode = (req.headers["sec-fetch-mode"] or ""):lower()
      local dest = (req.headers["sec-fetch-dest"] or ""):lower()
      return mode ~= "navigate" or dest ~= "document"
    end
    local inner = Csrf.middleware{ token = false, strict_same_site = true, exempt = same_host }(plain)
    return function(req: Types.Request): Types.Response
      local peer = req.raw.peer
      local identity: Tailnet.Identity? = nil
      local funneled = false
      local at = req.raw.listener
      local opened = if at ~= nil then req.app.opened[at] else nil end
      local at_named = named ~= nil and at ~= nil and at.kind == "unix" and at.path == named
      local passed = req.raw.whois
      if passed ~= nil then
        -- A connection handed over by the starter (cosmic.net.passage) with the peer's identity. A sandboxed child
        -- has no daemon or node to query, so the starter looked it up.
        if passed ~= "null" then
          local who, why = decoded(passed, peer)
          if who == nil then return unasked(req, why) end
          identity = of_whois(who)
        end
      elseif opened == "serve" or at_named then
        -- A socket the daemon's Serve forwards requests to. The daemon strips any client-sent
        -- Tailscale-Funnel-Request header. Only root and this user can enter the directory of the socket Web.serve
        -- opened. For the socket named by `socket`, the kernel reports who connected.
        if opened == "serve" or from_daemon(req, assert(named)) then
          funneled = req.headers["tailscale-funnel-request"] == "?1"
          local from = if funneled then nil else forwarded_from(req) end
          if from ~= nil then
            local who, why = by_daemon(from, if at_named then service else nil end)
            if who == nil then return unasked(req, assert(why)) end
            identity = peer_of(who)
          end
        end
      elseif peer ~= nil and peer.kind == "tcp" and peer.host ~= nil then
        -- With `node`, only its own listeners have peers its map knows. Without `node`, the machine's daemon
        -- identifies peers, except on a stack listener (a node in this process), where the daemon would match whoever
        -- has the same address on its own tailnet.
        local reached: string? = nil
        local nameable = opened ~= "stack"
        if node ~= nil then
          nameable = at ~= nil and node:owns(at)
          funneled = at ~= nil and node:funnels(at)
          if at ~= nil then reached = at.host end
        end
        if nameable then
          local who, why = by_peer(Ip.unmap_text(assert(peer.host)), reached)
          if who == nil then return unasked(req, assert(why)) end
          identity = peer_of(who)
        end
      end
      if funneled then req:set(FUNNEL, true) end
      if identity ~= nil then
        if not host_ok(req) then
          return Response.problem(403, "this host name does not belong to this node")
        end
        if cross_site(req) then
          return Response.problem(403, "a page of another site cannot act as this tailnet visitor")
        end
        req:set(IDENTITY, identity)
        -- The headers middleware sets a nonce (even if empty) on the way in. When it wraps this middleware, it adds
        -- its own framing policy.
        local decided = req:get(Headers.NONCE) ~= nil
        local reply = inner(req)
        return if decided then reply else unframed(reply) end
      elseif required then
        return Response.problem(403, "this is served to the tailnet alone")
      end
      return plain(req)
    end
  end
end

--- Returns whether [`Web.tailnet`] found that Funnel brought `req` from the internet. This is true when the daemon
--- sets the `Tailscale-Funnel-Request` header on a Serve socket, or when `req` arrived on a
--- [`cosmic.tailnet.Node.listen_funnel`] listener of the middleware's `node`. Funneled requests have no identity.
function Tailnet.funnel(req: Types.Request): boolean
  return req:get(FUNNEL) == true
end

--- Returns middleware that responds 403 when a request has no identity or its identity lacks capability `name`
--- (`example.com/cap/admin`). Place it inside [`Web.tailnet`], on the app, a mount, or a route. Grant a capability in
--- the tailnet policy's `grants` with an `app` member naming it:
---
---     { "src": ["group:admins"], "dst": ["tag:web"],
---       "app": { "example.com/cap/admin": [{}] } }
function Tailnet.require_cap(name: string): Types.Middleware
  if name == "" then error("web: require_cap takes a capability's name", 2) end
  return function(inner: Types.Handler): Types.Handler
    return function(req: Types.Request): Types.Response
      local identity = req:get(IDENTITY)
      if identity == nil or identity.caps[name] == nil then
        return Response.problem(403, "this needs the capability " .. name)
      end
      return inner(req)
    end
  end
end

--- Returns where an app behind the daemon's Serve listens: a unix socket in a fresh private directory. The
--- directory has mode 0700, so only the daemon (as root) and this program's user can reach the socket. This
--- creates the directory only. Calling [`put_up`] in the result makes the daemon's site at `port` of `domain` (the
--- node's first name by default) pass every path to the socket.
local function through_serve(client: Tailscale.Client, via: Types.TailnetVia,
                             port: integer, domain?: string): (Reached) | (nil, Failure)
  local dir, why = Fs.mkdtemp("cosmic-serve-")
  if dir == nil then return nil, Failure.within(why, "web: tailnet") end
  -- The socket needs no `mode` of its own. Anyone the directory keeps out cannot reach it, and
  -- [`Net.ServeSpec.listen`] would set the mode of every socket the app listens at. The directory also gives a fresh
  -- path, free of any file from an earlier run.
  local socket = dir .. "/s"
  -- The most a socket's path holds on macOS, less its NUL; Linux holds 107.
  if #socket > 103 then
    local _, _ = Fs.remove_tree(dir)
    return nil, Failure.new("web: tailnet: the socket's path " .. socket .. " is too long for a socket path: set a shorter TMPDIR")
  end
  local spec: Tailscale.ServeSpec = { domain = domain, port = port, funnel = via == "funnel", proxy = "unix:" .. socket }
  return {
    listeners = { Net.unix(socket) },
    certs = nil,
    put_up = function(): (Tailscale.Serving) | (nil, Failure)
      local served, refused = client:serve(spec)
      if served == nil then return nil, Failure.within(refused, "web: tailnet") end
      return served
    end,
    cleanup = function()
      local _, _ = Fs.remove_tree(dir)
    end,
    socket = socket,
  }
end

--- Returns where [`Web.serve`]'s `tailnet` listens and the certificates it presents. By default, it listens on each
--- of the node's tailnet addresses at `o.port` (443). It gets the certificate for `o.domain` (the node's first name
--- by default) from the daemon of `o.client` ([`Tailscale.connect`] by default). Any address the host cannot listen
--- on, such as IPv6 when the kernel has IPv6 off, is left out.
---
--- Returns nil and a Failure if the daemon cannot be queried, the node is not running, the node has no address the
--- host can listen on, or it has no name for a certificate.
---
--- With `o.via` set to "serve" or "funnel", it listens on a private unix socket instead. The daemon serves the node's
--- name and forwards each request. See [`Types.TailnetVia`].
function Tailnet.serving(o: Types.TailnetServe): (Reached) | (nil, Failure)
  local via: Types.TailnetVia = o.via or "listen"
  -- Convert to text: an unchecked caller may pass any value, so do not rely on type narrowing.
  local via_text = tostring(via)
  if via_text ~= "listen" and via_text ~= "serve" and via_text ~= "funnel" then
    error("web: tailnet.via must be listen, serve or funnel", 3)
  end
  local port = o.port or 443
  local least = if via == "listen" then 0 else 1 end
  if math.type(port) ~= "integer" or port < least or port > 65535 then
    error("web: tailnet.port must be from " .. tostring(least) .. " to 65535", 3)
  end
  if via == "funnel" and port ~= 443 and port ~= 8443 and port ~= 10000 then
    error("web: tailnet: Funnel opens ports 443, 8443 and 10000 only", 3)
  end
  local client = o.client
  if client == nil then
    local made, why = Tailscale.connect()
    if made == nil then return nil, Failure.within(why, "web: tailnet") end
    client = made
  end
  local status, why = client:status()
  if status == nil then return nil, Failure.within(why, "web: tailnet") end
  if status.backend_state ~= "Running" then
    return nil, Failure.new("web: tailnet: the node is not running (" .. status.backend_state .. ")")
  end
  local domain = o.domain or status.cert_domains[1]
  if via ~= "listen" then return through_serve(client, via, port, domain) end
  if domain == nil then
    return nil, Failure.new("web: tailnet: the node has no name to get a certificate for: enable HTTPS in the tailnet's DNS settings")
  end
  if #status.addresses == 0 then
    return nil, Failure.new("web: tailnet: the node has no tailnet address")
  end
  local listeners: mut {Net.Address} = {}
  local unlistened: mut {string} = {}
  for _, address in ipairs(status.addresses) do
    -- Probe port 0 to skip addresses the host has no interface for or whose family (such as IPv6) the kernel
    -- disables, so they do not fail the serve. Any other failure is left for the serve at the real port.
    local probe, refused = Net.listen(Net.tcp(address, 0))
    local cause = if probe == nil then sys.errno_name(refused.errno) else "" end
    if probe ~= nil then local _, _ = probe:close() end
    if cause == "EADDRNOTAVAIL" or cause == "EAFNOSUPPORT" then
      unlistened[#unlistened + 1] = tostring(refused)
    else
      listeners[#listeners + 1] = Net.tcp(address, port)
    end
  end
  if #listeners == 0 then
    return nil, Failure.new("web: tailnet: the host cannot listen on any of the node's addresses: " ..
        table.concat(unlistened, "; "))
  end
  return { listeners = listeners, certs = client:certs(domain) }
end

return Tailnet
