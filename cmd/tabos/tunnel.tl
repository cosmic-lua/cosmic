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

--- Whether some peer of `config` takes every address of a family.
local function takes_all(config: Wireguard.Config): boolean
  for _, peer in ipairs(config.peers) do
    for _, prefix in ipairs(peer.allowed_ips) do
      if prefix:find("/0$") ~= nil then return true end
    end
  end
  return false
end

--- The tab's tunnel.
local class Tunnel
  keys: Home.Keys
  --- Opens a WebSocket: the host's.
  web_socket?: Wireguard.WebSocketDial
  log: function(line: string)
  mut tunnel?: Wireguard.Tunnel
  mut config?: Wireguard.Config
  --- Why it is not up where it should be, "" for nothing said.
  mut why: string
  --- Counts each begin and stop, so that a slow begin sees that another came after it.
  mut turn: integer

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
    return config == nil or takes_all(config)
  end

  --- What the config that is kept says; nil where it cannot be read.
  function known(self): Wireguard.Config?
    if self.config == nil then
      local read, _ = Wireguard.decode(self:kept("config"))
      self.config = read
    end
    return self.config
  end

  --- Brings the tunnel up from what is kept, once.
  function begin(self): (true) | (nil, Failure)
    local config, bad = Wireguard.decode(self:kept("config"))
    if config == nil then return nil, bad end
    self:stop()
    self.config = config
    local mine = self.turn
    local tunnel, why = Wireguard.start(config, { log = self.log,
      relay = { url = self:kept("relay"), token = self:kept("token"), web_socket = self.web_socket } }, WAIT)
    if tunnel == nil then
      if self.turn == mine then self.why = why.message end
      return nil, why
    end
    if self.turn ~= mine then
      tunnel:close()
      return nil, Failure.new("the tunnel was ended meanwhile")
    end
    self.tunnel, self.why = tunnel, ""
    return true
  end

  --- Brings the tunnel up again after a load of the page, and tries on while it is wanted and no one else began it.
  function resume(self)
    local wait = Clock.seconds(1)
    while self:wanted() do
      local mine = self.turn + 1
      local up, why = self:begin()
      if up ~= nil or self.turn ~= mine then return end
      self.log("wireguard: " .. why.message)
      if Clock.sleep(wait) == nil then return end
      if self.turn ~= mine then return end
      wait = math.min(wait * 2, Clock.seconds(60))
    end
  end

  --- Closes the tunnel, which stays wanted.
  function stop(self)
    self.turn = self.turn + 1
    local tunnel = self.tunnel
    self.tunnel, self.config, self.why = nil, nil, ""
    if tunnel ~= nil then tunnel:close() end
  end

  --- Brings the tunnel up as `ask` says, with its config, relay and token, or as it was kept.
  function up(self, ask: Ask): (Ask) | (nil, Failure)
    local config, relay, token = ask["config"], ask["relay"], ask["token"]
    if config is string then
      if #config > CONFIG_MOST then return nil, Failure.new("a config of more than 64 KB") end
      local read, bad = Wireguard.decode(config)
      if read == nil then return nil, bad end
    elseif self:kept("config") == "" then
      return nil, Failure.new("this tab has no tunnel yet: `cosmic wireguard up FILE --relay=wss://…`")
    end
    if (if relay is string then relay else self:kept("relay") end) == "" or
        (if token is string then token else self:kept("token") end) == "" then
      return nil, Failure.new("a browser sends no UDP, so a tunnel here needs a relay: --relay=wss://…")
    end
    for name, value in pairs({ config = config, relay = relay, token = token }) do
      if value is string then
        local ok, why = self.keys:write("wireguard." .. name, value)
        if ok == nil then return nil, why end
      end
    end
    local was = self:wanted()
    local ok, why = self.keys:write("wireguard.on", "yes")
    if ok == nil then return nil, why end
    local begun, lost = self:begin()
    if begun == nil then
      -- One that was wanted before stays so: what it is to carry goes no other way.
      if not was then
        local ended, bad = self:down()
        if ended == nil then return nil, bad end
      end
      return nil, lost
    end
    return self:status()
  end

  --- Ends the tunnel. With `forget`, its config and token go too.
  function down(self, forget?: boolean): (Ask) | (nil, Failure)
    self:stop()
    for _, name in ipairs(if forget == true then { "on", "config", "relay", "token" } else { "on" } end) do
      local ok, why = self.keys:write("wireguard." .. name, "")
      if ok == nil then return nil, why end
    end
    return {}
  end

  --- How the tunnel stands. It says no key but the peers' public ones.
  function status(self): Ask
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
    return { wanted = self:wanted(), up = tunnel ~= nil, why = self.why, kept = self:kept("config") ~= "",
      relay = self:kept("relay"), addresses = if config ~= nil then table.concat(config.addresses, ", ") else "" end,
      all = self:carries_all(), peers = Json.array(peers) }
  end

  --- Whether `host` is a name in a domain of the config's own (`DNS`), which the public is never asked for.
  function claims(self, host: string): boolean
    local config = if self:wanted() then self:known() else nil end
    if config == nil then return false end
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
    local addresses: {string}? = nil
    if Packet.address(host) ~= nil then
      addresses = { host }
    elseif #tunnel.config.dns > 0 then
      local found, _ = tunnel:resolve(host, Clock.seconds(5))
      addresses = found
    end
    for _, address in ipairs(addresses or {}) do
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
  --- Why there is no node.
  away?: Failure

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

  --- Connects to `host`: a machine of the tailnet first, then what the tunnel takes, then the tailnet's exit node.
  function dial(self, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local node, tunnel = self.node, self.tunnel.tunnel
    if node ~= nil and self:lookup(host) ~= nil then return node:dial(host, port, opts) end
    if tunnel ~= nil then
      local address = self.tunnel:lookup(host)
      if address ~= "" then return tunnel:dial(address, port, opts) end
      -- Its own words say why: no DNS line, no answer, or no peer that takes the address.
      if self.tunnel:carries_all() or self.tunnel:claims(host) or (node == nil and self.away == nil) then
        return tunnel:dial(host, port, opts)
      end
    elseif self.tunnel:carries_all() then
      return nil, Failure.new("the WireGuard tunnel carries every site, and it is not up: `cosmic wireguard up` tries again, `cosmic wireguard down` ends that")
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
function Tunnels.open(keys: Home.Keys, log: function(line: string), web_socket?: Wireguard.WebSocketDial): Tunnel
  local tunnel: Tunnel = { keys = keys, log = log, web_socket = web_socket, why = "", turn = 0, tunnel = nil, config = nil }
  return tunnel
end

--- The ways by `node`, where it is up, and `tunnel`. `away` is why there is no node, where one is to carry everything.
function Tunnels.ways(tunnel: Tunnel, node?: Tailnet.Node, away?: Failure): Ways
  local ways: Ways = { tunnel = tunnel, node = node, away = away }
  return ways
end

return Tunnels
