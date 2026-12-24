--- Who a request comes from on the tailnet, for an app served to it: the
--- user and node behind the connection, as the machine's tailscaled says,
--- and the capabilities the tailnet policy grants them on this node. The
--- policy is the app's permission system and there is no login: a person
--- on the tailnet is already known.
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
--- [`Web.tailnet`] asks the daemon who the connection's far end is
--- ([`cosmic.tailscale.Client.whois`]) and keeps the result on the request, where
--- [`Web.who`] reads it and [`Web.require_cap`] tests it. It
--- responds by itself:
---
--- - 403 to a request from no node of the tailnet, unless `required` is
---   false, when the request goes on with no identity;
--- - 503 where the daemon cannot be asked, or refuses the app (a 403 of
---   its own), writing why to the app's sink: an app that cannot tell who
---   asks admits nobody.
---
--- The address asked about is the connection's own, never one a header
--- names: `trusted_proxy` moves [`Web.Request.client`], not this. A
--- whois waits as a task of the server's run, so other connections go
--- on meanwhile, and a reply is kept for `cache_ns` per address. A
--- connection from this node's own address has no identity: any process
--- here can make one, a proxy or a Serve or Funnel forward among them.
---
--- Behind `tailscale serve`, the daemon makes the connection, and sets
--- the address that asked last in `X-Forwarded-For`: who asked is its
--- whois of that address, so a tagged node has an identity as a person's
--- has, and the capabilities are those the policy grants it. The header
--- counts at a unix socket alone, since any local process can connect to a
--- loopback port and write it, and at two kinds of socket:
---
--- - the one [`Web.serve`]'s `tailnet = { via = "serve" }` listens at, in
---   a private directory which only root and the program's own user can
---   enter. It files the daemon's Serve configuration itself, and takes
---   it down when the server stops;
--- - the one `socket` names, which a Serve configuration filed outside
---   the app passes requests to (a Tailscale Service's, say). A
---   connection there counts only where the kernel says root or the
---   program's own user made it
---   ([`cosmic.http.server.Request.peer_user`]): one of any other user
---   has no identity, which the app's sink is told once for each such
---   user. A daemon run as a user of its own, or seen from a user
---   namespace that does not map root, is such a user too, and where the
---   program itself runs as 65534 (`nobody`), only root counts.
---
--- A request there with no `X-Forwarded-For` (a process of this machine),
--- from this node's own address, or that Funnel brought has no identity,
--- and where the daemon cannot be asked it is 503. The identity headers
--- the daemon sends (`Tailscale-User-Login` and the rest) are never read.
---
--- With `service` (`svc:hub`), the capabilities at `socket` are those the
--- policy grants at that Service, as a grant whose `dst` is the Service
--- gives them, and not at the node:
---
---     { "src": ["group:admins"], "dst": ["svc:hub"],
---       "app": { "example.com/cap/admin": [{}] } }
---
--- Without `service` they are the node's, so whoever a grant makes an
--- admin of the node or its tag is one of the app: name the Service
--- unless the policy's grants are written for the node. It is not
--- required, since such a policy is a sound one, and a daemon before
--- 1.100 can say no other.
---
--- A reply of the daemon is kept for `cache_ns` (60 seconds), so a
--- capability the policy takes back still counts for up to that long.
--- One is dropped sooner where the daemon has joined another tailnet
--- (`tailscale switch`, a new login), in which the address may be
--- another node's: a request a second or more after the last look (or
--- a sixtieth of `cache_ns`, where that is less) has the daemon say
--- which node this one is, and where that changed every reply is
--- dropped. Where the daemon cannot be asked then, the response is 503,
--- though a reply be kept. A `whois` given in the daemon's place is not
--- asked that.
--- A request that has an identity is also made to a host name of the tailnet
--- (an address, "localhost", one label, a `.ts.net` name, or one of
--- `hosts`; or, where the app sets `trusted_hosts`, one of those alone), or it is 403: a page of another
--- site cannot use the visitor's identity through a name it controls that
--- the browser resolves to this node (DNS rebinding). An unsafe request
--- of such a request must come from this origin, by the `Origin`, `Referer`
--- and `Sec-Fetch-Site` headers, as [`cosmic.web.csrf`]'s Origin layer says
--- (`same-site` counts as cross-site: the nodes of a tailnet share a
--- site); no token is needed, since the identity is not a cookie. A safe
--- request of such a request is 403 too where a page of another site sent
--- it other than by navigating (an EventSource, a fetch, an embed), by
--- `Sec-Fetch-Site` and `Sec-Fetch-Mode`, or by an `Origin` of another host
--- where those are not sent: the identity goes with every request from
--- the visitor's machine, so another site must not open an event stream
--- as the visitor. A link from another site still opens the page.
--- A browser sends the `Sec-Fetch-` headers only over https and to a
--- loopback address. Over plain http, then, a frame, an image or another
--- plain GET of another site cannot be told from a link, and runs: a safe
--- request must change nothing, as anywhere on the web. So that no other
--- site can show the app in a frame, the app's reply to an identity
--- gets `X-Frame-Options: SAMEORIGIN` where it has no such header. Where
--- [`cosmic.web.headers`]'s middleware is around this one, its
--- `frame_options` decides instead.
--- A connection a sandboxed child takes from [`cosmic.net.passage`]
--- whose starter served it with `whois` says who the peer is itself:
--- that whois counts, and no daemon or node is asked. It counts for as
--- long as the connection lasts and is never asked again, so a
--- capability the policy takes back still counts on a connection kept
--- busy, until the starter closes it. The starter decides there what
--- `node`, `whois`, `client`, `socket`, `service` and `cache_ns` decide
--- elsewhere, so those options do nothing for such a connection, and
--- [`Web.tailnet_funnel`] says nothing of it;
--- `required` and `hosts` still do.
--- `via = "funnel"`, or a node's Funnel listener, opens the site to the
--- internet as well. A request
--- through Funnel has no identity; [`Web.tailnet_funnel`] tells it
--- apart, so a public app can set `required = false` and still know who
--- on the tailnet asks.
--- @public

