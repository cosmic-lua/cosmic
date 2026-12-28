--- Serves the PAC file and status pages for a proxy ([`cosmic.net.proxy`]) into a tailnet. The proxy dials through a
--- [`cosmic.tailnet`] node in this process ([`cosmic.net.router`]), so a machine without Tailscale (no root, no TUN
--- device, and no changes to routes or DNS) can reach the tailnet through the proxy. `cosmic tailscale proxy` runs
--- one.
---
---     Poll.run(function()
---       local node = assert(Tailnet.start{ hostname = "laptop-proxy", state = dir })
---       local router = Router.new({ Router.tailnet{ node = node } })
---       assert(Net.serve{
---         listeners = { Net.tcp("127.0.0.1", 1080) },
---         serve = function(conn: Net.Conn)
---           NetProxy.serve(conn, { dial = router:dialer(), pac = function(): string
---             return Proxy.pac("127.0.0.1:1080", node:suffix())
---           end })
---         end,
---       })
---     end)
---
--- The router dials only tailnet names and addresses, plus public hosts when an exit node is set
--- ([`Router.tailnet`]). [`Proxy.report`] renders a status page showing how the tailnet is reached, and
--- [`Proxy.home`] renders the tailnet's home page. Anyone who reaches a proxy without a password acts as the node's
--- user on the tailnet, so listen only on loopback.
--- @public

local Clock = require("cosmic.clock")
local HostName = require("cosmic.net.host_name")
local Html = require("cosmic.html")
local Ip = require("cosmic.net.ip")
local Json = require("cosmic.json")
local NetProxy = require("cosmic.net.proxy")
local Poll = require("cosmic.poll")
local type Tailnet = require("cosmic.tailnet")
local type TsNode = require("cosmic.tailscale.node")
local type Wireguard = require("cosmic.wireguard")

local record Proxy
end

--- Returns the node's single-label name as control named it (`laptop`, or `laptop-1` if the name was taken), or
--- `fallback` before its first map.
function Proxy.own_name(node: Tailnet.Node, fallback: string): string
  local map = node:netmap()
  if map == nil then return fallback:lower() end
  return HostName.bare(map.self.name):match("^[^.]+") or fallback:lower()
end

--- Returns true if `host` (any case, with or without a trailing dot) matches the node's own single-label or full
--- name. Returns false before the node's first map.
function Proxy.own(node: Tailnet.Node, host: string): boolean
  local map = node:netmap()
  if map == nil then return false end
  local full = HostName.bare(map.self.name)
  local name = HostName.bare(host)
  return name ~= "" and (name == full or name == full:match("^[^.]+"))
end

--- Returns the sorted single-label names the tailnet resolves under the node's suffix: each node in the map (`hub`
--- for `hub.example.ts.net`) and each Tailscale Service. Returns an empty list before the node's first map.
function Proxy.names(node: Tailnet.Node): {string}
  local map = node:netmap()
  if map == nil then return {} end
  local tail = "." .. node:suffix()
  local seen: mut {string: boolean} = {}
  local function add(full: string)
    local name = HostName.bare(full)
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

--- Returns the PAC file line that sends names under `domain` to `proxy`.
local function names_line(domain: string, proxy: string): string
  local quoted = HostName.bare(domain):gsub("[^%w._-]", "")
  return ("  if (host === %q || dnsDomainIs(host, %q)) return %q;"):format(quoted, "." .. quoted, "PROXY " .. proxy)
end

