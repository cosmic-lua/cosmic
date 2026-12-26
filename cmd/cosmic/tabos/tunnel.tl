--- The tab's WireGuard tunnel ([`cosmic.wireguard`]), as the tab's router ([`cosmic.net.router`]) takes it. A browser gives no UDP, so the tunnel always goes through a relay (`cosmic wireguard relay`).
---
--- The config and the relay's token are kept with the node's keys, which no program of the terminal can read.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local type Home = require("cmd.cosmic.tabos.home")
local Router = require("cosmic.net.router")
local type Tailnet = require("cosmic.tailnet")
-- Opened where a tunnel is read or made: a tab with none starts without it.
local type Wireguard = require("cosmic.wireguard")

local WAIT <const> = Clock.seconds(20)
--- The most bytes of a config file.
local CONFIG_MOST <const> = 65536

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
  --- The tunnel while it is up, as the router takes it.
  mut carrier?: Router.Network
  --- What the config that is kept says, once it was read.
  mut config?: Wireguard.Config
  --- Why it is not up where it should be, "" for nothing said.
  mut why: string
  --- Counts what makes an `up` that still waits come too late: another that came up, an end, a Ctrl-C.
  mut turn: integer

  function kept(self, name: string): string
    local held, _ = self.keys:read("wireguard." .. name)
    return if held is string then held else "" end
  end

  --- Whether the tab is to have its tunnel, up now or not.
  function wanted(self): boolean
    return self:kept("on") == "yes"
  end

  --- The tunnel as the router takes it, up or not, so that nothing goes another way while it is not; nil where the tab is to have none.
  function network(self): Router.Network?
    if not self:wanted() then return nil end
    if self.carrier ~= nil then return self.carrier end
    return Router.wireguard{ config = self:known(), away = Failure.new("the WireGuard tunnel carries this site, and it is not up: " ..
        "`cosmic wireguard status` says why, `cosmic wireguard down` ends that") }
  end

  --- Whether the tunnel is to carry what goes to the internet, up now or not.
  function carries_all(self): boolean
    local network = self:network()
    return network ~= nil and network:carries_rest()
  end

  --- What the config that is kept says; nil where it cannot be read.
  function known(self): Wireguard.Config?
    if self.config == nil then
      local Wires = require("cosmic.wireguard")
      local config, _ = Wires.decode(self:kept("config"))
      self.config = config
    end
    return self.config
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
    self.tunnel, self.config, self.carrier = tunnel, config, Router.wireguard{ config = config, tunnel = tunnel }
    return true
  end

  --- Closes the tunnel, and has one that is still coming up end.
  function stop(self)
    local tunnel = self.tunnel
    self.turn = self.turn + 1
    self.tunnel, self.carrier, self.why = nil, nil, ""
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
      self.config = nil
    end
    local ok, why = self.keys:write_all(gone)
    if ok == nil then return nil, why end
    return true
  end

  --- How the tunnel stands. It says no key but the peers' public ones.
  function status(self): Standing
    local tunnel, config = self.tunnel, self.config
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
      addresses = if config ~= nil then config.addresses else {} end, peers = peers }
  end
end

--- What carries the connections of the tab.
local class Ways
  router: Router
  --- The tailnet's node, where it is up.
  node?: Tailnet.Node

  --- The whole name of the machine or the Service of the tailnet that `host` names by its first label, which is the name in its
  --- certificate; `host` where it names none so.
  function full(self, host: string): string
    local node = self.node
    if node == nil or host:find("[.:]") ~= nil or node:suffix() == "" or node:lookup(host) == nil then
      return host
    end
    return host:lower() .. "." .. node:suffix()
  end
end

local record Tunnels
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
    carrier = nil, config = nil }
  return tunnel
end

--- The ways by `networks`, one of them that of `node`, where it is up.
function Tunnels.ways(networks: {Router.Network}, node?: Tailnet.Node): Ways
  return { router = Router.new(networks), node = node }
end

return Tunnels
