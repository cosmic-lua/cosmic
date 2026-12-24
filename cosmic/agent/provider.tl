--- @public
--- Where `cosmic agent` sends its conversation: a provider says how one
--- request to a model's API is made and how its streamed reply is read.
--- The conversation itself is kept in the Messages API's form whichever
--- provider serves it, so a session goes on across providers.
---
--- A provider gives:
---
--- - `body`, the request's JSON, from an [`Provider.Input`];
--- - `headers`, the request's headers, from those a credential signs with;
--- - `message`, a streamed reply read as one Messages API message (its
---   content blocks whole, a tool call's input decoded, its usage, and
---   `bad_calls`, the calls whose input is not JSON, by id: why); and
--- - `explain`, what a failed request's status and body say to the
---   person (or the model) who must act on them; and
--- - for a provider whose server compacts no conversation, [`compact_at`]
---   and `summary`: before a request that would read past that many
---   tokens, the model sums up the conversation by a request of its own,
---   and the summary is kept as a compaction block, as the Messages API's
---   server keeps its own; and `context`, how much the model takes, which
---   [`compact_at`] goes by.
---
--- [`cosmic.agent.anthropic`] is the Messages API and
--- [`cosmic.agent.openrouter`] is OpenRouter, which serves many models
--- through OpenAI's chat completions API. `cosmic agent` picks one with
--- `--provider`; a program sets `provider` of [`cosmic.agent.Options`].
---
---     local Agent = require("cosmic.agent")
---     local OpenRouter = require("cosmic.agent.openrouter")
---     local sign = assert(OpenRouter.sign(Env.get))
---     local agent = Agent.new({ provider = OpenRouter.provider, sign = sign, cwd = ".",
---       model = "anthropic/claude-haiku-4.5" })

local type Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Stream = require("cosmic.agent.stream")

local record Provider
  --- What one request is made from.
  record Input
    --- The model, as the provider names it.
    model: string
    --- How hard it thinks: low, medium, high, xhigh or max.
    effort: string
    --- The system prompt, which every session with the same project reads alike.
    system: string
    --- What follows the system prompt: the working directory and the MCP servers; "" for none.
    where: string
    --- The tools, as [`Tools.definitions`] gives them (the Messages API's form).
    tools: Json.Value
    --- The conversation, in the Messages API's form.
    messages: {Json.Value}
    --- The most the reply may be.
    max_tokens: integer
    --- Whether the reply is streamed; false only for a warming request.
    stream: boolean
    --- The id of the last reply, for a provider that diagnoses its cache; nil for none, "" to ask for it again.
    last_reply?: string
    --- Whether thinking that came under other instructions or tools than the request has is dropped, not refused, by a
    --- provider that binds it to them (the Messages API).
    drops_thinking?: boolean
    --- What names the conversation, the same for each of its requests, for a provider that routes a conversation
    --- to the server that holds its cache (OpenRouter; the Messages API needs none); nil for a session kept nowhere.
    session?: string
  end

  --- What prompts a model takes.
  record Context
    --- How many tokens, input and output together.
    tokens: integer
    --- The least prompt that has higher prices, for all of it; nil where one price holds.
    price_step?: integer
  end

  --- The provider's name, as `--provider` says it.
  name: string
  --- The API's root, unless one is given.
  base_url: string
  --- Where a request goes, after the root.
  path: string
  --- The beta features a request asks for, kept with it; "" for none.
  betas: string
  --- Whether a request that asks for no reply keeps the conversation in the provider's cache.
  warms: boolean
  --- Whether a reply says why the cache missed, against the reply before.
  diagnoses: boolean
  --- Whether the model can be sent audio (a block of type `input_audio`).
  takes_audio: boolean
  --- Whether a reply's usage holds its `cost`, in USD, so no price table is needed.
  reports_cost: boolean
  --- What prompts `model` takes: nil where that cannot be told. `get` reads a path under the API's root, signed as a request is: the body of
  --- a reply of status 200, else nil. Asked once a run for each model a session is given, and again the next turn where
  --- the API did not answer; nil for a provider whose requests need not fit by it (the Messages API).
  context?: function(model: string, get: function(path: string): string?): Provider.Context?
  --- How many tokens the next request may read (those from the cache too) before the model sums up the conversation,
  --- by a request of `summary`'s, where the model takes `context` tokens (nil where that is not known) and a prompt of
  --- `step` has higher prices (nil where none is known): for a provider whose server compacts none; nil where the server
  --- compacts (the Messages API).
  compact_at?: function(context?: integer, step?: integer): integer
  --- The body of a request that asks the model to sum up the conversation of `input`, for a provider that [`compact_at`]
  --- names; its reply's text becomes a compaction block, which the provider sends in place of what came before.
  summary?: function(input: Provider.Input): {string: Json.Value}
  --- The request's headers, from those the credential signs with.
  --- With `drops_thinking`, those of a request whose [`Provider.Input`] says so.
  headers: function(signed: {string: string}, drops_thinking: boolean): {string: string}
  --- The request's body.
  body: function(input: Provider.Input): {string: Json.Value}
  --- The message a streamed reply says, or nil and why. `delta` is told of each piece as it comes. Where the model
  --- failed but said what it used, a message of `failed`, why, and `usage` alone, so that what it cost is counted.
  message: function(read: Stream.Read, delta?: function(piece: Stream.Piece)): ({string: Json.Value}) | (nil, Failure)
  --- What a request that failed with `status` and `body` says, for the one who reads it.
  explain: function(status: integer, body: string): string
end

return Provider
