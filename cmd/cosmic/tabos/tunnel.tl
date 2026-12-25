--- The tab's WireGuard tunnel ([`cosmic.wireguard`]), and which way leads to a host: the tailnet, the tunnel, or the
--- tailnet's exit node. A browser gives no UDP, so the tunnel always goes through a relay (`cosmic wireguard relay`).
---
--- The config and the relay's token are kept with the node's keys, which no program of the terminal can read.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local type Home = require("cmd.cosmic.tabos.home")
local Ip = require("internal.cosmic.ip")
local type Net = require("cosmic.net")
local type Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local type Tailnet = require("cosmic.tailnet")
-- Opened where a tunnel is read or made: a tab with none starts without it.
local type Wireguard = require("cosmic.wireguard")

local WAIT <const> = Clock.seconds(20)
--- The most bytes of a config file.
local CONFIG_MOST <const> = 65536

--- How long the config's DNS is not asked about names that may be anyone's, after it answered nothing.
local QUIET_NS <const> = Clock.seconds(30)

--- The prefixes that `texts` spell.
local function prefixes_of(texts: {string}): {Ip.Prefix}
  local out: mut {Ip.Prefix} = {}
  for _, text in ipairs(texts) do
    local prefix = Ip.prefix(text)
    if prefix ~= nil then out[#out + 1] = prefix end
  end
  return out
end

--- What reaches a tailnet's machines alone: Tailscale's own ranges.
local TAILNET <const> = prefixes_of({ "100.64.0.0/10", "fd7a:115c:a1e0::/48" })

--- Whether one of `prefixes` holds the address `bytes`.
local function holds(prefixes: {Ip.Prefix}, bytes: string): boolean
  for _, prefix in ipairs(prefixes) do
    if Ip.contains(prefix, bytes) then return true end
  end
  return false
end

--- Whether `outer` holds all of `inner`.
local function covers(outer: Ip.Prefix, inner: Ip.Prefix): boolean
  return outer.bits <= inner.bits and Ip.contains(outer, inner.bytes)
end

--- Which part of `whole` the `prefixes` take: 0 to 1.
local function share(prefixes: {Ip.Prefix}, whole: Ip.Prefix): number
  -- Of two prefixes, one holds the other or they share nothing, and in this order one stands before all that it holds.
  local sorted = table.move(prefixes, 1, #prefixes, 1, {})
  table.sort(sorted, function(a: Ip.Prefix, b: Ip.Prefix): boolean
    return if a.bytes == b.bytes then a.bits < b.bits else a.bytes < b.bytes end
  end)
  local part, last: number, Ip.Prefix? = 0.0, nil
  for _, prefix in ipairs(sorted) do
    if covers(prefix, whole) then return 1 end
    if covers(whole, prefix) and not (last ~= nil and covers(last, prefix)) then
      part = part + 2.0 ^ (whole.bits - prefix.bits)
      last = prefix
    end
  end
  return part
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

--- What a config says, with what is asked of it for each connection.
local record Read
  config: Wireguard.Config
  --- The prefixes that its peers take.
  prefixes: {Ip.Prefix}
  --- [`takes_most`].
  most: boolean
end

--- Whether `prefixes` are of a tunnel for the internet: they take most of the addresses of a family, as `0.0.0.0/0`
--- does, and `0.0.0.0/1, 128.0.0.0/1`, and all but the private ranges. IPv6's public addresses start with 001.
local function takes_most(prefixes: {Ip.Prefix}): boolean
  return share(prefixes, Ip.prefix("0.0.0.0/0")!) > 0.5 or share(prefixes, Ip.prefix("2000::/3")!) > 0.5
end

--- `config`, read once.
local function read_of(config: Wireguard.Config): Read
  local prefixes = prefixes_of(taken(config))
  return { config = config, prefixes = prefixes, most = takes_most(prefixes) }
end

--- The name `name` as names are compared: lower case, with no final dot.
local function bare(name: string): string
  return (name:lower():gsub("%.$", ""))
end

--- Whether the name `host` is `domain`, or in it.
local function within(host: string, domain: string): boolean
  local suffix = "." .. bare(domain)
  return suffix ~= "." and ("." .. bare(host)):sub(-#suffix) == suffix
end

--- How many bytes the peers of `tunnel` have sent.
local function received(tunnel: Wireguard.Tunnel): integer
  local bytes = 0
  for _, peer in ipairs(tunnel:status()) do
    bytes = bytes + peer.received_bytes
  end
  return bytes
end

--- What an `up` is given: a config file's text, the relay's URL and its token. Nil for what was kept.
local record Offer
  config?: string
  relay?: string
  token?: string
end

--- An [`Offer`] with nothing left out.
local record Whole
  config: string
  relay: string
  token: string
end

--- What an `up` did.
local record Risen
  --- Whether another config was there before.
  other: boolean
end

--- How a peer stands.
local record Peer
  --- Its public key.
  key: string
  endpoint: string
  allowed: {string}
  received_bytes: integer
  sent_bytes: integer
  --- How long ago its last handshake was; nil for none yet.
  seen_seconds?: integer
end

--- How the tunnel stands.
local record Standing
  wanted: boolean
  up: boolean
  --- Why it is not up where it is wanted, "" for nothing said.
  why: string
  --- Whether a config is kept.
  kept: boolean
  relay: string
  addresses: {string}
  peers: {Peer}
end

--- The tab's tunnel.
local class Tunnel
  keys: Home.Keys
  log: function(line: string)
  --- Called once a tunnel is up.
  on_up: function()
  mut tunnel?: Wireguard.Tunnel
  --- What the config that is kept says, once it was read.
  mut read?: Read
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
    return config == nil or config.most
  end

  --- What the config that is kept says; nil where it cannot be read.
  function known(self): Read?
    local Wires = require("cosmic.wireguard")
    if self.read == nil then
      local config, _ = Wires.decode(self:kept("config"))
      if config ~= nil then self.read = read_of(config) end
    end
    return self.read
  end

  --- Starts the tunnel of `text`, a config, and closes the one before it once it is up. Where it fails, that one stays.
  --- `keep` is called in between.
  function begin(self, text: string, relay: string, token: string, keep?: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
    local Wires = require("cosmic.wireguard")
    local config, bad = Wires.decode(text)
    if config == nil then return nil, bad end
    local mine = self.turn
    local tunnel, why = Wires.start(config, { log = self.log,
      relay = { url = relay, token = token } }, WAIT)
    if tunnel == nil then return nil, why end
    if self.turn ~= mine then
      tunnel:close()
      return nil, Failure.new("the tunnel was ended, or another came up, meanwhile")
    end
    if keep ~= nil then
      local ok, lost = keep()
      if ok == nil then
        tunnel:close()
        return nil, lost
      end
    end
    self:stop()
    self.tunnel, self.read = tunnel, read_of(config)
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
      local mine = self.turn
      local up, why = self:begin(self:kept("config"), self:kept("relay"), self:kept("token"))
      if up ~= nil then return self.on_up() end
      if self.tunnel ~= nil then return end
      -- One that was given up for the person's own `up` says nothing.
      if self.turn == mine then
        self.log("wireguard: " .. why.message)
        self.why = why.message
      end
      if not Clock.sleep(wait) then return end
      wait = math.min(wait * 2, Clock.seconds(60))
    end
  end

  --- `offer`, with what is kept in place of what it leaves out: nil and why where no tunnel can be started by it.
  function ready(self, offer: Offer): (Whole) | (nil, Failure)
    local Wires = require("cosmic.wireguard")
    local text, relay, token = offer.config or self:kept("config"), offer.relay or self:kept("relay"), offer.token or self:kept("token")
    if text == "" then
      return nil, Failure.new("this tab has no tunnel yet: `cosmic wireguard up FILE --relay=wss://…`")
    end
    if #text > CONFIG_MOST then return nil, Failure.new("a config of more than 64 KB") end
    if relay == "" or token == "" then
      return nil, Failure.new("a browser sends no UDP, so a tunnel here needs a relay: --relay=wss://…")
    end
    local config, bad = Wires.decode(text)
    if config == nil then return nil, bad end
    local made, why = Wires.new(config, { relay = { url = relay, token = token } })
    if made == nil then return nil, why end
    made:close()
    return { config = text, relay = relay, token = token }
  end

  --- Brings the tunnel up by `offer`, or as it was kept: whether it replaced one with another config, whose network may
  --- have the same addresses. Where that fails, all stays as it was, and nothing of `offer` is kept.
  function up(self, offer: Offer): (Risen) | (nil, Failure)
    local whole, bad = self:ready(offer)
    if whole == nil then return nil, bad end
    local was = self:kept("config")
    -- The latest one wins: over one before it, and over [`resume`].
    self.turn = self.turn + 1
    local begun, lost = self:begin(whole.config, whole.relay, whole.token, function(): (true) | (nil, Failure)
      return self.keys:write_all({ ["wireguard.config"] = whole.config, ["wireguard.relay"] = whole.relay,
        ["wireguard.token"] = whole.token, ["wireguard.on"] = "yes" })
    end)
    if begun == nil then return nil, lost end
    self.on_up()
    return { other = was ~= "" and was ~= whole.config }
  end

  --- Ends the tunnel. With `forget`, its config and token go too.
  function down(self, forget?: boolean): (true) | (nil, Failure)
    self:stop()
    local gone: mut {string: string} = { ["wireguard.on"] = "" }
    if forget == true then
      for _, name in ipairs({ "config", "relay", "token" }) do
        gone["wireguard." .. name] = ""
      end
      self.read = nil
    end
    local ok, why = self.keys:write_all(gone)
    if ok == nil then return nil, why end
    return true
  end

  --- How the tunnel stands. It says no key but the peers' public ones.
  function status(self): Standing
    local tunnel, read = self.tunnel, self.read
    local peers: mut {Peer} = {}
    if tunnel ~= nil then
      for i, peer in ipairs(tunnel:status()) do
        local seen = peer.last_handshake_ns
        peers[#peers + 1] = { key = peer.public_key, endpoint = peer.endpoint or "", allowed = tunnel.config.peers[i]!.allowed_ips,
          received_bytes = peer.received_bytes, sent_bytes = peer.sent_bytes,
          seen_seconds = if seen ~= nil then (Clock.now_ns() - seen) // Clock.seconds(1) else nil end }
      end
    end
    return { wanted = self:wanted(), up = tunnel ~= nil, why = self.why, kept = self:kept("config") ~= "", relay = self:kept("relay"),
      addresses = if read ~= nil then read.config.addresses else {} end, peers = peers }
  end

  --- Whether `host` is the tunnel's own, up or not, so that no one else is asked for it: a name in a domain of the
  --- config's (`DNS`), or an address that a tunnel for some addresses takes.
  function claims(self, host: string): boolean
    local read = if self:wanted() then self:known() else nil end
    if read == nil then return false end
    local bytes = Packet.address(host)
    if bytes ~= nil then return not read.most and holds(read.prefixes, bytes) end
    for _, domain in ipairs(read.config.search) do
      if within(host, domain) then return true end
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
    local before = received(tunnel)
    local found, why = tunnel:resolve(host, Clock.seconds(5))
    if found == nil then
      -- A peer that sent something meanwhile is there: only the name's own servers are not.
      if why.kind == "timeout" and received(tunnel) == before then
        self.quiet_until = Clock.monotonic_ns() + QUIET_NS
      end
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
    local bytes = Packet.address(host)
    if bytes ~= nil then return holds(TAILNET, bytes) end
    -- One label may be a machine's name, which only the node can tell.
    if self.node == nil and not bare(host):find(".", 1, true) then return true end
    return within(host, "ts.net") or within(host, self.tailnet)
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

--- What [`Tunnels.ways`] takes.
local record Around
  node?: Tailnet.Node
  tailnet: string
  away?: Failure
  exits: boolean
end

local record Tunnels
  type Around = Around
  type Offer = Offer
  type Whole = Whole
  type Risen = Risen
  type Peer = Peer
  type Standing = Standing
  type Tunnel = Tunnel
  type Ways = Ways
end

--- The tunnel that `keys` holds, not up yet.
function Tunnels.open(keys: Home.Keys, log: function(line: string), on_up: function()): Tunnel
  local tunnel: Tunnel = { keys = keys, log = log, on_up = on_up, why = "", turn = 0, tunnel = nil,
    read = nil, quiet_until = 0 }
  return tunnel
end

--- The ways by `tunnel` and by what is `around` it, each as in [`Ways`].
function Tunnels.ways(tunnel: Tunnel, around: Around): Ways
  local ways: Ways = { tunnel = tunnel, node = around.node, tailnet = around.tailnet, away = around.away, exits = around.exits }
  return ways
end

return Tunnels
