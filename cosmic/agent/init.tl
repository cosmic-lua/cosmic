--- The loop of `cosmic agent`, as pi's agent loop: send the conversation to
--- the Messages API, show what the model says, run each tool it calls
--- and send back the results, until it ends its turn. The conversation
--- is a session's, so a chat goes on from one prompt to the next.
---
--- Each message, and each tool's output, is kept before it is shown,
--- so a run that ends in the middle of a turn loses nothing it showed:
--- [`Agent.Session.resume`] takes the turn up again where it was left.
---
---     local sign = assert(Auth.from(Env.get, "https://api.anthropic.com"))
---     local agent = Agent.new({ sign = sign, cwd = cwd, model = Agent.MODELS.sonnet })
---     local function say(line: string) print(line) end
---     agent.on = Show.text(say, say)
---     local ok, why = agent:prompt("what is in this directory?")
---     agent:close()
---
--- An agent is a value with fields: what [`Agent.new`] gives each is a
--- default to read and to change between prompts (the model, the effort,
--- the tools, the system prompt, the sandbox), and `on`, `steering` and `stopping`
--- are how a program of its own hears the agent and steers it
--- ([`Agent.Event`], [`cosmic.agent.show`]).
---
--- `before` and `after` are the agent's own policy over each tool call
--- the model makes, and each call a snippet of run makes of the agent
--- (history, git, github, mcp, use): `before` may block a call, with a reason the model
--- reads (or the snippet, raised), and `after` may change a result
--- before it is kept or read
--- ([`Agent.Before`], [`Agent.After`], [`cosmic.agent.check`]). They are
--- one layer, over what a call means to do: the sandbox holds what the
--- code that runs can do, and what a snippet does with no call of the
--- agent (its Host helpers, fetch through the relay) only the sandbox
--- sees.
---
---     agent.before = Check.all({ Check.only({ "run", "history" }), Check.budget({ run = 20 }) })
---
--- How the agent works, which is how pi works:
---
--- 1. the prompt joins the conversation, as the user's
--- 2. the conversation, the system prompt and the tools go to the
---    Messages API, cached as one prefix; the reply is streamed, and
---    put back together whole
--- 3. the reply is kept, then the model's text is printed, and each
---    tool it calls is run
--- 4. the results go back as the next user message, and it goes to 2
--- 5. when the model ends its turn, the prompt is done
---
--- A reply that fails before any word or call of it comes is asked for
--- once more (the Messages API's only where no thinking came either);
--- one that fails later, or twice in a row, ends the turn.
---
--- The model's replies are kept as they came, thinking included, so
--- the next request continues them. There is no limit on turns, no
--- approval of tool calls.
---
--- A conversation has no length limit either: before a request that
--- would read past 150k tokens (90k of Haiku 5.5, whose prices rise at
--- 100k; less of a model known to take less), the model sums up what came
--- before the newest step, by a request of its own, and from then on
--- only that summary, that step and what came since are sent
--- ([`cosmic.agent.compaction`]).
---
--- Each request asks the API (beta headers): to fall back to another
--- model where one refuses (server-side-fallback-2026-07-01); to say
--- why the cache missed, against the reply before
--- (cache-diagnosis-2026-04-07: requests.cache_miss); and to take a
--- summary it wrote on demand (compact-2026-09-04). A credential may
--- add its own (oauth). A session gone on with under other instructions
--- or tools may have a request refused, as thinking is bound to what
--- came before it: that request goes again, and it and the later ones
--- ask that such thinking be dropped (thinking-binding-controls-2026-08-01).
---
--- Each message, and each tool's whole output, is kept in sessions.db
--- before it is shown (`cosmic docs cosmic.agent.sessions`). So a run that ends in
--- the middle of a turn loses nothing it showed, and `cosmic agent resume`
--- (or ask or chat with --continue) takes the turn up where it was:
--- each tool call that ended gets its kept output as its result, one
--- that never ended gets a result of interrupted, not run again, and the
--- request the run was in is sent again. A turn is started again at
--- most 5 times; after that, a new prompt goes on.
---
--- Ctrl-C stops the turn: a reply that streams ends where it is, its
--- words so far kept; the tool running is ended, the rest are
--- given a result of stopped, and the turn is kept as stopped, not to be
--- resumed; SIGTERM ends the agent once the turn is kept. A turn the
--- model ended, refused or ran out of tokens is not resumed either.
--- In chat at a terminal, a line typed while the model works
--- steers it: it goes to the model after the tool call running, and
--- the calls after it are skipped. /later <prompt> waits for the turn
--- to end, as a prompt of its own.

local AgentGithub = require("cosmic.agent.github")
local AgentMcp = require("cosmic.agent.mcp")
local Anthropic = require("cosmic.agent.anthropic")
local Auth = require("cosmic.agent.auth")
local Clock = require("cosmic.clock")
local Compaction = require("cosmic.agent.compaction")
local Http = require("cosmic.http")
local Attachment = require("cosmic.agent.attachment")
local Worker = require("cosmic.agent.worker")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Sandbox = require("cosmic.sandbox")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local Poll = require("cosmic.poll")
local type Time = require("cosmic.time")
local String = require("cosmic.string")
local Failure = require("cosmic.failure")
local Stream = require("cosmic.stream")
local Streamed = require("cosmic.agent.stream")
local Prompt = require("cosmic.agent.prompt")
local Gemini = require("cosmic.agent.gemini")
local OpenAI = require("cosmic.agent.openai")
local Provider = require("cosmic.agent.provider")
local Tools = require("cosmic.agent.tools")

local record Agent
  --- An open reply: its status and headers, and its body, which the agent reads to its end and closes.
  record Reply
    --- The HTTP status.
    status: integer
    --- The reply's headers, by lowercase name.
    headers: {string: string}
    --- The body: an [`Http.Response`] itself, or [`Stream.from_string`] in a test.
    body: Stream.Reader
  end

  --- Opens one request: Http.open's work, so a test can stand in.
  type Send = function(url: string, opts: Http.OpenOptions): (Reply) | (nil, Failure)

  --- The most one turn ([`Agent.Session.prompt`], or `resume`) may
  --- spend: each field nil for no limit. The first limit reached ends the
  --- turn for good, the tool calls of its last reply given results of
  --- stopped, with why ([`Agent.BUDGET_SPENT`]). Tokens, cost and turns
  --- are counted when each request comes back, so the request that
  --- reaches a limit is the last. Where that is a summary the agent asked
  --- for and got, one more goes, whose reply keeps the summary. The time
  --- is counted from the turn's start, and a tool that runs past it is
  --- stopped as the user stops one. A turn resumed
  --- ([`Agent.Session.resume`]) counts from nothing again. The model
  --- reads the limits beside the turn's prompt. Once a limit is mostly
  --- spent (a quarter left, or one request), a note with the tool results
  --- tells it to finish.
  record Budget
    --- Tokens new to each request of the turn: input, cache writes and
    --- output. Cache reads are left out: each counts the whole prefix
    --- again, which `cost` weighs at its price.
    tokens?: integer
    --- USD, at [`Agent.cost`]'s prices; a model with no price counts nothing.
    cost?: number
    --- Requests: the model's turns.
    turns?: integer
    --- Seconds of wall clock.
    seconds?: number
  end

  --- What [`Agent.new`] makes an agent with. Each field but `sign` and
  --- `cwd` has a default, and each is a field of the agent after.
  record Options
    --- What signs each request (cosmic.agent.auth).
    sign: Auth.Sign
    --- Where the tools run from.
    cwd: string
    --- The model, as the API names it; the latest Opus ([`Agent.MODELS`]) by default.
    model?: string
    --- How hard it thinks: low, medium, high, xhigh or max; the model's ([`Agent.effort`]) by default.
    effort?: string
    --- The API's root; the provider's by default.
    base_url?: string
    --- Where the conversation goes ([`cosmic.agent.provider`]): the Messages API ([`cosmic.agent.anthropic`])
    --- by default. `model` is named as the provider names it, and `sign` signs for it.
    provider?: Provider
    --- The tools the model is offered (cosmic.agent.tools); [`Tools.all`]'s, run alone, by default.
    tools?: {Tools.Tool}
    --- The system prompt; [`Prompt.build`]'s for `cwd` and `tools` by default.
    system?: string
    --- What the system prompt is followed by, in a block past its cache mark; [`Prompt.where`]'s for `cwd` and
    --- the servers of `mcp` by default, "" for nothing. The working directory and the servers are here, not in
    --- `system`, so `system` is the same in each directory and for each set of servers, and read from the cache
    --- that a session elsewhere wrote.
    where?: string
    --- What opens a request; Http.open by default.
    send?: Send
    --- The layers the tools are held to (cosmic.agent.policy), each held stacked: only what every layer lets
    --- them do ([`Sandbox.intersect`]); nil or {} for nothing.
    sandbox?: {Sandbox.Policy}
    --- Whether a snippet may run programs (Host.bash; [`Worker.Options`] `commands`); false by default, so none runs
    --- where a sandbox holds it. With no sandbox, a snippet may still run one.
    commands?: boolean
    --- What a snippet may load code from ([`Worker.Options`] `modules`): nil is the standard library and the working
    --- directory's tree ([`Worker.MODULES`]), {} none.
    modules?: {string}
    --- The worker the run tool sends its snippets to (cosmic.agent.worker); nil for none.
    worker?: Worker.Set
    --- The MCP servers a snippet may call (cosmic.agent.mcp); nil for none.
    mcp?: AgentMcp.Set
    --- What pushes to the origin on GitHub and opens pull requests, for [`Host.git_push`] and [`Host.github_pr`]
    --- (cosmic.agent.github), held to the origin `cwd` has as the session is made ([`AgentGithub.fixed`]); nil for no
    --- GitHub credential.
    github?: AgentGithub.Forge
    --- The build of cosmic, kept with each request.
    build?: string
    --- The conversation so far, each message as the API takes it; none by default.
    messages?: {Json.Value}
    --- The database the session is kept in (cosmic.agent.sessions); nil for one kept nowhere.
    db?: Sqlite.Handle
    --- The session's id in `db`.
    id?: integer
    --- How often its last turn was started again, as kept; 0 by default.
    restarts?: integer
    --- Whether its last turn ended for good, as kept; false by default, so a conversation that ends with the user's word is unfinished.
    ended?: boolean
    --- The most each turn may spend; nil for no limit.
    budget?: Budget
  end

  --- The kind of a [`Agent.TextEvent`].
  enum TextKind "text" end
  --- The kind of a [`Agent.ToolEvent`].
  enum ToolKind "tool" end
  --- The kind of a [`Agent.ResultEvent`].
  enum ResultKind "result" end
  --- The kind of a [`Agent.MessageEvent`].
  enum MessageKind "message" end
  --- The kind of a [`Agent.DeltaEvent`].
  enum DeltaKind "delta" end
  --- The kind of a [`Agent.RequestEvent`].
  enum RequestKind "request" end

  --- The model said `text`.
  record TextEvent
    --- "text".
    kind: TextKind
    --- What it said.
    text: string
    --- True where the message that holds it also calls a tool, or the
    --- user stopped it: words on the way, not the turn's answer.
    calls?: boolean
  end

  --- The model called the tool `name` with `input`.
  record ToolEvent
    --- "tool".
    kind: ToolKind
    --- The tool's name.
    name: string
    --- What the model gave it.
    input: Tools.Object
  end

  --- The tool `name` gave `result`.
  record ResultEvent
    --- "result".
    kind: ResultKind
    --- The tool's name.
    name: string
    --- What it gave.
    result: Tools.Result
  end

  --- The model is saying `text`, a piece of it as it streams in. Its
  --- pieces come before the message kept, the request's end and the
  --- [`Agent.TextEvent`] that holds them whole. A request whose stream
  --- fails ends the turn after its pieces, with a "request" event that
  --- says so: a UI drops the partial words there. A later prompt or
  --- resume sends the request afresh. Where the user stopped it, the
  --- words so far are the message, told before that event.
  record DeltaEvent
    --- "delta".
    kind: DeltaKind
    --- The piece of the model's words.
    text: string
    --- The index of the content block it belongs to: it changes where
    --- the model starts another text block.
    index: integer
  end

  --- `message` was added to the conversation.
  record MessageEvent
    --- "message".
    kind: MessageKind
    --- The message, as the API takes it.
    message: Json.Value
    --- When it came, as [`Clock.now_ns`] gives it.
    at: Time.Instant
    --- The model that wrote it, where it is a reply.
    model?: string
  end

  --- A request to the API ended, as it was kept: its tokens, cost and time.
  record RequestEvent
    --- "request".
    kind: RequestKind
    --- The request.
    request: Sessions.Request
  end

  --- Who made a [`Agent.Call`]: the model, or a snippet's code, through
  --- its host: history, git, github, mcp, or a tool by [`Host.use`], each asked
  --- as a call of its own.
  enum Caller "model" "code" end

  --- The kind of a [`Agent.BlockedEvent`].
  enum BlockedKind "blocked" end

  --- The agent's `before` blocked a call `name`, for `reason`: a tool
  --- call of the model, which reads the reason as its result, or a
  --- snippet's call of the agent, which raises it in the snippet.
  record BlockedEvent
    --- "blocked".
    kind: BlockedKind
    --- The call's name ([`Agent.Call`]'s).
    name: string
    --- Who made it.
    caller: Caller
    --- What it was given.
    input: Tools.Object
    --- Why: what `before` said, or what it raised.
    reason: string
  end

  --- A call, as `before` and `after` see it: a tool call of the model,
  --- or a snippet's call of the agent.
  record Call
    --- The tool's name (a snippet's [`Host.use`] too), or the snippet's
    --- call's: history, git.push, github.pr,
    --- mcp.servers, mcp.tools or mcp.call.
    name: string
    --- What it was given, as the tool gets it: read it, and change none of it.
    input: Tools.Object
    --- Who made it.
    caller: Caller
    --- The agent's working directory.
    cwd: string
    --- The session's id where it is kept; nil where it is not.
    id?: integer
    --- The paths it touches, as the tool says ([`Tools.Tool`]'s `paths`);
    --- none for a tool that says none, which may touch any (run).
    paths: {Tools.Touch}
    --- Whether the user stopped the turn.
    stopped: function(): boolean
  end

  --- What runs before each tool call the model makes, and each call a
  --- snippet makes of the agent: nil lets it run, a string blocks it,
  --- and the model reads that string as the reason. A hook that raises
  --- blocks the call, with the error as the reason, so a bug fails
  --- closed; so does a tool's `paths` that raises. A call of a tool the
  --- agent does not offer is not asked: it gets a result of not found.
  --- cosmic.agent.check makes the common ones.
  ---
  --- A snippet's call has `caller` "code", its name the call's, its
  --- input the arguments the snippet sent, unchecked, and no paths
  --- ([`Tools.Context`] `guard` lists them); one of [`Host.use`] has the
  --- tool's name, input and paths, as the model's call would. A blocked
  --- one raises "host: <name>: Blocked: <reason>" in the snippet, which
  --- the model reads only as the snippet passes it on. Such calls may
  --- come at once, from a snippet's tasks, and while its time runs.
  type Before = function(call: Call): string?

  --- What runs after each call that ran, before its result is kept and
  --- the model reads it, or a snippet reads it (where nothing is kept):
  --- nil keeps the result, a result takes its place
  --- (to redact a secret, or cut it short). What is kept is `raw` where
  --- it is set, else `text`: redact both, or give a result with no `raw`.
  --- A snippet's call gives its result as JSON text, escaped as JSON is,
  --- or its failure as an error result; the text it is given back is
  --- read as JSON where it is JSON. A hook that raises makes the result
  --- an error that says so.
  type After = function(call: Call, result: Tools.Result): Tools.Result?

  --- What an agent tells its `on` as it goes, each after what it tells
  --- of is kept (but a "delta", which comes as the model's words arrive):
  --- `kind` tells them apart.
  ---
  ---     agent.on = function(e: Agent.Event)
  ---       if e.kind == "text" then print(e.text) elseif e.kind == "tool" then print("> " .. e.name) end
  ---     end
  type Event = TextEvent | ToolEvent | ResultEvent | BlockedEvent | MessageEvent | RequestEvent | DeltaEvent

  --- What a model costs, in USD a million tokens: a cache read, and
  --- input and output. A cache write is 1.25 times input for five
  --- minutes, 2 times for an hour.
  record Price
    --- USD a million input tokens.
    input: number
    --- USD a million output tokens.
    output: number
    --- USD a million tokens read from the cache.
    cache_read: number
    --- The prices of a whole request whose prompt is long (over 100,000 tokens of Haiku, 272,000 of OpenAI), those read from and written to the cache
    --- included: nil where a long prompt costs no more a token.
    long?: Agent.Price
  end

  --- An agent: one conversation, how it calls the API, and how it is
  --- heard. What [`Agent.new`] gave `model`, `effort`, `sign`,
  --- `base_url`, `tools`, `system`, `send`, `sandbox`, `commands`, `worker`, `mcp` and
  --- `build` is a default: change it between prompts. `on`, `steering`
  --- and `stopping` are the caller's to set. The rest is the agent's
  --- state, kept as it goes: read it, but leave it to the agent.
  interface Session
    --- The model, as the API names it.
    mut model: string
    --- How hard it thinks: low, medium, high, xhigh or max.
    mut effort: string
    --- What signs each request (cosmic.agent.auth).
    mut sign: Auth.Sign
    --- The API's root; the provider's where nil.
    mut base_url?: string
    --- Where the conversation goes ([`cosmic.agent.provider`]).
    mut provider: Provider
    --- The tools the model is offered, read at each request: a call to
    --- one not here gets a result of not found. The system prompt is not
    --- built again when they change: set `system` to
    --- `Prompt.build(cwd, Prompt.contexts(cwd), { tools = tools })` too.
    mut tools: {Tools.Tool}
    --- The system prompt, sent as a block with a cache mark of its own.
    mut system: string
    --- What follows the system prompt, past its cache mark: the working directory and the MCP servers; "" for nothing.
    mut where: string
    --- Where the tools run from.
    cwd: string
    --- What opens a request; Http.open where nil.
    mut send?: Send
    --- The layers the tools are held to (cosmic.agent.policy), stacked as [`Sandbox.intersect`] joins them at
    --- each call; nil or {} for nothing. A call is blocked when they do not join.
    mut sandbox?: {Sandbox.Policy}
    --- Whether a snippet may run programs (Host.bash): a worker started without them is started again with them. The
    --- system prompt says whether programs run, so one changed here is told the model only by a new `system`
    --- ([`Prompt.build`] with the same `commands`).
    mut commands: boolean
    --- What a snippet may load code from ([`Agent.Options`] `modules`).
    mut modules?: {string}
    --- The worker the run tool sends its snippets to (cosmic.agent.worker); nil for none.
    mut worker?: Worker.Set
    --- The MCP servers a snippet may call (cosmic.agent.mcp); nil for none.
    mut mcp?: AgentMcp.Set
    --- What pushes to the origin on GitHub and opens pull requests (cosmic.agent.github); nil for none.
    mut github?: AgentGithub.Forge
    --- The build of cosmic, kept with each request.
    mut build?: string
    --- Hears each [`Agent.Event`]; nil for none. An error it raises does not
    --- end the turn: the event is lost, and the first error is `on_failed`.
    mut on?: function(event: Event)
    --- Asked before each call ([`Agent.Before`]); nil lets each run.
    mut before?: Before
    --- Asked after each call that ran ([`Agent.After`]); nil keeps each result.
    mut after?: After
    --- The first error `on` raised; nil where it raised none. Set it to
    --- nil to hear of the next.
    mut on_failed?: string
    --- What the user sent while the model worked: given to the model
    --- after the tool call that runs, and the calls after it skipped.
    mut steering?: function(): {string}
    --- Whether the user stops the turn: asked between steps, and ten
    --- times a second while a request or a tool waits, until it says yes. The caller sets
    --- it; the agent sets `stopped` after.
    mut stopping?: function(): boolean
    --- The conversation, each message as the API takes it.
    messages: mut {Json.Value}
    --- The database it is kept in (cosmic.agent.sessions);
    --- nil for a session kept nowhere.
    mut db?: Sqlite.Handle
    --- Its id in `db`.
    mut id?: integer
    --- How often its last turn was started again (`resume`).
    mut restarts: integer
    --- Whether its last turn ended for good: not to be resumed.
    mut ended: boolean
    --- Asks to open a path to the tools ([`Tools.Context`] `request`). The caller sets it.
    mut request?: function(path: string, letters: string): string?
    --- Asked after each reply's tool results are kept: true leaves the turn there, unfinished, for a later run to resume.
    --- The caller sets it; the agent sets `paused` after.
    mut pausing?: function(): boolean
    --- Whether the last turn this run ran was left so: the agent sets it.
    mut paused: boolean
    --- Whether the user stopped the last turn this run ran (`stopping`
    --- said so): the agent sets it.
    mut stopped: boolean
    --- Whether the last turn this run ran ended as its budget was spent
    --- ([`Agent.BUDGET_SPENT`]): the agent sets it.
    mut spent: boolean
    --- The id of the last reply, which the next request names for its
    --- cache diagnosis; nil until one came, or was read from where it is
    --- kept; "" where the API refused the one named, so none is named.
    mut last_reply?: string
    --- When the last request was sent ([`Clock.now_ns`]), one of `warm`'s
    --- too, where it came back whole and asked for no summary: the cache keeps
    --- what it read or wrote 5 minutes from then. Nil where none was, or
    --- the last failed or was for a summary, as `warm` would only repeat it.
    mut sent_ns?: Time.Instant
    --- The tokens the last request read (those of the cache too) and its reply wrote, its reasoning included: about
    --- what the next reads before what is new. Nil until one came back, or was read from where it is kept.
    mut read?: integer
    --- How many messages `read` counts: what came after them is new to the next request.
    mut read_to?: integer
    --- How many tokens the model takes, input and output together ([`Provider.Context`]); nil where that is not known,
    --- or the provider does not say; less than it says once a request was refused as too long.
    mut context?: integer
    --- The least prompt the model has higher prices for ([`Provider.Context`]); nil where none is known.
    mut price_step?: integer
    --- True where the model is known to take no images.
    mut no_images?: boolean
    --- The provider and model `context` is of; nil until it was asked, and where `context` is a guess.
    mut context_of?: string
    --- The last of `messages` that a compaction block heads, a summary of what came before, or that is the mark of
    --- `clear`, which sends nothing of it. Nil where none is. The
    --- message holds nothing else (or, in a session an older cosmic kept, the reply after it), and its `carried` is how
    --- many messages before it the summary leaves out, which are sent after the summary.
    mut compacted_at?: integer
    --- Whether `messages` holds a sound, which some providers take none of.
    mut holds_audio: boolean
    --- How many summaries in a row were refused (HTTP 400), cut off or empty: each more, the next may cover half as much.
    mut summary_failures: integer
    --- Whether the last request was refused as one that does not fit the model's context is, however few tokens it
    --- counts for here.
    mut refused: boolean
    --- The most tokens a reply may be for the rest of the turn, once a request was refused as one the credit left does
    --- not pay for in whole (HTTP 402); nil where none was.
    mut affordable?: integer
    --- Whether the provider is to drop the thinking that was kept under other instructions or tools than the session
    --- has now ([`Provider.Input`]), once it refused a request for that.
    mut drops_thinking: boolean
    --- The most each turn may spend ([`Agent.Budget`]); nil for no limit.
    mut budget?: Budget

    --- Adds `text` as the user's, and runs the loop until the model ends
    --- its turn: true, or nil and why. Why is the API's trouble, the
    --- model's refusal, or that the user stopped it; the conversation
    --- keeps what was said before it. A blank prompt is refused, as the
    --- API refuses it. With `attachments` ([`cosmic.agent.attachment`]:
    --- at most 20 images and 5 sounds), the model reads or hears them
    --- with the words, in their order after the words: a model that takes
    --- no image is refused by its provider, and the error says so; a
    --- provider that takes no audio (the Messages API) refuses a sound
    --- before anything is kept.
    prompt: function(Session, text: string, attachments?: {Attachment.Item}): (true) | (nil, Failure)
    --- Takes the unfinished turn up again, as `prompt` runs one: a
    --- request the run ended in the middle of is sent again. At most 5
    --- times a turn: nil and why after that, or where no turn is
    --- unfinished.
    resume: function(Session): (true) | (nil, Failure)
    --- Whether the last turn is unfinished: it did not end (the model
    --- ended it, refused, ran out, or the user stopped it), and the
    --- user's (a prompt or tool results) is the last word.
    unfinished: function(Session): boolean
    --- Gives each tool call of the last message a result, where that
    --- message is the model's and its calls have none (a run ended in the
    --- middle of its calls), so the API takes the conversation again. A
    --- call whose output was kept gets that output. One that never ended
    --- gets interrupted, and is not run again.
    settle: function(Session): (true) | (nil, Failure)
    --- Sends the conversation as the last request sent it, to the user's
    --- last word, asking for no reply: the cache keeps it 5 minutes more,
    --- for 0.05x of its input price (0.1x on Haiku), where writing it again costs 1.25x.
    --- Call it while the user is idle, before 5 minutes pass from
    --- `sent_ns`: true, or nil and why. Nothing is sent, and true
    --- comes back, where `sent_ns` is nil.
    warm: function(Session): (true) | (nil, Failure)
    --- Begins anew between turns: the model reads nothing of what was said so far, which stays in `messages` and where
    --- the session is kept. An unfinished turn is not to be resumed. The files, the model and the settings stay.
    clear: function(Session): (true) | (nil, Failure)
    --- Ends the worker and the MCP servers. The database is the caller's to
    --- close. Safe to call more than once; the agent is not to be
    --- prompted after.
    close: function(Session)
  end

  --- The models to choose from: the latest Opus, Sonnet and Haiku.
  record Models
    --- The latest Opus.
    opus: string
    --- The latest Sonnet.
    sonnet: string
    --- The latest Haiku: the cheapest, for many short runs such as evals.
    haiku: string
  end
  --- The models `--model` names, the latest of each.
  MODELS: Models
  --- The model, unless one is named.
  MODEL: string
  --- The effort, unless one is named, of a model [`Agent.effort`] names none for.
  EFFORT: string
  --- The effort of `model`, as the API names it, unless one is named: low for Haiku, which at medium spent a
  --- quarter more on the same evals and passed no more of them; [`Agent.EFFORT`] for the rest.
  effort: function(model: string): string
  --- What a turn that spent its budget ends with, before a colon and
  --- the limit it reached.
  BUDGET_SPENT: string
end

Agent.MODELS = { opus = "claude-opus-5-6", sonnet = "claude-sonnet-5-6", haiku = "claude-haiku-5-5" }
Agent.MODEL = "opus"
Agent.EFFORT = "medium"
-- Haiku 5.5, eval/agent with run only, 12 tasks x3 in two rounds (2026-11-25): medium $0.0013-0.0014 a run, low
-- $0.0010-0.0011, every run passed at both.
local EFFORTS <const>: {string: string} = { ["claude-haiku-5-5"] = "low" }
--- The effort of `model` unless one is named: low for Haiku, [`Agent.EFFORT`] for the rest.
function Agent.effort(model: string): string
  -- A haiku named through OpenRouter (anthropic/claude-haiku-4.5) is as quick as the direct one.
  if model:find("claude-haiku", 1, true) ~= nil then return "low" end
  return EFFORTS[model] or Agent.EFFORT
end
Agent.BUDGET_SPENT = "the turn's budget is spent"
--- How often a turn is started again before resume gives up on it.
local RESTARTS <const> = 5
--- Why a turn ended, where the user stopped it.
local STOPPED <const> = "stopped by the user"
--- How often a request asks whether the user stopped the turn.
local STOP_EVERY <const> = Clock.ms(100)
-- The list prices, 2026-12 (`cosmic docs cosmic.agent.sessions` says how a request's cost is kept),
-- with the models `fallbacks = "default"` can serve in their place: Opus 5.5, Opus 5
-- and Opus 4.8 for Opus 5.6, Sonnet 5.5 and Sonnet 5 for Sonnet 5.6.
--- The prices, by the model as the API names it.
local PRICES <const>: {string: Agent.Price} = {
  ["claude-opus-5-6"] = { input = 4, output = 20, cache_read = 0.2 },
  ["claude-sonnet-5-6"] = { input = 2, output = 10, cache_read = 0.1 },
  ["claude-opus-5-5"] = { input = 4, output = 20, cache_read = 0.2 },
  ["claude-sonnet-5-5"] = { input = 2, output = 10, cache_read = 0.1 },
  ["claude-opus-5"] = { input = 5, output = 25, cache_read = 0.5 },
  ["claude-opus-4-8"] = { input = 5, output = 25, cache_read = 0.5 },
  ["claude-sonnet-5"] = { input = 2, output = 10, cache_read = 0.2 },
  ["claude-haiku-5-5"] = { input = 0.1, output = 0.5, cache_read = 0.01,
    long = { input = 0.5, output = 2.5, cache_read = 0.05 } },
  ["gpt-6.3-astra"] = { input = 8, output = 40, cache_read = 0.4, long = { input = 16, output = 60, cache_read = 0.8 } },
  ["gpt-6.2-astra"] = { input = 8, output = 40, cache_read = 0.4, long = { input = 16, output = 60, cache_read = 0.8 } },
  ["gpt-6.2-sol"] = { input = 2, output = 10, cache_read = 0.1, long = { input = 4, output = 15, cache_read = 0.2 } },
  ["gpt-6.1-sol"] = { input = 2, output = 10, cache_read = 0.1, long = { input = 4, output = 15, cache_read = 0.2 } },
  ["gpt-6.1-terra"] = { input = 1, output = 5, cache_read = 0.05, long = { input = 2, output = 7.5, cache_read = 0.1 } },
  ["gpt-6-luna"] = { input = 0.1, output = 0.5, cache_read = 0.01, long = { input = 0.2, output = 0.75, cache_read = 0.02 } },
  ["gemini-4-carbon"] = { input = 4, output = 20, cache_read = 0.2 },
  ["gemini-4-neon"] = { input = 3, output = 15, cache_read = 0.15 },
  ["gemini-helium"] = { input = 1.5, output = 7.5, cache_read = 0.075 },
  ["gemini-4-hydrogen"] = { input = 1.5, output = 7.5, cache_read = 0.075 },
  ["gemini-3.5-flash-lite"] = { input = 0.3, output = 2.5, cache_read = 0.03 },
  ["gemini-3.1-pro-preview"] = { input = 2, output = 12, cache_read = 0.2, long = { input = 4, output = 18, cache_read = 0.4 } },
}
local MAX_TOKENS <const> = 32000
--- The most a summary of the conversation may be, with the thinking before it: Anthropic asks for 16000 at least of Opus 5.6.
local SUMMARY_TOKENS <const> = 16000

--- What an error says, where even its tostring raises.
local function told(err: any): string
  local ran, text = pcall(tostring, err)
  if ran then return text end
  return "an error that cannot be shown"
end

--- Tells `s`'s `on` of `event`, where it has one; an error it raises is
--- kept as `on_failed`, the first only, and the agent goes on.
local function tell(s: Agent.Session, event: Agent.Event)
  local on = s.on
  if on == nil then return end
  local ran, err = pcall(on, event)
  if not ran and s.on_failed == nil then s.on_failed = told(err) end
end

--- What `layers` hold stacked ([`Sandbox.intersect`]): false for no sandbox where `layers` is nil; nil and why
--- for no layer, or layers that do not join, the sandbox's failure kept.
local function joined(layers?: {Sandbox.Policy}): (Sandbox.Policy | false) | (nil, Failure)
  if layers == nil then return false end
  if #layers == 0 then return nil, Failure.new("the sandbox has no layer: give nil for none") end
  if #layers == 1 then return layers[1] end
  local policy, why = Sandbox.intersect(table.unpack(layers))
  if policy == nil then return nil, Failure.within(why, "the sandbox's layers do not join") end
  return policy
end

--- [`joined`] of `s.sandbox`, kept while its layers are the same: the worker runs on under the policy it was
--- started with, and starts again under another.
local record Joined
  from: {Sandbox.Policy}
  policy?: Sandbox.Policy
end
local JOINED: mut {Agent.Session: Joined} = setmetatable({}, { __mode = "k" })

local function held_policy(s: Agent.Session): (Sandbox.Policy | false) | (nil, Failure)
  local layers = s.sandbox
  local kept = JOINED[s]
  if layers ~= nil and kept ~= nil and #kept.from == #layers then
    local same = true
    for i, layer in ipairs(layers) do
      if kept.from[i] ~= layer then same = false end
    end
    if same then
      local policy = kept.policy
      if policy == nil then return false end
      return policy
    end
  end
  local policy, why = joined(layers)
  if policy == nil then return nil, why end
  local copy: mut {Sandbox.Policy} = {}
  for _, layer in ipairs(layers or {}) do
    copy[#copy + 1] = layer
  end
  if layers ~= nil then
    JOINED[s] = { from = copy, policy = if policy ~= false then policy else nil end }
  else
    JOINED[s] = nil
  end
  return policy
end

--- Reads the repository of `s` for its forge, held as its tools are ([`Tools.reads`]).
function Agent.reads(s: Agent.Session, timeout_ns: integer): AgentGithub.Reads
  local held, why = held_policy(s)
  if held == nil then
    return function(_: AgentGithub.Asked): (AgentGithub.Found) | (nil, Failure) return nil, why end
  end
  return Tools.reads(s.worker, s.cwd, if held ~= false then held else nil end, timeout_ns)
end

--- The paths a call by code of `name` with `input` touches: its tool's, where it is one code may call
--- ([`Tools.for_code`]) and says; none for a host call of the agent (history, git, github, mcp). Nil and why where they fail.
local function code_paths(s: Agent.Session, name: string, input: Tools.Object): ({Tools.Touch}) | (nil, Failure)
  local t = Tools.find(s.tools, name)
  local paths = if t ~= nil and Tools.for_code(t) then t.paths else nil end
  if paths == nil then return {} end
  local ran, found = pcall(paths, input, s.cwd)
  if not ran then return nil, Failure.new("the tool's paths failed: " .. tostring(found)) end
  return found
end

--- What `before` of `s` says of `call`: nil to run it, or why not.
local function blocked(s: Agent.Session, call: Agent.Call): string?
  local before = s.before
  if before == nil then return nil end
  local ran, reason = pcall(before, call)
  if not ran then return "the agent's before hook failed: " .. told(reason) end
  if reason == nil then return nil end
  return told(reason)
end

--- `result` of `call`, as `after` of `s` makes it.
local function afterward(s: Agent.Session, call: Agent.Call, result: Tools.Result): Tools.Result
  local after = s.after
  if after == nil then return result end
  local ran, made = pcall(after, call, result)
  if not ran then
    return { text = "The agent's after hook failed: " .. told(made), is_error = true, changes = result.changes }
  end
  -- What the snippet changed is shown whatever the hook made of what the model reads, and the answer it gave ends the
  -- turn where the hook left the result one that ran. The images it showed stay unless the hook gave others, or `{}`.
  if made ~= nil and made.changes == nil then made.changes = result.changes end
  if made ~= nil and made.answer == nil and not made.is_error then made.answer = result.answer end
  if made ~= nil and made.images == nil then made.images = result.images end
  return made or result
end

--- Whether `block` stands for all that came before it: a summary of it, or the mark of [`Agent.Session.clear`], which leaves nothing.
local function stands_for(block: {string: Json.Value}?): boolean
  if block == nil then return false end
  return block["type"] == "clear" or (block["type"] == "compaction" and block["content"] is string)
end

--- Whether `message` begins anew from a block that stands for what came before it.
local function begins_anew(message: {string: Json.Value}): boolean
  if message["role"] ~= "assistant" then return false end
  for _, item in ipairs(Json.array_of(message["content"]) or {}) do
    if stands_for(Json.object_of(item)) then return true end
  end
  return false
end

--- Whether `m`, a message, is the mark of [`Agent.Session.clear`].
local function cleared(m?: Json.Value): boolean
  local message = Json.object_of(m)
  local first = Json.object_of((Json.array_of(message and message["content"]) or {})[1])
  return first ~= nil and first["type"] == "clear"
end

--- What of `messages`, a session's, came after its last clear ([`Agent.Session.clear`]): all of them where there was none.
function Agent.since_clear(messages: {Json.Value}): mut {Json.Value}
  local out: mut {Json.Value} = {}
  for _, m in ipairs(messages) do
    if cleared(m) then out = {} else table.insert(out, m) end
  end
  return out
end

--- Adds `message` to `s`, and keeps it where `s` is kept: nil and
--- why, and `s` as it was, where it cannot be kept.
local function add(s: Agent.Session, message: Json.Value, served?: string): (true) | (nil, Failure)
  local db, id = s.db, s.id
  local at = Clock.now_ns()
  if db ~= nil and id ~= nil then
    local kept, why = Sessions.add(db, id, message, s.model, at, served)
    if not kept then return nil, why end
  end
  local messages = s.messages
  messages[#messages + 1] = message
  if not s.holds_audio and Attachment.holds_audio({ message }) then s.holds_audio = true end
  local object = Json.object_of(message)
  if object ~= nil and begins_anew(object) then s.compacted_at = #messages end
  tell(s, { kind = "message", message = message, at = at,
    model = if object ~= nil and object["role"] == "assistant" then served or s.model else nil end })
  return true
end

--- Keeps the state of `s`'s last turn: how often it was started again,
--- and whether it ended for good.
local function mark(s: Agent.Session, restarts: integer, ended: boolean): (true) | (nil, Failure)
  local db, id = s.db, s.id
  if db ~= nil and id ~= nil then
    local kept, why = Sessions.mark(db, id, restarts, ended)
    if not kept then return nil, why end
  end
  s.restarts, s.ended = restarts, ended
  return true
end

--- The tool results for the tool calls of `s`'s last message,
--- where it is the model's and they went without results (a run ended in
--- the middle of its calls): so the API takes the conversation again.
--- A call whose output was kept gets it as its result; one that never
--- ended gets a result of interrupted, not run again.
local function settle(s: Agent.Session): (true) | (nil, Failure)
  local last, _ = Json.to_object(s.messages[#s.messages])
  if last == nil or last["role"] ~= "assistant" then return true end
  local content, _ = Json.to_array(last["content"])
  local results: mut {Json.Value} = {}
  for _, item in ipairs(content or {}) do
    local block, _ = Json.to_object(item)
    local id = block and block["id"]
    if block ~= nil and block["type"] == "tool_use" and id is string then
      local db, session = s.db, s.id
      local kept: Sessions.Answer? = nil
      if db ~= nil and session ~= nil then
        local found, why = Sessions.answer(db, session, id)
        if found == nil then return nil, why end
        if found ~= false then kept = found end
      end
      results[#results + 1] = if kept ~= nil then
        { type = "tool_result", tool_use_id = id, content = kept.text, is_error = kept.is_error }
        else
        { type = "tool_result", tool_use_id = id, content = "Interrupted: the call never ended.", is_error = true }
        end
    end
  end
  if #results == 0 then return true end
  return add(s, { role = "user", content = Json.array(results) })
end

--- The content of a tool's result: its text, and after it the images it showed.
local function with_images(text: string, images?: {Attachment.Item}): Json.Value
  if images == nil or #images == 0 then return text end
  local blocks: mut {Json.Value} = { { type = "text", text = text } }
  for _, item in ipairs(images) do
    blocks[#blocks + 1] = Attachment.block(item)
  end
  return Json.array(blocks)
end

--- Keeps `result` of the call `call` of `tool` with `input` where `s`
--- is kept: the result as the model reads it, or nil and why.
local function record(s: Agent.Session, call: string, tool: string, input: Tools.Object,
                      result: Tools.Result): (string) | (nil, Failure)
  local db, id = s.db, s.id
  if db == nil or id == nil then return result.text end
  local given, _ = Json.encode(input)
  local output, why = Sessions.output(db, id, { tool = tool, input = given or "{}", text = result.raw or result.text,
    is_error = result.is_error, call = call })
  if output == nil then return nil, why end
  if result.raw == nil then return result.text end
  local run = Tools.find(s.tools, "run")
  if run == nil or not Tools.for_model(run) then return result.text end
  -- The way to the whole comes first: a model that reads only the top fetches it again where it was served once.
  -- Printed whole, it is cut again, so the note says to work on it in the snippet.
  local shown = "[The whole output is kept as output " .. tostring(output) .. ": in run, Host.output(" ..
    tostring(output) .. ") returns its whole text; find or count in it there and print only what you need, since printed whole " ..
    "it is cut again.]\n" .. result.text
  local kept, shown_why = Sessions.shown(db, output, shown)
  if not kept then return nil, shown_why end
  return shown
end

--- About how many tokens `bytes` of text are to a model: more than most count, so what is new to a request is not
--- taken for less than it is.
local function tokens_of(bytes: integer): integer
  return (bytes + 2) // 3
end

--- About how many tokens an image is to a model, whatever its bytes.
local IMAGE_TOKENS <const> = 1600
--- How many bytes of base64 of a sound are about a token, by its format, at 32 tokens a second: speech of 32 kbit/s
--- as MP3 (M4A and Ogg count as it does), and WAV and FLAC of 16 kHz, one channel (a higher rate counts for more than
--- it is).
local SOUND_BYTES <const>: {string: integer} = { mp3 = 167, flac = 667, wav = 1333 }

--- About how many tokens a message's content is to a model (its thinking left out).
local function tokens_in(content?: Json.Value): integer
  if content is string then return tokens_of(#content) end
  local total = 0
  for _, item in ipairs(Json.array_of(content) or {}) do
    local block = Json.object_of(item)
    if block ~= nil then
      local kind, text = block["type"], block["text"]
      if kind == "text" and text is string then
        total = total + tokens_of(#text)
      elseif kind == "tool_result" or kind == "compaction" then
        total = total + tokens_in(block["content"])
      elseif kind == "tool_use" then
        local input = block["input"]
        local json, _ = Json.encode(if input == nil then Json.null else input end)
        total = total + tokens_of(#(json or ""))
      elseif kind == "image" then
        total = total + IMAGE_TOKENS
      elseif kind == "input_audio" then
        local heard = Json.object_of(block["input_audio"])
        local data, format = heard and heard["data"], heard and heard["format"]
        if data is string then
          total = total + #data // ((if format is string then SOUND_BYTES[format] else nil end) or SOUND_BYTES["mp3"]!)
        end
      end
    end
  end
  return total
end

--- About how many tokens each request of `s` reads whatever was said: the system prompt and the tools.
local function standing(s: Agent.Session): integer
  local tools, _ = Json.encode(Tools.definitions(s.tools, s.commands))
  return tokens_of(#s.system + #s.where + #(tools or ""))
end

--- `message` less the compaction block or the mark of a clear that heads it: nil where it holds nothing else.
local function without_summary(message: {string: Json.Value}): Json.Value?
  local out: mut {string: Json.Value} = {}
  for k, v in pairs(message) do
    if k ~= "carried" then out[k] = v end
  end
  local blocks: mut {Json.Value} = {}
  for _, item in ipairs(Json.array_of(message["content"]) or {}) do
    local block = Json.object_of(item)
    if block == nil or (block["type"] ~= "compaction" and block["type"] ~= "clear") then
      blocks[#blocks + 1] = item
    end
  end
  if #blocks == 0 then return nil end
  out["content"] = Json.array(blocks)
  return out
end

--- `message` less the summary that heads it, where one does: nil where it holds nothing else.
local function less_summary(message?: Json.Value): Json.Value?
  local object = Json.object_of(message)
  if object ~= nil and begins_anew(object) then return without_summary(object) end
  return message
end

--- The first `upto` messages of `s` as a request sends them: the last summary, as a message of its own, then what it does
--- not cover. That is as many messages before the one that holds it as that says in `carried` (none, where the server of
--- an older cosmic put it at the head of a reply), what else that one holds, and what came since. An older summary among
--- them is left out: the last covers it. After [`Agent.Session.clear`] it is what came since, alone.
local function sent_of(s: Agent.Session, upto: integer): {Json.Value}
  local at = s.compacted_at or 0
  local message = Json.object_of(s.messages[at]) or {}
  local from = at - (Json.integer_of(message["carried"]) or 0)
  local out: mut {Json.Value} = {}
  if at > 0 and upto >= from then
    for _, item in ipairs(Json.array_of(message["content"]) or {}) do
      local block = Json.object_of(item)
      if block ~= nil and block["type"] == "compaction" and block["content"] is string then
        out[1] = { role = "assistant", content = Json.array({ item }) }
      end
    end
  else
    from = 1
  end
  for i = from, upto do
    local kept = less_summary(s.messages[i])
    if kept ~= nil then out[#out + 1] = kept end
  end
  return out
end

--- About how many tokens the messages of `s` from `from` to `upto` are, less the summaries that head them.
local function tokens_between(s: Agent.Session, from: integer, upto: integer): integer
  local total = 0
  for i = from, upto do
    local message = Json.object_of(less_summary(s.messages[i]))
    total = total + tokens_in(message and message["content"])
  end
  return total
end

--- About how many tokens the next request of `s` reads: what the last one read and wrote, and the messages since; all
--- of it by its size where none came back (a session gone on with, or summed up since).
local function to_read(s: Agent.Session): integer
  local read, read_to = s.read, s.read_to
  local total, from = 0, 1
  if read ~= nil and read_to ~= nil then
    total, from = read, read_to + 1
  else
    total = standing(s)
    for _, m in ipairs(sent_of(s, #s.messages)) do
      local message = Json.object_of(m)
      total = total + tokens_in(message and message["content"])
    end
    return total
  end
  for i = from, #s.messages do
    local message = Json.object_of(s.messages[i])
    total = total + tokens_in(message and message["content"])
  end
  return total
end

--- The least a reply may be: with less room by the count here, which is more than most text is, the provider says
--- whether the request fits.
local LEAST_TOKENS <const> = 4000
--- The most a summary may be in a context of which this is an eighth or more, and what it covers at the least.
local SMALL_SUMMARY <const> = 8000
--- The least a summary may be.
local LEAST_SUMMARY <const> = 1000

--- The most tokens a reply of `s` may be, of `most`, to a request that reads `reads`: a quarter of what the model takes
--- or what is left of it, where those are less, since a request whose input and `max_tokens` pass the model's context
--- is refused. A summary is no more than an eighth either, past [`SMALL_SUMMARY`]: of a small context, the room is worth
--- more to the conversation.
local function reply_tokens(s: Agent.Session, most: integer, reads: integer): integer
  local context = s.context
  if context == nil then return most end
  local summary = most == SUMMARY_TOKENS
  local least = if summary then LEAST_SUMMARY else LEAST_TOKENS end
  local share = if summary then math.min(context // 4, math.max(context // 8, SMALL_SUMMARY)) else context // 4 end
  return math.min(most, share, math.max(context - reads, least))
end

--- The last message of `s` that is not a summary alone: the user's, the model's, or the mark of a clear.
local function last_said(s: Agent.Session): integer
  local last = #s.messages
  while last > 0 and less_summary(s.messages[last]) == nil and not cleared(s.messages[last]) do
    last = last - 1
  end
  return last
end

--- Where the newest step of `s` begins, which a summary leaves out so the model still reads it as it is: the user's
--- last message, or, where that holds tool results, the model's before it, which called for them.
local function newest_of(s: Agent.Session): integer
  local last = last_said(s)
  local message = Json.object_of(s.messages[last])
  for _, item in ipairs(Json.array_of(message and message["content"]) or {}) do
    local block = Json.object_of(item)
    if block ~= nil and block["type"] == "tool_result" then return math.max(last - 1, 1) end
  end
  return last
end

--- About how many tokens the ask for a summary is.
local ASK_TOKENS <const> = 300

--- The first message of `s` that no summary covers yet, which a new summary covers first.
local function unsummed_from(s: Agent.Session): integer
  local at = s.compacted_at
  if at == nil then return 1 end
  local message = Json.object_of(s.messages[at])
  return at - (Json.integer_of(message and message["carried"]) or 0)
end

--- About how many tokens the messages of `s` that no summary covers are, by where a summary would stop.
local record Sizes
  --- What each request reads before them: the system prompt, the tools, and the summary of what came before.
  head: integer
  --- How many tokens they are from the first to each, by its place in the conversation; 0 before the
  --- first ([`unsummed_from`]).
  sums: mut {integer: integer}
end

--- The sizes of `s`, each message read once.
local function sizes_of(s: Agent.Session): Sizes
  local from, at = unsummed_from(s), s.compacted_at
  local head = standing(s)
  if at ~= nil then
    local message = Json.object_of(s.messages[at])
    for _, item in ipairs(Json.array_of(message and message["content"]) or {}) do
      local block = Json.object_of(item)
      if block ~= nil and block["type"] == "compaction" then
        head = head + tokens_in(block["content"])
      end
    end
  end
  local sums: mut {integer: integer} = { [from - 1] = 0 }
  local total = 0
  for i = from, #s.messages do
    total = total + tokens_between(s, i, i)
    sums[i] = total
  end
  return { head = head, sums = sums }
end

--- About how many tokens a request reads for a summary of `s`, of these `sizes`, that leaves out the messages from
--- `cut` on, but for the ask.
local function covered(s: Agent.Session, sizes: Sizes, cut: integer): integer
  local read, read_to, sums = s.read, s.read_to, sizes.sums
  local before = sizes.head + (sums[cut - 1] or 0)
  if read == nil or read_to == nil then return before end
  local counted = sums[read_to] or 0
  if cut > read_to then return read + (sums[cut - 1] or 0) - counted end
  -- The provider counted these messages, and the sizes here are mostly too high: what is covered is no less than its
  -- share of that count, nor than what the rest leaves of it.
  local kept = counted - (sums[cut - 1] or 0)
  return math.max(read - kept, (read * before) // math.max(before + kept, 1))
end

--- Whether a step of `s` begins at message `at`, so a summary may leave out what is from there on: not where that parts
--- a call from its result.
local function begins_step(s: Agent.Session, at: integer): boolean
  local message = Json.object_of(s.messages[at])
  for _, item in ipairs(Json.array_of(message and message["content"]) or {}) do
    local block = Json.object_of(item)
    if block ~= nil and block["type"] == "tool_result" then return false end
  end
  return true
end

--- Where a summary of `s` stops, whose next request reads `reads` tokens: the first message it leaves out. That is the
--- newest step, or an older one where the request for a whole summary of what came before would not fit the model's
--- context, or the last summaries failed. Where no step leaves that room, the first that has a summary cover more than
--- a small one may be. Nil where there is none. `covers` is about how many tokens of messages it covers.
local function cut_of(s: Agent.Session, reads: integer): {at: integer, covers: integer}?
  local from, newest, context = unsummed_from(s), newest_of(s), s.context
  if newest <= from then return nil end
  local summary = reply_tokens(s, SUMMARY_TOKENS, 0)
  local sizes, alone = sizes_of(s), standing(s)
  local most = math.max((context or math.maxinteger) - summary - ASK_TOKENS - alone, 0)
  -- What it covers at the least: more than the last summary, which is no gain alone, and more than a small one may be.
  local floor = math.max(math.min(summary, SMALL_SUMMARY), sizes.head - alone + LEAST_SUMMARY)
  local failures = s.summary_failures
  if failures > 0 then
    most = math.min(most, reads - alone) >> math.min(failures, 16)
  end
  local least: {at: integer, covers: integer}? = nil
  for cut = newest, from + 1, -1 do
    if begins_step(s, cut) then
      local before = covered(s, sizes, cut) - alone
      if before <= floor then break end
      if before <= most then return { at = cut, covers = before } end
      least = { at = cut, covers = before }
    end
  end
  return least
end

--- The key that names `s`, kept somewhere, to a provider: a hash of its directory and id, which says neither, and
--- differs between the sessions of two directories (and so mostly of two machines) that have the same id.
local function session_key(s: Agent.Session): string
  return Hash.hex_sha256("cosmic agent session\0" .. s.cwd .. "\0" .. tostring(s.id or 0)):sub(1, 32)
end

--- What the next request of `s` is made from: its conversation up to `upto` messages (all where nil), and `stream`;
--- where `cut` is given, what a request for a summary of the messages before that one is made from.
local function input_of(s: Agent.Session, upto?: integer, cut?: integer): Provider.Input
  local last = #s.messages
  local sent = sent_of(s, upto or (if cut ~= nil then cut - 1 else last end))
  local most = MAX_TOKENS
  if upto ~= nil then
    most = 0
  elseif s.context ~= nil then
    -- Read only where the model's context is known: each message counted is read whole.
    most = if cut ~= nil then reply_tokens(s, SUMMARY_TOKENS, covered(s, sizes_of(s), cut) + ASK_TOKENS)
      else reply_tokens(s, MAX_TOKENS, to_read(s)) end
  elseif cut ~= nil then
    most = SUMMARY_TOKENS
  end
  most = math.min(most, s.affordable or most)
  return { model = s.model, effort = s.effort, system = s.system, where = s.where,
    tools = Tools.definitions(s.tools, s.commands), messages = sent,
    max_tokens = most,
    stream = upto == nil, last_reply = s.last_reply, drops_thinking = s.drops_thinking,
    session = if s.id ~= nil then session_key(s) else nil end }
end

local function headers(s: Agent.Session): ({string: string}) | (nil, Failure)
  local signed, why = s.sign()
  if signed == nil then return nil, why end
  return s.provider.headers(signed, s.drops_thinking)
end

--- What `usage` costs on `model`, in USD: nil for a model with no price.
function Agent.cost(model: string, usage: {string: Json.Value}): number?
  -- OpenAI says which release of the model replied (gpt-6.2-sol-2026-11-17), which costs the same.
  local listed = PRICES[model] or PRICES[(model:gsub("%-%d%d%d%d%-%d%d%-%d%d$", ""))]
  if listed == nil then return nil end
  -- As floats, which no count is too large for.
  local function n(v?: Json.Value): number return if v is number then v + 0.0 else 0.0 end end
  local input, output, read = n(usage["input_tokens"]), n(usage["output_tokens"]), n(usage["cache_read_input_tokens"])
  local five, hour = n(usage["cache_creation_input_tokens"]), 0.0
  local split, _ = Json.to_object(usage["cache_creation"])
  if split ~= nil then
    five, hour = n(split["ephemeral_5m_input_tokens"]), n(split["ephemeral_1h_input_tokens"])
  end
  local short = Anthropic.SHORT_PROMPT[model] or Gemini.SHORT_PROMPT[model] or (if model:sub(1, 4) == "gpt-" then OpenAI.SHORT_PROMPT else nil end)
  local p = if short ~= nil and input + read + five + hour > short then listed.long or listed else listed end
  return (input * p.input + output * p.output + read * p.cache_read + five * 1.25 * p.input + hour * 2 * p.input) / 1e6
end

--- What a reply's `usage` costs, in USD, where `model` sent it:
--- after a fallback, each attempt of `usage.iterations` at its own
--- model's price, the declined ones too (an upper bound: some declines
--- before any output are not billed). An attempt's prompt is taken as a
--- request's own, where a long prompt costs more ([`Agent.Price`]'s
--- `long`). Nil where an attempt's model has no price.
function Agent.billed(model: string, usage: {string: Json.Value}): number?
  local attempts, _ = Json.to_array(usage["iterations"])
  if attempts == nil or #attempts == 0 then return Agent.cost(model, usage) end
  local total = 0.0
  for _, a in ipairs(attempts) do
    local attempt, _ = Json.to_object(a)
    if attempt == nil then return nil end
    local named = attempt["model"]
    -- The attempt that replied is the top-level usage, whose split of
    -- cache writes (5m, 1h) an attempt may not carry.
    local priced: mut {string: Json.Value} = {}
    for k, v in pairs(attempt) do
      priced[k] = v
    end
    local split = usage["cache_creation"]
    if attempt["type"] == "fallback_message" and attempt["cache_creation"] == nil and split ~= nil then
      priced["cache_creation"] = split
    end
    local cost = Agent.cost(if named is string then named else model end, priced)
    if cost == nil then return nil end
    total = total + cost
  end
  return total
end

--- The headers that hold a credential, by name; and any named as a
--- key, a token or a secret is held one too.
local CREDENTIALS <const>: {string: boolean} = { authorization = true, ["proxy-authorization"] = true,
  ["x-api-key"] = true, cookie = true, ["set-cookie"] = true }

--- Headers, as JSON, less any that may hold a credential.
local function kept_headers(h: {string: string}): string
  local out: mut {string: Json.Value} = {}
  for k, v in pairs(h) do
    local name = k:lower()
    local secret = CREDENTIALS[name] == true or name:match("[-_]key$") ~= nil or name:match("[-_]token$") ~= nil or
      name:find("secret", 1, true) ~= nil
    if not secret then out[k] = v end
  end
  local text, _ = Json.encode(out)
  return text or "{}"
end

--- Opens a request with Http.open.
local function open(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
  local res, why = Http.open(url, opts)
  if res == nil then return nil, why end
  return { status = res.status, headers = res.headers, body = res }
end

--- The body of what `s`'s API says at `path` under its root, signed as a request is; nil where it says none, and
--- whether it answered at all: a request that failed may be answered later.
local function get(s: Agent.Session, path: string): string?, boolean
  local signed, _ = headers(s)
  if signed == nil then return nil, false end
  local send: Agent.Send = s.send or open
  local got, _ = send((s.base_url or s.provider.base_url) .. path, { method = "GET", headers = signed,
    timeout_ns = Clock.seconds(10), connect_timeout_ns = Clock.seconds(5) })
  if got == nil then return nil, false end
  local text, _ = Stream.read_all(got.body)
  local _, _ = got.body:close()
  if got.status == 200 then return text, text ~= nil end
  return nil, got.status == 404
end

--- The provider and model of `s`, as [`Agent.Session.context_of`] names them.
local function model_of(s: Agent.Session): string
  return s.provider.name .. " " .. s.model
end

--- Has `s` know how many tokens its model takes, asked once for each model it is given, and again the next turn where
--- the API did not answer: a turn goes on without.
local function learn_context(s: Agent.Session)
  local of = model_of(s)
  if s.context_of == of then return end
  local answered = true
  s.context, s.price_step, s.no_images = nil, nil, nil
  local takes = s.provider.context(s.model, function(path: string): string?
    local text, came = get(s, path)
    if not came then answered = false end
    return text
  end)
  if takes ~= nil then
    s.context, s.price_step, s.no_images = takes.tokens, takes.price_step, takes.no_images
  end
  if answered then s.context_of = of end
end

--- A count of tokens a reply gives, held to 0 to 2^53, so that the counts of a turn add up to an integer.
local function token_count(v?: Json.Value): integer
  return math.max(0, math.min(Json.integer_of(v) or 0, 1 << 53))
end

--- Fills in `r` with what `reply` says it used, and what that cost.
function Agent.counted(r: Sessions.Request, reply: {string: Json.Value})
  local whole = Json.object_of(reply["usage"])
  if whole == nil then return end
  local usage = whole
  -- The Messages API counts what a summary used only here, and the reply it did not write as nothing.
  if r.summary == true then
    local calls = Json.array_of(whole["iterations"]) or {}
    usage = Json.object_of(calls[#calls]) or whole
  end
  r.input_tokens = token_count(usage["input_tokens"])
  r.output_tokens = token_count(usage["output_tokens"])
  r.cache_read = token_count(usage["cache_read_input_tokens"])
  local write = token_count(usage["cache_creation_input_tokens"])
  r.cache_write_5m, r.cache_write_1h = write, 0
  local split, _ = Json.to_object(usage["cache_creation"])
  if split ~= nil then
    r.cache_write_5m = token_count(split["ephemeral_5m_input_tokens"])
    r.cache_write_1h = token_count(split["ephemeral_1h_input_tokens"])
  end
  -- A provider that reports the cost of a request (OpenRouter) has no price table here.
  local reported = whole["cost"]
  r.cost = if reported is number then reported else Agent.billed(r.served or r.model, whole) end
end

--- A request of `s`'s, as it is to be kept: what `call` fills in.
local function request_of(s: Agent.Session): Sessions.Request
  return { started = Clock.now_ns() // Clock.ms(1), ms = 0, model = s.model, effort = s.effort,
    max_tokens = MAX_TOKENS, betas = s.provider.betas, system = s.system, place = s.where, status = 0, headers = "{}", shape = "{}",
    build = s.build }
end

--- Keeps that the API refused `r`, by `said`, so that it can go again without what was refused: that one is then a request
--- of its own.
local function refused_as_sent(s: Agent.Session, r: Sessions.Request, said: string, started: integer)
  local now, db, id = Clock.now_ns(), s.db, s.id
  if db ~= nil and id ~= nil then
    local _, _ = Sessions.request(db, id, { ...r, reply = said, ms = (now - started) // Clock.ms(1),
      error = s.provider.explain(r.status, said) })
  end
  -- The next one is not sent yet.
  r.started, r.status, r.headers, r.request_id, r.request_headers = now // Clock.ms(1), 0, "{}", nil, nil
end

--- Sends `s`'s conversation once, as `r`, which it fills in with what
--- came back: the reply, or nil and why. With `warming`, the first
--- `warming` messages alone, asking for no reply, unstreamed: a warm
--- request, whose reply the next request does not name. With `cut`, a
--- request for a summary of the messages before that one. The words of a
--- reply are added to `words` as they come.
local function exchange(s: Agent.Session, r: Sessions.Request, warming?: integer, cut?: integer, words?: mut {string}):
    ({string: Json.Value}) | (nil, Failure)
  local started = Clock.now_ns()
  -- Kept warm only from a request that came back whole and asked for a reply.
  s.sent_ns = nil
  local function failed(why: Failure): (nil, Failure)
    r.error, r.ms = tostring(why), (Clock.now_ns() - started) // Clock.ms(1)
    return nil, why
  end
  local db, id = s.db, s.id
  if s.last_reply == nil and db ~= nil and id ~= nil then
    s.last_reply = Sessions.last_reply(db, id)
  end
  -- A warming request asks for no tokens, which the API takes only unstreamed: it reads the prefix (from the cache)
  -- and replies with no output.
  local provider = s.provider
  -- Audio kept by another provider (a resumed session) would only fail at the API, every turn.
  if not provider.takes_audio and s.holds_audio then
    return failed(Failure.new("this session holds audio, which the " .. provider.name .. " provider does not take: " ..
        "go on with a model of --provider gemini or openrouter, or start a fresh session with cosmic agent ask"))
  end
  local input = input_of(s, warming, cut)
  local body = if cut ~= nil then provider.summary(input) else provider.body(input) end
  r.max_tokens = Json.integer_of(body["max_tokens"]) or Json.integer_of(body["max_output_tokens"]) or input.max_tokens
  local text, why = Json.encode(body)
  if text == nil then return failed(why) end
  -- The body less what is kept elsewhere: the messages, the system
  -- prompt, the diagnostics, which name the reply before (its row's), and the session's routing key, so the sessions
  -- of one shape share its row. OpenAI and Google have other names for some of them.
  local rest: mut {string: Json.Value} = {}
  for k, v in pairs(body) do
    if k ~= "messages" and k ~= "system" and k ~= "diagnostics" and k ~= "session_id" and k ~= "input" and
        k ~= "instructions" and k ~= "prompt_cache_key" and k ~= "contents" and k ~= "systemInstruction" then
      rest[k] = v
    end
  end
  local shape, _ = Json.encode(rest)
  r.shape = shape or "{}"
  local send: Agent.Send = s.send or open
  local url = (s.base_url or provider.base_url) .. provider.path(s.model)
  local signed, sign_why = headers(s)
  if signed == nil then return failed(sign_why) end
  r.betas = signed["anthropic-beta"] or provider.betas
  r.request_headers = kept_headers(signed)
  local got, send_why = send(url, { method = "POST", headers = signed, body = text,
    -- A stream may run long; one that stalls (no byte in two minutes,
    -- pings included) is ended.
    timeout_ns = Http.FOREVER, low_speed_bytes = 1, low_speed_ns = Clock.minutes(2),
    connect_timeout_ns = Clock.seconds(30),
    retry = { attempts = 4, statuses = { 429, 500, 502, 503, 504, 529 } } })
  if got == nil then return failed(send_why) end
  r.status, r.headers, r.request_id = got.status, kept_headers(got.headers), got.headers["request-id"]
  local reader = got.body
  if got.status ~= 200 then
    local read, read_why = Stream.read_all(reader)
    local _, _ = reader:close()
    local said = read or ("the body could not be read: " .. tostring(read_why))
    -- An id the API will not diagnose against (another model's, or one
    -- gone) is no reason to fail: the request goes again naming none.
    local named = s.last_reply
    if provider.diagnoses and got.status == 400 and named ~= nil and named ~= "" and
        (said:find("previous_message_id", 1, true) ~= nil or said:find("diagnostics", 1, true) ~= nil) then
      s.last_reply = ""
      refused_as_sent(s, r, said, started)
      return exchange(s, r, warming, cut, words)
    end
    -- Thinking holds for the instructions and tools it came under. A session gone on with may have others: an AGENTS.md
    -- changed since, other options, another cosmic, or a key that cannot read it. It goes on without that thinking.
    local refusal = provider.refuses_thinking
    if refusal ~= nil and got.status == 400 and not s.drops_thinking and said:find(refusal, 1, true) ~= nil then
      s.drops_thinking = true
      refused_as_sent(s, r, said, started)
      return exchange(s, r, warming, cut, words)
    end
    r.reply = said
    return failed(Failure.new(provider.explain(got.status, said)))
  end
  if warming ~= nil then
    local said, read_why = Stream.read_all(reader)
    local _, _ = reader:close()
    if said == nil then return failed(Failure.within(read_why, "the reply could not be read")) end
    r.reply = said
    local reply, bad = Json.decode_object(said)
    if reply == nil then return failed(Failure.within(bad, "the reply is not a JSON object")) end
    r.ms = (Clock.now_ns() - started) // Clock.ms(1)
    local served, stop = reply["model"], reply["stop_reason"]
    r.served = if served is string then served else nil end
    r.stop_reason = if stop is string then stop else nil end
    Agent.counted(r, reply)
    s.sent_ns = started
    return reply
  end
  -- What came, kept as it came where it cannot be put back together.
  local raw: mut {string} = {}
  local function read(): (string | false) | (nil, Failure)
    local chunk, read_why = reader:read()
    if chunk == nil then return nil, read_why end
    if chunk ~= false then raw[#raw + 1] = chunk end
    return chunk
  end
  -- Which of the reply's texts the last words were of.
  local text_index: integer? = nil
  local reply, stream_why = provider.message(read, function(piece: Streamed.Piece)
    if r.first_ms == nil then r.first_ms = (Clock.now_ns() - started) // Clock.ms(1) end
    local said = piece.text
    -- A summary is no reply: its words are not shown.
    if said ~= nil and said ~= "" and cut == nil then
      if words ~= nil then
        if #words > 0 and piece.index ~= text_index then words[#words + 1] = "\n\n" end
        words[#words + 1], text_index = said, piece.index
      end
      -- Shielded, so that a stop cuts no event short as it is written.
      local function show() tell(s, { kind = "delta", text = said, index = piece.index }) end
      if Poll.in_task() then Poll.shielded(show) else show() end
    end
  end)
  local _, _ = reader:close()
  if reply == nil then
    r.reply = table.concat(raw)
    return failed(stream_why)
  end
  local broke = reply["failed"]
  if broke is string then
    r.reply = table.concat(raw)
    Agent.counted(r, reply)
    return failed(Failure.new(broke))
  end
  local assembled, _ = Json.encode(reply)
  r.reply = assembled
  local reply_id = reply["id"]
  if reply_id is string and provider.diagnoses and cut == nil then s.last_reply = reply_id end
  r.ms = (Clock.now_ns() - started) // Clock.ms(1)
  local served, stop = reply["model"], reply["stop_reason"]
  r.served = if served is string then served else nil end
  r.stop_reason = if stop is string then stop else nil end
  Agent.counted(r, reply)
  if provider.warms and cut == nil then s.sent_ns = started end
  return reply
end

--- [`exchange`], ended where it is once the user stops the turn: nil and [`STOPPED`] then, with `s.stopped` set. The
--- API may send nothing for a long time (a tool call's input comes whole), so the request goes in a task, and this one
--- asks meanwhile. What either raises is raised here, once the task has ended.
local function call(s: Agent.Session, r: Sessions.Request, warming?: integer, cut?: integer, words?: mut {string}):
    ({string: Json.Value}) | (nil, Failure)
  local asked = s.stopping
  if asked == nil then return exchange(s, r, warming, cut, words) end
  local reply: {string: Json.Value}? = nil
  local why = Failure.new(STOPPED)
  -- What a request or `stopping` raised.
  local raised: string? = nil
  Poll.within(function()
    local sending = Poll.spawn(function()
      local fine, fault = pcall(function()
        local got, trouble = exchange(s, r, warming, cut, words)
        if got ~= nil then reply = got else why = trouble end
      end)
      if not fine then raised = tostring(fault) end
    end)
    local function finish_early()
      sending:cancel()
      Poll.shielded(function() local _, _ = sending:join() end)
    end
    while not sending:has_ended() do
      local _, waited = sending:join(STOP_EVERY)
      if sending:has_ended() then break end
      if waited ~= nil and waited.kind == "cancelled" then
        finish_early()
        break
      end
      local answered, halted = pcall(asked)
      if not answered or halted then
        finish_early()
        if not answered then
          raised = raised or tostring(halted)
        else
          -- A warm request is no part of a turn.
          s.stopped = s.stopped or warming == nil
          if reply == nil then why, r.error = Failure.new(STOPPED), STOPPED end
        end
      end
    end
  end)
  if raised ~= nil then error(raised, 0) end
  local got = reply
  if got == nil then return nil, why end
  return got
end

--- Keeps request `r` where `s` is kept, then tells `s.on` of it.
local function keep_request(s: Agent.Session, r: Sessions.Request): (true) | (nil, Failure)
  local db, id = s.db, s.id
  if db ~= nil and id ~= nil then
    local kept, why = Sessions.request(db, id, r)
    if kept == nil then return nil, why end
  end
  tell(s, { kind = "request", request = r })
  return true
end

--- Sends `s`'s conversation as its last request sent it, asking for no
--- reply, and keeps that request: true, or nil and why.
local function warm(s: Agent.Session): (true) | (nil, Failure)
  if s.sent_ns == nil then return true end
  -- The last request ended at the user's last word: the API takes no
  -- conversation that ends in the model's.
  local last = #s.messages
  while last > 0 do
    local m, _ = Json.to_object(s.messages[last])
    if m ~= nil and m["role"] == "user" then break end
    last = last - 1
  end
  if last == 0 then return true end
  local r = request_of(s)
  local reply, why = call(s, r, last)
  local kept, keep_why = keep_request(s, r)
  if reply == nil then return nil, why end
  if not kept then return nil, keep_why end
  return true
end

--- Whether the user stopped the turn, by `s.stopping`: once it said so, it is not asked again.
local function stopped(s: Agent.Session): boolean
  local asked = s.stopping
  if not s.stopped and asked ~= nil then s.stopped = asked() end
  return s.stopped
end

--- What the user sent meanwhile, by `s.steering`, less blank lines: none
--- where nothing asks.
local function steering(s: Agent.Session): {string}
  local asked = s.steering
  if asked == nil then return {} end
  local out: mut {string} = {}
  for _, t in ipairs(asked()) do
    if not t:match("^%s*$") then out[#out + 1] = t end
  end
  return out
end

--- Ends the turn for good, so it is not resumed.
local function finish(s: Agent.Session): true
  local _, _ = mark(s, s.restarts, true)
  return true
end

--- Ends the turn for good, so it is not resumed, for what `why` says.
local function fail(s: Agent.Session, why: string): (nil, Failure)
  local _, _ = mark(s, s.restarts, true)
  return nil, Failure.new(why)
end

--- Ends the turn as the user stopped it.
local function stop(s: Agent.Session): (nil, Failure)
  s.stopped = true
  return fail(s, STOPPED)
end

--- What a turn spent so far, against [`Agent.Budget`].
local record Spent
  mut tokens: integer
  mut cost: number
  mut turns: integer
  started: integer
end

--- Adds request `r` to `spent`.
local function spend(spent: Spent, r: Sessions.Request)
  spent.turns = spent.turns + 1
  -- What is new to each request: a cache read counts the whole prefix
  -- again each time, which the cost weighs at its price.
  spent.tokens = spent.tokens + (r.input_tokens or 0) + (r.output_tokens or 0) + (r.cache_write_5m or 0) +
    (r.cache_write_1h or 0)
  spent.cost = spent.cost + (r.cost or 0)
end

--- Why `s`'s turn may go no further, having spent `spent`: nil where
--- each limit of its budget is still ahead.
local function spent_why(s: Agent.Session, spent: Spent): string?
  local b = s.budget
  if b == nil then return nil end
  local limit = b.tokens
  if limit ~= nil and spent.tokens >= limit then
    return Agent.BUDGET_SPENT .. ": " .. String.counted(spent.tokens, "token") .. ", of " .. tostring(limit)
  end
  local most = b.cost
  if most ~= nil and spent.cost >= most then
    return Agent.BUDGET_SPENT .. ": " .. string.format("$%.4f, of $%.4f", spent.cost, most)
  end
  local turns = b.turns
  if turns ~= nil and spent.turns >= turns then
    return Agent.BUDGET_SPENT .. ": " .. String.counted(spent.turns, "request") .. ", of " .. tostring(turns)
  end
  local seconds = b.seconds
  local took = (Clock.monotonic_ns() - spent.started) / 1e9
  if seconds ~= nil and took >= seconds then
    return Agent.BUDGET_SPENT .. ": " .. string.format("%.1f s, of %g s", took, seconds)
  end
  return nil
end

--- `usd` as the budget notes show it: cents, or tenths of a cent below a dime.
local function dollars(usd: number): string
  return string.format(if usd ~= 0 and usd < 0.1 then "$%.4f" else "$%.2f" end, usd)
end

--- The limits of budget `b`, each with what `spent` used of it where given: "2 of 6 requests, $0.04 of $0.25".
local function budget_text(b: Agent.Budget, spent?: Spent): string
  local parts: mut {string} = {}
  local function put(used: string?, most: string)
    parts[#parts + 1] = if used ~= nil then used .. " of " .. most else most end
  end
  local tokens, cost, turns, seconds = b.tokens, b.cost, b.turns, b.seconds
  if turns ~= nil then
    put(if spent ~= nil then tostring(spent.turns) else nil end, String.counted(turns, "request"))
  end
  if tokens ~= nil then
    put(if spent ~= nil then tostring(spent.tokens) else nil end, String.counted(tokens, "token"))
  end
  if cost ~= nil then
    put(if spent ~= nil then dollars(spent.cost) else nil end, dollars(cost))
  end
  if seconds ~= nil then
    local took = if spent ~= nil then string.format("%.0f s", (Clock.monotonic_ns() - spent.started) / 1e9) else nil end
    put(took, string.format("%g s", seconds))
  end
  return table.concat(parts, ", ")
end

--- What begins and ends the two texts on a turn's budget, by which they are told from the user's words.
local BUDGET <const> = "This turn's budget: "
local BUDGET_END <const> = ". The turn ends when the first of these is spent, so plan to finish within it."
local SPENT <const> = "Budget: spent "
local SPENT_END <const> = ". The next reply may be the last: finish now with what you have."

--- What the model reads at the start of a turn with budget `b`, so it plans to finish within it.
local function budget_note(b: Agent.Budget): string
  return BUDGET .. budget_text(b) .. BUDGET_END
end

--- What the model reads with its tool results once `s`'s turn has spent most of a limit (the next request may be
--- the last), else nil.
local function nearly_spent(s: Agent.Session, spent: Spent): string?
  local b = s.budget
  if b == nil then return nil end
  local near = false
  local function over(used: number, most?: number)
    if most ~= nil and used >= 0.75 * most then near = true end
  end
  local turns = b.turns
  if turns ~= nil and spent.turns + 1 >= turns then near = true end
  over(spent.tokens, b.tokens)
  over(spent.cost, b.cost)
  over((Clock.monotonic_ns() - spent.started) / 1e9, b.seconds)
  if not near then return nil end
  return SPENT .. budget_text(b, spent) .. SPENT_END
end

--- Whether `text`, a block of a message to the model, is the agent's own word on the turn's budget, not the user's.
function Agent.is_budget_note(text: string): boolean
  return (text:sub(1, #BUDGET) == BUDGET and text:sub(-#BUDGET_END) == BUDGET_END) or
    (text:sub(1, #SPENT) == SPENT and text:sub(-#SPENT_END) == SPENT_END)
end

--- How many times a turn may send a refused request again only because the model is now known to take less. It may send
--- one refused for the credit left as many times in a row.
local SHORTER_MOST <const> = 3

--- Runs the loop from where `s` is, until the model ends its turn, or
--- its budget is spent.
--- The most replies in a row that may hold a broken tool call before the turn ends.
local BROKEN_MOST <const> = 3

--- What providers say of a request that does not fit the model's context, and not of another limit (`max_tokens`, say, or
--- the length of a name), which no summary helps.
local TOO_LONG <const>: {string} = { "context length", "context_length", "context window", "context size",
  "prompt is too long", "input is too long", "input token count", "too many tokens", "prompt length",
  "input length", "context limit", "reduce the length", "tokens + `max_new_tokens` must be" }

--- Whether `r`, a request that failed, says that it does not fit the model's context.
local function says_too_long(r: Sessions.Request): boolean
  local said = (r.reply or ""):lower()
  for _, words in ipairs(TOO_LONG) do
    if said:find(words, 1, true) ~= nil then return true end
  end
  return false
end

--- Whether `r`, a request of `s` that failed, was refused as one that does not fit: it says so, or by the count here it
--- is one that a summary may help.
local function too_long(s: Agent.Session, r: Sessions.Request): boolean
  return r.status == 400 and (says_too_long(r) or to_read(s) >= Compaction.at(s.provider.compact_at, s.context))
end

--- How a refusal names the model's context, in lower case: `maximum context length is 65536 tokens`, `210000 tokens >
--- 200000 maximum`, `exceed context limit: 188240 + 21333 > 200000`. A number cut short (`128k`) is none.
local NAMES_CONTEXT <const>: {string} = { "context %a+ is ([%d,]+)%f[%W]", "context %a+ of ([%d,]+)%f[%W]",
  "context %a+ %(([%d,]+)%f[%W]", "%d tokens > ([%d,]+)%f[%W]", "context limit: %d+ %+ %d+ > ([%d,]+)%f[%W]",
  "context length: ([%d,]+)%f[%W]", "maximum prompt length is ([%d,]+)%f[%W]",
  "tokens %+ `max_new_tokens` must be %S+ ([%d,]+)%f[%W]" }
--- The least a refusal lowers what is taken for the context to: a number under it is one of something else, and a guess
--- under it says that the server refuses for another reason.
local LEAST_CONTEXT <const> = 4000

--- How many tokens the model takes, by the words of `r`, which was refused; nil where they do not say.
local function context_named(r: Sessions.Request): integer?
  local said = (r.reply or ""):lower()
  for _, pattern in ipairs(NAMES_CONTEXT) do
    local found = said:match(pattern)
    local tokens = if found ~= nil then math.tointeger(tonumber((found:gsub(",", "")))) else nil end
    if tokens ~= nil and tokens >= LEAST_CONTEXT then return tokens end
  end
  return nil
end

--- Has `s` know that its model takes less than was known, once `r`, which read about `reads` tokens, was refused as one
--- that does not fit: what the refusal names, or, where it names nothing, `reads` and half of what `r` asked for. That is
--- a guess, made for a summary, and for a reply only where nothing was known: the count here may be too low, and then a
--- summary helps more than a context taken for smaller than it is. What a refusal names is kept while the session has
--- this model and no guess lowers it; a guess, for the turn. Whether it takes less now.
local function learn_refused(s: Agent.Session, r: Sessions.Request, reads: integer): boolean
  if not says_too_long(r) then return false end
  local named = context_named(r)
  if named == nil and s.context ~= nil and r.summary ~= true then return false end
  local context = named or math.max(reads + r.max_tokens // 2, LEAST_CONTEXT)
  if context >= (s.context or math.maxinteger) then return false end
  -- The next turn asks the API again where none is named.
  s.context, s.context_of = context, if named ~= nil then model_of(s) else nil end
  return true
end

--- The most tokens a reply may be once the provider refused to serve a longer one on the credit left, which it counts at
--- the price of a whole reply: most replies are far shorter.
local CHEAP_TOKENS <const> = 8000
--- The least a reply is asked for on the credit left: with fewer, a turn gets nowhere.
local LEAST_CHEAP <const> = 2000

--- Has `s` ask for shorter replies this turn, once `r` was refused as one the credit left does not pay for: as many
--- tokens as the refusal says it does (`You requested up to 32000 tokens, but can only afford 6174`), of
--- [`CHEAP_TOKENS`]. Whether that is fewer than `r` asked for.
local function learn_afford(s: Agent.Session, r: Sessions.Request): boolean
  if r.status ~= 402 then return false end
  local named = (r.reply or ""):match("can only afford (%d+)")
  local most = math.min(CHEAP_TOKENS, (if named ~= nil then math.tointeger(tonumber(named)) else nil end) or CHEAP_TOKENS)
  if most < LEAST_CHEAP or most >= r.max_tokens then return false end
  s.affordable = most
  return true
end

--- Asks the model to sum up `s`'s conversation, by a request of its own ([`Provider.summary`]). The summary covers the
--- messages before `cut`, and the summary before it, and is added as a message of its own, which the next request sends
--- in their place, in another process too. The request is kept, and spent from the budget (but is no turn). Where no
--- summary came: what became of it, and why where it could not be kept.
local function sum_up(s: Agent.Session, spent: Spent, cut: integer): "came" | "refused" | "cut off" | "failed" | "unkept",
    Failure?
  local asked = request_of(s)
  asked.seq = #s.messages + 1
  asked.summary = true
  local reply, _ = call(s, asked, nil, cut)
  spent.tokens = spent.tokens + (asked.input_tokens or 0) + (asked.output_tokens or 0) + (asked.cache_write_5m or 0) +
    (asked.cache_write_1h or 0)
  spent.cost = spent.cost + (asked.cost or 0)
  local _, _ = keep_request(s, asked)
  -- One not answered, or broken off, says nothing of how much it covered.
  if reply == nil and asked.status ~= 400 then return "failed", nil end
  s.summary_failures = s.summary_failures + 1
  if reply == nil then
    s.refused = too_long(s, asked)
    if s.refused then
      local _ = learn_refused(s, asked, covered(s, sizes_of(s), cut) + ASK_TOKENS)
    end
    return "refused", nil
  end
  local words: mut {string} = {}
  local summary: Json.Value? = nil
  for _, item in ipairs(Json.array_of(reply["content"]) or {}) do
    local block = Json.object_of(item)
    local text = block and block["text"]
    if block ~= nil and block["type"] == "text" and text is string then words[#words + 1] = text end
    -- One the API wrote is kept as it came: it takes no other back.
    if block ~= nil and block["type"] == "compaction" and block["content"] is string then
      summary = item
    end
  end
  local summed = table.concat(words, "\n")
  -- A refusal's words sum up nothing.
  local whole = reply["stop_reason"] ~= "max_tokens" and reply["stop_reason"] ~= "refusal"
  if summary == nil and whole and summed:match("^%s*$") == nil then
    summary = { type = "compaction", content = summed }
  end
  if summary == nil then return "cut off", nil end
  local added, why = add(s, { role = "assistant", carried = #s.messages - cut + 1,
    content = Json.array({ summary }) }, asked.served)
  if not added then return "unkept", why end
  s.summary_failures, s.refused = 0, false
  -- A count from before a summary is no more what the next request reads.
  s.read, s.read_to = nil, nil
  return "came", nil
end

--- Whether the next request of `s`, which reads `reads` tokens, would leave its reply less than `room` of the model's
--- context, or the last was refused.
local function overfull(s: Agent.Session, reads: integer, room: integer): boolean
  local context = s.context
  return s.refused or (context ~= nil and reads + room > context)
end

--- Whether `s`'s conversation is to be summed up before its next request: that would read past [`Compaction.at`], or was
--- refused as too long. The first message the summary leaves out ([`cut_of`]), or nil.
local function crowded(s: Agent.Session): integer?
  -- One message is a prompt that nothing came before.
  if #s.messages < 2 then return nil end
  local most, reads, at = Compaction.at(s.provider.compact_at, s.context, s.price_step), to_read(s), s.compacted_at
  if reads < most and not s.refused then return nil end
  -- Right after a summary, one more only where the request would not fit.
  if at == #s.messages and not overfull(s, reads, LEAST_TOKENS) then return nil end
  local found = cut_of(s, reads)
  if found == nil then return nil end
  local cut, before = found.at, found.covers
  -- Where it stops at the message after the last summary, or before, a new one covers that summary and steps it left out:
  -- of few, it would be mostly the old one again.
  local little = at ~= nil and cut <= at + 1 and tokens_between(s, unsummed_from(s), cut - 1) < most // 4
  -- Where what a summary would cover is little of it (the system prompt and the tools, or the newest step, are the
  -- most), it would save little, and be asked for at each step: only a request that would not fit is worth one then.
  -- After summaries that failed, one covers so much less, and is worth one so much sooner.
  if before >= ((most // 2) >> math.min(s.summary_failures, 16)) and not little then return cut end
  return if overfull(s, reads, reply_tokens(s, MAX_TOKENS, 0)) then cut else nil end
end

--- Has `s`, gone on with, know what its last request read, from where it is kept.
local function learn_read(s: Agent.Session)
  local db, id = s.db, s.id
  if s.read ~= nil or db == nil or id == nil then return end
  local last = Sessions.last_read(db, id)
  -- One from before the last summary read what is no more sent.
  if last ~= nil and last.seq <= #s.messages and last.seq >= (s.compacted_at or 0) then
    s.read, s.read_to = last.tokens, last.seq
  end
end

local function loop(s: Agent.Session): (true) | (nil, Failure)
  local spent: Spent = { tokens = 0, cost = 0.0, turns = 0, started = Clock.monotonic_ns() }
  local budget = s.budget
  local most_seconds = if budget ~= nil then budget.seconds else nil end
  -- A budget of centuries, which no integer of nanoseconds holds, is none.
  local deadline = if most_seconds ~= nil and most_seconds < 2 ^ 32 then spent.started + math.floor(math.max(most_seconds, 0) * 1e9) else nil end
  -- How many replies in a row held a broken call: past a few, the model is not getting it right.
  local broken_replies = 0
  -- Whether a summary is no more asked for this turn, since one failed: each would cost about what a request does.
  local summary_failed = false
  -- Whether one was cut off this turn.
  local cut_off_before = false
  -- How many times one was sent again only to ask for fewer tokens.
  local shorter = 0
  -- How many times in a row one was sent again for fewer tokens on the credit left.
  local cheaper = 0
  -- Whether the last request was sent once more, as its reply failed before any piece of it came.
  local sent_again = false
  -- Whether the last reply's tool calls ran, and their results are kept.
  local calls_ran = false
  s.affordable = nil
  learn_context(s)
  learn_read(s)
  while true do
    if stopped(s) then return stop(s) end
    local over = spent_why(s, spent)
    if over ~= nil then
      s.spent = true
      return fail(s, over)
    end
    local pausing = s.pausing
    if calls_ran and pausing ~= nil and pausing() then
      s.paused = true
      -- The resume that follows is no new try of a turn that failed.
      local marked, mark_why = mark(s, s.restarts - 1, false)
      if not marked then return nil, mark_why end
      return nil, Failure.new("the turn is paused")
    end
    -- Why the budget is spent, where the summary to come spent it.
    local summary_over: string? = nil
    local cut = if summary_failed then nil else crowded(s) end
    while cut ~= nil do
      local context = s.context
      local outcome, unkept = sum_up(s, spent, cut)
      if unkept ~= nil then return nil, unkept end
      if stopped(s) then return stop(s) end
      local next_cut = crowded(s)
      -- Where the summary spent the budget, one request still goes, unless it needs one more summary to fit.
      summary_over = spent_why(s, spent)
      if summary_over ~= nil and (outcome ~= "came" or next_cut ~= nil) then
        s.spent = true
        return fail(s, summary_over .. (if outcome == "came" then "; the conversation needs one more summary"
          else "; the summary of the conversation failed" end))
      end
      if outcome ~= "came" then
        -- A refused one cost nothing: one of fewer messages may fit, or one that asks for fewer tokens. One cut off is
        -- worth one more only where nothing else can be sent.
        local again = outcome == "refused" or
          (outcome == "cut off" and not cut_off_before and overfull(s, to_read(s), LEAST_TOKENS))
        cut_off_before = cut_off_before or outcome == "cut off"
        summary_failed = not (again and next_cut ~= nil)
        if not summary_failed and next_cut ~= nil and next_cut >= cut then
          shorter = shorter + 1
          summary_failed = s.context == context or shorter > SHORTER_MOST
        end
        if summary_failed then next_cut = nil end
      end
      cut = next_cut
    end
    local request = request_of(s)
    local words: mut {string} = {}
    local reply, why = call(s, request, nil, nil, words)
    if reply == nil then
      s.refused = too_long(s, request)
      if s.refused and summary_over == nil and not stopped(s) then
        local reads = to_read(s)
        local less = learn_refused(s, request, reads) and reply_tokens(s, MAX_TOKENS, reads) < request.max_tokens
        -- One refused, which cost nothing, may fit with more of the conversation summed up, or where there is nothing to
        -- sum up, with a shorter reply.
        local again = not summary_failed and crowded(s) ~= nil
        if not again and less and shorter < SHORTER_MOST then
          again, shorter = true, shorter + 1
        end
        if again then
          local _, _ = keep_request(s, request)
          continue
        end
      end
      -- One refused for the credit left cost nothing either, and a shorter reply may be paid for.
      if summary_over == nil and cheaper < SHORTER_MOST and not stopped(s) and learn_afford(s, request) then
        cheaper = cheaper + 1
        local _, _ = keep_request(s, request)
        continue
      end
    end
    spend(spent, request)
    if reply == nil then
      -- What the user read of a reply before they stopped it stays, as the model's words.
      local read = if stopped(s) then String.trim(table.concat(words)) else "" end
      if read ~= "" then
        local added, add_why = add(s, { role = "assistant", content = Json.array({ { type = "text", text = read } }) }, request.served)
        if not added then return nil, add_why end
        request.seq = #s.messages
        tell(s, { kind = "text", text = read, calls = true })
      end
      local _, _ = keep_request(s, request)
      if stopped(s) then return stop(s) end
      if summary_over ~= nil then
        -- The one request past the budget: none more goes this turn.
        s.spent = true
        return fail(s, summary_over .. "; its last request failed: " .. tostring(why))
      end
      -- A reply that began (its status is 200) and failed before any piece of it was told (a word or a call; the
      -- Messages API's thinking too) showed and ran nothing: the same request often does the next time.
      if request.status == 200 and request.first_ms == nil and not sent_again and spent_why(s, spent) == nil then
        sent_again = true
        continue
      end
      return nil, why
    end
    s.refused, sent_again, cheaper = false, false, 0
    local content, _ = Json.to_array(reply["content"])
    local said = Json.array(content or {})
    -- An empty reply is no turn: the API takes no empty assistant message back.
    if #said > 0 then
      local answer: mut {string: Json.Value} = { role = "assistant", content = said }
      -- A provider's own record of the model's reasoning (OpenRouter's, OpenAI's, Google's), kept to send back with the message.
      local thought = reply["reasoning_details"]
      if thought ~= nil then
        -- With the model that wrote it: another model is not sent it.
        answer["reasoning_details"], answer["reasoning_model"] = thought, s.model
      end
      local added, add_why = add(s, answer, request.served)
      if not added then
        local _, _ = keep_request(s, request)
        return nil, add_why
      end
      request.seq = #s.messages
    end
    local input_tokens = request.input_tokens
    -- A reply that says nothing of its usage counts as nothing, not as an empty conversation.
    if input_tokens ~= nil and input_tokens + (request.cache_read or 0) + (request.cache_write_5m or 0) +
        (request.cache_write_1h or 0) > 0 then
      s.read = input_tokens + (request.cache_read or 0) + (request.cache_write_5m or 0) +
        (request.cache_write_1h or 0) + (request.output_tokens or 0)
      s.read_to = #s.messages
    end
    -- What a request used is worth keeping, but not worth the turn: the turn goes on without it.
    local _, _ = keep_request(s, request)
    local results: mut {Json.Value} = {}
    local beside: mut {Json.Value} = {}
    local sent: mut {string} = {}
    local halted = false
    -- Why a result could not be kept, which ends the turn.
    local failed: Failure? = nil
    -- Why the budget halted the turn, where it did rather than the user.
    local spent_reason: string? = nil
    local calls = false
    -- What a snippet gave by Host.reply: the turn ends with it as the model's reply.
    local reply_given: string? = nil
    -- The calls whose input came broken (cut off by max_tokens, say), by id: each is told to the model, not run.
    local bad_calls = Json.object_of(reply["bad_calls"]) or {}
    local cut_off = reply["stop_reason"] == "max_tokens"
    broken_replies = if next(bad_calls) ~= nil then broken_replies + 1 else 0 end
    for _, item in ipairs(content or {}) do
      local block, _ = Json.to_object(item)
      if block ~= nil and block["type"] == "tool_use" then calls = true end
    end
    for _, item in ipairs(content or {}) do
      local block, _ = Json.to_object(item)
      local kind = block and block["type"]
      local said_text = block and block["text"]
      local name = block and block["name"]
      if kind == "text" and said_text is string then
        tell(s, { kind = "text", text = said_text, calls = calls })
      elseif block ~= nil and kind == "tool_use" then
        local id = block["id"]
        local call_id = if id is string then id else "" end
        if not halted and failed == nil then
          if stopped(s) then
            halted = true
          else
            spent_reason = spent_why(s, spent)
            halted = spent_reason ~= nil
          end
        end
        if #sent == 0 and not halted and failed == nil then
          for _, t in ipairs(steering(s)) do
            sent[#sent + 1] = t
          end
        end
        if halted or failed ~= nil or #sent > 0 or reply_given ~= nil then
          -- Given results all the same: the API takes no tool call left without its result.
          local why_not = if halted and spent_reason ~= nil then "Stopped: " .. spent_reason .. "."
            elseif halted then "Stopped: the user stopped the turn." elseif failed ~= nil then
            "Not run: the agent could not keep what came before." elseif #sent > 0 then
            "Skipped: the user sent a message instead." else "Skipped: a snippet before it gave the answer." end
          results[#results + 1] = { type = "tool_result", tool_use_id = call_id, content = why_not, is_error = true }
        elseif bad_calls[call_id] is string then
          -- Never run, nor shown to hooks: its input is not what the model meant.
          local called = if name is string then name else "?" end
          local result: Tools.Result = { text = "Not run: the call of " .. called .. " came broken: " ..
              tostring(bad_calls[call_id]) .. "\n" ..
              (if cut_off then "The reply ran past max_tokens, which cut the call off: send it again, smaller " ..
                  "(split the work into several calls)." else "Send it again, with its input as one JSON object." end),
            is_error = true }
          tell(s, { kind = "result", name = called, result = result })
          results[#results + 1] = { type = "tool_result", tool_use_id = call_id, content = result.text, is_error = true }
        else
          local called = if name is string then name else "?" end
          local input, _ = Json.to_object(block["input"])
          local given = input or {}
          tell(s, { kind = "tool", name = called, input = given })
          -- A tool that runs past the turn's time is stopped as the user stops one.
          local asking = function(): boolean return stopped(s) or spent_why(s, spent) ~= nil end
          -- A tool for code alone is not the model's to call: it is not offered, so it is not found.
          local listed = Tools.find(s.tools, called)
          local tool = if listed ~= nil and Tools.for_model(listed) then listed else nil end
          local paths = tool and tool.paths
          local touched: {Tools.Touch} = {}
          local reason: string? = nil
          if paths ~= nil and (s.before ~= nil or s.after ~= nil) then
            local ran, found = pcall(paths, given, s.cwd)
            if ran then touched = found else reason = "the tool's paths failed: " .. told(found) end
          end
          local asked_call: Agent.Call = { name = called, input = given, caller = "model", cwd = s.cwd, id = s.id,
            paths = touched, stopped = asking }
          local result: Tools.Result
          local held, unjoined = held_policy(s)
          if reason == nil and held == nil then reason = tostring(unjoined) end
          local policy: Sandbox.Policy? = if held ~= nil and held ~= false then held else nil end
          if reason == nil and tool ~= nil then reason = blocked(s, asked_call) end
          if reason ~= nil then
            result = { text = "Blocked: " .. reason, is_error = true }
            tell(s, { kind = "blocked", name = called, caller = "model", input = given, reason = reason })
          else
            local context: Tools.Context = { cwd = s.cwd, db = s.db, session = s.id,
              policy = policy, worker = s.worker,
              mcp = s.mcp, github = s.github, request = s.request, stopped = asking, deadline_ns = deadline, tools = s.tools,
              commands = s.commands, modules = s.modules,
              unseen = function(images: {Attachment.Item}): string?
                if s.no_images == true then return "the model " .. s.model .. " takes no images" end
                local room, no_room = Attachment.fits_session(Agent.since_clear(s.messages), images)
                return if room then nil else tostring(no_room) end
              end,
              guard = if s.before == nil then nil else function(host: string, args: Tools.Object): string?
                local touches, touches_why = code_paths(s, host, args)
                local by_code: Agent.Call = { name = host, input = args, caller = "code", cwd = s.cwd, id = s.id,
                  paths = touches or {}, stopped = asking }
                local why_not = if touches == nil then tostring(touches_why) else blocked(s, by_code) end
                if why_not ~= nil then
                  tell(s, { kind = "blocked", name = host, caller = "code", input = args, reason = why_not })
                end
                return why_not
              end end,
              amend = if s.after == nil then nil else function(host: string, args: Tools.Object,
                                                               answered: Tools.Result): Tools.Result
                local touches, _ = code_paths(s, host, args)
                local by_code: Agent.Call = { name = host, input = args, caller = "code", cwd = s.cwd, id = s.id,
                  paths = touches or {}, stopped = asking }
                return afterward(s, by_code, answered)
              end end }
            result = if tool ~= nil then Tools.dispatch(s.tools, called, given, context) else
              { text = Tools.unknown(s.tools, called), is_error = true } end
            if tool ~= nil then result = afterward(s, asked_call, result) end
          end
          if result.answer ~= nil then reply_given = result.answer end
          local shown, record_why = record(s, call_id, called, given, result)
          if shown == nil then failed = record_why end
          tell(s, { kind = "result", name = called, result = result })
          -- The API takes text alone in a result that failed: its images stand after the results.
          results[#results + 1] = { type = "tool_result", tool_use_id = call_id, is_error = result.is_error,
            content = with_images(shown or result.text, if result.is_error then nil else result.images end) }
          if result.is_error then
            for _, image in ipairs(result.images or {}) do
              beside[#beside + 1] = Attachment.block(image)
            end
          end
        end
      end
    end
    for _, image in ipairs(beside) do
      results[#results + 1] = image
    end
    if #results > 0 and not halted and failed == nil then
      for _, t in ipairs(steering(s)) do
        sent[#sent + 1] = t
      end
    end
    for _, t in ipairs(sent) do
      results[#results + 1] = { type = "text", text = t }
    end
    -- None where the budget is spent already: the turn ends next, and a later prompt would read it stale.
    local near = if #results > 0 and not halted and spent_why(s, spent) == nil then nearly_spent(s, spent) else nil end
    if near ~= nil then results[#results + 1] = { type = "text", text = near } end
    -- Each tool call gets its result before any stop, so the session stays one the API takes.
    if #results > 0 then
      local answers: Json.Value = { role = "user", content = Json.array(results) }
      local added, add_why = add(s, answers)
      if not added then
        -- Held here all the same, so this conversation stays one the API takes.
        s.messages[#s.messages + 1] = answers
        return nil, add_why
      end
    end
    if failed ~= nil then return nil, failed end
    if broken_replies >= BROKEN_MOST then
      return fail(s, "the model sent a broken tool call in " .. String.counted(broken_replies, "reply", "replies") .. " in a row" ..
          (if cut_off then ", each cut off by max_tokens" else "" end))
    end
    if halted and spent_reason ~= nil then
      s.spent = true
      return fail(s, spent_reason)
    end
    if halted then return stop(s) end
    -- A snippet gave the answer (Host.reply): it is the reply, kept as the model's, and no request asks for one. Not
    -- where the user wrote meanwhile: the model reads that next.
    if reply_given ~= nil and #sent == 0 then
      local added, add_why = add(s, { role = "assistant", content = Json.array({ { type = "text", text = reply_given } }) })
      if not added then return nil, add_why end
      tell(s, { kind = "text", text = reply_given, calls = false })
      return finish(s)
    end
    local stop_reason = reply["stop_reason"]
    if stop_reason == "refusal" then return fail(s, "the model refused") end
    -- A call that max_tokens cut off is told to the model, which sends it again: the turn goes on.
    if stop_reason == "max_tokens" and next(bad_calls) == nil then
      return fail(s, "the reply ran past max_tokens" ..
          (if s.affordable == request.max_tokens then ", which a refusal for the credit left lowered to " ..
              tostring(s.affordable) else "" end))
    end
    calls_ran = #results > 0
    if not calls_ran then
      if stopped(s) then return stop(s) end
      -- What the user sent while the model wrote is the next of the turn.
      local more = steering(s)
      if #more == 0 then return finish(s) end
      local added, add_why = add(s, { role = "user", content = table.concat(more, "\n\n") })
      if not added then return nil, add_why end
    end
  end
end

--- Adds `text` to `s` as the user's, and runs the loop until the model ends its turn.
local function prompt(s: Agent.Session, text: string, attachments?: {Attachment.Item}): (true) | (nil, Failure)
  if text:match("^%s*$") then return nil, Failure.new("the prompt is blank") end
  local items = attachments or {}
  for _, item in ipairs(items) do
    if item.kind == "audio" and not s.provider.takes_audio then
      return nil, Failure.new("the " .. s.provider.name .. " provider does not support audio; use --provider gemini, or " ..
          "openrouter with a model that hears (https://openrouter.ai/models?input_modalities=audio), or send the prompt without audio")
    end
  end
  local fits, fit_why = Attachment.check(items)
  if not fits then return nil, fit_why end
  local room, room_why = Attachment.fits_session(Agent.since_clear(s.messages), items)
  if not room then return nil, room_why end
  s.stopped, s.spent, s.paused = false, false, false
  local marked, mark_why = mark(s, 0, false)
  if not marked then return nil, mark_why end
  local budget = s.budget
  -- The budget goes in the turn's message, not the system prompt, so the cache holds whatever the budget.
  -- The words come first, then the attachments, then the budget: a session's list shows the first block.
  local content: Json.Value = text
  if budget ~= nil or #items > 0 then
    local blocks: mut {Json.Value} = { { type = "text", text = text } }
    for _, item in ipairs(items) do
      blocks[#blocks + 1] = Attachment.block(item)
    end
    if budget ~= nil then blocks[#blocks + 1] = { type = "text", text = budget_note(budget) } end
    content = Json.array(blocks)
  end
  local kept, keep_why = add(s, { role = "user", content = content })
  if not kept then return nil, keep_why end
  return loop(s)
end

--- Whether `s`'s last turn is unfinished.
local function unfinished(s: Agent.Session): boolean
  local last, _ = Json.to_object(s.messages[last_said(s)])
  return last ~= nil and last["role"] == "user" and not s.ended
end

--- Takes `s`'s unfinished turn up again, at most `RESTARTS` times a turn.
local function resume(s: Agent.Session): (true) | (nil, Failure)
  if not unfinished(s) then return nil, Failure.new("no unfinished turn") end
  if s.restarts >= RESTARTS then
    return nil, Failure.new("the turn was started again " .. String.counted(s.restarts, "time") .. "; give a prompt to go on")
  end
  s.stopped, s.spent, s.paused = false, false, false
  local marked, mark_why = mark(s, s.restarts + 1, false)
  if not marked then return nil, mark_why end
  return loop(s)
end

--- Has the next request of `s` send nothing of what was said so far, which stays kept.
local function clear(s: Agent.Session): (true) | (nil, Failure)
  if #s.messages == 0 or cleared(s.messages[#s.messages]) then return true end
  local added, why = add(s, { role = "assistant", content = Json.array({ { type = "clear" } }) })
  if not added then return nil, why end
  -- What the last requests told of the conversation, which none sends again.
  s.read, s.read_to, s.sent_ns, s.last_reply = nil, nil, nil, ""
  s.summary_failures, s.refused, s.holds_audio = 0, false, false
  local db, id = s.db, s.id
  if db ~= nil and id ~= nil then
    local forgot, forget_why = Sessions.forget_allowed(db, id)
    if not forgot then return nil, forget_why end
  end
  return mark(s, 0, true)
end

--- Ends what the tools of `s` started.
local function close(s: Agent.Session)
  local worker = s.worker
  if worker ~= nil then Worker.close(worker) end
  local mcp = s.mcp
  if mcp ~= nil then AgentMcp.close(mcp) end
end

--- The agent [`Agent.new`] makes: [`Agent.Session`]'s fields, and its
--- methods, each the function above of its name.
local class AgentSession is Agent.Session
  function prompt(self, text: string, attachments?: {Attachment.Item}): (true) | (nil, Failure)
    return prompt(self, text, attachments)
  end

  function resume(self): (true) | (nil, Failure)
    return resume(self)
  end

  function unfinished(self): boolean
    return unfinished(self)
  end

  function settle(self): (true) | (nil, Failure)
    return settle(self)
  end

  function clear(self): (true) | (nil, Failure)
    return clear(self)
  end

  function warm(self): (true) | (nil, Failure)
    return warm(self)
  end

  function close(self)
    close(self)
  end
end

--- The servers of `set` in its order; none where there is no set.
local function servers_of(set?: AgentMcp.Set): {AgentMcp.Server}
  local out: mut {AgentMcp.Server} = {}
  if set == nil then return out end
  for _, name in ipairs(set.names) do
    out[#out + 1] = assert(set.servers[name])
  end
  return out
end

--- A new agent, from `options`: a session kept where `options.db` is, or
--- nowhere. A kept session's tool calls left without results are not settled
--- here: call `settle` before its next prompt.
---
---     local agent = Agent.new({ sign = sign, cwd = "/src", effort = "low", system = "Be brief." })
---     print(agent.model, agent.effort) -- claude-opus-5-6  low
function Agent.new(options: Agent.Options): Agent.Session
  local held: mut {Json.Value} = {}
  for _, m in ipairs(options.messages or {}) do
    held[#held + 1] = m
  end
  local compacted_at: integer? = nil
  local sounds = false
  -- Whether the last reply that is kept is of what was said since the last clear.
  local replied = true
  for i, m in ipairs(held) do
    local message = Json.object_of(m)
    if message ~= nil and begins_anew(message) then compacted_at = i end
    if cleared(m) then
      replied = false
    elseif message ~= nil and message["role"] == "assistant" then
      replied = true
    end
    -- No request sends a sound from before a clear.
    sounds = not cleared(m) and (sounds or Attachment.holds_audio({ m }))
  end
  local tools: mut {Tools.Tool} = {}
  for _, t in ipairs(options.tools or Tools.all()) do
    tools[#tools + 1] = t
  end
  local model = options.model or Agent.MODELS.opus
  local github = options.github
  if github ~= nil and github.origin == nil then github = AgentGithub.fixed(github, options.cwd) end
  local agent: AgentSession = {
    model = model, effort = options.effort or Agent.effort(model), sign = options.sign, base_url = options.base_url,
    provider = options.provider or Anthropic.provider,
    tools = tools,
    system = options.system or Prompt.build(options.cwd, Prompt.contexts(options.cwd),
      { tools = tools, commands = options.commands == true, loads = options.modules }),
    where = options.where or Prompt.where(options.cwd, servers_of(options.mcp)), cwd = options.cwd,
    send = options.send, sandbox = options.sandbox, commands = options.commands == true, modules = options.modules,
    worker = options.worker, mcp = options.mcp, github = github,
    build = options.build, messages = held, db = options.db, id = options.id,
    restarts = options.restarts or 0, ended = options.ended == true, stopped = false, spent = false,
    on = nil, before = nil, after = nil, on_failed = nil, steering = nil, stopping = nil, request = nil, pausing = nil, paused = false, last_reply = if replied then nil else "" end,
    sent_ns = nil, read = nil, read_to = nil, context = nil, price_step = nil, no_images = nil, context_of = nil,
    compacted_at = compacted_at, holds_audio = sounds, summary_failures = 0, refused = false, affordable = nil, drops_thinking = false,
    budget = options.budget,
  }
  return agent
end

return Agent
