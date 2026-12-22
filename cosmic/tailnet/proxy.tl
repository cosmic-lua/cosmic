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
--- tailnet. `GET /proxy.pac` asked of the proxy itself, not through it,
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

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local type Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")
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

  --- How long each wait may last, in nanoseconds; a nil field takes its
  --- default.
  record Timeouts
    --- A request (and its credential) to be read whole (10 seconds).
    head?: integer
    --- A connection to the target to be made (15 seconds): a peer
    --- reached first through DERP takes a handshake or two.
    connect?: integer
    --- No byte in either direction of a tunnel (1 hour): a browser
    --- holds a connection to a page open while it is shown.
    idle?: integer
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
--- What a refusal of [`Proxy.tailnet`] says, which [`failed`] looks for.
local OUTSIDE <const> = "the proxy reaches the tailnet alone"
--- The ranges of Tailscale's addresses, as [`cosmic.tailnet`] reads them.
local TAILSCALE_V4 <const> = assert(Ip.prefix("100.64.0.0/10"))
local TAILSCALE_V6 <const> = assert(Ip.prefix("fd7a:115c:a1e0::/48"))
--- Of those, 4via6: a subnet router's way to the hosts of its routes,
--- which the node does not take (see the TODO below).
local VIA6 <const> = assert(Ip.prefix("fd7a:115c:a1e0:b1a::/64"))

--- `host:port`, an IPv6 host in brackets.
local function target(host: string, port: integer): string
  if host:find(":", 1, true) then host = "[" .. host .. "]" end
  return host .. ":" .. tostring(port)
end

--- Whether `address`, a numeric address, is one of the tailnet's.
local function on_tailnet(address: string): boolean
  local bytes = Packet.address(address)
  if bytes == nil then return false end
  return Ip.contains(TAILSCALE_V4, bytes) or (Ip.contains(TAILSCALE_V6, bytes) and not Ip.contains(VIA6, bytes))
end

-- TODO: subnet routes (a peer's advertised ranges, and their 4via6
-- addresses) and names the tailnet's own DNS servers answer (split DNS)
-- are refused; waits on [`cosmic.tailnet`] taking subnet routes and
-- resolving through those servers (its own TODOs).

--- Dials through `node` the targets of its tailnet alone: a name its map
--- holds ([`Tailnet.Node.lookup`]) or a numeric address in Tailscale's
--- ranges (100.64.0.0/10, fd7a:115c:a1e0::/48, but 4via6). Any other is refused
--- with a [`Failure`] saying so ([`Proxy.is_outside`]), before a packet
--- is sent. A name under `suffix` ([`Proxy.suffix`]) that the map lacks
--- is no such refusal: the tailnet's to name, it is reached no other way.
function Proxy.tailnet(node: Proxy.Node, suffix?: function(): string): Proxy.Dial
  return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local address = node:lookup(host)
    if address == nil then
      -- The tailnet's own to name, so never looked for elsewhere.
      local tail = if suffix ~= nil then suffix() else "" end
      local name = host:lower():gsub("%.+$", "")
      if tail ~= "" and (name == tail or name:sub(-#tail - 1) == "." .. tail) then
        return nil, Failure.new("no node or service of the tailnet is named " .. host)
      end
      return nil, Failure.new(host .. " is no name of the tailnet (" .. OUTSIDE .. ")")
    end
    if not on_tailnet(address) then
      return nil, Failure.new(address .. " is no address of the tailnet (" .. OUTSIDE .. ")")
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

--- `text` with HTML's special characters escaped.
local function html(text: string): string
  return (text:gsub("[&<>\"]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ["\""] = "&quot;" }))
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
        local pong, _ = node:ping(address, PING_NS)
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
  digest?: string
  pac?: function(): string
  status?: function(): string
  home?: function(): string
  own?: function(host: string): boolean
  stats: Proxy.Stats
  log: function(line: string)
  head: integer
  connect: integer
  idle: integer
end

--- Whether `given` is the password, compared in constant time: both are
--- hashed to a fixed length, and every byte of the digests is compared.
local function is_password(run: Run, given: string): boolean
  local want = assert(run.digest)
  local have = Hash.sha256(given)
  local diff = 0
  for i = 1, #want do
    diff = diff | (String.byte_at(have, i) ~ String.byte_at(want, i))
  end
  return diff == 0
