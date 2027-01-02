--- The agent loop of `cosmic agent`, modeled on pi's agent loop. It sends the conversation to the Messages API, shows
--- what the model says, runs each tool call, and sends back the results until the model ends its turn. The
--- conversation belongs to a session, so a chat continues from one prompt to the next.
---
--- The agent saves each message and each tool output before showing it. A run that ends mid-turn loses nothing it
--- showed, and [`Agent.Session.resume`] resumes the turn where it stopped.
---
---     local sign = assert(Auth.from(Env.get, "https://api.anthropic.com"))
---     local agent = Agent.new({ sign = sign, cwd = cwd, model = Models.id("sonnet") })
---     local function say(line: string) print(line) end
---     agent.on = Show.text(say, say)
---     local ok, why = agent:prompt("what is in this directory?")
---     agent:close()
---
--- An agent is a value with fields. [`Agent.new`] sets defaults that you can read and change between prompts (the
--- model, effort, tools, system prompt, and sandbox). `on`, `steering`, and `stopping` let a caller observe and steer
--- the agent ([`Agent.Event`], [`cosmic.agent.show`]).
---
--- `before` and `after` enforce policy on every tool call the model makes and every call a run snippet makes to the
--- agent (history, git, github, mcp, use). `before` can block a call with a reason shown to the model (or raised in
--- the snippet). `after` can change a result before it is saved or read ([`Agent.Before`], [`Agent.After`],
--- [`cosmic.agent.check`]). These hooks govern what a call intends to do. The sandbox governs what running code can
--- do, including snippet actions that do not call the agent (its Host helpers and fetch through the relay).
---
---     agent.before = Check.all({ Check.only({ "run", "history" }), Check.budget({ run = 20 }) })
---
--- How the agent works, matching pi:
---
--- 1. The prompt joins the conversation as a user message.
--- 2. The conversation, system prompt, and tools go to the Messages API, cached as one prefix. The agent streams the
---    reply and reassembles it.
--- 3. The agent saves the reply, prints the model's text, and runs each tool call.
--- 4. The tool results go back as the next user message, and the loop returns to step 2.
--- 5. When the model ends its turn, the prompt is done.
---
--- If a reply fails before any text or tool call arrives, the agent retries once (for the Messages API, only if no
--- thinking arrived either). A reply that fails later, or fails twice in a row, ends the turn.
---
--- The agent saves the model's replies as received, including thinking, so the next request continues from them.
--- There is no limit on turns and no approval step for tool calls.
---
--- A conversation has no length limit either. Before a request that would read past 150k tokens (90k for Haiku 5.5,
--- whose price rises at 100k, or less for a model known to take less), a separate request asks the model to summarize
--- everything before the newest step. From then on, only that summary, that step, and later messages are sent
--- ([`cosmic.agent.compaction`]).
---
--- Each request sends beta headers asking the API to:
---
--- - fall back to another model when one refuses (server-side-fallback-2026-07-01)
--- - report why the cache missed compared to the previous reply (cache-diagnosis-2026-04-07: requests.cache_miss)
--- - accept an on-demand summary (compact-2026-09-04)
---
--- A credential may add its own beta headers (oauth). If a session continues under different instructions or tools,
--- the API may refuse a request because thinking is bound to what came before it. The agent retries that request, and
--- that request and later ones ask the API to drop incompatible thinking (thinking-binding-controls-2026-08-01).
---
--- The agent saves each message and each tool's full output in sessions.db before showing it
--- (`cosmic docs cosmic.agent.sessions`). A run that ends mid-turn loses nothing it showed, and `cosmic agent resume`
--- (or ask or chat with --continue) resumes the turn where it stopped. Finished tool calls use their saved output,
--- unfinished tool calls get an interrupted result instead of running again, and the in-flight request is sent again.
--- A turn resumes at most 5 times; after that, a new prompt continues the session.
---
--- Ctrl-C stops the turn. A streaming reply ends immediately with its text so far saved. The running tool is stopped,
--- remaining tools get a stopped result, and the turn is saved as stopped so it will not resume. SIGTERM exits the
--- agent once the turn is saved. A turn that the model ended, refused, or ran out of tokens does not resume either.
---
--- In terminal chat, typing a line while the model works steers it: the line goes to the model after the running tool
--- call finishes, and later calls are skipped. /later <prompt> waits for the turn to end and runs as its own prompt.

local AgentGithub = require("cosmic.agent.github")
local AgentMcp = require("cosmic.agent.mcp")
local Anthropic = require("cosmic.agent.anthropic")
local Auth = require("cosmic.agent.auth")
local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Compaction = require("cosmic.agent.compaction")
local Http = require("cosmic.http")
local Attachment = require("cosmic.agent.attachment")
local Worker = require("cosmic.agent.worker")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Map = require("cosmic.map")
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
local Models = require("cosmic.agent.models")
local OpenAI = require("cosmic.agent.openai")
local Provider = require("cosmic.agent.provider")
local Tools = require("cosmic.agent.tools")

