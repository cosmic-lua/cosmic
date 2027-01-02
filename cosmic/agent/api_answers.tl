--- The module that answers a conversation of [`cosmic.agent.srv`] with the API of a model ([`cosmic.agent.runner`]). The loop is
--- that of [`cosmic.agent`].

local Agent = require("cosmic.agent")
local AgentMcp = require("cosmic.agent.mcp")
local Attachment = require("cosmic.agent.attachment")
local Choice = require("cosmic.agent.choice")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Linked = require("cosmic.agent.linked")
local Poll = require("cosmic.poll")
local Prompt = require("cosmic.agent.prompt")
local type Runner = require("cosmic.agent.runner")
local Sessions = require("cosmic.agent.sessions")
local type Sqlite = require("cosmic.sqlite")
local Tools = require("cosmic.agent.tools")
local Worker = require("cosmic.agent.worker")

local record ApiAnswers
  --- What [`ApiAnswers.runner`] takes.
  record Options
    --- The database of the conversations. The messages are read from there, and kept there.
    db: Sqlite.Handle
    --- The folder of a conversation with no setting `dir`.
    cwd: string
    --- As [`Files.Options.api`], [`Files.Options.tools`] and [`Files.Options.worker`].
    api?: function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
    tools?: {Tools.Tool}
    worker?: function(): Worker.Set
    --- As [`Files.Options.keeps`].
    keeps?: boolean
  end

  --- What the answers of one conversation have in common.
  record Kept
    --- The model and the folder that `made` is for.
    model: string
    dir: string
    made: Agent.Options
    --- What runs the snippets, once an answer needed it.
    mut worker?: Worker.Set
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

--- Returns the name that [`Choice.backend`] has for the setting `model`, or nil if another module answers that one. The
--- models of OpenRouter have a slash, as those of the other modules, so `openrouter/` is before their names.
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
local function images_of(turn: Runner.Turn): ({Attachment.Item}) | (nil, Failure)
  local out: mut {Attachment.Item} = {}
  for _, name in ipairs(Linked.names(turn.text)) do
    local bytes, unread = turn:read_file(name)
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
local function linked(turn: Runner.Turn, result: Tools.Result): Tools.Result
  local text = result.text
  for _, image in ipairs(result.images or {}) do
    local link, why = turn:keep_image(Attachment.block(image))
    text = text .. "\n" .. (if link ~= nil then link else "[image: " .. tostring(why) .. "]" end)
  end
  return { ...result, text = text }
end

