--- @public
--- A module that runs an agent for the conversations of [`cosmic.agent.srv`]. That program has the files, the settings, the
--- log and the transcript of each conversation. The module answers one text, and says what the agent does. The API of a model
--- is one such module, and Claude Code is another one ([`cosmic.agent.claude_code.srv`]).

local type AgentService = require("cosmic.agent.service")
local type Failure = require("cosmic.failure")
local type Tools = require("cosmic.agent.tools")

local record Runner
  --- The tools of the program that has `ID/loop`.
  record Machine
    --- Each runs in that program.
    tools: {Tools.Tool}
    --- The folder that they work in.
    cwd: string
    --- What that program tells an agent about them, or "".
    told: string
  end

  --- One text, and what the module can do while it answers. In `settings`, `model` has no name of the module before it.
  interface Turn is AgentService.Turn
    --- Returns the texts that came meanwhile, for an agent that takes them while it works. What the turn says from then on
    --- answers these. A text that no module takes gets a turn of its own.
    steers: function(self: Turn): {string}
    --- Returns true if the answer must end.
    stopped: function(self: Turn): boolean
    --- Returns the tools of `machine` as functions, for a module that speaks no MCP ([`Turn.mcp`]). Returns false if no program has
    --- them and none can be started.
    machine: function(self: Turn): (Machine | false) | (nil, Failure)
    --- Returns the bytes of the file `name` in `ID/files/`, or false if there is none.
    read_file: function(self: Turn, name: string): (string | false) | (nil, Failure)
    --- Says that the module has put the messages so far in the database itself. Only the module of the APIs does so. The
    --- messages of each other module come from what its turn says.
    stored: function(self: Turn)
  end

  --- Answers one text, in a task of its own. Returns nil and a Failure if the answer has no normal end.
  answers: function(turn: Turn): (true) | (nil, Failure)
  --- The values of the settings that nobody set.
  settings?: {string: string}
  --- The kinds of tools that the agent can use: "own", "machine", both or none. None if nil.
  tools?: {string}
  --- True if the module looks at [`Turn.stopped`], and ends its answer itself. If not, `stop` cancels the task of the answer, so
  --- its next wait fails.
  stops?: boolean
  --- Has the agent forget the conversation `id`, besides what [`Turn.remember`] kept.
  clear?: function(id: string): (true) | (nil, Failure)
end

return Runner