local record Agent
  --- What a request got.
  type Reply = Provider.Reply
  --- Sends one request, as [`Http.open`] does.
  type Send = Provider.Send

  --- The spending limits for one turn ([`Agent.Session.prompt`] or `resume`). Leave a field nil for no limit.
  ---
  --- The first limit reached ends the turn permanently. Tool calls from its last reply get a stopped result
  --- explaining why ([`Agent.BUDGET_SPENT`]). Tokens, cost, and turns are counted when each request finishes, so the
  --- request that hits a limit is the last. If that request was a compaction summary, one more request runs so its
  --- reply keeps the summary. Time is measured from the start of the turn, and a tool that runs past the limit is
  --- stopped as if the user stopped it.
  ---
  --- A resumed turn ([`Agent.Session.resume`]) resets all counters. The model sees the limits beside the turn's
  --- prompt. Once a limit is mostly spent (a quarter left, or one request), a note with the tool results tells the
  --- model to finish.
  record Budget
    --- New tokens per request in the turn: input, cache writes, and output. Cache reads are excluded because each
    --- recounts the whole prefix; `cost` accounts for them at their price.
    tokens?: integer
    --- USD, at [`Agent.cost`]'s prices; a model with no price counts nothing.
    cost?: number
    --- Requests: the model's turns.
    turns?: integer
    --- Seconds of wall clock.
    seconds?: number
  end

  --- Options for [`Agent.new`]. Every field except `sign` and `cwd` has a default, and each becomes a field on the
  --- agent.
  record Options
    --- What signs each request (cosmic.agent.auth).
    sign: Auth.Sign
    --- Where the tools run from.
    cwd: string
    --- The model, as the API names it; the latest Opus ([`cosmic.agent.models`]) by default.
    model?: string
    --- Thinking effort: low, medium, high, xhigh, or max. Defaults to the model's effort ([`Agent.effort`]).
    effort?: string
    --- API base URL. Defaults to the provider's URL.
    base_url?: string
    --- The API provider ([`cosmic.agent.provider`]). Defaults to the Messages API ([`cosmic.agent.anthropic`]).
    --- `model` must use the provider's naming, and `sign` must sign for it.
    provider?: Provider
    --- The tools the model is offered (cosmic.agent.tools); [`Tools.all`]'s, run alone, by default.
    tools?: {Tools.Tool}
    --- The system prompt; [`Prompt.build`]'s for `cwd` and `tools` by default.
    system?: string
    --- Text placed after the system prompt, past its cache mark. Defaults to [`Prompt.where`] for `cwd` and the `mcp`
    --- servers; pass "" for nothing. The working directory and servers live here instead of `system` so `system`
    --- stays identical across directories and server sets and can reuse the cache written by other sessions.
    where?: string
    --- What opens a request; Http.open by default.
    send?: Send
    --- Sandbox policy layers applied to tools (cosmic.agent.policy). Layers stack so tools can do only what every
    --- layer allows ([`Sandbox.intersect`]). Pass nil or {} for no sandbox.
    sandbox?: {Sandbox.Policy}
    --- Whether a snippet may run programs (Host.bash; [`Worker.Options`] `commands`). Defaults to false, which blocks
    --- programs under a sandbox. Without a sandbox, a snippet can still run programs.
    commands?: boolean
    --- Modules a snippet may load ([`Worker.Options`] `modules`). Defaults to nil for the standard library and the
    --- working directory's tree ([`Worker.MODULES`]); pass {} for none.
    modules?: {string}
    --- The worker the run tool sends its snippets to (cosmic.agent.worker); nil for none.
    worker?: Worker.Set
    --- The MCP servers a snippet may call (cosmic.agent.mcp); nil for none.
    mcp?: AgentMcp.Set
    --- GitHub forge used by [`Host.git_push`] and [`Host.github_pr`] to push to origin and open pull requests
    --- (cosmic.agent.github). Locked to the origin of `cwd` when the session is created ([`AgentGithub.fixed`]). Nil
    --- for no GitHub credential.
    github?: AgentGithub.Forge
    --- The build of cosmic, kept with each request.
    build?: string
    --- The conversation so far, each message as the API takes it; none by default.
    messages?: {Json.Value}
    --- The database the session is kept in (cosmic.agent.sessions); nil for one kept nowhere.
    db?: Sqlite.Handle
    --- The session's id in `db`.
    id?: string
    --- How often its last turn was started again, as kept; 0 by default.
    restarts?: integer
    --- Whether its last turn ended for good, as kept; false by default, so a conversation that ends with the user's word is unfinished.
    ended?: boolean
    --- The most each turn may spend; nil for no limit.
    budget?: Budget
    --- Asked before each call ([`Agent.Before`]); nil lets each run.
    before?: Before
    --- Asked after each call that ran ([`Agent.After`]); nil keeps each result.
    after?: After
    --- Asked before each call while `auto` returns true ([`Agent.Judge`]); nil judges none.
    judge?: Judge
    --- Returns whether auto mode is on, for `judge`. This is asked at each call, so that it can change in a turn. Nil for off. While
    --- it is on and `judge` is nil, each call is blocked.
    auto?: function(): boolean
    --- Asks to open a path to the tools ([`Tools.Context`] `request`); nil if nobody can.
    request?: function(path: string, letters: string): string?
    --- Called after each reply's tool results are stored ([`Agent.Session`] `pausing`); nil pauses no turn.
    pausing?: function(): boolean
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
    --- Whether [`Agent.DeltaEvent`]s gave it already.
    streamed?: boolean
  end

  --- The model called the tool `name` with `input`.
  record ToolEvent
    --- "tool".
    kind: ToolKind
    --- The id of the call, which its result has too.
    id: string
    --- The tool's name.
    name: string
    --- What the model gave it.
    input: Tools.Object
  end

  --- The tool `name` gave `result`.
  record ResultEvent
    --- "result".
    kind: ResultKind
    --- The id of the call.
    id: string
    --- The tool's name.
    name: string
    --- What it gave.
    result: Tools.Result
  end

  --- A streamed piece of the model's `text`. Deltas arrive before the message is kept, before the request ends, and
  --- before the [`Agent.TextEvent`] that holds the full text. If the stream fails, the turn ends after those pieces
  --- with a "request" event that reports the failure. A UI drops the partial text in that case. A later prompt or
  --- resume sends the request again. If the user stops the turn, the text so far becomes the message and arrives
  --- before the "request" event.
  record DeltaEvent
    --- "delta".
    kind: DeltaKind
    --- The piece of the model's words.
    text: string
    --- The index of the content block that `text` belongs to. The index changes when the model starts a new text
    --- block.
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

  --- Who made a [`Agent.Call`]: the model, or a snippet's code through its host. Host calls include history, git,
  --- github, mcp, and tools called with [`Host.use`], each passed as its own call.
  enum Caller "model" "code" end

  --- The kind of a [`Agent.BlockedEvent`].
  enum BlockedKind "blocked" end

  --- The agent's `before` hook blocked a call `name` for `reason`. For a model tool call, the model receives `reason`
  --- as the tool result. For a snippet call to the agent, `reason` is raised in the snippet.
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
    --- The tool's name (including for a snippet's [`Host.use`]), or the snippet call's name: history, git.push,
    --- github.pr, mcp.servers, mcp.tools or mcp.call.
    name: string
    --- What it was given, as the tool gets it: read it, and change none of it.
    input: Tools.Object
    --- Who made it.
    caller: Caller
    --- The agent's working directory.
    cwd: string
    --- The session's id where it is kept; nil where it is not.
    id?: string
    --- The paths the call touches, as reported by [`Tools.Tool`]'s `paths`. Empty for a tool that declares none. Such
    --- a tool may touch any path (for example, run).
    paths: {Tools.Touch}
    --- Whether the user stopped the turn.
    stopped: function(): boolean
  end

  --- Runs before each tool call from the model and each call a snippet makes to the agent. Returning nil lets the
  --- call run. Returning a string blocks the call, and the model receives that string as the reason. If the hook or a
  --- tool's `paths` raises, the call is blocked with the error as the reason so a bug fails closed. A call to a tool
  --- the agent does not offer skips the hook and returns a not-found result. cosmic.agent.check builds common hooks.
  ---
  --- A snippet call sets `caller` to "code", its name to the call's name, its input to the unchecked arguments from
  --- the snippet, and has no paths ([`Tools.Context`] `guard` lists them). A [`Host.use`] call has the tool's name,
  --- input and paths, just like a model call. A blocked snippet call raises "host: <name>: Blocked: <reason>" in the
  --- snippet. The model sees that error only if the snippet passes it on. Snippet calls may arrive concurrently from
  --- a snippet's tasks while its time runs.
  type Before = function(call: Call): string?

  --- Decides in the user's place whether the agent may do what it is about to do, as a [`Before`] of auto mode: it gets the
  --- same calls after that one let them run, and its answer has the same meaning. `session` has the conversation, which shows
  --- what the user asked for. cosmic.agent.judge asks a model.
  type Judge = function(call: Call, session: Session): string?

  --- Runs after each call that executed, before its result is stored and returned to the model or snippet (snippet
  --- results are not stored). Returning nil keeps the original result. Returning a result replaces it, for example to
  --- redact a secret or shorten it.
  ---
  --- The stored text is `raw` if set, otherwise `text`. Redact both, or return a result with no `raw`. For a snippet
  --- call, the hook receives the result as JSON text (with JSON escaping) or the failure as an error result. Returned
  --- text is parsed as JSON when valid. If the hook raises, the result becomes an error reporting that failure.
  type After = function(call: Call, result: Tools.Result): Tools.Result?

  --- An event passed to the agent's `on` callback as the agent runs. Each event arrives after what it describes is
  --- stored, except "delta", which arrives as the model's text streams in. Use `kind` to tell them apart.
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
    --- The prices for a whole request with a long prompt (over 100,000 tokens for Haiku, 272,000 for OpenAI),
    --- including tokens read from and written to the cache. Nil if a long prompt costs the same per token.
    long?: Agent.Price
  end

  --- An agent session: one conversation, its API configuration, and its callbacks. The values [`Agent.new`] sets for
  --- `model`, `effort`, `sign`, `base_url`, `tools`, `system`, `send`, `sandbox`, `commands`, `worker`, `mcp` and
  --- `build` are defaults that you can change between prompts. `on`, `steering` and `stopping` are for the caller to
  --- set. The remaining fields hold the agent's state. Read them, but do not modify them.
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
    --- The tools offered to the model, read on each request. A call to a tool not in this list returns a not-found
    --- result. Changing `tools` does not rebuild the system prompt. Set `system` to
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
    --- The sandbox layers that constrain tools (cosmic.agent.policy), combined with [`Sandbox.intersect`] on each
    --- call. Nil or {} for no sandbox. A call is blocked if the layers do not intersect.
    mut sandbox?: {Sandbox.Policy}
    --- Whether a snippet may run programs (Host.bash). A worker started without program access is restarted with it.
    --- The system prompt states whether programs can run, so after changing `commands`, rebuild `system` with
    --- [`Prompt.build`] using the same `commands`.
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
    --- Asked before each call while `auto` returns true ([`Agent.Judge`]); nil judges none.
    mut judge?: Judge
    --- Returns whether auto mode is on; nil for off.
    mut auto?: function(): boolean
    --- The first error `on` raised; nil where it raised none. Set it to
    --- nil to hear of the next.
    mut on_failed?: string
    --- Returns messages the user sent while the model worked. They are given to the model after the current tool call
    --- finishes, and the calls after it are skipped.
    mut steering?: function(): {string}
    --- Returns true when the user stops the turn. Polled between steps and ten times a second while a request or tool
    --- waits, until it returns true. The caller sets it. The agent sets `stopped` after.
    mut stopping?: function(): boolean
    --- Returns whether `stopping` is true only because this program ends. The turn is then left unfinished, for a later run to
    --- resume, and the words of a reply that was not whole are not kept. The caller sets it.
    mut closing?: function(): boolean
    --- The conversation, each message as the API takes it.
    messages: mut {Json.Value}
    --- The database it is kept in (cosmic.agent.sessions);
    --- nil for a session kept nowhere.
    mut db?: Sqlite.Handle
    --- Its id in `db`.
    mut id?: string
    --- How often its last turn was started again (`resume`).
    mut restarts: integer
    --- Whether its last turn ended for good: not to be resumed.
    mut ended: boolean
    --- Asks to open a path to the tools ([`Tools.Context`] `request`). The caller sets it.
    mut request?: function(path: string, letters: string): string?
    --- Called after each reply's tool results are stored. Returning true leaves the turn unfinished for a later run
    --- to resume. The caller sets it. The agent sets `paused` after.
    mut pausing?: function(): boolean
    --- Whether the last turn in this run was paused. The agent sets it.
    mut paused: boolean
    --- Whether the user stopped the last turn in this run (`stopping` returned true). The agent sets it.
    mut stopped: boolean
    --- Whether the last turn in this run ended because its budget was spent ([`Agent.BUDGET_SPENT`]). The agent sets
    --- it.
    mut spent: boolean
    --- The id of the last reply, sent in the next request for cache diagnosis. Nil until a reply arrives or is loaded
    --- from storage. Set to "" when the API refused the previous id, so none is sent.
    mut last_reply?: string
    --- When the last complete non-summary request was sent ([`Clock.now_ns`]), including requests from `warm`. The
    --- cache keeps what it read or wrote for 5 minutes from this time. Nil when no request has been sent, or when the
    --- last request failed or asked for a summary, since `warm` would only repeat it.
    mut sent_ns?: Time.Instant
    --- Total tokens the last request read (including cached tokens) and its reply wrote (including reasoning). This
    --- estimates what the next request reads before new messages. Nil until a reply arrives or is loaded from
    --- storage.
    mut read?: integer
    --- Number of messages counted in `read`. Messages after this count are new to the next request.
    mut read_to?: integer
    --- Total input and output tokens the model accepts ([`Provider.Context`]). Nil when unknown or not reported by
    --- the provider. Lowered below the reported limit after a request is refused as too long.
    mut context?: integer
    --- Smallest prompt size at which the model charges higher prices ([`Provider.Context`]). Nil when unknown.
    mut price_step?: integer
    --- True where the model is known to take no images.
    mut no_images?: boolean
    --- The provider and model that `context` describes. Nil until queried, or when `context` is a guess.
    mut context_of?: string
    --- Index of the last message in `messages` that starts with a compaction summary of earlier messages or a `clear`
    --- mark (which sends nothing before it). Nil when none exists. The message holds nothing else, except in sessions
    --- saved by an older cosmic where it also holds the following reply. Its `carried` field counts how many earlier
    --- messages the summary leaves out to send after the summary.
    mut compacted_at?: integer
    --- Whether `messages` contains audio, which some providers do not accept.
    mut holds_audio: boolean
    --- Consecutive summaries that were refused (HTTP 400), cut off, or empty. Each failure halves how much the next
    --- summary covers.
    mut summary_failures: integer
    --- Whether the last request was refused for exceeding the model's context, regardless of the local token count.
    mut refused: boolean
    --- Maximum reply tokens for the rest of the turn after a request is refused for insufficient credit (HTTP 402).
    --- Nil when no refusal occurred.
    mut affordable?: integer
    --- Whether the provider drops thinking kept under different instructions or tools than the session now has
    --- ([`Provider.Input`]), set after a request is refused for that reason.
    mut drops_thinking: boolean
    --- The most each turn may spend ([`Agent.Budget`]); nil for no limit.
    mut budget?: Budget

    --- Adds `text` as a user message and runs the loop until the model ends its turn. Returns true, or nil and a
    --- failure (an API error, a model refusal, or a user stop). The conversation keeps messages from before the
    --- failure. A blank prompt fails because the API refuses it. When `attachments` is given
    --- ([`cosmic.agent.attachment`], at most 20 images and 5 sounds), the model receives them in order after `text`.
    --- If the model does not accept images, the provider refuses the request and the error says so. If the provider
    --- does not accept audio (the Messages API), an audio attachment fails before anything is saved.
    prompt: function(Session, text: string, attachments?: {Attachment.Item}): (true) | (nil, Failure)
    --- Resumes the unfinished turn like `prompt`, resending any request interrupted mid-run. Allows at most 5 resumes
    --- per turn. Returns true, or nil and a failure after that limit or when no turn is unfinished.
    resume: function(Session): (true) | (nil, Failure)
    --- Returns whether the last turn is unfinished: it did not end (by the model finishing, refusing, or running out,
    --- or by the user stopping it) and the last message is from the user (a prompt or tool results).
    unfinished: function(Session): boolean
    --- Adds results for unanswered tool calls in the last message when that message is from the model (for example,
    --- after a run ended mid-call), so the API accepts the conversation again. A call with saved output gets that
    --- output. A call that never finished gets an interrupted result and is not run again.
    settle: function(Session): (true) | (nil, Failure)
    --- Resends the conversation up to the last user message without asking for a reply, extending the cache for 5
    --- more minutes. Reading the cache costs 0.05x the input price (0.1x on Haiku), compared to 1.25x to write it
    --- again. Call while the user is idle, within 5 minutes of `sent_ns`. Returns true, or nil and a failure. Does
    --- nothing and returns true when `sent_ns` is nil.
    warm: function(Session): (true) | (nil, Failure)
    --- Starts a fresh conversation between turns. The model sees nothing from earlier messages, which remain in
    --- `messages` and in storage. Any unfinished turn is not resumed. Files, model, and settings remain unchanged.
    clear: function(Session): (true) | (nil, Failure)
    --- Stops the worker and the MCP servers. The caller is responsible for closing the database. Safe to call more
    --- than once. Do not prompt the agent after closing it.
    close: function(Session)
  end

  --- The default effort for models without a specific effort in [`Agent.effort`].
  EFFORT: string
  --- Returns the default effort for `model` (given as an API model name). Returns low for Haiku, which costs a
  --- quarter more at medium on the same evals with no extra passes, and [`Agent.EFFORT`] for all other models.
  effort: function(model: string): string
  --- Returns the budget that `text` says: limits joined by commas, each tokens=N, cost=USD, turns=N or time=N (seconds, or with s,
  --- m or h), such as `cost=0.50,time=10m`. Returns nil and a Failure, which begins with the word `budget`, if `text` names no limit,
  --- repeats one, or gives one that is not a positive number.
  budget: function(text: string): (Budget) | (nil, Failure)
  --- Error prefix when a turn spends its budget, followed by a colon and the limit reached.
  BUDGET_SPENT: string
