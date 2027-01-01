--- `cosmic agent serve`: serves the Claude Code of this computer ([`cosmic.agent.claude_code.srv`]) or the conversations of
--- `cosmic agent` ([`cosmic.agent.srv`]) as files, and with `--port` offers them on the tailnet for as long as it runs.

local type Agent = require("cosmic.agent")
local ClaudeService = require("cosmic.agent.claude_code.srv")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Files = require("cosmic.agent.srv")
local Fs = require("cosmic.fs")
local Ip = require("cosmic.net.ip")
local Loop = require("cosmic.agent.loop")
local Offers = require("cosmic.tailscale.offers")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local type Sqlite = require("cosmic.sqlite")
local Tailscale = require("cosmic.tailscale")

--- See the module's comment.
local record AgentServe
  --- Connects to the tailscaled of this computer.
  type Connect = function(): (Tailscale.Client) | (nil, Failure)

  --- What [`AgentServe.keep`] offers.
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

  --- What [`AgentServe.conversations`] takes.
  record Conversations
    --- The database of the sessions ([`Sessions.open`]).
    db: Sqlite.Handle
    --- The folder of a conversation that names none.
    cwd: string
    --- As [`Loop.Options.api`].
    api: function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
    --- Takes the session `id`, so that no other run of `cosmic agent` has it, and returns what gives it back.
    hold: function(id: string): (function()) | (nil, Failure)
  end
end

--- The folder with the services of this computer, as the programs of `cosmic machine` have it.
local SERVICES <const> = "/n"

--- The name of the service with the conversations.
local CONVERSATIONS <const> = "agent"

--- Returns the folder with the files of the agent service `name` of this computer.
local function service_at(name: string): (string) | (nil, Failure)
  local folder <const> = SERVICES .. "/" .. name
  if name == CONVERSATIONS or Fs.stat(folder) == nil then
    return nil, Failure.new("this computer serves no agent " .. name .. " now. `cosmic agent serve` serves claude")
  end
  return folder
end

--- Serves the conversations of `given` at the socket of the service `agent`, until a signal comes. An agent service of this
--- computer, such as `claude`, answers them too while it runs.
function AgentServe.conversations(given: AgentServe.Conversations): (true) | (nil, Failure)
  local sockets, why = Service.sockets()
  if sockets == nil then return nil, why end
  local mounted, unmounted = Directory.mount_services(SERVICES, sockets)
  if mounted == nil then return nil, unmounted end
  local _unmounts <close> = Defer.new(function() mounted:close() end)
  local set: Files.Set? = nil
  return Service.run(CONVERSATIONS, function(): (Service.At) | (nil, Failure)
    local made, unmade = Files.open({ db = given.db, cwd = given.cwd,
      service = service_at,
      loop = function(id: string): (true) | (nil, Failure)
        local free, taken = given.hold(id)
        if free == nil then return nil, taken end
        local _frees <close> = Defer.new(free)
        return Loop.hold(SERVICES .. "/" .. CONVERSATIONS, { id = id, db = given.db, cwd = given.cwd, leaves = true, api = given.api })
      end })
    if made == nil then return nil, unmade end
    set = made
    return made.at
  end, function()
    local made = set
    if made ~= nil then made:close() end
  end)
end

--- Keeps `kept` offered by `offers`, until the task is cancelled. tailscaled can start later than this program, leave the
--- tailnet, or join another one with other addresses: this then makes the offer again. It tells each trouble once.
function AgentServe.keep(connect: AgentServe.Connect, offers: Offers, kept: AgentServe.Kept)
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
        local own = now.self
        local name = if own ~= nil then own.dns_name else "" end
        tell("offered at tcp://" .. Ip.authority(if name ~= "" then name else now.addresses[1] or "" end, kept.port))
      end
    end
    if Clock.sleep(kept.every) == nil then return end
  end
end

--- Serves Claude Code until a signal comes, or `conversations` if that is not nil, and offers it at `port` of the tailnet if
--- that is not nil. `say` gets each news, a line without its end. Returns nil and a Failure if the service cannot listen.
function AgentServe.run(port: integer?, conversations: AgentServe.Conversations?, say: function(line: string)): (true) | (nil, Failure)
  local name = if conversations ~= nil then CONVERSATIONS else "claude" end
  local sockets, why = Service.sockets()
  if sockets == nil then return nil, why end
  local done, undone: true?, Failure? = nil, nil
  Poll.run(function()
    local offers <close> = Offers.new(Offers.daemon(Tailscale.connect), sockets)
    local keeper: Poll.Task? = nil
    if port ~= nil then
      keeper = Poll.spawn(function()
        -- A service that cannot listen mostly ends this before there is an offer.
        if Clock.sleep(Clock.ms(100)) == nil then return end
        AgentServe.keep(Tailscale.connect, offers, { name = name, port = port, say = say, every = Clock.seconds(5) })
      end)
    end
    if conversations ~= nil then
      done, undone = AgentServe.conversations(conversations)
    else
      done, undone = ClaudeService.run()
    end
    if keeper ~= nil then keeper:cancel() end
  end)
  if done == nil then return nil, undone! end
  return true
end

return AgentServe