end

--- The password of a Basic `Proxy-Authorization` value, or nil.
local function basic_password(authorization?: string): string?
  if authorization == nil then return nil end
  local scheme, rest = authorization:match("^(%S+)%s+(.-)%s*$")
  if scheme == nil or rest == nil or Wire.lower(scheme) ~= "basic" then return nil end
  local decoded, _ = Codec.unbase64(rest)
  if decoded == nil then return nil end
  return decoded:match("^[^:]*:(.*)$")
end

--- `conn`'s next bytes before `deadline`: the bytes, or nil and why ("" at
--- the end).
local function read_before(conn: Net.Conn, deadline: integer): string?, string
  local left = deadline - Clock.monotonic_ns()
  if left <= 0 then return nil, Poll.TIMEOUT end
  conn:set_timeout(left)
  local data, why = conn:read(CHUNK)
  if data == nil then return nil, why.message end
  if data == false then return nil, "" end
  return data, ""
end

--- Sends `text`, waiting at most `ns`: whether it went.
local function send(conn: Net.Conn, text: string, ns: integer): boolean
  conn:set_timeout(ns)
  local ok, _ = conn:write(text)
  return ok == true
end

--- Carries bytes both ways between `client` and `far` until both have
--- ended what they send, one fails, or no byte moves either way for
--- `run.idle`. A side that ends is passed on as a half-close. `first`
--- goes to `far` first; `answer`, where given, rewrites what `far` sends.
local function carry(run: Run, client: Net.Conn, far: Net.Conn, first: string, answer?: Wire.ResponseCloser)
  local stamp = Clock.monotonic_ns()
  local over = false
  local stats = run.stats
  local function pump(from: Net.Conn, to: Net.Conn, up: boolean, rewrite?: Wire.ResponseCloser)
    while not over do
      local left = run.idle - (Clock.monotonic_ns() - stamp)
      if left <= 0 then
        over = true
        return
      end
      from:set_timeout(left)
      local data, why = from:read(CHUNK)
      if over then return end
      if data == false then
        local _, _ = to:shutdown("write")
        return
      end
      if data == nil then
        if why.kind ~= "timeout" then
          over = true
          return
        end
      else
        local out: string = data
        if rewrite ~= nil then
          local rewritten, _ = rewrite:feed(data)
          if rewritten == nil then
            over = true
            return
          end
          out = rewritten
        end
        stamp = Clock.monotonic_ns()
        if out ~= "" and not send(to, out, run.idle) then
          over = true
          return
        end
        if up then stats.up = stats.up + #out else stats.down = stats.down + #out end
      end
    end
  end
  stats.open, stats.served = stats.open + 1, stats.served + 1
  local done = false
  -- A kill ends this task alone: closing both sides fails what `down` waits for.
  local _ <close> = Defer.new(function()
    stats.open = stats.open - 1
    if done then return end
    over = true
    local _, _ = far:close()
    local _, _ = client:close()
  end)
  if first ~= "" and not send(far, first, run.idle) then return end
  stats.up = stats.up + #first
  local down = Poll.spawn(function()
    pump(far, client, false, answer)
    -- One side failing ends the other's wait, a write to the far side too.
    if over then
      local _, _ = client:close()
      local _, _ = far:close()
    end
  end)
  pump(client, far, true)
  if over then
    local _, _ = far:close()
    local _, _ = client:close()
  end
  local _, _ = down:join()
  done = true
end

--- Ends a refused connection after its reply: the client's side is shut
--- and what it still sends read for a moment, so the reply is not lost to
--- a reset that unread bytes make.
local function close_refused(conn: Net.Conn)
  local _, _ = conn:shutdown("write")
  conn:set_timeout(Clock.ms(200))
  for _ = 1, 2 do
    local data, _ = conn:read(CHUNK)
    if data == nil or data == false then break end
  end
end

--- Whether `why` is [`Proxy.tailnet`]'s refusal of a host that is not
--- the tailnet's.
function Proxy.is_outside(why: Failure): boolean
  return why.message:find(OUTSIDE, 1, true) ~= nil
end

