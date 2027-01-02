--- The conversations of `cosmic agent` as files ([`cosmic.agent.srv`]), for `cosmic serve agent` ([`cmd.cosmic.serve`]).

local type Agent = require("cosmic.agent")
local ClaudeAnswers = require("cosmic.agent.claude_answers")
local ClaudeCode = require("cosmic.agent.claude_code")
local type Failure = require("cosmic.failure")
local Files = require("cosmic.agent.srv")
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

--- Serves the conversations of `given` at the socket of the service `agent`, until a signal comes. The Claude Code of this
--- computer answers for `claude/opus`.
function AgentServe.conversations(given: AgentServe.Conversations): (true) | (nil, Failure)
  local set: Files.Set? = nil
  return Service.run("agent", function(): (Service.At) | (nil, Failure)
    local made, unmade = Files.open({ db = given.db, cwd = given.cwd, runners = { claude = ClaudeAnswers.runner(ClaudeCode.start()) },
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
