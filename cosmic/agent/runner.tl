--- @public
--- A module that runs an agent for the conversations of [`cosmic.agent.srv`]. That program has the files, the settings, the
--- log and the transcript of each conversation. The module answers one text, and says what the agent does. The API of a model
--- is one such module, and Claude Code is another one ([`cosmic.agent.claude_answers`]).

local type Failure = require("cosmic.failure")
local type Json = require("cosmic.json")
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

  --- The answer to a question about a call.
  record Verdict
    --- Whether the call may go on.
    allowed: boolean
    --- The words after `deny`, or "".
    words: string
  end

  --- What an answer used of one model. Nil is for what the agent does not know.
  record Usage
    --- The name of the model that answered.
    model: string
    --- Tokens that the model read and that no cache had.
    input?: integer
    --- Tokens that the model wrote, with those of its thinking.
    output?: integer
    --- Tokens that came from the cache.
    cache_read?: integer
    --- Tokens that went into the cache.
    cache_write?: integer
    --- The price in dollars, by the price list. A subscription does not pay it.
    cost_usd?: number
    --- How many tokens the model can hold.
    context?: integer
    --- How many tokens the conversation has after the last request of the answer: what that request read and wrote. The
    --- other counts are sums over all requests, so they do not tell this. Only the model of that request has it.
    held?: integer
  end

  --- The answer to one text. An error or a Failure ends it, and `end` in the log says why.
  interface Turn
    --- The text, as valid UTF-8; "" with `resumes`.
    text: string
    --- Whether the agent goes on with the answer that [`Runner.unfinished`] spoke of, and gets no new text.
    resumes: boolean
    --- The conversation's id.
    id: string
    --- The settings by their names: `model`, `effort`, `tools`, `dir` and those of [`Runner.takes`], as the answer began. One that
    --- nobody set is nil or has the value of [`Runner.settings`].
    settings: {string: string}
    --- Returns what the setting `name` has now, or nil if nobody set it, for an agent that follows a change while it works.
    setting: function(self: Turn, name: string): string?
    --- The folder of a conversation with no setting `dir` ([`Files.Options.cwd`]).
    cwd: string
    --- What [`remember`] kept before this turn, "" at first and after `clear`.
    memory: string
    --- Keeps `memory` for the next turn, also over a new start of the service.
    remember: function(self: Turn, memory: string): (true) | (nil, Failure)
    --- Adds a piece of the answer.
    reply: function(self: Turn, text: string): (true) | (nil, Failure)
    --- Says that the agent uses the tool `name`.
    call: function(self: Turn, id: string, name: string, input: Json.Value): (true) | (nil, Failure)
    --- Says what the call `id` gave.
    result: function(self: Turn, id: string, text: string, is_error: boolean): (true) | (nil, Failure)
    --- Asks if the call `id` may go on, and waits for `allow` or `deny`. Returns nil and a Failure if the turn ends first.
    question: function(self: Turn, id: string, name: string, input: Json.Value): (Verdict) | (nil, Failure)
    --- Sends a message of MCP to the program that has the tools of the machine (`ID/loop`), and waits for its answer. A
    --- message with no `id` gets an empty object. Returns nil and a Failure if no program has them, or if it goes away
    --- first.
    mcp: function(self: Turn, message: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
    --- Returns the text as content blocks of the Messages API, with each image of `ID/files/` right after its link. Returns
    --- nil and a Failure if a file that the text links as an image is not one that a model takes ([`Attachment.new`]).
    content: function(self: Turn): ({Json.Value}) | (nil, Failure)
    --- Keeps an image that the agent has, such as one that a tool gave, in `ID/files/`. `block` is that image as
    --- a content block of the Messages API. Returns the Markdown link to it, for [`result`] or [`reply`].
    keep_image: function(self: Turn, block: {string: Json.Value}): (string) | (nil, Failure)
    --- Says what the answer used of one model.
    usage: function(self: Turn, usage: Usage): (true) | (nil, Failure)
    --- Returns the texts that came meanwhile, for an agent that takes them while it works. What the turn says from then on
    --- answers these. A text that no module takes gets a turn of its own.
    steers: function(self: Turn): {string}
    --- Says that the answer stops here, and goes on once `resume` is written to `ctl`, also after a new start of the service.
    --- [`Runner.answers`] returns then.
    pauses: function(self: Turn)
    --- Returns true if the answer must end.
    stopped: function(self: Turn): boolean
    --- Returns true if the service ends, so that the answer must end but is not over: `resume` can go on with it.
    closing: function(self: Turn): boolean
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
  --- The settings that this agent takes besides `model`, `effort`, `tools` and `dir`, by their names. Each function returns nil and a
  --- Failure for a value that it cannot be.
  takes?: {string: function(value: string): (true) | (nil, Failure)}
  --- The kinds of tools that the agent can use: "own", "machine", both or none. None if nil.
  tools?: {string}
  --- True if the module looks at [`Turn.stopped`], and ends its answer itself. If not, `stop` cancels the task of the answer, so
  --- its next wait fails.
  stops?: boolean
  --- Returns whether the last answer of the conversation `id` has more to come: it was paused, or its program ended. Nil for an
  --- agent that cannot go on with one. No answer runs then.
  unfinished?: function(id: string): boolean
  --- Ends what the agent keeps between the answers of the conversation `id`, which this program now closes.
  ends?: function(id: string)
  --- Has the agent forget the conversation `id`, besides what [`Turn.remember`] kept.
  clear?: function(id: string): (true) | (nil, Failure)
end

return Runner
