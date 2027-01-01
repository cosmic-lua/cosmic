--- Answers a conversation of [`cosmic.agent.srv`] with the API of a model, for [`cosmic.agent.loop`]. The loop is
--- that of [`cosmic.agent`], and what it does becomes lines of the log, as those of an agent service
--- ([`cosmic.agent.service`]).

local Agent = require("cosmic.agent")
local AgentService = require("cosmic.agent.service")
local Attachment = require("cosmic.agent.attachment")
local Choice = require("cosmic.agent.choice")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Linked = require("cosmic.agent.linked")
local Rand = require("cosmic.rand")
local Sessions = require("cosmic.agent.sessions")
local type Sqlite = require("cosmic.sqlite")
local type Tools = require("cosmic.agent.tools")

local record ApiAnswers
  --- One text for the agent, and what the conversation does for its answer.
  record Turn
    --- The text.
    text: string
    --- The database and the id of the conversation. The messages are read from there, and kept there.
    db: Sqlite.Handle
    id: string
    --- The model, its key and its tools.
    options: Agent.Options
    --- Adds a line to the log: its kind, and the name and the value of each field.
    says: function(kind: string, fields: {{Json.Value}})
    --- Called when a message is in the database, with all words of the agent so far.
    stored: function()
    --- Returns the texts that came meanwhile, and that the model gets now.
    steers: function(): {string}
    --- Returns true if the answer must end.
    stopped: function(): boolean
    --- Returns the bytes of a file of the conversation, or false if there is none.
    read: function(name: string): (string | false) | (nil, Failure)
    --- Keeps a file of the conversation.
    write: function(name: string, bytes: Codec.Bytes): (true) | (nil, Failure)
    --- What the answers before this one learned of the model. This one adds to it.
    learned: Learned
  end

  --- What an agent finds out by its requests, as [`Agent.Session`] has it.
  record Learned
    mut context?: integer
    mut context_of?: string
    mut price_step?: integer
    mut no_images?: boolean
    mut drops_thinking?: boolean
  end
end

--- Returns the name that [`Choice.backend`] has for the setting `model`, or nil if an agent service answers that one. The
--- models of OpenRouter have a slash, as those of a service, so `openrouter/` is before their names.
function ApiAnswers.model(model: string): string?
  local routed = model:match("^openrouter/(.+/.+)$")
  if routed ~= nil then return routed end
  if model:find("/", 1, true) ~= nil or Choice.provider(model) == nil then return nil end
  return model
end

--- Returns what [`Agent.new`] takes for the model `name` in the folder `cwd`, with the key that the environment has. Returns
--- nil and a Failure if there is no key.
function ApiAnswers.options(name: string, cwd: string): (Agent.Options) | (nil, Failure)
  local on, why = Choice.backend(Env.get, { provider = Choice.provider(name), model = name })
  if on == nil then return nil, why end
  return { provider = on.provider, model = on.model, sign = on.sign, base_url = on.base_url, cwd = cwd, commands = true }
end

