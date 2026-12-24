--- A proxy into a tailnet: one port that takes HTTP CONNECT, plain HTTP
--- to an absolute `http://` URL and SOCKS5, and reaches each target
--- through a [`cosmic.tailnet`] node of this process. A machine with no
--- Tailscale of its own (no root, no TUN device, no change to its routes
--- or DNS) reaches the tailnet through it: a browser by a proxy setting
--- or the PAC file the proxy serves, a command line by `curl -x`,
--- `ssh -o ProxyCommand` or `ALL_PROXY`. `cosmic tailscale proxy` runs one.
---
---     Poll.run(function()
---       local node = assert(Tailnet.start{ hostname = "laptop-proxy", state = dir })
---       assert(Net.serve{
---         listeners = { Net.tcp("127.0.0.1", 1080) },
---         serve = function(conn: Net.Conn)
---           Proxy.serve(conn, { dial = Proxy.tailnet(node), pac = function(): string
---             return Proxy.pac("127.0.0.1:1080", Proxy.suffix(node))
---           end })
---         end,
---       })
---     end)
---
--- Each connection is read as its first byte says: 5, SOCKS5's version,
--- is SOCKS5, and any other byte HTTP. The requests are read as the
--- sandbox relay ([`cosmic.sandbox`]) reads its own, and a refusal names
--- why. A target is a host and a port: a MagicDNS name of the
--- tailnet (`wiki.example.ts.net`, or `wiki` under the node's own
--- suffix), a Tailscale Service's name, or an address of the tailnet.
--- [`Proxy.tailnet`] dials only those: the proxy carries nothing to the
--- internet, so a browser that sends it everything reaches only the
--- tailnet. Told that its node has an exit node
--- ([`Tailnet.Node.use_exit_node`]), it dials public hosts through that
--- one too, and never by the machine's own network. `GET /proxy.pac` asked of the proxy itself, not through it,
--- gets [`Options.pac`]: a PAC file that sends the tailnet's names and
--- addresses to the proxy and the rest direct.
--- `GET /status` gets [`Options.status`]: how the tailnet is reached
--- ([`Proxy.report`]). `GET http://<the node's own name>/` made through
--- the proxy gets [`Options.home`]: the tailnet's home page
--- ([`Proxy.home`]).
---
--- With [`Options.password`] every connection presents it before
--- anything else: a CONNECT or plain request as the password of a Basic
--- `Proxy-Authorization` (any user name), and SOCKS5 by RFC 1929's
--- username and password (any user name), the only method then offered.
--- The PAC file is served all the same: a browser fetches it with no
--- credential, and it holds none, only the tailnet's suffix. Without one,
--- whoever reaches the port acts as the node's user on the tailnet:
--- listen on the loopback alone.
---
--- Both pages are served to a request whose `Host` is a numeric address
--- or `localhost`, and not to another site's page: a request by any other
--- name gets a 421, and another site's script or fetch a 403.
---
--- The target's own protocol runs end to end through the tunnel: TLS to
--- a service's ts.net name is between the client and the service, and
--- the proxy reads none of it. A plain HTTP request carries one exchange,
--- its response told to close the connection.
--- @public

local Address = require("cosmic.relay.address")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Front = require("internal.cosmic.proxy_front")
local Tunnel = require("internal.cosmic.tunnel")
local Hash = require("cosmic.hash")
local Html = require("cosmic.html")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local type Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local type Tailnet = require("cosmic.tailnet")
local type TsNode = require("cosmic.tailscale.node")
local Wire = require("internal.cosmic.relay_wire")

