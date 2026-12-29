--- @public
--- Model API providers for `cosmic agent`. A provider defines how to build a request to a model API and how to read
--- its streamed reply. The conversation stays in the Messages API format regardless of provider, so a session can
--- continue across providers.
---
--- A provider supplies:
---
--- - `body`: builds the request JSON from a [`Provider.Input`].
--- - `headers`: builds the request headers from the signed credential headers.
--- - `message`: reads a streamed reply into one Messages API message (complete content blocks, decoded tool-call
---   inputs, usage, and `bad_calls` mapping non-JSON tool-call IDs to their error reasons).
--- - `explain`: turns a failed request's status and body into a message for the user or model to act on.
--- - Compaction support ([`cosmic.agent.compaction`]) for conversations that exceed the model's limit: `summary`
---   builds a request asking the model to summarize the conversation, `context` gives the model's context window, and
---   `compact_at` sets when to summarize if `context` is unknown.
---
--- [`cosmic.agent.anthropic`] uses the Messages API, [`cosmic.agent.openai`] uses OpenAI's Responses API,
--- [`cosmic.agent.gemini`] uses Google's Gemini API, and [`cosmic.agent.openrouter`] uses OpenRouter's chat
--- completions API. `cosmic agent` selects a provider with `--provider`; a program sets `provider` in
--- [`cosmic.agent.Options`].
---
---     local Agent = require("cosmic.agent")
---     local OpenRouter = require("cosmic.agent.openrouter")
---     local sign = assert(OpenRouter.sign(Env.get))
---     local agent = Agent.new({ provider = OpenRouter.provider, sign = sign, cwd = ".",
---       model = "anthropic/claude-haiku-4.5" })

local type Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local type ByteStream = require("cosmic.stream")
local Stream = require("cosmic.agent.stream")

local record Provider
  --- What one request is made from.
  record Input
    --- The model, as the provider names it.
    model: string
    --- How hard it thinks: low, medium, high, xhigh or max.
    effort: string
    --- The system prompt, shared across sessions in the same project.
    system: string
    --- What follows the system prompt: the working directory and the MCP servers; "" for none.
    where: string
    --- The tools, as [`Tools.definitions`] gives them (the Messages API's form).
    tools: Json.Value
    --- The conversation in the Messages API format. A compacted conversation starts with its summary: a model message
    --- containing only a compaction block.
    messages: {Json.Value}
    --- The maximum number of tokens in the reply.
    max_tokens: integer
    --- Whether the reply is streamed; false only for a warming request.
    stream: boolean
    --- The id of the last reply, for a provider that diagnoses its cache; nil for none, "" to ask for it again.
    last_reply?: string
    --- Whether thinking from other instructions or tools is dropped instead of refused by a provider that binds it to
    --- them (the Messages API). For a provider that cannot read it (OpenAI with another organization's key, or
    --- Gemini), the thinking is not sent.
    drops_thinking?: boolean
    --- An identifier for the conversation, shared by all its requests, for providers that route to the server holding
    --- the cache (OpenRouter; the Messages API needs none). Nil for a session kept nowhere.
    session?: string
  end

  --- What prompts a model takes.
  record Context
    --- Total input and output tokens, or nil if unknown.
    tokens?: integer
    --- The smallest prompt size at which higher pricing applies to the whole prompt, or nil if one price holds.
    price_step?: integer
    --- True for a model that is known to take no images.
    no_images?: boolean
  end

  --- An open reply: its status and headers, and its body, which the agent reads to its end and closes.
  record Reply
    --- The HTTP status.
    status: integer
    --- The reply's headers, by lowercase name.
    headers: {string: string}
    --- The body: an [`Http.Response`] itself, or [`cosmic.stream.from_string`] in a test.
    body: ByteStream.Reader
  end

  --- Opens one HTTP request, matching Http.open so a test can substitute its own.
  type Send = function(url: string, opts: Http.OpenOptions): (Reply) | (nil, Failure)

  --- The provider's name, as `--provider` says it.
  name: string
  --- The API's root, unless one is given.
  base_url: string
  --- Returns the request path for `model` after the API root.
  path: function(model: string): string
  --- The beta features a request asks for, kept with it; "" for none.
  betas: string
  --- Whether a request that asks for no reply keeps the conversation in the provider's cache.
  warms: boolean
  --- Whether a reply reports why the cache missed compared to the previous reply.
  diagnoses: boolean
  --- Text of an HTTP 400 refusal of thinking in the conversation. When seen, the request retries with
  --- `drops_thinking`. Nil if the provider does not refuse thinking.
  refuses_thinking?: string
  --- Whether the model can be sent audio (a block of type `input_audio`).
  takes_audio: boolean
  --- Whether a reply's usage holds its `cost`, in USD, so no price table is needed.
  reports_cost: boolean
  --- Returns what prompts `model` takes, or nil if unknown. `get` fetches a signed path under the API root and
  --- returns the body on status 200, or nil otherwise. Called once per run for each model in a session, and retried
  --- on the next turn if the API did not respond.
  context: function(model: string, get: function(path: string): string?): Provider.Context?
  --- How many tokens a request may read before the model sums up the conversation, where the model's context is not
  --- known ([`Compaction.at`]).
  compact_at: integer
  --- Returns the request body asking the model to summarize the conversation in `input`. The reply holds the summary
  --- either as text or as a compaction block to send back as received.
  summary: function(input: Provider.Input): {string: Json.Value}
  --- Returns the request headers from `signed`, the headers the credential signs with. When `drops_thinking` is true,
  --- returns those for a request whose [`Provider.Input`] sets it.
  headers: function(signed: {string: string}, drops_thinking: boolean): {string: string}
  --- Returns the request body.
  body: function(input: Provider.Input): {string: Json.Value}
  --- Returns the message from a streamed reply, or nil and a failure. Calls `delta` with each piece as it arrives. If
  --- the model fails after reporting usage, returns a message with only `failed` (the reason) and `usage`, so its
  --- cost is counted.
  message: function(read: Stream.Read, delta?: function(piece: Stream.Piece)): ({string: Json.Value}) | (nil, Failure)
  --- Returns a readable error message for a request that failed with `status` and `body`.
  explain: function(status: integer, body: string): string
  --- Sends a request, for a provider that is not reached over HTTP. It is given the request that [`Http.open`] would
  --- take, and returns the reply. Nil for HTTP.
  send?: Provider.Send
  --- Ends what the provider keeps between requests, such as a process. Nil for nothing.
  close?: function()
end

--- Returns `provider` with the program that listens at the Unix socket `path` in place of its API, such as a proxy that
--- adds the key. The requests go over HTTP without TLS, with the host of the API in their `Host` header.
---
---     local anthropic = Provider.at(Anthropic.provider, assert(Machine.sockets()["anthropic"]))
function Provider.at(provider: Provider, path: string): Provider
  return { ...provider, base_url = (provider.base_url:gsub("^https:", "http:")),
    send = function(url: string, opts: Http.OpenOptions): (Provider.Reply) | (nil, Failure)
      local got, why = Http.open(url, { ...opts, via = Net.unix(path) })
      if got == nil then return nil, why end
      return { status = got.status, headers = got.headers, body = got }
    end }
end

return Provider