--- Appends PAC file lines to `lines` that send `tunnel`'s traffic to `proxy`: names under its domains and the IPv4
--- addresses of its peers.
local function add_tunnel(lines: mut {string}, proxy: string, tunnel: Wireguard.Config)
  for _, domain in ipairs(tunnel.search) do
    local line = names_line(domain, proxy)
    lines[#lines + 1] = line
  end
  for _, peer in ipairs(tunnel.peers) do
    for _, text in ipairs(peer.allowed_ips) do
      local prefix = Ip.prefix(text)
      if prefix ~= nil and #prefix.bytes == 4 then
        -- When given only a numeric address, `isInNet` does no lookup.
        local line = ('  if (/^([0-9]+\\.){3}[0-9]+$/.test(host) && isInNet(host, %q, %q)) return %q;'):format(
          Ip.text({ prefix.bytes:byte(1, 4) }), Ip.text({ Ip.mask(("\255"):rep(4), prefix.bits):byte(1, 4) }), "PROXY " .. proxy)
        lines[#lines + 1] = line
      end
    end
  end
end

--- Returns a PAC file that routes tailnet traffic to `proxy` (`127.0.0.1:1080`) and all other requests direct. It
--- routes names under `suffix` (`example.ts.net`; skipped if ""), single-label names (`hub`, which the proxy resolves
--- under the tailnet suffix when dialing), and numeric tailnet addresses. Single-label names not on the tailnet (such
--- as intranet names) also reach the proxy, which refuses them. `localhost` goes direct. The PAC file never resolves
--- names because a browser's `isInNet` would look up every host. If `tunnel` is given (a WireGuard config the proxy
--- also routes through), names under its `DNS` domains and IPv4 addresses in its `AllowedIPs` also go to `proxy`.
--- IPv6 addresses in `AllowedIPs` do not.
function Proxy.pac(proxy: string, suffix: string, tunnel?: Wireguard.Config): string
  local lines: mut {string} = {
    "function FindProxyForURL(url, host) {",
    "  host = host.toLowerCase().replace(/\\.$/, \"\");",
  }
  -- A single-label suffix would match an entire public TLD, such as com.
  if suffix:find(".", 1, true) ~= nil then
    lines[#lines + 1] = names_line(suffix, proxy)
  end
  if tunnel ~= nil then add_tunnel(lines, proxy, tunnel) end
  -- Exclude `localhost` and IPv6 addresses, which also have no dot.
  lines[#lines + 1] = ("  if (isPlainHostName(host) && host !== \"localhost\" && host.indexOf(\":\") < 0) return %q;")
    :format("PROXY " .. proxy)
  lines[#lines + 1] = ("  if (/^100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.[0-9]+\\.[0-9]+$/.test(host)) return %q;")
    :format("PROXY " .. proxy)
  lines[#lines + 1] = ("  if (/^\\[?fd7a:115c:a1e0:/.test(host)) return %q;"):format("PROXY " .. proxy)
  lines[#lines + 1] = "  return \"DIRECT\";"
  lines[#lines + 1] = "}"
  return table.concat(lines, "\n") .. "\n"
end

--- Returns a PAC file for a `proxy` that reaches public hosts through an exit node or `tunnel` (whose own hosts are
--- routed as in [`Proxy.pac`]). Every request goes to `proxy` except `localhost`, names under `localhost` or `local`,
--- and numeric loopback, link-local, or private addresses.
function Proxy.pac_all(proxy: string, tunnel?: Wireguard.Config): string
  local lines: mut {string} = {
    "function FindProxyForURL(url, host) {",
    "  host = host.toLowerCase().replace(/\\.$/, \"\");",
    "  if (/(^|\\.)localhost$/.test(host) || /^(127|169\\.254)\\.[0-9.]+$/.test(host) || /^\\[?(::1\\]?$|fe[89ab][0-9a-f]:)/.test(host)) return \"DIRECT\";",
  }
  if tunnel ~= nil then add_tunnel(lines, proxy, tunnel) end
  for _, line in ipairs({
      "  if (/\\.local$/.test(host) || /^(10|192\\.168|172\\.(1[6-9]|2[0-9]|3[01]))\\.[0-9.]+$/.test(host) ||",
      "    /^\\[?(?!fd7a:115c:a1e0:)f[cd][0-9a-f]{2}:/.test(host)) return \"DIRECT\";",
      ("  return %q;"):format("PROXY " .. proxy),
      "}",
  }) do
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n") .. "\n"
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

--- Returns the proxy's status page as text. Lists `node` (its name, addresses, home DERP region, state, and health),
--- `stats` counts, and each peer, with peers holding an active WireGuard session first. For each peer, shows its
--- datagram path (`direct ip:port`, `derp <region>` through its home region, or `idle, home derp <region>` with no
--- session), bytes received and sent, and last handshake. Active peers are disco-pinged in parallel with a 2 s
--- timeout to show round-trip time and the pong's path (`-` if none arrives; a direct pong may switch the peer's path
--- to direct). Must run in a [`Poll.run`] task.
function Proxy.report(node: Tailnet.Node, stats?: NetProxy.Stats): string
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
  -- Ping each active peer in its own task so the page waits only for the slowest one.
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

--- Returns the proxy's home page as HTML. Lists a `http://<name>/` link for each single-label name from
--- [`Proxy.names`] (which a browser using the proxy's PAC file reaches through the proxy), followed by the status
--- page from [`Proxy.report`]. Must run in a [`Poll.run`] task.
function Proxy.home(node: Tailnet.Node, stats?: NetProxy.Stats): string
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

return Proxy
