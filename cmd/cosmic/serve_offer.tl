--- Runs a service for `cosmic serve` ([`cmd.cosmic.serve`]), and offers it on a tailnet for as long as it runs: at the tailscaled of
--- this computer, or at a node of its own.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Ip = require("cosmic.net.ip")
local type Net = require("cosmic.net")
local Offers = require("cosmic.tailscale.offers")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Tailscale = require("cosmic.tailscale")
local type TsNode = require("cosmic.tailscale.node")
local bare = require("internal.build.bare")
local sys = require("cosmic.sys")

--- See the module's comment.
local record ServeOffer
  --- Connects to the tailscaled of this computer.
  type Connect = function(): (Tailscale.Client) | (nil, Failure)

  --- What [`ServeOffer.keep`] offers.
  record Kept
    --- The name of the service.
    name: string
    --- The port in the tailnet.
    port: integer
    --- Gets each news of the offer, a line without its end.
    say: function(line: string)
    --- The time between two looks at the tailnet, in nanoseconds.
    every: integer
  end

  --- What [`ServeOffer.join`] needs of a node, by the methods of [`cosmic.tailnet`]'s.
  record Node
    up: function(): (true) | (nil, Failure)
    listen: function(port: integer): (Net.Acceptor) | (nil, Failure)
    whois: function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
    status: function(): (TsNode.Status) | (nil, Failure)
    close: function()
  end

  --- Where the tailnet has the service.
  record Place
    --- The name of a node of its own, or nil for the tailscaled of this computer.
    hostname?: string
    --- The port. Without one, a node of its own has [`ServeOffer.PORT`], and the tailscaled offers nothing.
    port?: integer
  end

  --- The port of 9P.
  PORT: integer
end

ServeOffer.PORT = 564

--- Returns the line that says where the node with the status `now` has `port`.
local function offered(now: TsNode.Status, port: integer): string
  local own = now.self
  local name = if own ~= nil then own.dns_name else "" end
  return "offered at tcp://" .. Ip.authority(if name ~= "" then name else now.addresses[1] or "" end, port)
end

--- Keeps `kept` offered by `offers`, until the task is cancelled. tailscaled can start later than this program, leave the
--- tailnet, or join another one with other addresses: this then makes the offer again. It tells each trouble once.
function ServeOffer.keep(connect: ServeOffer.Connect, offers: Offers, kept: ServeOffer.Kept)
  -- The addresses that the offer listens at, "" without an offer.
  local held = ""
  local told = ""
  local function tell(line: string)
    if line ~= told then kept.say(line) end
    told = line
  end
  while true do
    local client, why = connect()
    local now: Tailscale.Status? = nil
    if client ~= nil then now, why = client:status() end
    if now == nil then
      if why!.kind == "cancelled" then return end
      -- What listens can go on, so the offer stays.
      tell("no answer from Tailscale, trying again: " .. why!.message)
    elseif now.backend_state == "Starting" or now.backend_state == "NoState" then
      -- It can have the same addresses soon, as after its own restart: what listens goes on.
      tell("waiting for Tailscale, which starts")
    elseif now.backend_state ~= "Running" then
      local _ = offers:stop(kept.name)
      held = ""
      tell("not offered: this computer is not in a tailnet now (" .. now.backend_state .. "). This goes on once it is")
    else
      local addresses = table.concat(now.addresses, " ")
      if addresses ~= held or offers:ports()[kept.name] == nil then
        local _ = offers:stop(kept.name)
        local done, undone = offers:serve(kept.name, kept.port)
        held = if done ~= nil then addresses else "" end
        if undone ~= nil and undone.kind == "cancelled" then return end
        if undone ~= nil then tell("not offered, trying again: " .. undone.message) end
      end
      if held ~= "" then
        tell(offered(now, kept.port))
      end
    end
    if Clock.sleep(kept.every) == nil then return end
  end
end

