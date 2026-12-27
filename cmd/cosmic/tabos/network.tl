--- Where the tab's connections go: its node of a tailnet, that tailnet's exit node, its WireGuard tunnel, or the browser's own way.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local type Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local type Key = require("cosmic.key")
local OwnSite = require("cmd.cosmic.tabos.own_site")
local type Page = require("cmd.cosmic.tabos.page")
local Poll = require("cosmic.poll")
local Router = require("cosmic.net.router")
local TailKey = require("cosmic.tailnet.key")
local Tailnet = require("cosmic.tailnet")
local Tunnels = require("cmd.cosmic.tabos.tunnel")
local Ways = require("cmd.cosmic.tabos.ways")

local type Ask = {string: Json.Value}

local class Network
  page: Page.Page
  keys: Home.Keys
  --- The WireGuard tunnel, where the tab has one.
  tunnel: Tunnels.Tunnel
  --- The tab's own site, which listens only while the node is up and the person has it on.
  site: OwnSite.OwnSite
  mut node?: Tailnet.Node
  mut up: boolean
  --- Where a person approves this machine, while that is waited for, or "".
  mut login: string

  --- The node, once it is up.
  function online(self): (Tailnet.Node) | (nil, Failure)
    local node = self.node
    if node == nil or not self.up then
      local out = self:way_out()
      if out == "" then return nil, Failure.new("this tab is not on a tailnet yet") end
      return nil, Failure.new("this tab is not on its tailnet yet, whose exit node " .. out ..
          " carries every site: `cosmic tailscale up --exit-node=` ends that")
    end
    return node
  end

  --- What carries a connection now: the tailnet, the tunnel, or both.
  function ways(self): (Tunnels.Ways) | (nil, Failure)
    local node, why = self:online()
    local tunnel = self.tunnel:network()
    local networks: mut {Router.Network} = {}
    local out = self:way_out() ~= ""
    if node ~= nil or out or (self.keys:kept("tab.control") ~= "" and self.keys:kept("tab.down") == "") then
      networks[1] = Router.tailnet{ node = node, suffix = self.keys:kept("secret.suffix"), away = why, exit = out }
    end
    -- Last, so that a tunnel for everything goes before an exit node.
    if tunnel ~= nil then networks[#networks + 1] = tunnel end
    if node == nil and #networks == 0 then return nil, why end
    return Tunnels.ways(networks, node)
  end

  --- Tells the page that the node is up, and keeps what its tailnet's names end in, which a start with no network knows by.
  function risen(self, node: Tailnet.Node)
    self.login = ""
    local status = node:status()
    local me = if status ~= nil then status.self else nil end
    if me ~= nil then local _, _ = self.keys:write("secret.suffix", Ways.suffix(me.dns_name)) end
    self.page:event("up", {})
  end

  --- Which way leads to `host`: `node`, the tailnet, the WireGuard tunnel and what an exit node carries, or `browser`, a public site. What a
  --- model's `agent` runs has the browser's way alone, exit node or not; so have the companies whose keys go there, and
  --- `git` with a token for GitHub. It fails where the store cannot be read, as the host may be a private one.
  function way(self, host: string, agent: boolean, git: boolean): (string) | (nil, Failure)
    if Ways.company(host) then return "browser" end
    -- Else a program could have the person sign it in by the browser, and hold the token itself.
    if host == Ways.SIGN_IN then
      return nil, Failure.new(host .. " is for the desktop alone: type `cosmic agent key github` in a terminal")
    end
    if git and host == "api.github.com" and self.keys:kept("secret.github") ~= "" then
      return "browser"
    end
    local held: mut {string: string} = {}
    for _, name in ipairs({ "tab.control", "secret.suffix", "tab.down", "tab.exit", "wireguard.on", "wireguard.config" }) do
      local got, why = self.keys:read(name)
      if got == nil then return nil, why end
      held[name] = if got is string then got else "" end
    end
    if Ways.own(host, if held["tab.control"] ~= "" then held["secret.suffix"] or "" else "" end) then
      return "node"
    end
    local ways, _ = self:ways()
    if ways == nil then return "browser" end
    -- The names that an agent asks for do not go into the tunnel, whose DNS would hear and answer them.
    local led = ways.router:way(host, { quiet = agent })
    return if led.own or (led.network ~= nil and not agent) then "node" else "browser" end
  end

  --- The machines of the tailnet, or the exit node that still carries every site where this tab is not on one.
  function machines(self): Ask
    local me, _ = self:status()
    if me ~= nil then
      return { joined = true, exit = "", machines = Json.array(require("cmd.cosmic.tabos.commands").machines(me)) }
    end
    return { joined = false, exit = self:way_out(), machines = Json.array({}) }
  end

  --- Joins the tailnet as `ask` says, or as it was joined before.
  function join(self, ask: Ask): (Ask) | (nil, Failure)
    if self.node ~= nil then return nil, Failure.new("this tab has a node already") end
    local control, key, name = ask["control"], ask["control_key"], ask["name"]
    if not (control is string) or not (name is string) then
      return nil, Failure.new("join takes a control and a name")
    end
    local public: Key.Public? = nil
    if key is string then
      local read, why = TailKey.parse_public("machine", key)
      if read == nil then return nil, why end
      public = read
    end
    local auth = ask["auth_key"]
    -- By its address, which stays with the machine: another may take its name.
    local exit = self.keys:kept("tab.exit_at")
    local node = Tailnet.new{ hostname = name, state = self.keys, control_url = control, control_key = public,
      auth_key = if auth is string then auth else "" end, derp_http = control:find("^http://") ~= nil,
      exit_node = if exit ~= "" then exit else nil end,
      on_login_url = function(url: string)
        self.login = url
        self.page:event("login", { url = url })
        if self.up then self:signed_in_again() end
      end,
      log = function(line: string) self.page:event("log", { text = line }) end }
    self.node, self.login = node, ""
    local _, _ = self.keys:write("tab.down", "")
    Poll.spawn(function()
      local ok, why = node:up(Clock.seconds(1800))
      if self.node ~= node then return end
      if ok == nil then
        node:close()
        self.node = nil
        self.page:event("down", { why = why.message })
        return
      end
      self.up = true
      local _, _ = self.keys:write("tab.control", control)
      local _, _ = self.keys:write("tab.name", name)
      if key is string then local _, _ = self.keys:write("tab.key", key) end
      local serve, _ = self.keys:read("tab.serve")
      if serve == "on" then local _, _ = self:serve(true) end
      self:risen(node)
    end)
    return {}
  end

  --- Has the machine `name` carry what goes to the internet, now and at the next join; "" for none.
  --- To have none takes no tailnet, which may not come back.
  function exit(self, name: string): (Ask) | (nil, Failure)
    local node, why = self:online()
    local address = ""
    if node ~= nil then
      local ok, why2 = node:use_exit_node(if name ~= "" then name else nil end)
      if ok == nil then return nil, why2 end
      address = if name ~= "" then node:lookup(name) or name else "" end
    elseif name ~= "" then
      return nil, why
    elseif self.node ~= nil then
      local _, _ = self.node!:use_exit_node(nil)
    end
    for key, value in pairs({ ["tab.exit"] = name, ["tab.exit_at"] = address }) do
      local kept, why3 = self.keys:write(key, value)
      if kept == nil then return nil, why3 end
    end
    return {}
  end

  --- The machine that carries what the tailnet does not have, "" for none: also while it is away, or this tab is not on
  --- its tailnet yet, so that nothing goes another way meanwhile.
  function way_out(self): string
    if self.keys:kept("tab.down") ~= "" then return "" end
    return self.keys:kept("tab.exit")
  end

  --- Tells the page once a node whose key had expired is approved again.
  function signed_in_again(self)
    Poll.spawn(function()
      while Clock.sleep(Clock.seconds(2)) do
        local node = self.node
        if node == nil then return end
        local status = node:status()
        if status ~= nil and status.backend_state == "Running" then
          self:risen(node)
          return
        end
      end
    end)
  end

  --- Closes the node, and forgets its keys.
  function leave(self): (Ask) | (nil, Failure)
    local _, _ = self:serve(false)
    local node = self.node
    self.node, self.up = nil, false
    if node ~= nil then node:close() end
    local ok, why = self.keys:forget()
    -- The next tailnet has its own names.
    if ok ~= nil then ok, why = self.keys:write("secret.suffix", "") end
    if ok == nil then return nil, why end
    return {}
  end

  function status(self): (Ask) | (nil, Failure)
    local node, why = self:online()
    if node == nil then return nil, why end
    local status, why2 = node:status()
    if status == nil then return nil, why2 end
    local peers: mut {Json.Value} = {}
    for _, p in ipairs(status.peers) do
      local user = status.users[p.user_id]
      peers[#peers + 1] = { name = p.host_name, dns = p.dns_name, os = p.os, online = p.online, address = p.addresses[1] or "",
        exit = if p.exit_node then "used" elseif p.exit_node_option then "offered" else "" end,
        user = if user ~= nil then user.login_name else "" end }
    end
    local services: mut {Json.Value} = {}
    for i, name in ipairs(self:services()) do
      services[i] = { name = name:match("^[^.]+") or name, dns = name, address = node:lookup(name) or "" }
    end
    local me = status.self
    local exit, exit_why = self.keys:kept("tab.exit"), ""
    if exit ~= "" then
      local found, lost = node:exit_node()
      if found == nil then
        exit_why = lost.message
      elseif found.online == false then
        exit_why = "it is offline"
      end
    end
    return { exit = exit, exit_why = exit_why, name = if me ~= nil then me.host_name else "" end, dns = if me ~= nil then me.dns_name else "" end,
      address = status.addresses[1] or "", peers = Json.array(peers), services = Json.array(services), serving = self.site.listener ~= nil }
  end

  --- The whole names of the tailnet's Services. A Tailscale Service has a name in the tailnet's DNS and no machine of its own.
  function services(self): {string}
    local node, _ = self:online()
    local map = if node ~= nil then node:netmap() else nil end
    local dns = if map ~= nil then map.dns else nil end
    local out, seen: mut {string}, mut {string: boolean} = {}, {}
    for _, one in ipairs((if dns ~= nil then Json.array_of(dns["ExtraRecords"]) else nil end) or {}) do
      local name = (Json.string_of((Json.object_of(one) or {})["Name"]) or ""):lower():gsub("%.$", "")
      if name ~= "" and not (seen[name] == true) then
        seen[name] = true
        out[#out + 1] = name
      end
    end
    return out
  end

  --- Closes the node and goes on without one; the next join is the same machine again.
  --- `again` where that join follows at once: the tab still counts as on its tailnet, and what an exit node carries
  --- goes no other way meanwhile.
  function down(self, again: boolean): (Ask) | (nil, Failure)
    local node = self.node
    if node == nil then return nil, Failure.new("this tab is not on a tailnet") end
    self.node, self.up = nil, false
    self.site:close()
    node:close()
    if not again then
      local ok, why = self.keys:write("tab.down", "yes")
      if ok == nil then return nil, why end
    end
    self.page:event("down", { why = "" })
    return {}
  end

  --- Begins or ends the tab's own site, now and at the next join.
  function serve(self, on: boolean): (true) | (nil, Failure)
    if on and self.site.listener ~= nil then return true end
    if not on then
      self.site:close()
    else
      local node, why = self:online()
      if node == nil then return nil, why end
      local ok, why2 = self.site:open(node)
      if ok == nil then return nil, why2 end
    end
    local _, _ = self.keys:write("tab.serve", if on then "on" else "off" end)
    return true
  end
end

local record Module
  type Network = Network
  --- What it answers the page, by the request's name.
  DOES: {string: function(self: Network, ask: Ask): (Ask) | (nil, Failure)}
end

Module.DOES = {
  join = function(self, ask): (Ask) | (nil, Failure)
    return self:join(ask)
  end,
  down = function(self, ask): (Ask) | (nil, Failure)
    return self:down(ask["again"] == true)
  end,
  status = function(self, _ask): (Ask) | (nil, Failure)
    return self:status()
  end,
  localapi = function(self, ask): (Ask) | (nil, Failure)
    local LocalApi = require("cmd.cosmic.tabos.local_api")
    local request = ask["request"]
    if not (request is string) then return nil, Failure.new("localapi takes a request") end
    local node, why = self:online()
    return { reply = LocalApi.answer(request, if node ~= nil then LocalApi.of(node) else nil end,
      if why ~= nil then why.message else "" end) }
  end,
  exit = function(self, ask): (Ask) | (nil, Failure)
    local name = ask["name"]
    if not (name is string) then return nil, Failure.new("exit takes a name") end
    return self:exit(name)
  end,
  machines = function(self, _ask): (Ask) | (nil, Failure)
    return self:machines()
  end,
  way = function(self, ask): (Ask) | (nil, Failure)
    local host = ask["host"]
    if not (host is string) then return nil, Failure.new("way takes a host") end
    local way, why = self:way(host, ask["agent"] == true, ask["git"] == true)
    if way == nil then return nil, why end
    return { way = way }
  end,
}

--- The network of the tab with these `keys`, on no tailnet yet.
function Module.new(page: Page.Page, keys: Home.Keys, files: Home.Files): Network
  local network: Network = { page = page, keys = keys, tunnel = Tunnels.open(keys, function(line: string)
    page:event("log", { text = line })
  end, function() page:event("tunnel", {}) end),
    site = OwnSite.new(page, files), node = nil, up = false, login = "" }
  return network
end

return Module