end

Agent.EFFORT = "medium"
-- Haiku 5.5, eval/agent with run only, 12 tasks x3 in two rounds (2026-11-25): medium $0.0013-0.0014 a run, low
-- $0.0010-0.0011, every run passed at both.
local EFFORTS <const>: {string: string} = { ["claude-haiku-5-5"] = "low" }
--- Returns the default effort for `model`: low for Haiku and [`Agent.EFFORT`] for all other models.
function Agent.effort(model: string): string
  -- A haiku named through OpenRouter (anthropic/claude-haiku-4.5) is as quick as the direct one.
  if model:find("claude-haiku", 1, true) ~= nil or model == "claude/haiku" then return "low" end
  return EFFORTS[model] or Agent.EFFORT
end
Agent.BUDGET_SPENT = "the turn's budget is spent"
--- Maximum number of restarts before resume gives up on a turn.
local RESTARTS <const> = 5
--- Why a turn ended, where the user stopped it.
local STOPPED <const> = "stopped by the user"
--- How often a request checks whether the user stopped the turn.
local STOP_EVERY <const> = Clock.ms(100)
-- The list prices, 2026-12 (`cosmic docs cosmic.agent.sessions` says how a request's cost is kept),
-- with the models `fallbacks = "default"` can serve in their place: Opus 5.5, Opus 5
-- and Opus 4.8 for Opus 5.6, Sonnet 5.5 and Sonnet 5 for Sonnet 5.6.
--- Model prices keyed by API model name.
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
--- Maximum tokens for a conversation summary including thinking. Anthropic requires at least 16000 for Opus 5.6.
local SUMMARY_TOKENS <const> = 16000

--- Returns the string form of `err`, falling back if tostring raises.
local function told(err: any): string
  local ran, text = pcall(tostring, err)
  if ran then return text end
  return "an error that cannot be shown"
end

--- Calls `on` on `s` with `event` if set. Records the first error `on` raises in `on_failed` and continues.
local function tell(s: Agent.Session, event: Agent.Event)
  local on = s.on
  if on == nil then return end
  local ran, err = pcall(on, event)
  if not ran and s.on_failed == nil then s.on_failed = told(err) end
end

--- Intersects `layers` with [`Sandbox.intersect`]. Returns false when `layers` is nil (no sandbox). Returns nil and a
--- failure when `layers` is empty or the layers cannot intersect, keeping the sandbox failure.
local function joined(layers?: {Sandbox.Policy}): (Sandbox.Policy | false) | (nil, Failure)
  if layers == nil then return false end
  if #layers == 0 then return nil, Failure.new("the sandbox has no layer: give nil for none") end
  if #layers == 1 then return layers[1] end
  local policy, why = Sandbox.intersect(table.unpack(layers))
  if policy == nil then return nil, Failure.within(why, "the sandbox's layers do not join") end
  return policy
end

--- Caches [`joined`] for `s.sandbox` while its layers stay the same. The worker keeps running under its current
--- policy and restarts if the policy changes.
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
  local copy = Array.copy(layers or {})
  if layers ~= nil then
    JOINED[s] = { from = copy, policy = if policy ~= false then policy else nil end }
  else
    JOINED[s] = nil
  end
  return policy
end

--- Returns a forge reader for `s`'s repository under the same sandbox policy as its tools ([`Tools.reads`]).
function Agent.reads(s: Agent.Session, timeout_ns: integer): AgentGithub.Reads
  local held, why = held_policy(s)
  if held == nil then
    return function(_: AgentGithub.Asked): (AgentGithub.Found) | (nil, Failure) return nil, why end
  end
  return Tools.reads(s.worker, s.cwd, if held ~= false then held else nil end, timeout_ns)
end

--- Returns the paths touched when code calls `name` with `input`. Uses the tool's paths function if code may call it
--- ([`Tools.for_code`]), or an empty list for agent host calls (history, git, github, mcp). Returns nil and a failure
--- if the paths function raises.
local function code_paths(s: Agent.Session, name: string, input: Tools.Object): ({Tools.Touch}) | (nil, Failure)
  local t = Tools.find(s.tools, name)
  local paths = if t ~= nil and Tools.for_code(t) then t.paths else nil end
  if paths == nil then return {} end
  local ran, found = pcall(paths, input, s.cwd)
  if not ran then return nil, Failure.new("the tool's paths failed: " .. tostring(found)) end
  return found
end

--- Returns nil if `before` on `s` and its judge allow `call`, or the reason to block it.
local function blocked(s: Agent.Session, call: Agent.Call): string?
  local before, judge, auto = s.before, s.judge, s.auto
  if before ~= nil then
    local ran, reason = pcall(before, call)
    if not ran then return "the agent's before hook failed: " .. told(reason) end
    if reason ~= nil then return told(reason) end
  end
  if auto == nil then return nil end
  local ran, reason = pcall(function(): string?
    if auto() then
      return if judge ~= nil then judge(call, s) else "auto mode is on, and there is no judge here" end
    end
    -- A push is held to what was judged only while auto mode is on.
    local forge = s.github
    if forge ~= nil then forge.judged = nil end
    return nil
  end)
  if not ran then return "the agent's judge failed: " .. told(reason) end
  if reason == nil then return nil end
  return told(reason)
end

--- Runs `after` on `s` with `call` and `result` if set, and returns the result.
local function afterward(s: Agent.Session, call: Agent.Call, result: Tools.Result): Tools.Result
  local after = s.after
  if after == nil then return result end
  local ran, made = pcall(after, call, result)
  if not ran then
    return { text = "The agent's after hook failed: " .. told(made), is_error = true, changes = result.changes }
  end
  -- Keep the snippet's changes regardless of how the hook rewrites the text. Keep its answer to end the turn if the
  -- hook did not mark the result as an error. Keep its images unless the hook supplied others or `{}`.
  if made ~= nil and made.changes == nil then made.changes = result.changes end
  if made ~= nil and made.answer == nil and not made.is_error then made.answer = result.answer end
  if made ~= nil and made.images == nil then made.images = result.images end
  return made or result
end

--- Returns whether `block` replaces all earlier messages, either as a compaction summary or as a
--- [`Agent.Session.clear`] mark.
local function stands_for(block: {string: Json.Value}?): boolean
  if block == nil then return false end
  return block["type"] == "clear" or (block["type"] == "compaction" and block["content"] is string)
end

--- Returns whether `message` starts fresh with a block that replaces earlier messages.
local function begins_anew(message: {string: Json.Value}): boolean
  if message["role"] ~= "assistant" then return false end
  for _, item in ipairs(Json.array_of(message["content"]) or {}) do
    if stands_for(Json.object_of(item)) then return true end
  end
  return false
end

--- Returns whether message `m` is a [`Agent.Session.clear`] mark.
local function cleared(m?: Json.Value): boolean
  local message = Json.object_of(m)
  local first = Json.object_of((Json.array_of(message and message["content"]) or {})[1])
  return first ~= nil and first["type"] == "clear"
end

--- Returns the messages in `messages` after the last [`Agent.Session.clear`] mark, or all of them if there is none.
function Agent.since_clear(messages: {Json.Value}): mut {Json.Value}
  local out: mut {Json.Value} = {}
  for _, m in ipairs(messages) do
    if cleared(m) then out = {} else table.insert(out, m) end
  end
  return out
end

--- Appends `message` to `s` and saves it to storage if `s` has a database. Returns true, or nil and a failure without
--- modifying `s` if saving fails.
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

--- Saves the state of `s`'s last turn: its restart count and whether it ended permanently.
local function mark(s: Agent.Session, restarts: integer, ended: boolean): (true) | (nil, Failure)
  local db, id = s.db, s.id
  if db ~= nil and id ~= nil then
    local kept, why = Sessions.mark(db, id, restarts, ended)
    if not kept then return nil, why end
  end
  s.restarts, s.ended = restarts, ended
  return true
end

--- Adds tool results for unanswered tool calls in `s`'s last message when it is from the model (for example, after a
--- run ended mid-call), so the API accepts the conversation again. A call with saved output gets that output. A call
--- that never finished gets an interrupted result and is not run again.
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