local record Proxy
  --- Connects to `host` (a name or a numeric address, as the request
  --- wrote it) at `port`, waiting at most `timeout_ns`: the connection,
  --- or nil and a [`Failure`] whose message the client is shown.
  type Dial = function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)

  --- What [`Proxy.tailnet`] dials through: a [`cosmic.tailnet`] node, or
  --- a test's stand-in.
  interface Node
    --- The address of a name of the tailnet, as [`Tailnet.Node.lookup`].
    lookup: function(Node, name: string): string?
    --- Connects over the tailnet, as [`Tailnet.Node.dial`].
    dial: function(Node, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
  end

  --- What [`Proxy.tailnet`] dials beside the names its node's map holds.
  record Reach
    --- The tailnet's MagicDNS suffix ([`Proxy.suffix`]), "" while it is
    --- not known.
    suffix?: function(): string
    --- Public hosts too, for a node that has an exit node.
    exit?: boolean
  end

  --- How long each wait may last, in nanoseconds; a nil field takes its
  --- default.
  record Timeouts
    --- A request (and its credential) to be read whole, from the
    --- connection's start, and a SOCKS5 request once its credential has
    --- passed (10 seconds).
    head_ns?: integer
    --- A connection to the target to be made (15 seconds): a peer
    --- reached first through DERP takes a handshake or two.
    connect_ns?: integer
    --- No byte in either direction of a tunnel (1 hour): a browser
    --- holds a connection to a page open while it is shown.
    idle_ns?: integer
  end

  --- What [`Proxy.serve`] takes.
  record Options
    --- How a target is reached: [`Proxy.tailnet`] of a node.
    dial: Dial
    --- The password every connection must present, 1 to 255 bytes (255
    --- is the most RFC 1929 carries); nil to ask for none.
    password?: string
    --- The PAC file served at `GET /proxy.pac` ([`Proxy.pac`]), with no
    --- password asked, to a client that names this proxy by a numeric
    --- address or `localhost`; nil for none.
    pac?: function(): string
    --- Where a line goes for each connection refused or failed, never
    --- holding a credential; nil for none.
    log?: function(line: string)
    --- The status page served at `GET /status` ([`Proxy.report`]), behind
    --- the password where there is one; nil for none.
    status?: function(): string
    --- The home page ([`Proxy.home`]) served to a plain HTTP request
    --- made through the proxy for a name `own` takes (the proxy node's
    --- own, `http://laptop/`), behind the password as any request
    --- through it; nil for none.
    home?: function(): string
    --- Whether a host asked of the proxy is its own, whose `home` it
    --- serves rather than dial it; nil for none.
    own?: function(host: string): boolean
    --- What the proxy has done, counted across its connections: one
    --- [`Stats`] given to each [`Proxy.serve`]; nil to count nothing.
    stats?: Stats
    --- The waits' lengths.
    timeouts?: Timeouts
  end

  --- What a proxy has done, which [`Proxy.serve`] counts as it goes.
  record Stats
    --- Tunnels open now.
    mut open: integer
    --- Tunnels made in all.
    mut served: integer
    --- Requests refused, or whose target could not be reached, as the
    --- log tells them: not a request yet to send its password.
    mut refused: integer
    --- Bytes carried from clients to targets.
    mut up: integer
    --- Bytes carried from targets back to clients.
    mut down: integer
  end
end

local HEAD_NS <const> = Clock.seconds(10)
local CONNECT_NS <const> = Clock.seconds(15)
local IDLE_NS <const> = Clock.hours(1)
--- The most bytes read at once, and the most a request may take.
local CHUNK <const> = 16384
--- The realm of the password asked for.
local REALM <const> = "cosmic tailscale proxy"
local target <const> = Ip.authority
local send <const> = Front.send
--- What [`Proxy.tailnet`] says of an address that is neither the
--- tailnet's, nor public, nor local, where its node has an exit node.
local NOT_CARRIED <const> = "no exit node carries it"
--- The `code` of that refusal, and the HTTP status that tells it to
--- [`Proxy.through`], which no other answer of the proxy has.
local NOT_CARRIED_CODE <const> = -421
local NOT_CARRIED_STATUS <const> = 421
--- An address no host has (RFC 5737), which [`Proxy.carries_out`] asks for.
local NO_HOST <const> = "192.0.2.1"
--- What a refusal of [`Proxy.tailnet`] says.
local OUTSIDE <const> = "the proxy reaches the tailnet alone"
--- The `code` of such a refusal ([`Proxy.is_outside`]): below 0, as no HTTP status is, so a dial that failed
--- on an HTTP answer of 403 is not taken for it, and its host dialed on the machine's own network ([`Proxy.or_direct`]).
local OUTSIDE_CODE <const> = -403
--- The ranges of Tailscale's addresses, as [`cosmic.tailnet`] reads them.
local TAILSCALE_V4 <const> = assert(Ip.prefix("100.64.0.0/10"))
local TAILSCALE_V6 <const> = assert(Ip.prefix("fd7a:115c:a1e0::/48"))
--- Of those, 4via6: a subnet router's way to the hosts of its routes,
--- which the node does not take (see the TODO below).
local VIA6 <const> = assert(Ip.prefix("fd7a:115c:a1e0:b1a::/64"))

--- Whether `address`, a numeric address, is one of the tailnet's.
local function on_tailnet(address: string): boolean
  local bytes = Packet.address(address)
  if bytes == nil then return false end
  return Ip.contains(TAILSCALE_V4, bytes) or (Ip.contains(TAILSCALE_V6, bytes) and not Ip.contains(VIA6, bytes))
end

--- The addresses of this machine and of the networks it is on.
local LOCAL <const>: {Ip.Prefix} = (function(): {Ip.Prefix}
  local out: mut {Ip.Prefix} = {}
  for _, cidr in ipairs({
      "0.0.0.0/8", "10.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "::/127", "fe80::/10",
      "fc00::/7",
  }) do
    out[#out + 1] = assert(Ip.prefix(cidr))
  end
  return out
end)()

--- Whether `host` is this machine's or its own network's to name: a
--- loopback, link-local or private address, or a name of one label or
--- under `localhost` or `local`. A number of one label (`134744072`) is
--- not, as a resolver may read a public address in it.
local function is_local(host: string): boolean
  local bytes = Packet.address(host)
  if bytes ~= nil then
    for _, prefix in ipairs(LOCAL) do
      if Ip.contains(prefix, bytes) then return true end
    end
    return false
  end
  local name = host:lower():gsub("%.+$", "")
  if name:find(".", 1, true) ~= nil then
    return name:find("%.localhost$") ~= nil or name:find("%.local$") ~= nil
  end
  return name:find("^%d+$") == nil and name:find("^0x%x*$") == nil and name:find(":", 1, true) == nil
end

-- TODO: subnet routes (a peer's advertised ranges, and their 4via6
-- addresses) and names the tailnet's own DNS servers answer (split DNS)
-- are refused; waits on [`cosmic.tailnet`] taking subnet routes and
-- resolving through those servers (its own TODOs).

--- Dials through `node` the targets of its tailnet alone: a name its map
--- holds ([`Tailnet.Node.lookup`]) or a numeric address in Tailscale's
--- ranges (100.64.0.0/10, fd7a:115c:a1e0::/48, but 4via6). Any other is refused
--- with a [`Failure`] saying so ([`Proxy.is_outside`]), before a packet
--- is sent. A name under `reach.suffix` that the map lacks
--- is no such refusal: the tailnet's to name, it is reached no other way.
---
--- With `reach.exit` true, every other host is dialed through `node` as
--- well, but this machine and its own network: a loopback, link-local or
--- private address, a name of one label, or one under `localhost` or
--- `local`. Those alone are then [`Proxy.is_outside`], so that no public
--- host is reached around the exit node ([`Proxy.or_direct`]) while that
--- one is away.
function Proxy.tailnet(node: Proxy.Node, reach?: Proxy.Reach): Proxy.Dial
  local suffix = if reach ~= nil then reach.suffix else nil end
  local exit = reach ~= nil and reach.exit == true
  return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local address = node:lookup(host)
    if address == nil then
      -- The tailnet's own to name, so never looked for elsewhere.
      local tail = if suffix ~= nil then suffix() else "" end
      local name = host:lower():gsub("%.+$", "")
      if tail ~= "" and (name == tail or name:sub(-#tail - 1) == "." .. tail) then
        return nil, Failure.new("no node or service of the tailnet is named " .. host)
      end
      if exit and not is_local(name) then
        return node:dial(host, port, { timeout_ns = timeout_ns })
      end
      return nil, Failure.coded(host .. " is no name of the tailnet (" .. OUTSIDE .. ")", OUTSIDE_CODE)
    end
    if not on_tailnet(address) and not (exit and Address.refused(address, {}) == "") then
      if exit and not is_local(address) then
        return nil, Failure.coded(address .. " is not public: " .. NOT_CARRIED, NOT_CARRIED_CODE)
      end
      return nil, Failure.coded(address .. " is no address of the tailnet (" .. OUTSIDE .. ")", OUTSIDE_CODE)
    end
    return node:dial(address, port, { timeout_ns = timeout_ns })
  end
end

--- The MagicDNS suffix of `node`'s tailnet (`example.ts.net`): its own
--- name past the first label, or the name where it has one label alone,
--- as [`Tailnet.Node.lookup`] reads it. "" before its first map.
function Proxy.suffix(node: Tailnet.Node): string
  local map = node:netmap()
  if map == nil then return "" end
  local own = map.self.name:lower():gsub("^%.+", ""):gsub("%.+$", "")
  return own:match("^[^.]+%.(.+)$") or own
end

--- The node's own name of one label, as control named it (`laptop`, or
--- `laptop-1` where the name was taken); `fallback` before its first map.
function Proxy.own_name(node: Tailnet.Node, fallback: string): string
  local map = node:netmap()
  if map == nil then return fallback:lower() end
  return map.self.name:lower():gsub("%.+$", ""):match("^[^.]+") or fallback:lower()
end

--- Whether `host`, as a client asks it of the proxy (any case, a final
--- dot or not), is the node's own name, of one label or full; false
--- before its first map.
function Proxy.own(node: Tailnet.Node, host: string): boolean
  local map = node:netmap()
  if map == nil then return false end
  local full = map.self.name:lower():gsub("%.+$", "")
  local name = host:lower():gsub("%.+$", "")
  return name ~= "" and (name == full or name == full:match("^[^.]+"))
end

--- The names of one label the tailnet answers under the node's own
--- suffix ([`Proxy.suffix`]), sorted: each node's of the map (`hub`
--- for `hub.example.ts.net`) and each Tailscale Service's. None
--- before the node's first map.
function Proxy.names(node: Tailnet.Node): {string}
  local map = node:netmap()
  if map == nil then return {} end
  local tail = "." .. Proxy.suffix(node)
  local seen: mut {string: boolean} = {}
  local function add(full: string)
    local name = full:lower():gsub("%.+$", "")
    if #tail > 1 and #name > #tail and name:sub(-#tail) == tail then
      local label = name:sub(1, #name - #tail)
      if label:find(".", 1, true) == nil then seen[label] = true end
    end
  end
  for _, n in ipairs({ map.self, table.unpack(map.peers) }) do
    add(n.name)
  end
  local dns = map.dns
  local records = if dns ~= nil then Json.array_of(dns["ExtraRecords"]) else nil end
  for _, v in ipairs(records or {}) do
    local r = Json.object_of(v)
    local name = if r ~= nil then r["Name"] else nil end
    if name is string then add(name) end
  end
  local out: mut {string} = {}
  for name in pairs(seen) do
    out[#out + 1] = name
  end
  table.sort(out)
  return out
end

--- A PAC file that sends to the proxy at `proxy` (`127.0.0.1:1080`) a
--- request to a name under `suffix` (`example.ts.net`; none where ""),
--- to a name of one label (`hub`, which the proxy looks up under the
--- tailnet's suffix as it dials), or to an address of the tailnet,
--- written as a number, and every other request direct. A name of one
--- label the tailnet lacks, an intranet's, so reaches the proxy, which
--- refuses it; `localhost` goes direct. It never resolves a name: a browser's
--- `isInNet` would look up every host it is asked of.
function Proxy.pac(proxy: string, suffix: string): string
  local lines: mut {string} = {
    "function FindProxyForURL(url, host) {",
    "  host = host.toLowerCase().replace(/\\.$/, \"\");",
  }
  if suffix ~= "" then
    local quoted = suffix:lower():gsub("[^%w.-]", "")
    lines[#lines + 1] = ("  if (host === %q || dnsDomainIs(host, %q)) return %q;"):format(quoted, "." .. quoted,
      "PROXY " .. proxy)
  end
  -- Neither `localhost` nor an IPv6 address, which has no dot either.
  lines[#lines + 1] = ("  if (isPlainHostName(host) && host !== \"localhost\" && host.indexOf(\":\") < 0) return %q;")
    :format("PROXY " .. proxy)
  lines[#lines + 1] = ("  if (/^100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.[0-9]+\\.[0-9]+$/.test(host)) return %q;")
    :format("PROXY " .. proxy)
  lines[#lines + 1] = ("  if (/^\\[?fd7a:115c:a1e0:/.test(host)) return %q;"):format("PROXY " .. proxy)
  lines[#lines + 1] = "  return \"DIRECT\";"
  lines[#lines + 1] = "}"
  return table.concat(lines, "\n") .. "\n"
end

--- A PAC file for the proxy at `proxy` of a node that has an exit node:
--- every request goes to the proxy but those to `localhost`, to names
--- under it or `local`, and to a loopback, link-local or private address
--- written as a number.
function Proxy.pac_all(proxy: string): string
  return table.concat({
    "function FindProxyForURL(url, host) {",
    "  host = host.toLowerCase().replace(/\\.$/, \"\");",
    "  if (/(^|\\.)localhost$|\\.local$/.test(host) || /^(127|10|169\\.254|192\\.168|172\\.(1[6-9]|2[0-9]|3[01]))\\.[0-9.]+$/.test(host) ||",
    "    /^\\[?(::1\\]?$|fe[89ab][0-9a-f]:|(?!fd7a:115c:a1e0:)f[cd][0-9a-f]{2}:)/.test(host)) return \"DIRECT\";",
    ("  return %q;"):format("PROXY " .. proxy),
    "}",
  }, "\n") .. "\n"
end

--- `text` with HTML's special characters escaped.
local function html(text: string): string
  return Html.raw(Html.escape(text))
end

--- `n` bytes in words: `512 B`, `1.5 KB`, `20.0 MB`.
local function bytes(n?: integer): string
  if n == nil then return "-" end
  if n < 1024 then return tostring(n) .. " B" end
  if n < 1024 * 1024 then return ("%.1f KB"):format(n / 1024) end
  if n < 1024 * 1024 * 1024 then return ("%.1f MB"):format(n / (1024 * 1024)) end
  return ("%.1f GB"):format(n / (1024 * 1024 * 1024))
end

--- How long a status page waits for each peer's pong.
local PING_NS <const> = Clock.seconds(2)

--- The proxy's status page, as text: `node` itself (its name, addresses,
--- home DERP region, state and health), what `stats` counted, and each
--- peer, the peers WireGuard holds a session with first: the path its
--- datagrams take (`direct ip:port`, or `derp <region>` through its
--- home region; `idle, home derp <region>` with no session), a round
--- trip measured now by a disco ping and the path its pong came by (of
--- the peers with a session alone, all at once, each waiting at most
--- 2 s: `-` where none came; a direct pong may move the peer's path
--- there), the bytes received from it and sent to it, and its last
--- handshake. Runs in a task of [`Poll.run`].
function Proxy.report(node: Tailnet.Node, stats?: Proxy.Stats): string
  local status = node:status()
  if status == nil then return "no status\n" end
  local lines: mut {string} = {}
  local own = status.self
  local name = if own ~= nil then own.dns_name else "?" end
  local home = if own ~= nil and own.relay ~= "" then own.relay else "none yet" end
  lines[#lines + 1] = ("%s %s, %s, home DERP region %s"):format(name, table.concat(status.addresses, " "),
    status.backend_state, home)
  lines[#lines + 1] = "health: " .. (if #status.health == 0 then "ok" else table.concat(status.health, "; ") end)
  if stats ~= nil then
    lines[#lines + 1] = ("proxy: tunnels open %d, made %d, refused or failed %d; up %s, down %s"):format(stats.open,
      stats.served, stats.refused, bytes(stats.up), bytes(stats.down))
  end
  local peers: mut {TsNode.Peer} = {}
  for _, p in ipairs(status.peers) do
    peers[#peers + 1] = p
  end
  table.sort(peers, function(a: TsNode.Peer, b: TsNode.Peer): boolean
    if a.active ~= b.active then return a.active end
    return a.dns_name < b.dns_name
  end)
  -- Each peer with a session is pinged in a task of its own, so the page
  -- waits for the slowest alone.
  local rtt: mut {string: string} = {}
  local pings: mut {Poll.Task} = {}
  for _, p in ipairs(peers) do
    local address = p.addresses[1]
    if p.active and address ~= nil then
      pings[#pings + 1] = Poll.spawn(function()
        local pong, _ = node:ping(address, "disco", PING_NS)
        if pong ~= nil then
          local via = if pong.endpoint ~= nil then "direct" else "derp" end
          rtt[p.id] = ("%d ms %s"):format(pong.latency_ns // Clock.ms(1), via)
        end
      end)
    end
  end
  for _, task in ipairs(pings) do
    local _, _ = task:join()
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = ("%-40s %-6s %-26s %-14s %-10s %-10s %s"):format("peer", "online", "path", "rtt", "received",
    "sent", "handshake")
  for _, p in ipairs(peers) do
    local path = "-"
    if p.direct ~= "" then
      path = "direct " .. p.direct
    elseif p.relay ~= "" then
      path = (if p.active then "derp " else "idle, home derp " end) .. p.relay
    end
    local ping = if p.active then rtt[p.id] or "-" else "" end
    lines[#lines + 1] = ("%-40s %-6s %-26s %-14s %-10s %-10s %s"):format(p.dns_name, if p.online then "yes" else "no" end,
      path, ping, bytes(p.rx_bytes), bytes(p.tx_bytes), p.last_handshake or "-")
  end
  return table.concat(lines, "\n") .. "\n"
end

--- The proxy's home page, as HTML: a link to each name of one label the
--- tailnet answers ([`Proxy.names`]), `http://<name>/`, which a browser
--- given the proxy's PAC file reaches through it, then the status page
--- ([`Proxy.report`]). Runs in a task of [`Poll.run`].
function Proxy.home(node: Tailnet.Node, stats?: Proxy.Stats): string
  local links: mut {string} = {}
  for _, name in ipairs(Proxy.names(node)) do
    local shown = html(name)
    links[#links + 1] = ('<li><a href="http://%s/">%s</a></li>'):format(shown, shown)
  end
  return table.concat({
    "<!DOCTYPE html>",
    '<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">',
    "<title>tailnet</title>",
    "<style>body{font:15px system-ui,sans-serif;margin:2em;max-width:70em}ul{columns:14em;padding:0}" ..
      "li{list-style:none;margin:.2em 0}pre{font-size:12px;overflow-x:auto}</style></head><body>",
    "<h1>tailnet</h1>",
    "<ul>" .. table.concat(links) .. "</ul>",
    "<h2>status</h2>",
    "<pre>" .. html(Proxy.report(node, stats)) .. "</pre>",
    "</body></html>",
    "",
  }, "\n")
end

--- One connection's settings, each chosen.
local record Run
  dial: Proxy.Dial
  --- What a request is held to, the password among it.
  terms: Front.Terms
  pac?: function(): string
  status?: function(): string
  home?: function(): string
  own?: function(host: string): boolean
  stats: Proxy.Stats
  log: function(line: string)
  connect: integer
  idle: integer
end

--- Carries bytes both ways between `client` and `far` ([`Tunnel.run`]),
--- counted in `run.stats`. `first` goes to `far` first; `answer`, where
--- given, rewrites what `far` sends.
local function carry(run: Run, client: Net.Conn, far: Net.Conn, first: string, answer?: Wire.ResponseCloser)
  local stats = run.stats
  stats.open, stats.served = stats.open + 1, stats.served + 1
  local _ <close> = Defer.new(function() stats.open = stats.open - 1 end)
  local _ = Tunnel.run({
    conn = client, name = "from the client", first = first,
    filter = Tunnel.through(nil, function(count: integer) stats.up = stats.up + count end),
  }, {
    conn = far, name = "from the far side",
    filter = Tunnel.through(answer, function(count: integer) stats.down = stats.down + count end),
  }, run.idle)
end

--- Whether `why` is [`Proxy.tailnet`]'s refusal of a host that is not
--- the tailnet's.
function Proxy.is_outside(why: Failure): boolean
  return why.kind == "library" and why.code == OUTSIDE_CODE
end

--- The refusal that tells of a dial to `host` that failed with `why`.
local function failed(why: Failure): Front.Refusal
  local words = tostring(why)
  if Proxy.is_outside(why) then return Front.refusal(words, 403, "not_allowed") end
  if why.kind == "library" and why.code == NOT_CARRIED_CODE then
    return Front.refusal(words, NOT_CARRIED_STATUS, "not_allowed")
  end
  if why.kind == "timeout" then return Front.unreached(words, Poll.TIMEOUT) end
  return Front.unreached(words, if why.errno ~= 0 then sys.errno_message(why.errno) else "" end)
end

--- The failure of a dial that another proxy answered with `status` and
--- `reason`, whose words alone say the cause. The client chose the
--- host's name, which must not pass for one: a cause is all that is past
--- the last ": ", and holds a space, as no host does.
local function answered(status: string, reason: string): Failure
  if status == "504" then return Failure.timeout(reason) end
  local cause = (reason:match("^.*: (.*)$") or reason):lower()
  for _, errno in ipairs({ sys.ECONNREFUSED, sys.ENETUNREACH, sys.EHOSTUNREACH }) do
    if cause == sys.errno_message(errno):lower() then return Failure.system(errno, nil, reason) end
  end
  return Failure.new(reason)
end

--- A reply of the proxy's own page, `body` of type `kind`.
local function page_reply(kind: string, body: string): string
  return ("HTTP/1.1 200 OK\r\nContent-Type: %s\r\n" ..
    "Content-Length: %d\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n" ..
    "Cross-Origin-Resource-Policy: same-origin\r\nConnection: close\r\n\r\n%s"):format(kind, #body, body)
end

--- The reply asking a browser for the password before the status page,
--- which it asks of the proxy as of a server, not through it.
local STATUS_AUTH_REPLY <const> = "HTTP/1.1 401 Unauthorized\r\n" ..
  "WWW-Authenticate: Basic realm=\"" .. REALM .. "\"\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"

--- The whole head of a request whose first bytes, `seen`, are read: read
--- on until its empty line, at most CHUNK bytes, before `deadline`; nil
--- where it does not end so.
local function read_head(conn: Net.Conn, seen: string, deadline: integer): string?
  local head = seen
  while head:find("\r\n\r\n", 1, true) == nil do
    if #head > CHUNK then return nil end
    local data, _ = Front.read_before(conn, deadline, CHUNK)
    if data == nil then return nil end
    head = head .. data
  end
  return head
end

--- Whether `host`, a Host header, names this machine by number or as
--- `localhost`: no name a page elsewhere could rebind.
local function local_host(host?: string): boolean
  if host == nil then return false end
  local name = host:lower():match("^%[([%x:.]+)%]") or host:lower():gsub(":%d+$", "")
  return name == "localhost" or Packet.address(name) ~= nil
end

--- The value of the header `name` (lower case) in `head`; nil where it
--- has none.
local function header_of(head: string, name: string): string?
  for line in head:gmatch("([^\r\n]*)\r\n") do
    if line == "" then break end
    local key, value = line:match("^([^:]+):%s*(.-)%s*$")
    if key ~= nil and Wire.lower(key) == name then return value end
  end
  return nil
end

--- Answers `conn` with `reply`, waiting at most `ns`, and ends it.
local function answer(conn: Net.Conn, reply: string, ns: integer)
  local _ = send(conn, reply, ns)
  Front.close_refused(conn)
end

--- Answers a request for one of the proxy's own pages, asked of it and not
--- through it, whose first bytes are `seen`: whether it was one.
local function serve_page(run: Run, conn: Net.Conn, seen: string, deadline: integer): boolean
  local page = seen:match("^GET (/[%w._-]*)[ ?]")
  local pac, report = run.pac, run.status
  if not ((page == "/proxy.pac" and pac ~= nil) or (page == "/status" and report ~= nil)) then
    return false
  end
  local head = read_head(conn, seen, deadline)
  if head == nil then
    run.log("refused a request for a page of the proxy whose head did not end in time or in 16 KB")
    answer(conn, Wire.connect_refusal(431, "the request's head did not end in time or in 16 KB"), Clock.seconds(1))
    return true
  end
  -- A page of another site must not read these, by a name rebound to
  -- this address or by a script tag: the PAC file is a script, and
  -- names the tailnet.
  if not local_host(header_of(head, "host")) then
    run.log("refused a page of the proxy asked for by another host's name")
    answer(conn, Wire.connect_refusal(421, "ask for this page by an address or localhost"), Clock.seconds(1))
    return true
  end
  -- A link followed to it is read by the person alone.
  local site = header_of(head, "sec-fetch-site")
  local followed = header_of(head, "sec-fetch-mode") == "navigate" and header_of(head, "sec-fetch-dest") == "document"
  if (site == "cross-site" or site == "same-site") and not followed then
    run.log("refused a page of the proxy to another site's page")
    answer(conn, Wire.connect_refusal(403, "this page is not for another site's"), Clock.seconds(1))
    return true
  end
  if page == "/proxy.pac" then
    answer(conn, page_reply("application/x-ns-proxy-autoconfig", pac!()), Clock.seconds(5))
    return true
  end
  local digest = run.terms.digest
  if digest ~= nil then
    local given, _ = Front.basic_password(header_of(head, "authorization"))
    if given == nil or not Front.matches(digest, given) then
      if given ~= nil then run.log("refused the status page a wrong credential") end
      answer(conn, STATUS_AUTH_REPLY, Clock.seconds(1))
      return true
    end
  end
  answer(conn, page_reply("text/plain; charset=utf-8", report!()), Clock.seconds(5))
  return true
end

--- How long the head of another proxy's answer may be.
local ANSWER_MOST <const> = 4096

--- Dials through another process's proxy at `address`, by HTTP CONNECT:
--- the unix socket one listens at with no password, say. `password` is
--- the one it asks for, where it does. A host outside the tailnet is
--- reported as [`Proxy.tailnet`] does.
function Proxy.through(address: Net.Address, password?: string): Proxy.Dial
  local credential = if password ~= nil then
    "Proxy-Authorization: Basic " .. Codec.base64("cosmic:" .. password) .. "\r\n" else "" end
  return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local deadline = Clock.monotonic_ns() + timeout_ns
    local conn, gone = Net.connect(address, { timeout_ns = timeout_ns })
    if conn == nil then return nil, Failure.within(gone, "the tailnet proxy") end
    local function failed_by(why: Failure): (Net.Conn) | (nil, Failure)
      local _, _ = conn:close()
      return nil, why
    end
    local function fail(why: string): (Net.Conn) | (nil, Failure)
      return failed_by(Failure.new(why))
    end
    local named = target(host, port)
    if named:find("[%c ]") ~= nil then
      return fail("no host name: it holds a space or a control character")
    end
    if not send(conn, ("CONNECT %s HTTP/1.1\r\nHost: %s\r\n%s\r\n"):format(named, named, credential), timeout_ns) then
      return fail("the tailnet proxy closed the connection")
    end
    -- A byte at a time: what follows the head is the target's, for the caller to read.
    local head = ""
    while head:sub(-4) ~= "\r\n\r\n" do
      local left = deadline - Clock.monotonic_ns()
      if left <= 0 then return failed_by(Failure.timeout(Poll.TIMEOUT)) end
      conn:set_timeout(left)
      local byte, why = conn:read(1)
      if byte == nil then return failed_by(why) end
      if byte == false or #head > ANSWER_MOST then
        return fail("the tailnet proxy gave no answer")
      end
      head = head .. byte
    end
    local status, reason = head:match("^HTTP/1%.%d (%d%d%d) ?([^\r]*)")
    if status == nil then return fail("the tailnet proxy gave no answer") end
    if status == "403" then
      local said = if reason!:find(OUTSIDE, 1, true) ~= nil then reason! else host .. ": " .. OUTSIDE end
      return failed_by(Failure.coded(said, OUTSIDE_CODE))
    end
    if status == tostring(NOT_CARRIED_STATUS) then
      return failed_by(Failure.coded(reason!, NOT_CARRIED_CODE))
    end
    if status ~= "200" then return failed_by(answered(status, reason!)) end
    conn:set_timeout(nil)
    return conn
  end
end

--- Whether `dial`, [`Proxy.tailnet`]'s or [`Proxy.through`]'s, has an
--- exit node carry public hosts ([`Proxy.Reach.exit`]); nil and a
--- [`Failure`] where it does not answer. It is asked for an address that
--- no host has, and dials nothing.
function Proxy.carries_out(dial: Proxy.Dial, timeout_ns: integer): (boolean) | (nil, Failure)
  local conn, why = dial(NO_HOST, 9, timeout_ns)
  if conn ~= nil then
    local _, _ = conn:close()
    return true
  end
  if Proxy.is_outside(why) then return false end
  if why.kind == "library" and why.code == NOT_CARRIED_CODE then return true end
  return nil, why
end

--- `dial`, for a program whose public hosts an exit node carries: while
--- `carried` holds, a refusal of a public host is no [`Proxy.is_outside`],
--- though the node now dialed through has no exit node, so that
--- [`Proxy.or_direct`] reaches none around it.
function Proxy.keep_carried(dial: Proxy.Dial, carried: function(): boolean): Proxy.Dial
  return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local conn, why = dial(host, port, timeout_ns)
    if conn ~= nil then return conn end
    if Proxy.is_outside(why) and carried() and not is_local(host) then
      return nil, Failure.new(host .. ": the proxy that reached the internet through an exit node has ended: " ..
          "start it again, and then this program")
    end
    return nil, why
  end
end

--- `dial`, and for a host it says is outside the tailnet, the machine's
--- own network: for a program that sends its every connection to one
--- proxy. `direct` stands in for [`Net.dial`] in a test.
function Proxy.or_direct(dial: Proxy.Dial, direct?: Proxy.Dial): Proxy.Dial
  local beside = direct or function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    return Net.dial(host, port, { timeout_ns = timeout_ns })
  end
  return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local conn, why = dial(host, port, timeout_ns)
    if conn ~= nil then return conn end
    if not Proxy.is_outside(why) then return nil, why end
    return beside(host, port, timeout_ns)
  end
end

--- The settings `opts` asks for, each chosen.
local function chosen(opts: Proxy.Options): Run
  local password = opts.password
  if password ~= nil and (#password == 0 or #password > 255) then
    error("tailnet proxy: a password is 1 to 255 bytes", 3)
  end
  local t = opts.timeouts or {}
  local stats: Proxy.Stats = opts.stats or { open = 0, served = 0, refused = 0, up = 0, down = 0 }
  local log = opts.log
  local head = t.head_ns or HEAD_NS
  return {
    dial = opts.dial, pac = opts.pac, status = opts.status, home = opts.home, own = opts.own, stats = stats,
    -- Every line the proxy logs is of a refusal or a failure.
    log = function(line: string)
      stats.refused = stats.refused + 1
      if log ~= nil then log(line) end
    end,
    terms = {
      digest = if password ~= nil then Hash.sha256(password) else nil end, secret = "the proxy's password",
      realm = REALM, server = "the proxy", first_ns = head, head_ns = head, cap = CHUNK,
    },
    connect = t.connect_ns or CONNECT_NS, idle = t.idle_ns or IDLE_NS,
  }
end

--- Joins `conn`, a client that speaks its own protocol and no proxy's, to
--- `port` of `host` by `opts.dial` until both have ended what they send;
--- the caller closes `conn`. Of `opts` it reads `dial`, `log`, `stats`
--- and `timeouts`: it asks for no password.
function Proxy.forward(conn: Net.Conn, host: string, port: integer, opts: Proxy.Options)
  local run = chosen(opts)
  local far, why = run.dial(host, port, run.connect)
  if far == nil then
    run.log(("%s: %s"):format(target(host, port), tostring(why)))
    return
  end
  carry(run, conn, far, "")
  local _, _ = far:close()
end

--- Serves one client connection, as the module's header says, until its
--- tunnel ends; the caller closes `conn` ([`Net.serve`] does). Raises
--- where `opts.password` is empty or longer than 255 bytes.
function Proxy.serve(conn: Net.Conn, opts: Proxy.Options)
  local run = chosen(opts)
  local deadline = Clock.monotonic_ns() + run.terms.first_ns
  local first, _ = Front.read_before(conn, deadline, CHUNK)
  if first == nil then return end
  local protocol = Front.protocol(first)
  local asked = Front.read(conn, protocol, first, deadline, run.terms)
  local refused = asked.refused
  if refused ~= nil then
    if refused.cause == "closed" then return end
    if protocol == "connect" and refused.cause == "request" and serve_page(run, conn, asked.rest, deadline) then
      return
    end
    -- A client sends its credential once asked: no news until it is wrong.
    if refused.cause ~= "unauthenticated" then
      run.log(("refused %s request: %s"):format(if protocol == "socks5" then "a SOCKS5" else "a" end, refused.reason))
    end
    Front.refuse(conn, protocol, refused, run.terms)
    return
  end
  local host, port, forward = asked.host, asked.port, asked.forward
  local home, own = run.home, run.own
  if forward ~= nil and home ~= nil and own ~= nil and own(host) then
    -- `/` alone: a browser asks for an icon too, and each page pings every peer.
    answer(conn, if port == 80 and forward:find("^GET / HTTP/") ~= nil then
      page_reply("text/html; charset=utf-8", home()) else
      Wire.connect_refusal(404, "the proxy's own name has its home page alone") end, Clock.seconds(5))
    return
  end
  local far, why = run.dial(host, port, run.connect)
  if far == nil then
    run.log(("%s: %s"):format(target(host, port), tostring(why)))
    Front.refuse(conn, protocol, failed(why), run.terms)
    return
  end
  if forward ~= nil then
    carry(run, conn, far, forward .. asked.rest, Wire.response_closer())
  elseif Front.accept(conn, protocol, run.idle) then
    carry(run, conn, far, asked.rest)
  end
  local _, _ = far:close()
end

return Proxy
