--- @public
--- Chooses the model that answers, its provider and its credential. [`Choice.backend`] does it for each program that has an
--- agent, from a name such as `opus`, `gpt-6-luna` or `anthropic/claude-haiku-5.5` ([`cosmic.agent.models`] lists the short
--- names):
---
---     local on = assert(Choice.backend(Env.get, { model = "sonnet" }))
---     local agent = Agent.new({ provider = on.provider, model = on.model, sign = on.sign, base_url = on.base_url, cwd = "." })
---
--- It also stores the default model set by `cosmic agent model` for runs without `--model`. It is saved as
--- the line `agent: model NAME` in the `settings` file beside the keys ([`cosmic.agent.keys`]). The name uses the same
--- form as `--model`, so `opus` continues to track the latest Opus.
---
---     local path = assert(Choice.path(Env.get))
---     assert(Choice.keep(path, "haiku"))
---     local name, why = Choice.read(path)
---     assert(name ~= nil, why)
---     print(if name is string then name else "none" end)
---
--- A socket of the machine named `agent-NAME` ([`cosmic.machine`]) is a provider of its own, NAME: what listens there
--- takes the Messages API, and its models are `NAME/MODEL`, such as `team/default`. It can be an agent that runs its
--- tools on its own server, and sends its calls as blocks that the agent shows and does not run
--- ([`cosmic.agent.stream`]).
---
--- Such a server keeps the conversation itself, so the agent never sums it up. A reply can end with the server's own
--- state, as `reasoning_details` = `{NAME: STATE}` in the `delta` of its `message_delta`: the agent keeps it with the
--- message. Each request then has the whole conversation and `resume` = `{state = STATE, after = N}`, the state of the
--- last reply that has one and the number of messages after that reply. A request without `resume` starts a
--- conversation. Each request of a session that the agent keeps also has `conversation`, the same id for each of them
--- (as OpenRouter's `session_id`), so that the first requests of two conversations are not taken for one.

local Anthropic = require("cosmic.agent.anthropic")
local Antigravity = require("cosmic.agent.antigravity")
local type Auth = require("cosmic.agent.auth")
local ClaudeCode = require("cosmic.agent.claude_code")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Gemini = require("cosmic.agent.gemini")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Keys = require("cosmic.agent.keys")
local Machine = require("cosmic.machine")
local Models = require("cosmic.agent.models")
local Net = require("cosmic.net")
local OpenAI = require("cosmic.agent.openai")
local OpenRouter = require("cosmic.agent.openrouter")
local type Program = require("cosmic.agent.program")
local Provider = require("cosmic.agent.provider")
local Retold = require("cosmic.agent.retold")
local String = require("cosmic.string")

local record Choice
  --- Where a conversation goes, and what signs it. Its fields are those of [`cosmic.agent.Options`].
  record Backend
    --- What makes each request and reads the reply.
    provider: Provider
    --- The model, as the provider names it.
    model: string
    --- What signs each request.
    sign: Auth.Sign
    --- The API's root.
    base_url: string
  end

  --- What [`Choice.backend`] chooses from. Each field may be left out.
  record Wanted
    --- The provider. If nil, COSMIC_AGENT_PROVIDER or the name of the model says it.
    provider?: string
    --- The model that was asked for.
    model?: string
    --- The model of the session that goes on, for when no other is asked for.
    kept?: string
    --- The provider when nothing above says one; the first with a credential ([`Choice.signed`]) if nil.
    otherwise?: string
  end
end

--- What the environment says of one provider.
local record Api
  provider: Provider
  base_url: function(env: function(string): string?): string
  sign: function(env: function(string): string?): (Auth.Sign) | (nil, Failure)
end

local APIS <const>: {string: Api} = {
  anthropic = { provider = Anthropic.provider, base_url = Anthropic.base_url, sign = Anthropic.sign },
  openai = { provider = OpenAI.provider, base_url = OpenAI.base_url, sign = OpenAI.sign },
  gemini = { provider = Gemini.provider, base_url = Gemini.base_url, sign = Gemini.sign },
  openrouter = { provider = OpenRouter.provider, base_url = OpenRouter.base_url, sign = OpenRouter.sign },
}

--- A program that answers in place of an API ([`Models.PROGRAMS`]).
local record Answers
  find: function(env: function(string): string?): (Program.Start) | (nil, Failure)
  provider: function(start: Program.Start): Provider
  sign: Auth.Sign
  --- The names of its models, in words.
  takes: string
end

local PROGRAMS <const>: {string: Answers} = {
  claude = { find = ClaudeCode.find, provider = ClaudeCode.provider, sign = ClaudeCode.sign, takes = "claude/opus, claude/sonnet or claude/haiku" },
  antigravity = { find = Antigravity.find, provider = Antigravity.provider, sign = Antigravity.sign,
    takes = "antigravity/ with helium, neon, carbon, hydrogen, opus or sonnet" },
}

--- The start of the name of a socket that is a provider of its own.
local AGENT <const> = "agent-"

--- Returns the providers that sockets `agent-NAME` of the machine are, by NAME, with the path of each socket.
function Choice.agents(): {string: string}
  local out: mut {string: string} = {}
  for name, path in pairs(Machine.sockets()) do
    if String.starts_with(name, AGENT) and #name > #AGENT then out[name:sub(#AGENT + 1)] = path end
  end
  return out
end

--- Returns the provider of the socket agent `name` at `path`, as the head of this module says.
local function remote(name: string, path: string): Provider
  -- What listens there keeps the conversation: it warms no cache, reports no miss, and sums up nothing.
  local there = Provider.at({ ...Anthropic.provider, name = name, warms = false, diagnoses = false,
    context = function(_: string): Provider.Context? return {} end, compact_at = math.maxinteger }, path)
  local body = there.body
  return { ...there, body = function(input: Provider.Input): {string: Json.Value}
    local out = Retold.copy(body(input))
    local kept, after = Retold.since(input.messages, name)
    if kept ~= nil then out["resume"] = { state = kept, after = #after } end
    if input.session ~= nil then out["conversation"] = input.session end
    return out
  end }
end

--- Returns the models of the socket `agent-NAME` as `NAME/MODEL`, in the order that its `GET /v1/models` gives them
--- (the Messages API's list), or nil and a failure if there is no such socket or it gives no list.
---
---     local names = Choice.models("team") or { "team/default" }
function Choice.models(name: string): ({string}) | (nil, Failure)
  local path = Choice.agents()[name]
  if path == nil then return nil, Failure.new("there is no socket " .. AGENT .. name) end
  local url = (Anthropic.provider.base_url:gsub("^https:", "http:")) .. "/v1/models"
  local got, why = Http.get(url, { timeout_ns = Clock.seconds(10), via = Net.unix(path), max_bytes = 1 << 20 })
  if got == nil then return nil, why end
  if got.status ~= 200 then
    return nil, Failure.new(AGENT .. name .. ": /v1/models gave " .. tostring(got.status))
  end
  local list, bad = Json.decode_object(got.body)
  if list == nil then return nil, bad end
  local out: mut {string} = {}
  for _, item in ipairs(Json.array_of(list["data"]) or {}) do
    local id = (Json.object_of(item) or {})["id"]
    if id is string and id ~= "" then out[#out + 1] = name .. "/" .. id end
  end
  if #out == 0 then return nil, Failure.new(AGENT .. name .. ": /v1/models lists no model") end
  return out
end

--- Returns the provider implied by the form of `name` (for example, maker/model is OpenRouter, claude/model is the
--- Claude Code of [`cosmic.agent.claude_code`], and antigravity/model is the Antigravity of
--- [`cosmic.agent.antigravity`]), or nil if `name` does not identify one.
function Choice.provider(name: string): string?
  if String.starts_with(name, ClaudeCode.PREFIX) then return "claude" end
  if String.starts_with(name, Antigravity.PREFIX) then return "antigravity" end
  local before = name:match("^([^/]+)/")
  if before ~= nil and Choice.agents()[before] ~= nil then return before end
  if name:find("/", 1, true) ~= nil then return "openrouter" end
  local found = Models.find(name)
  if found ~= nil then return found.provider end
  if name:sub(1, 7) == "claude-" then return "anthropic" end
  if name:sub(1, 7) == "gemini-" then return "gemini" end
  return if name:sub(1, 4) == "gpt-" then "openai" else nil end
end

--- Returns whether `name` matches the provider in COSMIC_AGENT_PROVIDER (read via `env`, or overridden by
--- `provider`), if one is set. When using a custom OpenAI API root, any model name is accepted.
function Choice.fits(name: string, env: function(string): string?, provider?: string): boolean
  local named = provider or env("COSMIC_AGENT_PROVIDER") or ""
  if named == "" then return true end
  if named == "openai" and (env("OPENAI_BASE_URL") or "") ~= "" then return true end
  return (Choice.provider(name) or "openai") == named
end

--- Returns the root of the API of `provider`, which a variable of `env` can change, or nil if there is no such provider.
function Choice.base_url(provider: string, env: function(string): string?): string?
  local api = APIS[provider]
  return if api ~= nil then api.base_url(env) else nil end
end

--- Returns the providers that have a credential in `env` or a Unix socket with their name ([`cosmic.machine`]), in the
--- order of [`Keys.PROVIDERS`].
function Choice.signed(env: function(string): string?): {string}
  local out: mut {string} = {}
  local sockets = Machine.sockets()
  for _, name in ipairs(Keys.PROVIDERS) do
    if APIS[name]!.sign(env) ~= nil or sockets[name] ~= nil then out[#out + 1] = name end
  end
  return out
end

--- Returns the words for a model name that no provider takes.
local function unknown(name: string): string
  if name == "" then return "the name of the model is empty" end
  local takes: mut {string} = {}
  for _, provider in ipairs({ "anthropic", "openai", "gemini" }) do
    local names: mut {string} = {}
    for _, one in ipairs(Models.of(provider)) do
      names[#names + 1] = one.name
    end
    takes[#takes + 1] = provider .. " has " .. table.concat(names, ", ") .. " and " ..
      (if provider == "anthropic" then "claude" elseif provider == "openai" then "gpt" else "gemini" end) .. "-..."
  end
  return "no provider has the model " .. name .. ": " .. table.concat(takes, "; ") .. "; openrouter has vendor/name; claude and antigravity have claude/opus and antigravity/helium"
end

--- Returns the provider, the model and the credential for what `wanted` names, or nil and a failure. `env`
--- reads the keys and the roots of the APIs, by the names of their environment variables. A program that keeps its keys
--- elsewhere gives a function that knows them. The last value is true if only the credential is missing.
function Choice.backend(env: function(string): string?, wanted: Choice.Wanted): (Choice.Backend) | (nil, Failure, boolean)
  local function refused(why: string): (nil, Failure, boolean)
    return nil, Failure.new(why), false
  end
  local named = wanted.provider or env("COSMIC_AGENT_PROVIDER")
  if named == "" then named = nil end
  local agents = Choice.agents()
  if named ~= nil and PROGRAMS[named] == nil and APIS[named] == nil and agents[named] == nil then
    return refused("the provider must be anthropic, openai, gemini, openrouter, claude, antigravity or the NAME of a " ..
        "socket agent-NAME, not " .. named)
  end
  local asked, kept = wanted.model, wanted.kept
  local name = asked or kept
  local of = if name ~= nil then Choice.provider(name) else nil end
  if asked == nil and kept ~= nil then
    -- Behind another root, OpenAI's API may serve models by any name.
    local elsewhere = named == "openai" and (env("OPENAI_BASE_URL") or "") ~= ""
    if named ~= nil and of ~= nil and of ~= named and not elsewhere then
      return refused("the session's model " .. kept .. " belongs to the provider " .. of .. ": use that provider, or choose another model")
    end
    if named == nil and of == nil then
      return refused("the session's model " .. kept .. " has no known provider: name the provider too")
    end
  end
  local chosen = named or of or (if name == nil then wanted.otherwise or Choice.signed(env)[1] else nil end) or "anthropic"
  local program = PROGRAMS[chosen]
  if program ~= nil then
    local model = name or Models.FIRST[chosen]!
    if Choice.provider(model) ~= chosen or model == chosen .. "/" then
      return refused(model .. " is not a model of " .. Models.PROGRAMS[chosen]! .. ": use " .. program.takes)
    end
    local start, absent = program.find(env)
    if start == nil then return nil, absent, false end
    return { provider = program.provider(start), model = model, sign = program.sign, base_url = "" }
  end
  local agent = agents[chosen]
  if agent ~= nil and APIS[chosen] == nil then
    local model = name or (chosen .. "/default")
    if Choice.provider(model) ~= chosen or model == chosen .. "/" then
      return refused(model .. " is not a model of " .. chosen .. ": use " .. chosen .. "/MODEL, such as " .. chosen .. "/default")
    end
    local there = remote(chosen, agent)
    return { provider = there, model = model:sub(#chosen + 2), sign = function(): {string: string}
      return {}
    end, base_url = there.base_url }
  end
  local api = APIS[chosen]
  if api == nil then return refused("there is no provider " .. chosen) end
  local model = name or Models.FIRST[chosen]!
  if chosen == "openrouter" and model:find("/", 1, true) == nil then
    return refused(model .. " is not a model of OpenRouter: use vendor/name, such as " .. Models.FIRST["openrouter"]! ..
        " (https://openrouter.ai/models)")
  end
  if chosen == "anthropic" and asked ~= nil and of ~= "anthropic" then
    return refused(if of ~= nil then "the model " .. asked .. " belongs to the provider " .. of .. ", not anthropic" else unknown(asked) end)
  end
  local socket = Machine.sockets()[chosen]
  local sign, unsigned = api.sign(env)
  if sign == nil and socket == nil then return nil, unsigned, true end
  -- The root of one provider may serve a model whose name is a short one of another.
  local short = Models.find(model)
  if short ~= nil and short.provider == chosen then model = short.model end
  if socket ~= nil then
    -- What listens there can add a key itself.
    local there = Provider.at(api.provider, socket)
    return { provider = there, model = model, sign = sign or function(): {string: string}
      return {}
    end, base_url = there.base_url }
  end
  return { provider = api.provider, model = model, sign = assert(sign), base_url = api.base_url(env) }
end

--- Returns the path to the settings file beside [`Keys.path`], or nil if [`Keys.path`] returns nil.
function Choice.path(env: function(string): string?): string?
  local keys = Keys.path(env)
  return if keys == nil then nil else Fs.dirname(keys) .. "/settings" end
end

--- Returns whether `name` is a valid model name: not a command-line option and containing no terminal control
--- characters.
local function is_name(name: string): boolean
  return #name <= 200 and name:find("^%w[%w%-._~:/]*$") ~= nil
end

--- Returns the contents of `path`, or "" if the file does not exist.
local function text_of(path: string): (string) | (nil, Failure)
  local status, why = Fs.status(path)
  if status == nil then return nil, why end
  if status.stat == nil then return "" end
  return Fs.read(path)
end

--- Returns the model that `line` of the settings file names, or nil if it is another line. A trailing comment starts
--- with a `#` between spaces.
local function model_in(line: string): string?
  local bare = (line .. " "):gsub("%s#%s.*$", " ")
  local name = bare:match("^%s*agent%s*:%s*model%s+(.*)$")
  return if name ~= nil then String.trim(name) else nil end
end

--- Returns `text` with its model set to `name`, or without one if `name` is nil. The first line that names a model
--- keeps its place and its comment, and later ones are removed. Other lines stay unchanged.
local function with_model(text: string, name?: string): string
  local wanted = if name ~= nil then "agent: model " .. name else nil end
  local lines: mut {string} = {}
  for line in String.lines(text) do
    if model_in(line) == nil then
      lines[#lines + 1] = line
    elseif wanted ~= nil then
      lines[#lines + 1] = wanted .. ((line .. " "):match("(%s+#%s.-)%s*$") or "")
      wanted = nil
    end
  end
  if lines[#lines] == "" then lines[#lines] = nil end
  if wanted ~= nil then lines[#lines + 1] = wanted end
  return if #lines == 0 then "" else table.concat(lines, "\n") .. "\n" end
end

--- Returns the model name from `path`, or false if none is set. Returns nil and a failure if the file cannot be read
--- or holds an invalid model name.
function Choice.read(path: string): (string | false) | (nil, Failure)
  local text, why = text_of(path)
  if text == nil then return nil, why end
  local name: string? = nil
  for line in String.lines(text) do
    -- The last line that names a model counts.
    name = model_in(line) or name
  end
  if name == nil then return false end
  if not is_name(name) then
    return nil, Failure.new("the line agent: model of " .. path .. " does not hold the name of a model")
  end
  return name
end

--- Saves `name` as the default model in `path`, or removes the setting if `name` is nil. Other lines in the file are
--- preserved.
function Choice.keep(path: string, name?: string): (true) | (nil, Failure)
  if name ~= nil and not is_name(name) then return nil, Failure.new("not the name of a model") end
  local text, why = text_of(path)
  if text == nil then return nil, why end
  local now = with_model(text, name)
  if now == text then return true end
  local made, made_why = Fs.mkdirs(Fs.dirname(path), 0x1c0)
  if made == nil then return nil, made_why end
  -- The user may store the file behind a symlink or with custom permissions.
  local status, status_why = Fs.status(path)
  if status == nil then return nil, status_why end
  if status.stat == nil then
    local link, _ = Fs.readlink(path)
    if link ~= nil then
      return nil, Failure.new(path .. " is a link to " .. link .. ", which is not there")
    end
    return Fs.save(path, now, 0x180)
  end
  local real, real_why = Fs.absolute(path)
  if real == nil then return nil, real_why end
  return Fs.save(real, now, status.stat.mode & 0x1ff)
end

return Choice