--- The status of a CONNECT reply, and the SOCKS5 reply, for a dial that
--- failed with `why`.
local function failed(why: Failure): integer, Wire.SocksReply
  local words = Wire.lower(tostring(why))
  -- First: Proxy.tailnet's words name the host the client asked for,
  -- which may hold any of the words below.
  if Proxy.is_outside(why) then return 403, "not_allowed" end
  if why.message == Poll.TIMEOUT or words:find("timed out", 1, true) ~= nil then
    return 504, "ttl_expired"
  end
  if words:find("refused", 1, true) ~= nil then return 502, "refused" end
  return 502, "host_unreachable"
end

--- A reply of the proxy's own page, `body` of type `kind`.
local function page_reply(kind: string, body: string): string
  return ("HTTP/1.1 200 OK\r\nContent-Type: %s\r\n" ..
    "Content-Length: %d\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n" ..
    "Cross-Origin-Resource-Policy: same-origin\r\nConnection: close\r\n\r\n%s"):format(kind, #body, body)
end

--- The reply refusing a request with no (or a wrong) credential.
local AUTH_REPLY <const> = "HTTP/1.1 407 Proxy Authentication Required\r\n" ..
  "Proxy-Authenticate: Basic realm=\"cosmic tailscale proxy\"\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"

--- The reply asking a browser for the password before the status page,
--- which it asks of the proxy as of a server, not through it.
local STATUS_AUTH_REPLY <const> = "HTTP/1.1 401 Unauthorized\r\n" ..
  "WWW-Authenticate: Basic realm=\"cosmic tailscale proxy\"\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"

--- The whole head of a request whose first bytes, `seen`, are read: read
--- on until its empty line, at most CHUNK bytes, before `deadline`; nil
--- where it does not end so.
local function read_head(conn: Net.Conn, seen: string, deadline: integer): string?
  local head = seen
  while head:find("\r\n\r\n", 1, true) == nil do
    if #head > CHUNK then return nil end
    local data, _ = read_before(conn, deadline)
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

--- Serves an HTTP connection whose first bytes are `first`.
local function serve_http(run: Run, conn: Net.Conn, first: string)
  local deadline = Clock.monotonic_ns() + run.head
  local reader = Wire.connect_reader()
  local all = ""
  local pending = first
  local request: Wire.Connect
  while true do
    local data: string?
    local why = ""
    if pending ~= "" then
      data, pending = pending, ""
    else
      data, why = read_before(conn, deadline)
    end
    if data == nil then
      if why == Poll.TIMEOUT then
        local _ = send(conn, Wire.connect_refusal(408, "request not received within " .. String.counted(run.head // Clock.seconds(1), "second")),
          Clock.seconds(1))
        close_refused(conn)
      end
      return
    end
    all = all .. data
    request = reader:feed(data)
    if request.status ~= "more" then break end
  end
  if request.status == "refused" then
    -- The proxy's own pages: asked of it, not through it.
    local page = all:match("^GET (/[%w._-]*)[ ?]")
    local pac, report = run.pac, run.status
    if (page == "/proxy.pac" and pac ~= nil) or (page == "/status" and report ~= nil) then
      local head = read_head(conn, all, deadline)
      if head == nil then
        run.log("refused a request for a page of the proxy whose head did not end in time or in 16 KB")
        local _ = send(conn, Wire.connect_refusal(431, "the request's head did not end in time or in 16 KB"),
          Clock.seconds(1))
        close_refused(conn)
        return
      end
      -- A page of another site must not read these, by a name rebound to
      -- this address or by a script tag: the PAC file is a script, and
      -- names the tailnet.
      if not local_host(header_of(head, "host")) then
        run.log("refused a page of the proxy asked for by another host's name")
        local _ = send(conn, Wire.connect_refusal(421, "ask for this page by an address or localhost"), Clock.seconds(1))
        close_refused(conn)
        return
      end
      -- A link followed to it is read by the person alone.
      local site = header_of(head, "sec-fetch-site")
      local followed = header_of(head, "sec-fetch-mode") == "navigate" and header_of(head, "sec-fetch-dest") == "document"
      if (site == "cross-site" or site == "same-site") and not followed then
        run.log("refused a page of the proxy to another site's page")
        local _ = send(conn, Wire.connect_refusal(403, "this page is not for another site's"), Clock.seconds(1))
        close_refused(conn)
        return
      end
      if page == "/proxy.pac" then
        local _ = send(conn, page_reply("application/x-ns-proxy-autoconfig", pac!()), Clock.seconds(5))
        close_refused(conn)
        return
      end
      if run.digest ~= nil then
        local given = basic_password(header_of(head, "authorization"))
        if given == nil or not is_password(run, given) then
          if given ~= nil then run.log("refused the status page a wrong credential") end
          local _ = send(conn, STATUS_AUTH_REPLY, Clock.seconds(1))
          close_refused(conn)
          return
        end
      end
      local _ = send(conn, page_reply("text/plain; charset=utf-8", report!()), Clock.seconds(5))
      close_refused(conn)
      return
    end
    local status = assert(request.http_status)
    run.log("refused a request: " .. assert(request.reason))
    if status ~= 0 then
      local _ = send(conn, Wire.connect_refusal(status, assert(request.reason)), Clock.seconds(1))
    end
    close_refused(conn)
    return
  end
  if run.digest ~= nil then
    local password = basic_password(request.authorization)
    if password == nil or not is_password(run, password) then
      -- A client sends its credential once asked: no news until it is wrong.
      if password ~= nil then run.log("refused a request with a wrong credential") end
      local _ = send(conn, AUTH_REPLY, Clock.seconds(1))
      close_refused(conn)
      return
    end
  end
  local host, port = assert(request.host), assert(request.port)
  local asked = request.forward
  if asked ~= nil and run.home ~= nil and run.own ~= nil and assert(run.own)(host) then
    -- `/` alone: a browser asks for an icon too, and each page pings every peer.
    local reply = if port == 80 and asked:find("^GET / HTTP/") ~= nil then
      page_reply("text/html; charset=utf-8", assert(run.home)()) else
      Wire.connect_refusal(404, "the proxy's own name has its home page alone") end
    local _ = send(conn, reply, Clock.seconds(5))
    close_refused(conn)
    return
  end
  local far, why = run.dial(host, port, run.connect)
  if far == nil then
    local status = failed(why)
    run.log(("%s: %s"):format(target(host, port), tostring(why)))
    local _ = send(conn, Wire.connect_refusal(status, tostring(why)), Clock.seconds(1))
    close_refused(conn)
    return
  end
  local leftover = all:sub(request.consumed + 1)
  local forward = request.forward
  if forward ~= nil then
    carry(run, conn, far, forward .. leftover, Wire.response_closer())
  else
    if not send(conn, Wire.connect_ok(), run.idle) then
      local _, _ = far:close()
      return
    end
    carry(run, conn, far, leftover)
  end
  local _, _ = far:close()
end

--- The bytes a client sent past the message read so far.
local record Pending
  mut rest: string
end

--- Reads from `conn` into a reader fed by `feed` until it decides, before
--- `deadline`: what it decided, `pending.rest` then the bytes after it; or
--- nil where the client closed or the wait ran out. `pending.rest` is fed
--- first.
local function decide<T>(conn: Net.Conn, deadline: integer, pending: Pending, feed: function(string): T,
                         status: function(T): Wire.Status, consumed: function(T): integer): T?
  local held = ""
  local rest = pending.rest
  pending.rest = ""
  while true do
    local data: string
    if rest ~= "" then
      data, rest = rest, ""
    else
      local got, _ = read_before(conn, deadline)
      if got == nil then return nil end
      data = got
    end
    held = held .. data
    local answer = feed(data)
    if status(answer) ~= "more" then
      pending.rest = held:sub(consumed(answer) + 1)
      return answer
    end
    if #held > CHUNK then return nil end
  end
end

--- Serves a SOCKS5 connection whose first bytes are `first`.
local function serve_socks(run: Run, conn: Net.Conn, first: string)
  local deadline = Clock.monotonic_ns() + run.head
  local wants_password = run.digest ~= nil
  local greeting = Wire.socks_greeting_reader(wants_password)
  local pending: Pending = { rest = first }
  local greeted = decide(conn, deadline, pending, function(chunk: string): Wire.SocksGreeting
    return greeting:feed(chunk)
  end, function(g: Wire.SocksGreeting): Wire.Status return g.status end,
    function(g: Wire.SocksGreeting): integer return g.consumed end)
  if greeted == nil then return end
  if greeted.status == "refused" then
    run.log(if greeted.method == 255 and wants_password then
      "refused a SOCKS5 client that offered no username/password authentication" else
      "refused a SOCKS5 greeting: " .. assert(greeted.reason) end)
    if greeted.method == 255 then
      local _ = send(conn, Wire.socks_method_reply(255), Clock.seconds(1))
    end
    close_refused(conn)
    return
  end
  if not send(conn, Wire.socks_method_reply(assert(greeted.method)), run.head) then return end
  if wants_password then
    local auth = Wire.socks_auth_reader()
    local given = decide(conn, deadline, pending, function(chunk: string): Wire.SocksAuth
      return auth:feed(chunk)
    end, function(a: Wire.SocksAuth): Wire.Status return a.status end,
      function(a: Wire.SocksAuth): integer return a.consumed end)
    if given == nil then return end
    if given.status == "refused" or not is_password(run, assert(given.password)) then
      run.log("refused a SOCKS5 client with no or a wrong credential")
      local _ = send(conn, Wire.socks_auth_reply(false), Clock.seconds(1))
      close_refused(conn)
      return
    end
    if not send(conn, Wire.socks_auth_reply(true), run.head) then return end
  end
  local reader = Wire.socks_request_reader()
  local request = decide(conn, deadline, pending, function(chunk: string): Wire.SocksRequest
    return reader:feed(chunk)
  end, function(r: Wire.SocksRequest): Wire.Status return r.status end,
    function(r: Wire.SocksRequest): integer return r.consumed end)
  if request == nil then return end
  if request.status == "refused" then
    run.log("refused a SOCKS5 request: " .. assert(request.reason))
    local _ = send(conn, Wire.socks_reply(assert(request.reply)), Clock.seconds(1))
    close_refused(conn)
    return
  end
  local host, port = assert(request.host), assert(request.port)
  local far, why = run.dial(host, port, run.connect)
  if far == nil then
    local _, reply = failed(why)
    run.log(("%s: %s"):format(target(host, port), tostring(why)))
    local _ = send(conn, Wire.socks_reply(reply), Clock.seconds(1))
    close_refused(conn)
    return
  end
  if send(conn, Wire.socks_reply("succeeded"), run.idle) then
    carry(run, conn, far, pending.rest)
  end
  local _, _ = far:close()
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
    local function fail(why: string): (Net.Conn) | (nil, Failure)
      local _, _ = conn:close()
      return nil, Failure.new(why)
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
      if left <= 0 then return fail(Poll.TIMEOUT) end
      conn:set_timeout(left)
      local byte, why = conn:read(1)
      if byte == nil then return fail(why.message) end
      if byte == false or #head > ANSWER_MOST then
        return fail("the tailnet proxy gave no answer")
      end
      head = head .. byte
    end
    local status, reason = head:match("^HTTP/1%.%d (%d%d%d) ?([^\r]*)")
    if status == nil then return fail("the tailnet proxy gave no answer") end
    if status == "403" and reason!:find(OUTSIDE, 1, true) == nil then
      return fail(host .. ": " .. OUTSIDE)
    end
    if status ~= "200" then return fail(reason!) end
    conn:set_timeout(nil)
    return conn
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
  return {
    dial = opts.dial, pac = opts.pac, status = opts.status, home = opts.home, own = opts.own, stats = stats,
    -- Every line the proxy logs is of a refusal or a failure.
    log = function(line: string)
      stats.refused = stats.refused + 1
      if log ~= nil then log(line) end
    end,
    digest = if password ~= nil then Hash.sha256(password) else nil end,
    head = t.head or HEAD_NS, connect = t.connect or CONNECT_NS, idle = t.idle or IDLE_NS,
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
  local first, _ = read_before(conn, Clock.monotonic_ns() + run.head)
  if first == nil then return end
  if first:byte(1) == 5 then
    serve_socks(run, conn, first)
  else
    serve_http(run, conn, first)
  end
end

return Proxy