--- Builds tool result content from `text` followed by any `images`.
local function with_images(text: string, images?: {Attachment.Item}): Json.Value
  if images == nil or #images == 0 then return text end
  local blocks: mut {Json.Value} = { { type = "text", text = text } }
  for _, item in ipairs(images) do
    blocks[#blocks + 1] = Attachment.block(item)
  end
  return Json.array(blocks)
end

--- Saves `result` for `call` of `tool` with `input` in `s`'s database. Returns the result text as the model reads it,
--- or nil and a failure.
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
  local shown = Sessions.pointer(output) .. result.text
  local kept, shown_why = Sessions.shown(db, output, shown)
  if not kept then return nil, shown_why end
  return shown
end

--- Returns an estimate of how many tokens `bytes` of text take. It overestimates so new request content is not
--- underestimated.
local function tokens_of(bytes: integer): integer
  return (bytes + 2) // 3
end

--- Estimated tokens for an image, regardless of its byte size.
local IMAGE_TOKENS <const> = 1600
--- Approximate base64 bytes per token for audio by format, at 32 tokens a second. Assumes 32 kbit/s speech for MP3
--- (M4A and Ogg use the same rate) and 16 kHz, one-channel audio for WAV and FLAC (higher rates overcount).
local SOUND_BYTES <const>: {string: integer} = { mp3 = 167, flac = 667, wav = 1333 }

--- Returns an estimate of the tokens in a message's `content`, excluding thinking blocks.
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

--- Returns an estimate of the fixed tokens every request of `s` reads: the system prompt and tool definitions.
local function standing(s: Agent.Session): integer
  local tools, _ = Json.encode(Tools.definitions(s.tools, s.commands))
  return tokens_of(#s.system + #s.where + #(tools or ""))
end

--- Returns `message` without its leading compaction or clear block, or nil if nothing else remains.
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

--- Returns `message` without any leading summary block, or nil if nothing else remains.
local function less_summary(message?: Json.Value): Json.Value?
  local object = Json.object_of(message)
  if object ~= nil and begins_anew(object) then return without_summary(object) end
  return message
end

--- Returns the first `upto` messages of `s` as a request sends them: the last summary as its own message, then what
--- it does not cover. That includes the `carried` messages before the summary's message (none if an older cosmic
--- server put it at the start of a reply), the rest of that message, and later messages. Older summaries are omitted
--- because the last covers them. After [`Agent.Session.clear`], returns only the messages since the clear.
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

--- Returns an estimate of the tokens in messages `from` to `upto` of `s`, excluding leading summaries.
local function tokens_between(s: Agent.Session, from: integer, upto: integer): integer
  local total = 0
  for i = from, upto do
    local message = Json.object_of(less_summary(s.messages[i]))
    total = total + tokens_in(message and message["content"])
  end
  return total
end

--- Returns an estimate of the tokens the next request of `s` reads. Uses the last request's count plus estimates for
--- later messages, or estimates the whole request from size when no count is available (a resumed or compacted
--- session).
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

--- Minimum token budget for a reply. When the estimate leaves less room than this, let the provider decide whether
--- the request fits.
local LEAST_TOKENS <const> = 4000
--- Maximum token budget for a summary when this is at least one-eighth of the context, and the minimum span a summary
--- must cover.
local SMALL_SUMMARY <const> = 8000
--- Minimum token budget for a summary.
local LEAST_SUMMARY <const> = 1000

--- Returns the token budget for a reply of `s`, capped at `most`, given a request that reads `reads` tokens. Limits
--- the budget to one-quarter of the model's context or the remaining room, because requests whose input plus
--- `max_tokens` exceed the context are refused. Caps summaries at one-eighth of the context above [`SMALL_SUMMARY`],
--- leaving more room for the conversation in small contexts.
local function reply_tokens(s: Agent.Session, most: integer, reads: integer): integer
  local context = s.context
  if context == nil then return most end
  local summary = most == SUMMARY_TOKENS
  local least = if summary then LEAST_SUMMARY else LEAST_TOKENS end
  local share = if summary then math.min(context // 4, math.max(context // 8, SMALL_SUMMARY)) else context // 4 end
  return math.min(most, share, math.max(context - reads, least))
end

--- Returns the index of the last message in `s` that is not a summary alone (a user message, a model message, or a
--- clear mark).
local function last_said(s: Agent.Session): integer
  local last = #s.messages
  while last > 0 and less_summary(s.messages[last]) == nil and not cleared(s.messages[last]) do
    last = last - 1
  end
  return last
end

--- Returns the index where the newest step of `s` begins, which a summary leaves out so the model still sees it
--- verbatim. This is the last user message, or the preceding model message if that message holds tool results.
local function newest_of(s: Agent.Session): integer
  local last = last_said(s)
  local message = Json.object_of(s.messages[last])
  for _, item in ipairs(Json.array_of(message and message["content"]) or {}) do
    local block = Json.object_of(item)
    if block ~= nil and block["type"] == "tool_result" then return math.max(last - 1, 1) end
  end
  return last
end

--- Estimated tokens for the summary prompt.
local ASK_TOKENS <const> = 300

--- Returns the index of the first message in `s` not yet covered by a summary.
local function unsummed_from(s: Agent.Session): integer
  local at = s.compacted_at
  if at == nil then return 1 end
  local message = Json.object_of(s.messages[at])
  return at - (Json.integer_of(message and message["carried"]) or 0)
end

--- Estimated token counts for the unsummarized messages of `s`, indexed by where a summary would stop.
local record Sizes
  --- Estimated tokens read before the unsummarized messages: the system prompt, tools, and latest summary.
  head: integer
  --- Cumulative token estimates from the first unsummarized message to each message index, or 0 before
  --- [`unsummed_from`].
  sums: mut {integer: integer}
end

--- Returns the token sizes of `s`, scanning each message once.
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

--- Returns an estimate of the tokens a summary request for `s` reads using `sizes`, excluding messages from `cut`
--- onward and excluding the summary prompt.
local function covered(s: Agent.Session, sizes: Sizes, cut: integer): integer
  local read, read_to, sums = s.read, s.read_to, sizes.sums
  local before = sizes.head + (sums[cut - 1] or 0)
  if read == nil or read_to == nil then return before end
  local counted = sums[read_to] or 0
  if cut > read_to then return read + (sums[cut - 1] or 0) - counted end
  -- The provider counted these messages and our estimates usually run high, so use the larger of the remainder after
  -- subtracting the kept estimate or the proportional share of the provider's count.
  local kept = counted - (sums[cut - 1] or 0)
  return math.max(read - kept, (read * before) // math.max(before + kept, 1))
end

--- Returns true if a step of `s` begins at message `at`, so a summary can stop before it without splitting a tool
--- call from its result.
local function begins_step(s: Agent.Session, at: integer): boolean
  local message = Json.object_of(s.messages[at])
  for _, item in ipairs(Json.array_of(message and message["content"]) or {}) do
    local block = Json.object_of(item)
    if block ~= nil and block["type"] == "tool_result" then return false end
  end
  return true
end

--- Returns where a summary of `s` stops (the first message left out) and an estimate of the tokens it `covers`, given
--- a next request of `reads` tokens. Picks the newest step, or an earlier step if a full summary does not fit the
--- model's context or recent summaries failed. If no step fits, picks the first step that covers more than a small
--- summary. Returns nil if no valid cut exists.
local function cut_of(s: Agent.Session, reads: integer): {at: integer, covers: integer}?
  local from, newest, context = unsummed_from(s), newest_of(s), s.context
  if newest <= from then return nil end
  local summary = reply_tokens(s, SUMMARY_TOKENS, 0)
  local sizes, alone = sizes_of(s), standing(s)
  local most = math.max((context or math.maxinteger) - summary - ASK_TOKENS - alone, 0)
  -- Minimum tokens to cover: more than the previous summary (which alone saves nothing) and more than a small
  -- summary.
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

--- Returns an opaque provider key for `s` by hashing its directory and id. This reveals neither value and separates
--- sessions with the same id in different directories.
local function session_key(s: Agent.Session): string
  return Hash.hex_sha256("cosmic agent session\0" .. s.cwd .. "\0" .. (s.id or "")):sub(1, 32)
end

--- Builds the provider input for the next request of `s`, using up to `upto` messages (all if nil). When `cut` is
--- given, builds a summary request for the messages before `cut`. Sets `stream` when `upto` is nil.
local function input_of(s: Agent.Session, upto?: integer, cut?: integer): Provider.Input
  local last = #s.messages
  local sent = sent_of(s, upto or (if cut ~= nil then cut - 1 else last end))
  local most = MAX_TOKENS
  if upto ~= nil then
    most = 0
  elseif s.context ~= nil then
    -- Compute token counts only when the model's context is known, because counting scans every message.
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

--- Returns the cost of `usage` on `model` in USD, or nil if `model` has no listed price.
function Agent.cost(model: string, usage: {string: Json.Value}): number?
  -- OpenAI includes the release date in the model name (such as gpt-6.2-sol-2026-11-17), which has the same price.
  local listed = PRICES[model] or PRICES[(model:gsub("%-%d%d%d%d%-%d%d%-%d%d$", ""))]
  if listed == nil then return nil end
  -- Convert to floats so large token counts do not overflow.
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

--- Returns the cost of a reply's `usage` in USD for `model`. After a fallback, prices each attempt in
--- `usage.iterations` at its own model's rate, including declined attempts (an upper bound, since some declines
--- before output are not billed). Evaluates each attempt's prompt length separately for long-prompt pricing
--- ([`Agent.Price`]'s `long`). Returns nil if any attempt's model has no listed price.
function Agent.billed(model: string, usage: {string: Json.Value}): number?
  local attempts, _ = Json.to_array(usage["iterations"])
  if attempts == nil or #attempts == 0 then return Agent.cost(model, usage) end
  local total = 0.0
  for _, a in ipairs(attempts) do
    local attempt, _ = Json.to_object(a)
    if attempt == nil then return nil end
    local named = attempt["model"]
    -- The replying attempt corresponds to the top-level usage, which may hold the 5m/1h cache-write split that the
    -- attempt entry omits.
    local priced = Map.copy(attempt)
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

--- Header names that hold credentials. Any header ending in key or token, or containing secret, is also treated as a
--- credential.
local CREDENTIALS <const>: {string: boolean} = { authorization = true, ["proxy-authorization"] = true,
  ["x-api-key"] = true, cookie = true, ["set-cookie"] = true }

--- Returns headers `h` encoded as JSON, omitting any that may hold a credential.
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

--- Sends a signed GET request to `path` under `s`'s API root. Returns the response body (or nil if none) and whether
--- the API responded, so a failed request can be retried later.
local function get(s: Agent.Session, path: string): string?, boolean
  local signed, _ = headers(s)
  if signed == nil then return nil, false end
  local send: Agent.Send = s.send or s.provider.send or open
  local got, _ = send((s.base_url or s.provider.base_url) .. path, { method = "GET", headers = signed,
    timeout_ns = Clock.seconds(10), connect_timeout_ns = Clock.seconds(5) })
  if got == nil then return nil, false end
  local text, _ = Stream.read_all(got.body)
  local _, _ = got.body:close()
  if got.status == 200 then return text, text ~= nil end
  return nil, got.status == 404
end

--- Returns the provider and model of `s` in the format stored in [`Agent.Session.context_of`].
local function model_of(s: Agent.Session): string
  return s.provider.name .. " " .. s.model
end

--- Fetches the context limit for `s`'s model once per model. If the API does not respond, the turn continues without
--- it and retries on the next turn.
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

--- Returns a reply's token count clamped to 0 to 2^53, so the counts of a turn add up to an integer.
local function token_count(v?: Json.Value): integer
  return math.max(0, math.min(Json.integer_of(v) or 0, 1 << 53))
end

--- Populates `r` with the token usage and cost reported in `reply`.
function Agent.counted(r: Sessions.Request, reply: {string: Json.Value})
  local whole = Json.object_of(reply["usage"])
  if whole == nil then return end
  local usage = whole
  -- The Messages API reports summary usage only in the last iteration; the top-level reply counts are zero.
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

--- Returns a new request record for `s` with default fields for `call` to fill in.
local function request_of(s: Agent.Session): Sessions.Request
  return { started = Clock.now_ns() // Clock.ms(1), ms = 0, model = s.model, effort = s.effort,
    max_tokens = MAX_TOKENS, betas = s.provider.betas, system = s.system, place = s.where, status = 0, headers = "{}", shape = "{}",
    build = s.build }
end

--- Records that the API refused `r` with response `said`, and resets `r` so the retry is logged as its own request.
local function refused_as_sent(s: Agent.Session, r: Sessions.Request, said: string, started: integer)
  local now, db, id = Clock.now_ns(), s.db, s.id
  if db ~= nil and id ~= nil then
    local _, _ = Sessions.request(db, id, { ...r, reply = said, ms = (now - started) // Clock.ms(1),
      error = s.provider.explain(r.status, said) })
  end
  -- The next one is not sent yet.
  r.started, r.status, r.headers, r.request_id, r.request_headers = now // Clock.ms(1), 0, "{}", nil, nil
end

--- Sends one request for `s`, populates `r` with the result, and returns the reply or nil and a failure. With
--- `warming`, sends only the first `warming` messages unstreamed with no reply to warm the cache; the next request
--- does not reference its reply. With `cut`, requests a summary of the messages before `cut`. Appends streamed reply
--- text to `words` as it arrives.
local function exchange(s: Agent.Session, r: Sessions.Request, warming?: integer, cut?: integer, words?: mut {string}):
    ({string: Json.Value}) | (nil, Failure)
  local started = Clock.now_ns()
  -- Mark the cache warm only after a full request that asked for a reply succeeds.
  s.sent_ns = nil
  local function failed(why: Failure): (nil, Failure)
    r.error, r.ms = tostring(why), (Clock.now_ns() - started) // Clock.ms(1)
    return nil, why
  end
  local db, id = s.db, s.id
  if s.last_reply == nil and db ~= nil and id ~= nil then
    s.last_reply = Sessions.last_reply(db, id)
  end
  -- A warming request asks for zero tokens, which the API accepts only unstreamed. It reads the cached prefix and
  -- returns no output.
  local provider = s.provider
  -- Fail early if a resumed session contains audio that the current provider does not accept.
  if not provider.takes_audio and s.holds_audio then
    return failed(Failure.new("this session holds audio, which the " .. provider.name .. " provider does not take: " ..
        "go on with a model of --provider gemini or openrouter, or start a fresh session with cosmic agent ask"))
  end
  local input = input_of(s, warming, cut)
  local body = if cut ~= nil then provider.summary(input) else provider.body(input) end
  r.max_tokens = Json.integer_of(body["max_tokens"]) or Json.integer_of(body["max_output_tokens"]) or input.max_tokens
  local text, why = Json.encode(body)
  if text == nil then return failed(why) end
  -- Strip fields stored elsewhere (messages, system prompt, diagnostics referencing the prior reply, and the session
  -- routing key) so sessions with the same request shape share one row. OpenAI and Google use different names for
  -- some of these fields.
  local rest: mut {string: Json.Value} = {}
  for k, v in pairs(body) do
    if k ~= "messages" and k ~= "system" and k ~= "diagnostics" and k ~= "session_id" and k ~= "input" and
        k ~= "instructions" and k ~= "prompt_cache_key" and k ~= "contents" and k ~= "systemInstruction" then
      rest[k] = v
    end
  end
  local shape, _ = Json.encode(rest)
  r.shape = shape or "{}"
  local send: Agent.Send = s.send or s.provider.send or open
  local url = (s.base_url or provider.base_url) .. provider.path(s.model)
  local signed, sign_why = headers(s)
  if signed == nil then return failed(sign_why) end
  r.betas = signed["anthropic-beta"] or provider.betas
  r.request_headers = kept_headers(signed)
  local got, send_why = send(url, { method = "POST", headers = signed, body = text,
    -- Allow long-running streams, but abort if no byte (including pings) arrives for two minutes.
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
    -- If the API rejects the previous reply id (from another model or expired), retry without it.
    local named = s.last_reply
    if provider.diagnoses and got.status == 400 and named ~= nil and named ~= "" and
        (said:find("previous_message_id", 1, true) ~= nil or said:find("diagnostics", 1, true) ~= nil) then
      s.last_reply = ""
      refused_as_sent(s, r, said, started)
      return exchange(s, r, warming, cut, words)
    end
    -- Thinking blocks are tied to the instructions, tools, and key that produced them. A resumed session may differ
    -- (a changed AGENTS.md, different options, another cosmic build, or another key), so retry without prior
    -- thinking.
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
  -- Raw chunks from the stream, kept in case a reply cannot be assembled.
  local raw: mut {string} = {}
  local function read(): (string | false) | (nil, Failure)
    local chunk, read_why = reader:read()
    if chunk == nil then return nil, read_why end
    if chunk ~= false then raw[#raw + 1] = chunk end
    return chunk
  end
  -- The text block index of the last words.
  local text_index: integer? = nil
  local reply, stream_why = provider.message(read, function(piece: Streamed.Piece)
    if r.first_ms == nil then r.first_ms = (Clock.now_ns() - started) // Clock.ms(1) end
    local said = piece.text
    -- A summary is not a reply, so its words are not shown.
    if said ~= nil and said ~= "" and cut == nil then
      if words ~= nil then
        if #words > 0 and piece.index ~= text_index then words[#words + 1] = "\n\n" end
        words[#words + 1], text_index = said, piece.index
      end
      -- Shielded so a stop does not cut an event short while it is being written.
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

--- Runs [`exchange`] and stops it if the user stops the turn, returning nil and [`STOPPED`] with `s.stopped` set.
--- Because the API may send nothing for a long time (a tool call's input arrives whole), the request runs in a
--- spawned task while this task checks for a stop. If either task raises an error, this function raises it after the
--- spawned task ends.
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
          -- A warm request is not part of a turn.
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

--- Records request `r` in `s`'s database if set, then notifies `s.on`.
local function keep_request(s: Agent.Session, r: Sessions.Request): (true) | (nil, Failure)
  local db, id = s.db, s.id
  if db ~= nil and id ~= nil then
    local kept, why = Sessions.request(db, id, r)
    if kept == nil then return nil, why end
  end
  tell(s, { kind = "request", request = r })
  return true
end

--- Sends `s`'s conversation as the last request sent it, asks for no reply, and records that request. Returns true,
--- or nil and a failure.
local function warm(s: Agent.Session): (true) | (nil, Failure)
  if s.sent_ns == nil then return true end
  -- The last request ended at the last user message. The API rejects a conversation that ends with a model message.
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

--- Returns whether the user stopped the turn according to `s.stopping`. Once `s.stopping` returns true, it is not
--- called again.
local function stopped(s: Agent.Session): boolean
  local asked = s.stopping
  if not s.stopped and asked ~= nil then s.stopped = asked() end
  return s.stopped
end

--- Returns the non-blank messages sent by the user via `s.steering`, or an empty list if `s.steering` is nil.
local function steering(s: Agent.Session): {string}
  local asked = s.steering
  if asked == nil then return {} end
  local out: mut {string} = {}
  for _, t in ipairs(asked()) do
    if not t:match("^%s*$") then out[#out + 1] = t end
  end
  return out
end

--- Marks the turn finished so it is not resumed.
local function finish(s: Agent.Session): true
  local _, _ = mark(s, s.restarts, true)
  return true
end

--- Marks the turn finished so it is not resumed, and returns nil and a failure with `why`.
local function fail(s: Agent.Session, why: string): (nil, Failure)
  local _, _ = mark(s, s.restarts, true)
  return nil, Failure.new(why)
end

--- Returns whether the stop of `s` comes from the end of this program.
local function closing(s: Agent.Session): boolean
  local closes = s.closing
  return closes ~= nil and closes()
end

--- Ends the turn, which the user stopped, or leaves it to a later run if this program ends.
local function stop(s: Agent.Session): (nil, Failure)
  if closing(s) then
    -- The resume counts one more.
    local _, _ = mark(s, s.restarts - 1, false)
    return nil, Failure.new("the program ends")
  end
  s.stopped = true
  return fail(s, STOPPED)
end

--- Seconds for each unit of time in a budget.
local SECONDS_OF <const>: {string: number} = { [""] = 1, s = 1, m = 60, h = 3600 }

--- Returns the budget that `text` says, as the value of `--budget` and of `budget` in `ctl`.
function Agent.budget(text: string): (Agent.Budget) | (nil, Failure)
  local most_tokens, turns: integer?, integer? = nil, nil
  local cost, seconds: number?, number? = nil, nil
  local named: mut {string: boolean} = {}
  local usage = "budget takes limits joined by commas: tokens=N, cost=USD, turns=N, time=N[s|m|h]"
  for part in text:gmatch("[^,]+") do
    local key, value = part:match("^%s*(%a+)=(.-)%s*$")
    if key == nil or value == nil then return nil, Failure.new(usage .. "; not one: " .. part) end
    if named[key] == true then return nil, Failure.new("budget names " .. key .. " twice") end
    named[key] = true
    if key == "tokens" or key == "turns" then
      local n = if value:match("^[1-9]%d*$") then math.tointeger(tonumber(value)) else nil end
      if n == nil then
        return nil, Failure.new("budget " .. key .. " takes a positive whole number: " .. value)
      end
      if key == "tokens" then most_tokens = n else turns = n end
    elseif key == "cost" then
      local n = if value:match("^%d*%.?%d+$") then tonumber(value) else nil end
      if n == nil or n <= 0 then
        return nil, Failure.new("budget cost takes a positive number of USD: " .. value)
      end
      cost = n
    elseif key == "time" then
      local amount, unit = value:match("^(%d*%.?%d+)([smh]?)$")
      local n = if amount ~= nil then tonumber(amount) else nil end
      local per = if unit ~= nil then SECONDS_OF[unit] else nil end
      if n == nil or per == nil or n <= 0 then
        return nil, Failure.new("budget time takes a positive number of seconds, or a number with s, m or h: " .. value)
      end
      seconds = n * per
    else
      return nil, Failure.new(usage .. "; not a limit: " .. key)
    end
  end
  if next(named) == nil then return nil, Failure.new(usage) end
  return { tokens = most_tokens, cost = cost, turns = turns, seconds = seconds }
end

--- Totals spent by a turn so far, tracked against [`Agent.Budget`].
local record Spent
  mut tokens: integer
  mut cost: number
  mut turns: integer
  started: integer
end

--- Adds request `r` to `spent`.
local function spend(spent: Spent, r: Sessions.Request)
  spent.turns = spent.turns + 1
  -- Count only tokens new to each request. Cache reads repeat the whole prefix each time and are accounted for in
  -- `cost`.
  spent.tokens = spent.tokens + (r.input_tokens or 0) + (r.output_tokens or 0) + (r.cache_write_5m or 0) +
    (r.cache_write_1h or 0)
  spent.cost = spent.cost + (r.cost or 0)
end

--- Returns why `s`'s turn cannot continue after spending `spent`, or nil if all budget limits still have room.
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

--- Formats `usd` for budget notes: cents, or tenths of a cent below a dime.
local function dollars(usd: number): string
  return string.format(if usd ~= 0 and usd < 0.1 then "$%.4f" else "$%.2f" end, usd)
end

--- Formats the limits of budget `b`, including usage from `spent` when given (for example, "2 of 6 requests, $0.04 of
--- $0.25").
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

--- Prefixes and suffixes for the two budget notes, used to distinguish them from user messages.
local BUDGET <const> = "This turn's budget: "
local BUDGET_END <const> = ". The turn ends when the first of these is spent, so plan to finish within it."
local SPENT <const> = "Budget: spent "
local SPENT_END <const> = ". The next reply may be the last: finish now with what you have."

--- Returns the budget note shown to the model at the start of a turn with budget `b`.
local function budget_note(b: Agent.Budget): string
  return BUDGET .. budget_text(b) .. BUDGET_END
end

--- Returns a warning note to attach to tool results once `s`'s turn has spent most of a limit (so the next request
--- may be the last), or nil.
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

--- Returns whether `text` is a budget note generated by the agent rather than a user message.
function Agent.is_budget_note(text: string): boolean
  return (text:sub(1, #BUDGET) == BUDGET and text:sub(-#BUDGET_END) == BUDGET_END) or
    (text:sub(1, #SPENT) == SPENT and text:sub(-#SPENT_END) == SPENT_END)
end

--- Maximum retries in a turn for a refused request after learning the model's context is smaller. Also caps
--- consecutive retries for requests refused due to remaining credit.
local SHORTER_MOST <const> = 3

--- Runs the loop from where `s` is, until the model ends its turn, or
--- its budget is spent.
--- The most replies in a row that may hold a broken tool call before the turn ends.
local BROKEN_MOST <const> = 3

--- Error substrings indicating a request exceeds the model's context window, excluding other limits (such as
--- `max_tokens` or name length) that a summary cannot fix.
local TOO_LONG <const>: {string} = { "context length", "context_length", "context window", "context size",
  "prompt is too long", "input is too long", "input token count", "too many tokens", "prompt length",
  "input length", "context limit", "reduce the length", "tokens + `max_new_tokens` must be" }

--- Returns whether failed request `r` reports that it exceeds the model's context.
local function says_too_long(r: Sessions.Request): boolean
  local said = (r.reply or ""):lower()
  for _, words in ipairs(TOO_LONG) do
    if said:find(words, 1, true) ~= nil then return true end
  end
  return false
end

--- Returns whether failed request `r` of `s` was refused for exceeding context: either the error says so, or the
--- local token estimate is high enough that a summary may help.
local function too_long(s: Agent.Session, r: Sessions.Request): boolean
  return r.status == 400 and (says_too_long(r) or to_read(s) >= Compaction.at(s.provider.compact_at, s.context))
end

--- Lowercase patterns that extract the model's context limit from a refusal message, such as
--- `maximum context length is 65536 tokens`, `210000 tokens > 200000 maximum`, or
--- `exceed context limit: 188240 + 21333 > 200000`. Abbreviated numbers like `128k` are ignored.
local NAMES_CONTEXT <const>: {string} = { "context %a+ is ([%d,]+)%f[%W]", "context %a+ of ([%d,]+)%f[%W]",
  "context %a+ %(([%d,]+)%f[%W]", "%d tokens > ([%d,]+)%f[%W]", "context limit: %d+ %+ %d+ > ([%d,]+)%f[%W]",
  "context length: ([%d,]+)%f[%W]", "maximum prompt length is ([%d,]+)%f[%W]",
  "tokens %+ `max_new_tokens` must be %S+ ([%d,]+)%f[%W]" }
--- Minimum context size accepted from a refusal. A smaller parsed number refers to something else, and a smaller
--- estimate means the server refused for another reason.
local LEAST_CONTEXT <const> = 4000

--- Returns the model's context limit in tokens parsed from refused request `r`, or nil if the message does not name
--- one.
local function context_named(r: Sessions.Request): integer?
  local said = (r.reply or ""):lower()
  for _, pattern in ipairs(NAMES_CONTEXT) do
    local found = said:match(pattern)
    local tokens = if found ~= nil then math.tointeger(tonumber((found:gsub(",", "")))) else nil end
    if tokens ~= nil and tokens >= LEAST_CONTEXT then return tokens end
  end
  return nil
end

--- Lowers `s`'s known context limit after request `r` (reading about `reads` tokens) is refused as too long. Uses the
--- limit named in the refusal, or estimates `reads` plus half of `r`'s `max_tokens` when none is named. Estimates
--- apply to summaries, and to replies only when no limit was known. The local count may be too low, so a summary
--- helps more than underestimating the context. A named limit lasts while the session keeps this model, unless a
--- later estimate lowers it. An estimate lasts for the turn. Returns whether the limit was lowered.
local function learn_refused(s: Agent.Session, r: Sessions.Request, reads: integer): boolean
  if not says_too_long(r) then return false end
  local named = context_named(r)
  if named == nil and s.context ~= nil and r.summary ~= true then return false end
  local context = named or math.max(reads + r.max_tokens // 2, LEAST_CONTEXT)
  if context >= (s.context or math.maxinteger) then return false end
  -- When no limit is named, the next turn queries the API again.
  s.context, s.context_of = context, if named ~= nil then model_of(s) else nil end
  return true
end

--- Maximum output tokens requested after the provider refuses a larger reply due to remaining credit. Providers price
--- the full requested limit even though most replies are much shorter.
local CHEAP_TOKENS <const> = 8000
--- Minimum output tokens requested when scaling down for remaining credit. Fewer tokens do not let a turn make
--- progress.
local LEAST_CHEAP <const> = 2000

--- Lowers `s`'s output token limit for this turn after `r` is refused for insufficient credit. Caps the limit at the
--- count named in the refusal (`You requested up to 32000 tokens, but can only afford 6174`) and [`CHEAP_TOKENS`].
--- Returns whether the new limit is lower than `r` requested.
local function learn_afford(s: Agent.Session, r: Sessions.Request): boolean
  if r.status ~= 402 then return false end
  local named = (r.reply or ""):match("can only afford (%d+)")
  local most = math.min(CHEAP_TOKENS, (if named ~= nil then math.tointeger(tonumber(named)) else nil end) or CHEAP_TOKENS)
  if most < LEAST_CHEAP or most >= r.max_tokens then return false end
  s.affordable = most
  return true
end

--- Asks the model to summarize `s`'s conversation in a separate request ([`Provider.summary`]). The summary covers
--- the messages before `cut` and any prior summary, and is saved as a message that future requests send in their
--- place, even across processes. The request is recorded and counted against the budget, but not as a turn. Returns
--- the outcome, and a failure if the summary could not be saved.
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
  -- An unanswered or interrupted request says nothing about how much it covered.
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
    -- Keep a compaction block written by the API as is; the API does not accept any other form back.
    if block ~= nil and block["type"] == "compaction" and block["content"] is string then
      summary = item
    end
  end
  local summed = table.concat(words, "\n")
  -- A refusal does not contain a summary.
  local whole = reply["stop_reason"] ~= "max_tokens" and reply["stop_reason"] ~= "refusal"
  if summary == nil and whole and summed:match("^%s*$") == nil then
    summary = { type = "compaction", content = summed }
  end
  if summary == nil then return "cut off", nil end
  local added, why = add(s, { role = "assistant", carried = #s.messages - cut + 1,
    content = Json.array({ summary }) }, asked.served)
  if not added then return "unkept", why end
  s.summary_failures, s.refused = 0, false
  -- The token count from before the summary does not match what the next request reads.
  s.read, s.read_to = nil, nil
  return "came", nil
end

--- Returns whether `s`'s next request (reading `reads` tokens) leaves less than `room` tokens of context for the
--- reply, or the last request was refused.
local function overfull(s: Agent.Session, reads: integer, room: integer): boolean
  local context = s.context
  return s.refused or (context ~= nil and reads + room > context)
end

--- Returns the first message index to exclude from a summary ([`cut_of`]) if `s`'s conversation should be summarized
--- before the next request, or nil. Summarizes when the next request would exceed [`Compaction.at`] or was refused as
--- too long.
local function crowded(s: Agent.Session): integer?
  -- A single message has no earlier conversation to summarize.
  if #s.messages < 2 then return nil end
  local most, reads, at = Compaction.at(s.provider.compact_at, s.context, s.price_step), to_read(s), s.compacted_at
  if reads < most and not s.refused then return nil end
  -- Right after a summary, summarize again only if the request would not fit.
  if at == #s.messages and not overfull(s, reads, LEAST_TOKENS) then return nil end
  local found = cut_of(s, reads)
  if found == nil then return nil end
  local cut, before = found.at, found.covers
  -- When `cut` is at or before the message after the last summary, a new summary covers that summary and the steps it
  -- left out. If those steps are small, it would mostly repeat the old summary.
  local little = at ~= nil and cut <= at + 1 and tokens_between(s, unsummed_from(s), cut - 1) < most // 4
  -- If the summary would cover only a small share of the request (because the system prompt, tools, or newest step
  -- dominate), it saves little and would trigger on every step. In that case, summarize only if the request would not
  -- fit. After failed summaries, lower the threshold so smaller summaries qualify sooner.
  if before >= ((most // 2) >> math.min(s.summary_failures, 16)) and not little then return cut end
  return if overfull(s, reads, reply_tokens(s, MAX_TOKENS, 0)) then cut else nil end
end

--- Loads the last request's token count for a resumed session `s` from its database.
local function learn_read(s: Agent.Session)
  local db, id = s.db, s.id
  if s.read ~= nil or db == nil or id == nil then return end
  local last = Sessions.last_read(db, id)
  -- Ignore counts from before the last summary, because those messages are not sent.
  if last ~= nil and last.seq <= #s.messages and last.seq >= (s.compacted_at or 0) then
    s.read, s.read_to = last.tokens, last.seq
  end
end

local function loop(s: Agent.Session): (true) | (nil, Failure)
  local spent: Spent = { tokens = 0, cost = 0.0, turns = 0, started = Clock.monotonic_ns() }
  local budget = s.budget
  local most_seconds = if budget ~= nil then budget.seconds else nil end
  -- Treat a budget too large to fit in integer nanoseconds as unlimited.
  local deadline = if most_seconds ~= nil and most_seconds < 2 ^ 32 then spent.started + math.floor(math.max(most_seconds, 0) * 1e9) else nil end
  -- Consecutive replies with a broken tool call; past a few, the model is stuck.
  local broken_replies = 0
  -- Stops asking for summaries this turn after one fails, because each costs about as much as a normal request.
  local summary_failed = false
  -- Whether a summary was cut off this turn.
  local cut_off_before = false
  -- Retries sent only to ask for fewer tokens.
  local shorter = 0
  -- Consecutive retries sent with fewer output tokens to fit remaining credit.
  local cheaper = 0
  -- Whether the last request was retried after its reply failed before any piece arrived.
  local sent_again = false
  -- Whether the last reply's tool calls ran and their results are saved.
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
      -- Resuming from a pause does not count as a retry of a failed turn.
      local marked, mark_why = mark(s, s.restarts - 1, false)
      if not marked then return nil, mark_why end
      return nil, Failure.new("the turn is paused")
    end
    -- Budget failure reason if the upcoming summary spends the budget.
    local summary_over: string? = nil
    local cut = if summary_failed then nil else crowded(s) end
    while cut ~= nil do
      local context = s.context
      local outcome, unkept = sum_up(s, spent, cut)
      if unkept ~= nil then return nil, unkept end
      if stopped(s) then return stop(s) end
      local next_cut = crowded(s)
      -- If the summary spends the budget, allow one final request unless it needs another summary to fit.
      summary_over = spent_why(s, spent)
      if summary_over ~= nil and (outcome ~= "came" or next_cut ~= nil) then
        s.spent = true
        return fail(s, summary_over .. (if outcome == "came" then "; the conversation needs one more summary"
          else "; the summary of the conversation failed" end))
      end
      if outcome ~= "came" then
        -- A refused summary costs nothing, so retrying with fewer messages or fewer tokens may fit. A cut-off summary
        -- is worth one retry only when nothing else can be sent.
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
        -- A refused request costs nothing and may fit after summarizing more of the conversation, or with a shorter
        -- reply if there is nothing to summarize.
        local again = not summary_failed and crowded(s) ~= nil
        if not again and less and shorter < SHORTER_MOST then
          again, shorter = true, shorter + 1
        end
        if again then
          local _, _ = keep_request(s, request)
          continue
        end
      end
      -- A request refused for remaining credit also costs nothing, and a shorter reply may be affordable.
      if summary_over == nil and cheaper < SHORTER_MOST and not stopped(s) and learn_afford(s, request) then
        cheaper = cheaper + 1
        local _, _ = keep_request(s, request)
        continue
      end
    end
    spend(spent, request)
    if reply == nil then
      -- Keep the partial reply the user saw before stopping as the model's message.
      local read = if stopped(s) and not closing(s) then String.trim(table.concat(words)) else "" end
      if read ~= "" then
        local added, add_why = add(s, { role = "assistant", content = Json.array({ { type = "text", text = read } }) }, request.served)
        if not added then return nil, add_why end
        request.seq = #s.messages
        tell(s, { kind = "text", text = read, calls = true, streamed = true })
      end
      local _, _ = keep_request(s, request)
      if stopped(s) then return stop(s) end
      if summary_over ~= nil then
        -- This was the one final request allowed past the budget; send no more this turn.
        s.spent = true
        return fail(s, summary_over .. "; its last request failed: " .. tostring(why))
      end
      -- A 200 reply that fails before emitting any piece (text, tool call, or Messages API thinking) showed and ran
      -- nothing, so retrying the same request often succeeds.
      -- One whose connection was reset is asked again even after its first words.
      local reset = Streamed.was_reset(why)
      if (reset or (request.status == 200 and request.first_ms == nil)) and not sent_again and spent_why(s, spent) == nil then
        sent_again = true
        if #words > 0 then tell(s, { kind = "delta", text = "\n\n", index = 0 }) end
        continue
      end
      return nil, why
    end
    s.refused, sent_again, cheaper = false, false, 0
    local content, _ = Json.to_array(reply["content"])
    local said = Json.array(content or {})
    -- An empty reply is not a turn: the API rejects an empty assistant message.
    if #said > 0 then
      local answer: mut {string: Json.Value} = { role = "assistant", content = said }
      -- A provider's own record of the model's reasoning (OpenRouter's, OpenAI's, Google's), kept to send back with the message.
      local thought = reply["reasoning_details"]
      if thought ~= nil then
        -- Store the model that wrote it so another model does not receive it.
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
    -- Ignore a reply that reports no usage instead of treating the conversation as empty.
    if input_tokens ~= nil and input_tokens + (request.cache_read or 0) + (request.cache_write_5m or 0) +
        (request.cache_write_1h or 0) > 0 then
      s.read = input_tokens + (request.cache_read or 0) + (request.cache_write_5m or 0) +
        (request.cache_write_1h or 0) + (request.output_tokens or 0)
      s.read_to = #s.messages
    end
    -- Keep request usage when possible, but let the turn continue if saving fails.
    local _, _ = keep_request(s, request)
    local results: mut {Json.Value} = {}
    local beside: mut {Json.Value} = {}
    local sent: mut {string} = {}
    local halted = false
    -- Why a result could not be kept, which ends the turn.
    local failed: Failure? = nil
    -- Reason the budget stopped the turn, when the budget stopped it rather than the user.
    local spent_reason: string? = nil
    local calls = false
    -- Reply text given by a snippet through Host.reply; ends the turn as the model's reply.
    local reply_given: string? = nil
    -- Calls with malformed input (for example, cut off by max_tokens), keyed by id. Each is reported to the model
    -- instead of run.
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
        tell(s, { kind = "text", text = said_text, calls = calls, streamed = #words > 0 })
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
          -- Return a result anyway: the API rejects a tool call without a result.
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
          tell(s, { kind = "result", id = call_id, name = called, result = result })
          results[#results + 1] = { type = "tool_result", tool_use_id = call_id, content = result.text, is_error = true }
        else
          local called = if name is string then name else "?" end
          local input, _ = Json.to_object(block["input"])
          local given = input or {}
          tell(s, { kind = "tool", id = call_id, name = called, input = given })
          -- A tool that runs past the turn's time is stopped as the user stops one.
          local asking = function(): boolean return stopped(s) or spent_why(s, spent) ~= nil end
          -- Tools restricted to code cannot be called by the model: they are not offered, so treat them as not found.
          local listed = Tools.find(s.tools, called)
          local tool = if listed ~= nil and Tools.for_model(listed) then listed else nil end
          local paths = tool and tool.paths
          local touched: {Tools.Touch} = {}
          local reason: string? = nil
          if paths ~= nil and (s.before ~= nil or s.auto ~= nil or s.after ~= nil) then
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
              guard = if s.before == nil and s.auto == nil then nil else function(host: string, args: Tools.Object): string?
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
          tell(s, { kind = "result", id = call_id, name = called, result = result })
          -- The API accepts only text in an error result, so attach its images after the results.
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
    -- After a stop, the messages stay with the caller for the next turn.
    if #results > 0 and not halted and not s.stopped and failed == nil then
      for _, t in ipairs(steering(s)) do
        sent[#sent + 1] = t
      end
    end
    for _, t in ipairs(sent) do
      results[#results + 1] = { type = "text", text = t }
    end
    -- Omit the warning when the budget is already spent: the turn ends next, so a later prompt would see a stale
    -- note.
    local near = if #results > 0 and not halted and spent_why(s, spent) == nil then nearly_spent(s, spent) else nil end
    if near ~= nil then results[#results + 1] = { type = "text", text = near } end
    -- Record every tool call result before stopping so the session stays valid for the API.
    if #results > 0 then
      local answers: Json.Value = { role = "user", content = Json.array(results) }
      local added, add_why = add(s, answers)
      if not added then
        -- Keep the results in memory anyway so the conversation stays valid for the API.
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
    -- A snippet gave the answer through Host.reply: record it as the model's reply without making another request.
    -- Skip this if the user sent a message meanwhile so the model reads it next.
    if reply_given ~= nil and #sent == 0 then
      local added, add_why = add(s, { role = "assistant", content = Json.array({ { type = "text", text = reply_given } }) })
      if not added then return nil, add_why end
      tell(s, { kind = "text", text = reply_given, calls = false, streamed = false })
      return finish(s)
    end
    local stop_reason = reply["stop_reason"]
    if stop_reason == "refusal" then return fail(s, "the model refused") end
    -- If max_tokens cut off a tool call, report it to the model so it can retry and continue the turn.
    if stop_reason == "max_tokens" and next(bad_calls) == nil then
      return fail(s, "the reply ran past max_tokens" ..
          (if s.affordable == request.max_tokens then ", which a refusal for the credit left lowered to " ..
              tostring(s.affordable) else "" end))
    end
    calls_ran = #results > 0
    if not calls_ran then
      if stopped(s) then return stop(s) end
      -- Messages the user sent while the model was writing continue the turn.
      local more = steering(s)
      if #more == 0 then return finish(s) end
      local added, add_why = add(s, { role = "user", content = table.concat(more, "\n\n") })
      if not added then return nil, add_why end
    end
  end
end

--- Adds `text` to `s` as a user message and runs the loop until the model ends its turn.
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
  -- Put the budget in the turn's message, not the system prompt, so the prompt cache stays valid across budget
  -- changes. Order the blocks as text, attachments, then budget, because the session list displays the first block.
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

--- Returns whether the last turn of `s` is unfinished.
local function unfinished(s: Agent.Session): boolean
  local last, _ = Json.to_object(s.messages[last_said(s)])
  return last ~= nil and last["role"] == "user" and not s.ended
end

--- Resumes the unfinished turn of `s`, at most `RESTARTS` times per turn.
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

--- Clears `s` so the next request sends no prior messages, while keeping the history.
local function clear(s: Agent.Session): (true) | (nil, Failure)
  if #s.messages == 0 or cleared(s.messages[#s.messages]) then return true end
  local added, why = add(s, { role = "assistant", content = Json.array({ { type = "clear" } }) })
  if not added then return nil, why end
  -- Reset per-conversation state from earlier requests.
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
  local ends = s.provider.close
  if ends ~= nil then ends() end
end

--- The agent created by [`Agent.new`]: holds [`Agent.Session`]'s fields and delegates each method to the function of
--- the same name above.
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

--- Returns the servers of `set` in order, or an empty list if `set` is nil.
local function servers_of(set?: AgentMcp.Set): {AgentMcp.Server}
  local out: mut {AgentMcp.Server} = {}
  if set == nil then return out end
  for _, name in ipairs(set.names) do
    out[#out + 1] = assert(set.servers[name])
  end
  return out
end

--- Returns a new agent from `options`, storing the session in `options.db` if set. Tool calls in a stored session
--- that have no results are not settled here: call `settle` before the next prompt.
---
---     local agent = Agent.new({ sign = sign, cwd = "/src", effort = "low", system = "Be brief." })
---     print(agent.model, agent.effort) -- claude-opus-5-6  low
function Agent.new(options: Agent.Options): Agent.Session
  local held = Array.copy(options.messages or {})
  local compacted_at: integer? = nil
  local sounds = false
  -- True if the last stored assistant reply came after the last clear.
  local replied = true
  for i, m in ipairs(held) do
    local message = Json.object_of(m)
    if message ~= nil and begins_anew(message) then compacted_at = i end
    if cleared(m) then
      replied = false
    elseif message ~= nil and message["role"] == "assistant" then
      replied = true
    end
    -- Ignore audio from before a clear, as no request sends it.
    sounds = not cleared(m) and (sounds or Attachment.holds_audio({ m }))
  end
  local tools = Array.copy(options.tools or Tools.all())
  local model = options.model or Models.id("opus")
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
    on = nil, before = options.before, after = options.after, judge = options.judge, auto = options.auto, on_failed = nil, steering = nil, stopping = nil, closing = nil, request = options.request,
    pausing = options.pausing, paused = false, last_reply = if replied then nil else "" end,
    sent_ns = nil, read = nil, read_to = nil, context = nil, price_step = nil, no_images = nil, context_of = nil,
    compacted_at = compacted_at, holds_audio = sounds, summary_failures = 0, refused = false, affordable = nil, drops_thinking = false,
    budget = options.budget,
  }
  return agent
end

return Agent