--- Returns the function that puts each event of the agent in the log, one that says that what comes next answers another
--- text, and one that puts in the log what all requests used. If a line cannot be written, [`Runner.Turn.stopped`] ends the answer.
local function teller(turn: Runner.Turn): function(event: Agent.Event), function(), function(context?: integer)
  -- Whether this answer has words already, and the block of the last ones.
  local spoke = false
  local block: integer? = nil
  -- What the requests used, by the model, and the models in the order in which they came.
  local used: mut {string: Runner.Usage} = {}
  local models: mut {string} = {}
  -- The model of the last request, and the tokens that this request read and wrote.
  local last, held = "", 0
  local function say(text: string)
    if text == "" then return end
    spoke = true
    local _, _ = turn:reply(text)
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
      turn:stored()
    elseif event.kind == "tool" then
      local _, _ = turn:call(event.id, event.name, event.input)
    elseif event.kind == "result" then
      local _, _ = turn:result(event.id, event.result.text, event.result.is_error)
    elseif event.kind == "request" then
      local request = event.request
      if request.output_tokens == nil then return end
      local model = request.served or request.model
      local before = used[model]
      if before == nil then models[#models + 1] = model end
      local found: Runner.Usage = before or { model = model, cost_usd = 0 }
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
      local _, _ = turn:usage({ ...used[model]!, context = context, held = if model == last and held > 0 then held else nil end })
    end
  end
end

--- Returns the agent that goes on with the conversation `id` of `db`.
local function agent_of(options: Agent.Options, db: Sqlite.Handle, id: string): (Agent.Session) | (nil, Failure)
  local loaded, unread = Sessions.load(db, id)
  if loaded == nil then return nil, unread end
  return Agent.new({ ...options, db = db, id = id, messages = loaded.messages, restarts = loaded.restarts, ended = loaded.ended })
end

--- Has the agent of `options` answer the text of `turn`, in the conversation of `db`. `learned` is what the answers before this
--- one learned of the model, and this one adds to it. Returns nil and a Failure if it does not end its answer.
local function answer(turn: Runner.Turn, db: Sqlite.Handle, options: Agent.Options, learned: ApiAnswers.Learned): (true) | (nil, Failure)
  local images, unread = images_of(turn)
  if images == nil then return nil, unread end
  local agent, why = agent_of(options, db, turn.id)
  if agent == nil then return nil, why end
  -- This program can have ended while a tool ran.
  local settled, unsettled = agent:settle()
  if settled == nil then return nil, unsettled end
  agent.context, agent.context_of, agent.price_step = learned.context, learned.context_of, learned.price_step
  agent.no_images, agent.drops_thinking = learned.no_images, learned.drops_thinking == true
  local hears, begins, uses = teller(turn)
  agent.closing = function(): boolean return turn:closing() end
  agent.on, agent.stopping = hears, function(): boolean return turn:stopped() end
  agent.steering = function(): {string}
    local texts = turn:steers()
    if #texts > 0 then begins() end
    return texts
  end
  local after = agent.after
  agent.after = function(call: Agent.Call, result: Tools.Result): Tools.Result?
    local made = if after ~= nil then after(call, result) else nil end
    local last = made or result
    return if call.caller == "model" and last.images ~= nil then linked(turn, last) else made end
  end
  local done, failed: true?, Failure? = nil, nil
  if turn.resumes then
    done, failed = agent:resume()
  else
    done, failed = agent:prompt(turn.text, images)
  end
  uses(agent.context)
  if agent.paused then turn:pauses() end
  learned.context, learned.context_of, learned.price_step = agent.context, agent.context_of, agent.price_step
  learned.no_images, learned.drops_thinking = agent.no_images, agent.drops_thinking
  if done == nil then return nil, failed! end
  return true
end

--- Returns the agent of the conversation `id` of `db` to read and change its messages. It sends no request.
local function silent(db: Sqlite.Handle, id: string): (Agent.Session) | (nil, Failure)
  return agent_of({ sign = function(): {string: string} return {} end, cwd = "/", tools = {}, system = "", where = "" }, db, id)
end

--- Returns whether the agent can go on with the last answer in the conversation `id` of `db`.
local function unfinished(db: Sqlite.Handle, id: string): boolean
  local agent, _ = silent(db, id)
  if agent == nil then return false end
  -- Its program can have ended while a tool ran.
  local settled, _ = agent:settle()
  return settled ~= nil and agent:unfinished()
end

--- Ends the programs of `kept`, except those that `new` has too.
local function close(kept: ApiAnswers.Kept, new?: ApiAnswers.Kept)
  local made = kept.made
  local next_made = if new ~= nil then new.made else nil end
  local worker, mcp, provider = kept.worker, made.mcp, made.provider
  if worker ~= nil and (new == nil or new.worker ~= worker) then Worker.close(worker) end
  if mcp ~= nil and (next_made == nil or next_made.mcp ~= mcp) then AgentMcp.close(mcp) end
  if provider ~= nil and provider.close ~= nil and (next_made == nil or next_made.provider ~= provider) then
    provider.close!()
  end
end

--- Has the model of the next text know nothing of what was said before in the conversation `id` of `db`.
local function clear(db: Sqlite.Handle, id: string): (true) | (nil, Failure)
  local agent, why = silent(db, id)
  if agent == nil then return nil, why end
  return agent:clear()
end

--- Returns true if the setting `tools` has the word `name`.
local function has_word(tools: string?, name: string): boolean
  return (" " .. (tools or "") .. " "):find(" " .. name .. " ", 1, true) ~= nil
end

--- Before the name of a tool of `machine`, for an agent that has those of this program too.
local MACHINE <const> = "machine_"
--- What such an agent is told.
local WHERE <const> = "The tools whose names begin with " .. MACHINE .. " run on another computer than your other ones: a cosmic machine, where the person " ..
  "works. Its files, programs and folders are not those of this computer. There, the tools have no sandbox."
--- What an agent is told that has the tools of this program in place of those of `machine`.
local AWAY <const> = "The tools of the person's own machine are not here now, as no window there shows this conversation. Your tools run on this computer."

--- Returns the module for the conversations of `options.db`.
function ApiAnswers.runner(options: ApiAnswers.Options): Runner
  local learned: mut {string: ApiAnswers.Learned} = {}
  local keeping: mut {string: ApiAnswers.Kept} = {}
  --- Returns what the next answer of the conversation `id` needs, and closes what the answer before had for another model or folder.
  local function kept_for(id: string, model: string, dir: string): (ApiAnswers.Kept) | (nil, Failure)
    local before = keeping[id]
    if before ~= nil and before.model == model and before.dir == dir then return before end
    local made, why: Agent.Options?, Failure? = nil, nil
    if options.api ~= nil then
      made, why = options.api(id, model, dir)
    else
      made, why = ApiAnswers.options(model, dir)
    end
    if made == nil then return nil, why! end
    -- The worker began in its folder. Another model can go on with what the snippets left there.
    local worker = made.worker or (if before ~= nil and before.dir == dir then before.worker else nil end)
    local kept: ApiAnswers.Kept = { model = model, dir = dir, made = made, worker = worker }
    if before ~= nil then close(before, kept) end
    keeping[id] = kept
    return kept
  end
  local function ends(id: string)
    local kept = keeping[id]
    keeping[id] = nil
    if kept ~= nil then Poll.shielded(function() close(kept) end) end
  end
  local function answers(turn: Runner.Turn): (true) | (nil, Failure)
    local settings = turn.settings
    local name = ApiAnswers.model(settings["model"] or "") or ""
    local dir = settings["dir"] or options.cwd
    local kept, why = kept_for(turn.id, name, dir)
    if kept == nil then return nil, why end
    local _ends <close> = Defer.new(function()
      if options.keeps ~= true then ends(turn.id) end
    end)
    local made = kept.made
    local budget = made.budget
    local limits = settings["budget"]
    if limits ~= nil then
      local limited, unlimited = Agent.budget(limits)
      if limited == nil then return nil, unlimited end
      budget = limited
      local model = made.model or ""
      if limited.cost ~= nil and not (made.provider ~= nil and made.provider!.reports_cost) and Agent.cost(model, {}) == nil then
        return nil, Failure.new("budget cost: the price of " .. model .. " is not known")
      end
    end
    local function auto(): boolean return turn:setting("auto") == "on" end
    if auto() and made.judge == nil then
      return nil, Failure.new("auto: no judge is here. Write `auto off` to ctl, and the agent asks nobody")
    end
    local tools: mut {Tools.Tool} = {}
    local system, where = made.system, made.where
    local commands = made.commands
    local own = has_word(settings["tools"], "own")
    if has_word(settings["tools"], "machine") then
      local found, unfound = turn:machine()
      if found == nil then return nil, unfound end
      if found == false then
        own = true
        where = (where or Prompt.where(dir)) .. "\n\n" .. AWAY
      elseif own then
        where = (where or Prompt.where(dir)) .. "\n\n" .. WHERE .. " They work in the folder " .. found.cwd .. "." .. (if found.told ~= "" then "\n\nWhat follows is about them, and names them without " .. MACHINE .. ".\n\n" .. found.told else "" end)
        for _, tool in ipairs(found.tools) do
          tools[#tools + 1] = { ...tool, name = MACHINE .. tool.name, description = "In the cosmic machine of the person: " .. tool.description,
            run = function(input: Tools.Object, context: Tools.Context): Tools.Result
              local result = tool.run(input, context)
              -- The line before the part of a long output ([`Sessions.pointer`]) names the tool that can read the whole.
              return { ...result, text = (result.text:gsub("^(%[The whole output is kept as output %w+: in )run,", "%1" .. MACHINE .. "run,")) }
            end }
        end
      else
        if found.told ~= "" then
          system, where = found.told, ""
        else
          where = "The tools run in a cosmic machine, where the person works, in the folder " .. found.cwd .. "."
        end
        -- The program with the loop runs them as it likes.
        commands = true
        for i, tool in ipairs(found.tools) do
          tools[i] = tool
        end
      end
    end
    if own then
      for i, tool in ipairs(made.tools or options.tools or Tools.all()) do
        table.insert(tools, i, tool)
      end
      if kept.worker == nil then
        kept.worker = if options.worker ~= nil then options.worker() else Worker.new() end
      end
    end
    -- The model never gets a text that was stopped while the tools started.
    if turn:stopped() then return nil, Failure.new("stopped") end
    local known = learned[turn.id] or {}
    learned[turn.id] = known
    return answer(turn, options.db, { ...made, cwd = dir, effort = settings["effort"] or made.effort, tools = tools, worker = if own then kept.worker else nil end, system = system, where = where,
      commands = commands, budget = budget, auto = auto }, known)
  end
  local takes: {string: function(value: string): (true) | (nil, Failure)} = {
    auto = function(value: string): (true) | (nil, Failure)
      if value == "on" or value == "off" then return true end
      return nil, Failure.new("auto takes on or off")
    end,
    budget = function(value: string): (true) | (nil, Failure)
      local budget, why = Agent.budget(value)
      if budget == nil then return nil, why end
      return true
    end,
  }
  return { answers = answers, tools = { "own", "machine" }, takes = takes, stops = true, ends = ends, unfinished = function(id: string): boolean
    return unfinished(options.db, id)
  end, clear = function(id: string): (true) | (nil, Failure)
    return clear(options.db, id)
  end }
end

return ApiAnswers