local Failure = require("cosmic.failure")
local Clock = require("cosmic.clock")
local Csrf = require("cosmic.web.csrf")
local Origin = require("cosmic.web.origin")
local Fs = require("cosmic.fs")
local Headers = require("cosmic.web.headers")
local Ip = require("internal.cosmic.ip")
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
    --- Who an address of the tailnet is, by the node's own map, with
    --- the capabilities granted at `at`, the address here it reached (a
    --- Tailscale Service's, where it came in at one).
    whois: function(Node, address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    --- Whether `address`, the listener a connection names, is one of the
    --- node's own listeners: the table itself, not the address it names,
    --- which a socket of the system's may share.
    owns: function(Node, address: Net.Address): boolean
    --- Whether `address`, likewise, is a listener of the node's that
    --- takes what Tailscale Funnel brings from the internet.
    funnels: function(Node, address: Net.Address): boolean
  end

  --- What [`Web.tailnet`] takes; every field is optional.
  record Options
    --- A [`cosmic.tailnet`] node the app is served on (`listening = {
    --- node:listen(80) }`): a request that came in at one of its
    --- listeners is who the node's own map says the connection's address
    --- is, which WireGuard vouches for; one that came in anywhere else
    --- has none. Its capabilities are those granted where it came in: at
    --- a Service's listener ([`cosmic.tailnet.Node.listen_service`]), a
    --- grant whose `dst` is the Service (`svc:hub`) gives them, and one
    --- that names the node or its tag does not. Its replies are not
    --- kept unless `cache_ns` says so, since the map is at hand. A
    --- request the machine's daemon passed on, at `socket` or at
    --- [`Web.serve`]'s own socket, is still who that daemon says
    --- (`whois`, `client`): one app may be served both ways. Without
    --- it, a request that came in at a listener of [`Web.serve`]'s
    --- `listening` (a stack's) has none: the machine's daemon knows
    --- nothing of a stack's addresses.
    --- A connection passed with a whois ([`cosmic.net.passage`]) is who
    --- that says, or nobody, with the capabilities it holds, whatever
    --- `node` is.
    node?: Tailnet.Node
    --- Asks who an address is, with the capabilities granted at
    --- `service` where one is given: a client's
    --- [`cosmic.tailscale.Client.whois`] by default, of `client` or
    --- [`Tailscale.connect`]'s daemon. Given, it is how a test stands in
    --- for the daemon, or a program puts a cache of its own in front;
    --- with `service`, such a function must pass it on, or the node's
    --- capabilities stand in for the Service's.
    whois?: function(address: string, service?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    --- The daemon to ask (`Tailscale.connect({ socket = path })`), in
    --- place of [`Tailscale.connect`]'s own; not with `whois`.
    client?: Tailscale.Client
    --- Respond 403 to a request with no identity (true); false lets it
    --- through with none.
    required?: boolean
    --- The path of a unix socket a Serve configuration filed outside the
    --- app passes requests to (a Tailscale Service's): who a request that
    --- comes in at it is comes from the daemon's whois of its last
    --- `X-Forwarded-For` entry, and is nobody where a user other than
    --- root and this program's own connected. It is the path exactly as
    --- the listener names it. See the module's description.
    socket?: string
    --- The Tailscale Service (`svc:hub`) whose socket `socket` is: the
    --- capabilities of a request there are those the policy grants at
    --- the Service, not at the node, whose grants count without it. Needs
    --- `socket`, and a daemon of 1.100 or later (an older one is 503).
    service?: string
    --- How long a reply of the daemon is kept for its address, in
    --- nanoseconds (60 seconds, and 0 for the replies of `node`); 0
    --- keeps none. A failure is never kept.
    cache_ns?: integer
    --- Host names besides an address, "localhost", a name of one label (a
    --- MagicDNS short name) and a `.ts.net` name that a request with an
    --- identity may be made to, in lowercase; any other 403s. Where the app
    --- sets `trusted_hosts`, those are the only hosts it may be made to, and
    --- this is ignored.
    hosts?: {string}
  end
end

--- The key a request's identity is kept under.
local IDENTITY: Types.Key<Tailnet.Identity> = Identities.TAILNET

--- The key that marks a request Funnel brought from the internet.
local FUNNEL: Types.Key<boolean> = Request.key("tailnet.funnel")

--- The most addresses a cache holds. A full one drops the replies that
--- stopped counting, and starts again where that frees less than a
--- quarter of it, so that it is not swept on every reply.
local CACHE_ENTRIES <const> = 4096

--- A reply of the daemon, and when it stops counting.
local record Kept
  who: Tailscale.WhoIs | false
  until_ns: integer
end

--- The replies kept for some addresses, and how many.
local record Cache
  mut entries: mut {string: Kept}
  mut held: integer
end

--- A passed connection's whois: the text its starter wrote, and what it holds.
local record Told
  text: string
  who: Tailscale.WhoIs
end

--- The whois a request's connection was passed with ([`Tailscale.whois_decode`]
--- of `text`), decoded once for the connection: kept under `peer`, the one
--- table the server gives every request of it, and dropped with that. The
--- text is compared too, so a table shared by two connections names each
--- by its own. A text that holds no whois is not kept.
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

--- `cache` with room for one more address at `now`.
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

--- The identity a whois reply names.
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

--- A question put to the daemon, or to what stands in for it: who an
--- address is, with the capabilities granted at a second name.
local type Whois = function(address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)

--- Which node the daemon is ([`Tailscale.Client.self_key`]).
local type SelfKey = function(): (string) | (nil, Failure)

--- The questions put to `given`, or to [`Tailscale.connect`]'s daemon,
--- made on the first call, so an app that never meets a request asks for
--- no daemon.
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

--- A look at which node the daemon is, under way: what the requests that
--- came meanwhile wait on, and what it came to.
local class Looking
  done: Poll.Notifier
  began_ns: integer
  --- It said which node.
  mut settled: boolean
  --- Why it could not. Neither where the request that looked was ended or
  --- cancelled first.
  mut failure?: Failure
  mut over: boolean

  function __close(self)
    self.over = true
    self.done:notify_all()
  end
end

--- `whois`, each reply kept for `cache_ns` under its address and `at`
--- (a Service's name, or the address here the peer reached), whose
--- capabilities are its own. With `self_key`, no reply is kept past a
--- change of the node it names, noticed by the first request
--- `look_ns` after the last look, nor one after which the daemon was
--- another node than at the last look. Not told apart is a daemon that
--- switched away since that look and back in the moment between its reply
--- and its key. The requests that come during a look share it.
local function keeping(whois: Whois, cache_ns: integer, self_key?: SelfKey): Whois
  if cache_ns == 0 then return whois end
  -- Peers and strangers apart, so that addresses off the tailnet,
  -- which anyone has many of, never push a peer's reply out.
  local peers: Cache = { entries = {}, held = 0 }
  local strangers: Cache = { entries = {}, held = 0 }
  local look_ns = math.min(cache_ns // 60, Clock.seconds(1))
  local node_key = ""
  local seen_ns: integer? = nil
  -- Counts the nodes this daemon has been: a reply asked for under one
  -- is not kept under the next.
  local turn = 0
  -- Counts the replies that came from another node than the last look saw.
  local doubts = 0
  -- Asks which node the daemon is, and drops what is kept where it is
  -- another. False where a doubt came meanwhile: the daemon may have been
  -- asked before it.
  local function looked(look: SelfKey): (boolean) | (nil, Failure)
    local now, doubted = Clock.monotonic_ns(), doubts
    local found, why = look()
    if found == nil then return nil, why end
    if doubted ~= doubts then return false end
    -- A later look has ended first.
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
  -- [`looked`], where the last look is `look_ns` old: by one request for
  -- all that come within `look_ns` of its begin.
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
          -- A cancel is this request's, not the daemon's: one that waits looks itself.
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
      -- A stranger's reply carries no key, so it takes a look of its own.
      local key = if who ~= false then who.self_key else self_key() end
      if key ~= node_key then
        -- The daemon is another node than the last look saw: the next request looks.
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

--- The middleware that finds who each request comes from: see the module's
--- description.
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
  -- Who a direct connection is from: the node's map where there is one,
  -- the second argument then the address here the peer reached. Kept
  -- apart from the daemon's replies, which may be of another tailnet.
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
  -- Whether the Host a request with an identity was made to is a name of
  -- this node: DNS rebinding makes a name of another site reach it.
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
  -- The 503 for a request whose sender the daemon could not be asked
  -- about, `why` saying why in the app's sink.
  local function unasked(req: Types.Request, why: Failure): Types.Response
    local sink = req.app.spec.sink
    if sink ~= nil then sink:line("tailnet: " .. tostring(why)) end
    return Response.problem(503, "who this request is from cannot be told")
  end
  -- Whether root, as the daemon runs, or this program's own user made
  -- the connection at the socket `path`; the sink is told of another
  -- user once, however often they try.
  local told: mut {string: boolean} = {}
  local me: integer? = sys.geteuid()
  -- In a user namespace every user it does not map reads as 65534, this
  -- program's too where it is one, so that id tells nobody apart.
  if me == 65534 then me = nil end
  local function from_daemon(req: Types.Request, path: string): boolean
    local uid = req.raw.peer_user
    if uid ~= nil and (uid == 0 or uid == me) then return true end
    local whom = if uid ~= nil then "user " .. tostring(uid) else "a user the system does not name" end
    local sink = req.app.spec.sink
    if sink ~= nil and told[whom] ~= true then
      told[whom] = true
      sink:line("tailnet: " .. whom .. " connected to " .. path ..
          ", neither root nor this program's user, so its requests name nobody: tailscaled must run as one of them")
    end
    return false
  end
  -- The address the daemon's Serve says the request came from, in the
  -- X-Forwarded-For it sets over any a client sent (its last entry), or
  -- nil where there is none, or it is no address: the daemon sets one
  -- bare address, so anything else is no peer's.
  local function forwarded_from(req: Types.Request): string?
    local list = req.headers["x-forwarded-for"]
    if list == nil then return nil end
    local last = String.trim(list:match("^.*,(.*)$") or list)
    return if Ip.address(last) ~= nil then Ip.unmap_text(last) else nil end
  end
  -- The identity `who` gives; none for no peer, or this node's own
  -- address, which is any process here and not its owner.
  local function peer_of(who: Tailscale.WhoIs | false): Tailnet.Identity?
    if who == false or who.own then return nil end
    return of_whois(who)
  end
  -- `reply`, which only a page of this origin may show in a frame, unless it says who may.
  local function unframed(reply: Types.Response): Types.Response
    if Response.header(reply, "X-Frame-Options") ~= nil then return reply end
    local out = Response.copy(reply)
    Response.set_header(out, "X-Frame-Options", "SAMEORIGIN")
    return out
  end
  return function(plain: Types.Handler): Types.Handler
    -- Through Serve the app sees http where the browser used https, so a
    -- browser's own Origin is taken by its host, whatever the scheme; the
    -- Sec-Fetch-Site of such a request still must not be another site.
    local function same_host(req: Types.Request): boolean
      local from = req.headers["origin"]
      local site = req.headers["sec-fetch-site"]
      if from == nil or (site ~= nil and site:lower() ~= "same-origin") then return false end
      local normal = Origin.normalize(from)
      local here = Origin.of_request(req)
      if normal == nil or here == nil then return false end
      return normal:gsub("^https?://", "") == here:gsub("^https?://", "")
    end
    -- Whether a page of another site sent `req` other than by navigating
    -- the top document to it: a fetch, an EventSource, a frame or an embed,
    -- which carries the visitor's identity, since that is the address it
    -- comes from and no cookie a browser could withhold. Fetch metadata says
    -- so: a `Sec-Fetch-Site` of another site (`same-site` too, as the nodes
    -- of a tailnet share one) that is not a `navigate` of a `document`. A
    -- browser that sends none sends `Origin` on a GET only from script, so
    -- one of another host says the same. Its frames and images say nothing
    -- (`unframed`).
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
        -- A connection the starter handed over (cosmic.net.passage),
        -- saying who the peer is: a sandboxed child has no daemon or
        -- node to ask, and the starter, which holds the tailnet, asked.
        if passed ~= "null" then
          local who, why = decoded(passed, peer)
          if who == nil then return unasked(req, why) end
          identity = of_whois(who)
        end
      elseif opened == "serve" or at_named then
        -- A socket the daemon's Serve passes requests to. The daemon
        -- deletes a client's Tailscale-Funnel-Request. Only root and this
        -- user can enter the directory of the one Web.serve opened; at
        -- the one `socket` names, the kernel says who connected.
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
        -- With `node`, only its own listeners name a peer its map knows.
        -- Without, the machine's daemon does, but at no stack's listener
        -- (a node of this process): it would name whoever has the same
        -- address on its own tailnet.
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
          return Response.problem(403, "this host name is not one of this node's")
        end
        if cross_site(req) then
          return Response.problem(403, "a page of another site cannot act as this tailnet visitor")
        end
        req:set(IDENTITY, identity)
        -- The headers middleware gives a request a nonce, if an empty one, on the way in: one around this adds its own.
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

--- Whether [`Web.tailnet`] found that Funnel brought `req` from the
--- internet: as the daemon's `Tailscale-Funnel-Request` header says at a
--- socket its Serve passes requests to, or because it came in at a
--- [`cosmic.tailnet.Node.listen_funnel`] of the middleware's `node`. Such
--- a request has no identity.
function Tailnet.funnel(req: Types.Request): boolean
  return req:get(FUNNEL) == true
end

--- Middleware that responds 403 to a request whose identity lacks the
--- capability `name` (`example.com/cap/admin`), or that has none: put it
--- inside [`Web.tailnet`], on the app, a mount or a route. A capability is
--- granted in the tailnet policy's `grants`, with an `app` member naming it:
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

--- Where an app served through the daemon's Serve listens: a unix
--- socket of a fresh private directory (mode 0700, so the daemon, as
--- root, and the program's own user alone can reach it), which the
--- daemon's site at `port` of `domain` (the node's first name by
--- default) passes every path to.
local function through_serve(client: Tailscale.Client, via: Types.TailnetVia,
                             port: integer, domain?: string): (Reached) | (nil, Failure)
  local dir, why = Fs.mkdtemp("cosmic-serve-")
  if dir == nil then return nil, Failure.within(why, "web: tailnet") end
  -- The socket needs no `mode` of its own: nobody the directory keeps
  -- out reaches it, and [`Net.ServeSpec.listen`] would set the mode of
  -- every socket the app listens at. The directory also makes the path
  -- a fresh one, which no file left by an earlier run holds.
  local socket = dir .. "/s"
  -- The most a socket's path holds on macOS, less its NUL; Linux holds 107.
  if #socket > 103 then
    local _, _ = Fs.remove_tree(dir)
    return nil, Failure.new("web: tailnet: the socket's path " .. socket .. " is longer than a socket's path may be: set a shorter TMPDIR")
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

--- Where [`Web.serve`]'s `tailnet` listens, and the certificates it
--- presents: each of the node's tailnet addresses at `o.port` (443), and
--- the certificate of `o.domain`, the node's first name by default,
--- from the daemon of `o.client`, [`Tailscale.connect`]'s by default.
--- An address the host cannot listen at (an IPv6 one where the kernel
--- has IPv6 off) is left out. Nil and a Failure where the daemon cannot
--- be asked, the node is not running, or it has no address the host can
--- listen at or no name to get a certificate for.
--- With `o.via` "serve" or "funnel", it listens at a private unix
--- socket instead, and the daemon serves the node's name, passing each
--- request on: see [`Types.TailnetVia`].
function Tailnet.serving(o: Types.TailnetServe): (Reached) | (nil, Failure)
  local via: Types.TailnetVia = o.via or "listen"
  -- Read as text: a caller the checker does not read may pass any value, and no narrowing of it is taken as proved.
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
    -- An address the host has no interface for, or of a family the
    -- kernel has off (IPv6), is left out so it does not fail the serve:
    -- a listen at its port 0 tells. Any other failure is the serve's to
    -- meet, at the real port.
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
    return nil, Failure.new("web: tailnet: the host can listen at none of the node's addresses: " ..
        table.concat(unlistened, "; "))
  end
  return { listeners = listeners, certs = client:certs(domain) }
end

return Tailnet