--- Returns the images that the text of `turn` links.
local function images_of(turn: ApiAnswers.Turn): ({Attachment.Item}) | (nil, Failure)
  local out: mut {Attachment.Item} = {}
  for _, name in ipairs(Linked.names(turn.text)) do
    local bytes, unread = turn.read(name)
    if bytes == nil then return nil, unread end
    if bytes ~= false then
      local image, why = Attachment.new(bytes, "image")
      if image == nil then return nil, Failure.about(why, "files/" .. name) end
      out[#out + 1] = image
    end
  end
  return out
end

--- Keeps the images of `result` as files of the conversation, and returns it with their links.
local function linked(turn: ApiAnswers.Turn, result: Tools.Result): Tools.Result
  local text = result.text
  for _, image in ipairs(result.images or {}) do
    local id, why = Rand.id()
    if id ~= nil then
      local name = id .. "." .. (image.media_type:match("^image/(%w+)$") or "bin")
      local kept, unkept = turn.write(name, image.data)
      if kept ~= nil then
        text = text .. "\n" .. Linked.link(name)
        continue
      end
      why = unkept
    end
    text = text .. "\n[image: " .. tostring(why) .. "]"
  end
  return { ...result, text = text }
end

--- Returns the function that puts each event of the agent in the log, one that says that what comes next answers another
--- text, and one that puts in the log what all requests used.
local function teller(turn: ApiAnswers.Turn): function(event: Agent.Event), function(), function(context?: integer)
  -- Whether this answer has words already, and the block of the last ones.
  local spoke = false
  local block: integer? = nil
  -- What the requests used, by the model, and the models in the order in which they came.
  local used: mut {string: AgentService.Usage} = {}
  local models: mut {string} = {}
  -- The model of the last request, and the tokens that this request read and wrote.
  local last, held = "", 0
  local function say(text: string)
    if text == "" then return end
    spoke = true
    turn.says("reply", { { "text", text } })
  end
  local function hears(event: Agent.Event)
    if event.kind == "delta" then
      if spoke and block ~= event.index then say("\n\n") end
      block = event.index
      say(event.text)
    elseif event.kind == "text" then
      if event.streamed ~= true then
        if spoke then say("\n\n") end
        say(event.text)
      end
    elseif event.kind == "message" then
      block = nil
      turn.stored()
    elseif event.kind == "tool" then
      turn.says("call", { { "id", event.id }, { "name", event.name }, { "input", event.input } })
    elseif event.kind == "result" then
      turn.says("result", { { "id", event.id }, { "text", event.result.text }, { "is_error", event.result.is_error } })
    elseif event.kind == "request" then
      local request = event.request
      if request.output_tokens == nil then return end
      local model = request.served or request.model
      local before = used[model]
      if before == nil then models[#models + 1] = model end
      local found: AgentService.Usage = before or { model = model, cost_usd = 0 }
      local cost = request.cost
      last = model
      held = (request.input_tokens or 0) + (request.cache_read or 0) + (request.cache_write_5m or 0) + (request.cache_write_1h or 0) + (request.output_tokens or 0)
      used[model] = { model = model, input = (found.input or 0) + (request.input_tokens or 0), output = (found.output or 0) + (request.output_tokens or 0),
        cache_read = (found.cache_read or 0) + (request.cache_read or 0),
        cache_write = (found.cache_write or 0) + (request.cache_write_5m or 0) + (request.cache_write_1h or 0),
        cost_usd = if cost ~= nil and found.cost_usd ~= nil then found.cost_usd! + cost else nil end }
    end
  end
  return hears, function() spoke = false end, function(context?: integer)
    for _, model in ipairs(models) do
      turn.says("usage", AgentService.usage_fields({ ...used[model]!, context = context, held = if model == last and held > 0 then held else nil end }))
    end
  end
end

--- Returns the agent that goes on with the conversation `id` of `db`.
local function agent_of(options: Agent.Options, db: Sqlite.Handle, id: string): (Agent.Session) | (nil, Failure)
  local loaded, unread = Sessions.load(db, id)
  if loaded == nil then return nil, unread end
  return Agent.new({ ...options, db = db, id = id, messages = loaded.messages, restarts = loaded.restarts, ended = loaded.ended })
end

--- Has the agent answer the text of `turn`. Returns nil and a Failure if it does not end its answer.
function ApiAnswers.answer(turn: ApiAnswers.Turn): (true) | (nil, Failure)
  local images, unread = images_of(turn)
  if images == nil then return nil, unread end
  local agent, why = agent_of(turn.options, turn.db, turn.id)
  if agent == nil then return nil, why end
  -- This program can have ended while a tool ran.
  local settled, unsettled = agent:settle()
  if settled == nil then return nil, unsettled end
  local learned = turn.learned
  agent.context, agent.context_of, agent.price_step = learned.context, learned.context_of, learned.price_step
  agent.no_images, agent.drops_thinking = learned.no_images, learned.drops_thinking == true
  local hears, begins, uses = teller(turn)
  agent.on, agent.stopping = hears, turn.stopped
  agent.steering = function(): {string}
    local texts = turn.steers()
    if #texts > 0 then begins() end
    return texts
  end
  agent.after = function(call: Agent.Call, result: Tools.Result): Tools.Result?
    return if call.caller == "model" and result.images ~= nil then linked(turn, result) else nil end
  end
  local done, failed = agent:prompt(turn.text, images)
  uses(agent.context)
  learned.context, learned.context_of, learned.price_step = agent.context, agent.context_of, agent.price_step
  learned.no_images, learned.drops_thinking = agent.no_images, agent.drops_thinking
  if done == nil then return nil, failed end
  return true
end

--- Has the model of the next text know nothing of what was said before in the conversation `id` of `db`.
function ApiAnswers.clear(db: Sqlite.Handle, id: string): (true) | (nil, Failure)
  -- No request goes out, so there is nothing to sign.
  local agent, why = agent_of({ sign = function(): {string: string} return {} end, cwd = "/", tools = {}, system = "", where = "" }, db, id)
  if agent == nil then return nil, why end
  return agent:clear()
end

return ApiAnswers
