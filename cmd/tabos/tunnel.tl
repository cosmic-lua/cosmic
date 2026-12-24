--- The tab's WireGuard tunnel ([`cosmic.wireguard`]), and which way leads to a host: the tailnet, the tunnel, or the
--- tailnet's exit node. A browser gives no UDP, so the tunnel always goes through a relay (`cosmic wireguard relay`).
---
--- The config and the relay's token are kept with the node's keys, which no program of the terminal can read.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local type Home = require("cmd.tabos.home")
local Json = require("cosmic.json")
local type Net = require("cosmic.net")
local type Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local type Tailnet = require("cosmic.tailnet")
local Wireguard = require("cosmic.wireguard")

local type Ask = {string: Json.Value}

local WAIT <const> = Clock.seconds(20)
--- The most bytes of a config file.
local CONFIG_MOST <const> = 65536

--- How long the config's DNS is not asked about names that may be anyone's, after it answered nothing.
local QUIET_NS <const> = Clock.seconds(30)

--- What reaches a tailnet's machines alone: Tailscale's own ranges.
local TAILNET <const>: {string} = { "100.64.0.0/10", "fd7a:115c:a1e0::/48" }

--- The bits of the address `bytes`, as text of 0 and 1.
local function bits_of(bytes: string): string
  local out: mut {string} = {}
  for i = 1, #bytes do
    local byte = bytes:byte(i) or 0
    for at = 7, 0, -1 do
      out[#out + 1] = if ((byte >> at) & 1) == 1 then "1" else "0" end
    end
  end
  return table.concat(out)
end

--- The bits of each of `prefixes` that is of the family whose addresses have `size` bytes.
local function bits_in(prefixes: {string}, size: integer): {string}
  local out: mut {string} = {}
  for _, prefix in ipairs(prefixes) do
    local address, length = prefix:match("^(.+)/(%d+)$")
    local bytes = Packet.address(address or prefix)
    if bytes ~= nil and #bytes == size then
      out[#out + 1] = bits_of(bytes):sub(1, math.tointeger(tonumber(length or "")) or (size * 8))
    end
  end
  return out
end

--- Whether one of `prefixes` holds `address`, a numeric one; false for a name.
local function holds(prefixes: {string}, address: string): boolean
  local bytes = Packet.address(address)
  if bytes == nil then return false end
  local bits = bits_of(bytes)
  for _, prefix in ipairs(bits_in(prefixes, #bytes)) do
    if bits:sub(1, #prefix) == prefix then return true end
  end
  return false
end

--- Which part of what starts with the bits `under` the `prefixes`, bits too, take: 0 to 1.
local function share(prefixes: {string}, under: string): number
  local inside: mut {string} = {}
  for _, prefix in ipairs(prefixes) do
    if under:sub(1, #prefix) == prefix then return 1 end
    if prefix:sub(1, #under) == under then inside[#inside + 1] = prefix end
  end
  if #inside == 0 then return 0 end
  return (share(inside, under .. "0") + share(inside, under .. "1")) / 2
end

--- The prefixes that the peers of `config` take.
local function taken(config: Wireguard.Config): {string}
  local out: mut {string} = {}
  for _, peer in ipairs(config.peers) do
    for _, prefix in ipairs(peer.allowed_ips) do
      out[#out + 1] = prefix
    end
  end
  return out
end

--- Whether `config` is of a tunnel for the internet: its peers take most of the addresses of a family, as `0.0.0.0/0`
--- does, and `0.0.0.0/1, 128.0.0.0/1`, and all but the private ranges. IPv6's public addresses start with 001.
local function takes_most(config: Wireguard.Config): boolean
  local prefixes = taken(config)
  return share(bits_in(prefixes, 4), "") > 0.5 or share(bits_in(prefixes, 16), "001") > 0.5
end

--- The tab's tunnel.
local class Tunnel
  keys: Home.Keys
  --- Opens a WebSocket: the host's.
  web_socket?: Wireguard.WebSocketDial
  log: function(line: string)
  --- Called once a tunnel is up.
  on_up: function()
  mut tunnel?: Wireguard.Tunnel
  --- What the config that is kept says, once it was read.
  mut config?: Wireguard.Config
  --- Why it is not up where it should be, "" for nothing said.
  mut why: string
  --- Counts what makes an `up` that still waits come too late: another that came up, an end, a Ctrl-C.
  mut turn: integer
  --- Until when the config's DNS is not asked about names that may be anyone's.
  mut quiet_until: integer

  function kept(self, name: string): string
    local held, _ = self.keys:read("wireguard." .. name)
    return if held is string then held else "" end
  end

  --- Whether the tab is to have its tunnel, up now or not.
  function wanted(self): boolean
    return self:kept("on") == "yes"
  end

  --- Whether the tunnel is to carry what goes to the internet: also while it is not up, so that nothing goes
  --- another way meanwhile.
  function carries_all(self): boolean
    if not self:wanted() then return false end
    local config = self:known()
    return config == nil or takes_most(config)
  end

  --- What the config that is kept says; nil where it cannot be read.
  function known(self): Wireguard.Config?
    if self.config == nil then
      local read, _ = Wireguard.decode(self:kept("config"))
      self.config = read
    end
    return self.config
  end

  --- Starts the tunnel of `text`, a config, and closes the one before it once it is up. Where it fails, that one stays.
  function begin(self, text: string, relay: string, token: string): (true) | (nil, Failure)
    local config, bad = Wireguard.decode(text)
    if config == nil then return nil, bad end
    local mine = self.turn
    local tunnel, why = Wireguard.start(config, { log = self.log,
      relay = { url = relay, token = token, web_socket = self.web_socket } }, WAIT)
    if tunnel == nil then return nil, why end
    if self.turn ~= mine then
      tunnel:close()
      return nil, Failure.new("the tunnel was ended, or another came up, meanwhile")
    end
    self:stop()
    self.tunnel, self.config = tunnel, config
    return true
  end

  --- Closes the tunnel, and has one that is still coming up end.
  function stop(self)
    local tunnel = self.tunnel
    self.turn = self.turn + 1
    self.tunnel, self.why, self.quiet_until = nil, "", 0
    if tunnel ~= nil then tunnel:close() end
  end

  --- Gives up an `up` that still waits. What is up stays up.
  function cancel(self)
    self.turn = self.turn + 1
  end

  --- Brings the tunnel up again after a load of the page, and tries on while it is wanted and there is none.
  function resume(self)
    local wait = Clock.seconds(1)
    while self:wanted() and self.tunnel == nil do
      local up, why = self:begin(self:kept("config"), self:kept("relay"), self:kept("token"))
      if up ~= nil then return self.on_up() end
      if self.tunnel ~= nil then return end
      self.log("wireguard: " .. why.message)
      self.why = why.message
      if not Clock.sleep(wait) then return end
      wait = math.min(wait * 2, Clock.seconds(60))
    end
  end

  --- Brings the tunnel up as `ask` says, with its config, relay and token, or as it was kept. Where that fails, all
  --- stays as it was, and nothing of `ask` is kept.
  function up(self, ask: Ask): (Ask) | (nil, Failure)
    local config, relay, token = ask["config"], ask["relay"], ask["token"]
    local was = self:kept("config")
    if not (config is string) then
      if was == "" then
        return nil, Failure.new("this tab has no tunnel yet: `cosmic wireguard up FILE --relay=wss://…`")
      end
      config = was
    elseif #config > CONFIG_MOST then
      return nil, Failure.new("a config of more than 64 KB")
    end
    if not (relay is string) then relay = self:kept("relay") end
    if not (token is string) then token = self:kept("token") end
    if relay == "" or token == "" then
      return nil, Failure.new("a browser sends no UDP, so a tunnel here needs a relay: --relay=wss://…")
    end
    local begun, lost = self:begin(config, relay, token)
    if begun == nil then return nil, lost end
    for _, one in ipairs({ { "config", config }, { "relay", relay }, { "token", token }, { "on", "yes" } }) do
      local ok, why = self.keys:write("wireguard." .. one[1]!, one[2]!)
      if ok == nil then
        self:stop()
        self.config = nil
        return nil, why
      end
    end
    self.on_up()
    -- Another network may have the addresses of the one before.
    return self:status(was ~= "" and was ~= config)
  end

  --- Ends the tunnel. With `forget`, its config and token go too.
  function down(self, forget?: boolean): (Ask) | (nil, Failure)
    self:stop()
    for _, name in ipairs(if forget == true then { "on", "config", "relay", "token" } else { "on" } end) do
      local ok, why = self.keys:write("wireguard." .. name, "")
      if ok == nil then return nil, why end
    end
    if forget == true then self.config = nil end
    return {}
  end

  --- How the tunnel stands. It says no key but the peers' public ones.
  --- `other` says that an `up` replaced another config.
  function status(self, other?: boolean): Ask
    local tunnel, config = self.tunnel, self.config
    local peers: mut {Json.Value} = {}
    if tunnel ~= nil then
      for i, peer in ipairs(tunnel:status()) do
        local seen = peer.last_handshake_ns
        peers[#peers + 1] = { key = peer.public_key, endpoint = peer.endpoint or "",
          allowed = table.concat(tunnel.config.peers[i]!.allowed_ips, ", "), rx = peer.received_bytes, tx = peer.sent_bytes,
          seen = if seen ~= nil then seen // 1000000 else 0 end }
      end
    end
    return { other = other == true, wanted = self:wanted(), up = tunnel ~= nil, why = self.why, kept = self:kept("config") ~= "",
      relay = self:kept("relay"), addresses = if config ~= nil then table.concat(config.addresses, ", ") else "" end,
      all = self:carries_all(), peers = Json.array(peers) }
  end

  --- Whether `host` is the tunnel's own, up or not, so that no one else is asked for it: a name in a domain of the
  --- config's (`DNS`), or an address that a tunnel for some addresses takes.
  function claims(self, host: string): boolean
    local config = if self:wanted() then self:known() else nil end
    if config == nil then return false end
    if Packet.address(host) ~= nil then
      return not takes_most(config) and holds(taken(config), host)
    end
    for _, domain in ipairs(config.search) do
      local suffix = "." .. domain:lower()
      if ("." .. host:lower()):sub(-#suffix) == suffix then return true end
    end
    return false
  end

  --- An address of `host` that the tunnel takes, "" for none. A name is asked of the config's own servers.
  function lookup(self, host: string): string
    local tunnel = self.tunnel
    if tunnel == nil then return "" end
    if Packet.address(host) ~= nil then return if tunnel:takes(host) then host else "" end end
    if #tunnel.config.dns == 0 then return "" end
    local own = self:claims(host)
    if not own and Clock.monotonic_ns() < self.quiet_until then return "" end
    local found, why = tunnel:resolve(host, Clock.seconds(5))
    if found == nil then
      if why.kind == "timeout" then self.quiet_until = Clock.monotonic_ns() + QUIET_NS end
      return ""
    end
    for _, address in ipairs(found) do
      if tunnel:takes(address) then return address end
    end
    return ""
  end
end

--- What carries the connections of the tab.
local class Ways
  --- The tailnet's node, where it is up.
  node?: Tailnet.Node
  tunnel: Tunnel
  --- What the names of the tailnet that this tab is on, up or not, end in: "" for none.
  tailnet: string
  --- Why there is no node, where this tab is on a tailnet.
  away?: Failure
  --- Whether an exit node is to carry the internet.
  exits: boolean

  --- What the tailnet's own names end in, "" for no tailnet.
  function suffix(self): string
    local node = self.node
    return if node ~= nil then node:suffix() else "" end
  end

  --- The address of a machine of the tailnet that has the name or address `host`; nil for none.
  function lookup(self, host: string): string?
    local node = self.node
    if node == nil then return nil end
    local address = node:lookup(host)
    -- A numeric address is of the tailnet where a machine there has it.
    if address == host and node:whois(host) == false then return nil end
    return address
  end

  --- Whether `host` is a name or an address of the tailnet that this tab is on, known there or not: no one else is to
  --- hear of it.
  function own(self, host: string): boolean
    if self.node == nil and self.away == nil then return false end
    if Packet.address(host) ~= nil then return holds(TAILNET, host) end
    local name, suffix = "." .. host:lower(), "." .. self.tailnet
    return name:sub(-7) == ".ts.net" or (suffix ~= "." and name:sub(-#suffix) == suffix)
  end

  --- Connects to `host`: a machine of the tailnet first, then what the tunnel takes, then the tailnet's exit node.
  function dial(self, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local node, kept = self.node, self.tunnel
    local tunnel = kept.tunnel
    local own = self:own(host)
    if own or (node ~= nil and self:lookup(host) ~= nil) then
      if node == nil then
        return nil, self.away or Failure.new("this tab is not on its tailnet yet")
      end
      return node:dial(host, port, opts)
    end
    local all = kept:carries_all()
    if tunnel ~= nil then
      if not all then
        local address = kept:lookup(host)
        if address ~= "" then return tunnel:dial(address, port, opts) end
      end
      -- Its own words say why: no DNS line, no answer, or no peer that takes the address.
      if all or kept:claims(host) or (node == nil and not self.exits) then
        return tunnel:dial(host, port, opts)
      end
    elseif all or kept:claims(host) then
      return nil, Failure.new("the WireGuard tunnel carries " .. (if all then "every site" else host end) ..
          ", and it is not up: `cosmic wireguard status` says why, `cosmic wireguard down` ends that")
    end
    if node == nil then
      return nil, self.away or Failure.new("the WireGuard tunnel is not up: `cosmic wireguard status` says why")
    end
    return node:dial(host, port, opts)
  end
end

local record Tunnels
  type Tunnel = Tunnel
  type Ways = Ways
end

--- The tunnel that `keys` holds, not up yet. `web_socket` opens a WebSocket; nil for cosmic's own.
function Tunnels.open(keys: Home.Keys, log: function(line: string), on_up: function(), web_socket?: Wireguard.WebSocketDial): Tunnel
  local tunnel: Tunnel = { keys = keys, log = log, on_up = on_up, web_socket = web_socket, why = "", turn = 0, tunnel = nil,
    config = nil, quiet_until = 0 }
  return tunnel
end

--- What [`Tunnels.ways`] takes.
local record Around
  node?: Tailnet.Node
  tailnet: string
  away?: Failure
  exits: boolean
end

--- The ways by `tunnel` and by what is `around` it, each as in [`Ways`].
function Tunnels.ways(tunnel: Tunnel, around: Around): Ways
  local ways: Ways = { tunnel = tunnel, node = around.node, tailnet = around.tailnet, away = around.away, exits = around.exits }
  return ways
end

return Tunnels