--- Offers `kept` at a node that `make` returns, until the task is cancelled. `folder` has the sockets of the services. If the node
--- cannot join or ends, this makes another one. It tells each trouble once.
function ServeOffer.join(make: function(): ServeOffer.Node, folder: string, kept: ServeOffer.Kept)
  local told = ""
  local function tell(line: string)
    if line ~= told then kept.say(line) end
    told = line
  end
  while true do
    do
      local node = make()
      local _leaves <close> = Defer.new(node.close)
      local offers <close> = Offers.new({
        listen = function(port: integer): ({Net.Acceptor}) | (nil, Failure)
          local one, why = node.listen(port)
          if one == nil then return nil, why end
          return { one }
        end,
        whois = node.whois,
      }, folder)
      local done, undone = node.up()
      if done ~= nil then done, undone = offers:serve(kept.name, kept.port) end
      if done == nil then
        -- The failure of a node that was joining does not always say that the command ends.
        if Clock.sleep(Clock.ms(1)) == nil then return end
        tell("not offered, trying again: " .. undone!.message)
      else
        local now, _ = node.status()
        if now ~= nil then tell(offered(now, kept.port)) end
        while offers:ports()[kept.name] ~= nil do
          if Clock.sleep(kept.every) == nil then return end
        end
        tell("the node has ended, trying again")
      end
    end
    if Clock.sleep(kept.every) == nil then return end
  end
end

--- Runs `serves`, which serves the service `name` until a signal comes ([`Service.run`]), and offers it at `place`. `say` gets each
--- news, a line without its end. Returns nil and a Failure if the service cannot listen, or if another process has the node.
function ServeOffer.run(name: string, place: ServeOffer.Place, serves: function(): (true) | (nil, Failure), say: function(line: string)): (true) | (nil, Failure)
  local hostname = place.hostname
  local port = place.port or if hostname ~= nil then ServeOffer.PORT else nil end
  if port == nil then return serves() end
  local sockets, why = Service.sockets()
  if sockets == nil then return nil, why end
  local kept: ServeOffer.Kept = { name = name, port = port, say = say, every = Clock.seconds(5) }
  local keep: function()
  local lock: integer? = nil
  local _unlocks <close> = Defer.new(function()
    local held = lock
    if held ~= nil then local _, _ = sys.close(held) end
  end)
  if hostname ~= nil then
    local Nodes = require("cmd.cosmic.tailnet_run")
    local data, nowhere = Fs.data_dir("cosmic")
    if data == nil then return nil, nowhere end
    local state = data .. "/tailnet/" .. hostname
    local held, unheld = Nodes.lock(state)
    if held == nil then
      if Nodes.taken(unheld) then
        return nil, Failure.new("another process runs the node " .. hostname)
      end
      return nil, unheld
    end
    lock = held
    -- As `cosmic tailscale machine` does: the programs that the service starts do not get the key.
    local auth_key = Env.get("TS_AUTHKEY") or Env.get("TS_AUTH_KEY")
    for _, secret in ipairs({ "TS_AUTHKEY", "TS_AUTH_KEY" }) do
      local _, _ = Env.set(secret, nil)
    end
    keep = function()
      ServeOffer.join(function(): ServeOffer.Node
        local node = Nodes.node({ hostname = hostname, state = state, auth_key = auth_key }, bare.err)
        return {
          up = function(): (true) | (nil, Failure) return node:up() end,
          listen = function(at: integer): (Net.Acceptor) | (nil, Failure)
            local one, unheard = node:listen(at)
            if one == nil then return nil, unheard end
            return one
          end,
          whois = function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
            return node:whois(address)
          end,
          status = function(): (TsNode.Status) | (nil, Failure) return node:status() end,
          close = function() node:close() end,
        }
      end, sockets, kept)
    end
  else
    keep = function()
      local offers <close> = Offers.new(Offers.daemon(Tailscale.connect), sockets)
      ServeOffer.keep(Tailscale.connect, offers, kept)
    end
  end
  local done, undone: true?, Failure? = nil, nil
  Poll.run(function()
    local keeper = Poll.spawn(function()
      -- A service that cannot listen mostly ends this before there is an offer.
      if Clock.sleep(Clock.ms(100)) == nil then return end
      keep()
    end)
    done, undone = serves()
    keeper:cancel()
    local _, _ = keeper:join()
  end)
  if done == nil then return nil, undone! end
  return true
end

return ServeOffer
