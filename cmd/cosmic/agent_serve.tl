--- The conversations of `cosmic agent` as files ([`cosmic.agent.srv`]), for `cosmic serve agent` ([`cmd.cosmic.serve`]).

local type Agent = require("cosmic.agent")
local ClaudeCode = require("cosmic.agent.claude_code.srv")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Files = require("cosmic.agent.srv")
local Fs = require("cosmic.fs")
local Program = require("cosmic.agent.program")
local Service = require("cosmic.service")
local type Sqlite = require("cosmic.sqlite")

--- See the module's comment.
local record AgentServe
  --- What [`AgentServe.conversations`] takes.
  record Conversations
    --- The database of the sessions ([`Sessions.open`]).
    db: Sqlite.Handle
    --- The folder of a conversation that names none.
    cwd: string
    --- As [`Files.Options.api`].
    api: function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
    --- As [`Files.Options.hold`].
    hold: function(id: string): (function()) | (nil, Failure)
  end
end

--- Where this program mounts the services of this computer, or of its machine. A person can have mounted something else at `/n`.
local SERVICES <const> = "/cosmic/services"

--- The name of the service with the conversations.
local CONVERSATIONS <const> = "agent"

--- Returns the folder with the files of the agent service `name` of this computer.
local function service_at(name: string): (string) | (nil, Failure)
  local folder <const> = SERVICES .. "/" .. name
  if name == CONVERSATIONS or Fs.stat(folder) == nil then
    return nil, Failure.new("this computer serves no agent " .. name .. " now" .. (if name == "claude" then ". `cosmic serve claude` serves the conversations that began there" else "" end))
  end
  return folder
end

--- Serves the conversations of `given` at the socket of the service `agent`, until a signal comes. The Claude Code of this
--- computer answers for `claude/opus`. Any other agent service of this computer answers them too while it runs.
function AgentServe.conversations(given: AgentServe.Conversations): (true) | (nil, Failure)
  local sockets, why = Service.sockets()
  if sockets == nil then return nil, why end
  -- An agent that runs this has those of the service that runs the agent. This fails if there are none.
  local _, _ = Directory.unmount(SERVICES)
  local mounted, unmounted = Directory.mount_services(SERVICES, sockets)
  if mounted == nil then return nil, unmounted end
  local _unmounts <close> = Defer.new(function() mounted:close() end)
  local set: Files.Set? = nil
  return Service.run(CONVERSATIONS, function(): (Service.At) | (nil, Failure)
    local made, unmade = Files.open({ db = given.db, cwd = given.cwd,
      service = service_at, runners = { claude = ClaudeCode.runner(Program.here) },
      api = given.api, hold = given.hold })
    if made == nil then return nil, unmade end
    set = made
    return made.at
  end, function()
    local made = set
    if made ~= nil then made:close() end
  end)
end

return AgentServe
