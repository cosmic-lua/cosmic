--- The models that `cosmic agent model` offers: the names that `--model` takes, of the providers there is a key of.

local Agent = require("cosmic.agent")
local Gemini = require("cosmic.agent.gemini")
local OpenAI = require("cosmic.agent.openai")
local OpenRouter = require("cosmic.agent.openrouter")

local record Model
  --- One model to choose.
  record Row
    --- The name that `--model` takes.
    name: string
    --- The model, as the provider names it.
    model: string
    provider: string
  end
end

--- How many names a refusal gives.
local MOST_LIKE <const> = 8

--- The short names of a provider's models, the most able first.
local NAMES <const>: {string: {string}} = { anthropic = { "opus", "sonnet", "haiku" }, openai = { "astra", "sol", "terra", "luna" },
  gemini = { "carbon", "neon", "helium", "lite" } }

--- The models of the providers `signed`. `list` gives those of OpenRouter, or nil where they cannot be had: what
--- cosmic asks where none is named stands for them then.
function Model.rows(signed: {string}, list: function(): {string}?): {Model.Row}
  local out: mut {Model.Row} = {}
  local named: {string: {string: string}} = { openai = OpenAI.MODELS, gemini = Gemini.MODELS, anthropic = { opus = Agent.MODELS.opus,
    sonnet = Agent.MODELS.sonnet, haiku = Agent.MODELS.haiku } }
  for _, provider in ipairs(signed) do
    local ids = named[provider]
    for _, name in ipairs(if ids ~= nil then NAMES[provider] or {} else list() or { OpenRouter.MODEL } end) do
      out[#out + 1] = { name = name, model = if ids ~= nil then ids[name] or name else name end, provider = provider }
    end
  end
  return out
end

--- Whether one of `rows` is `name`, which may say after a colon how OpenRouter is to send it on.
function Model.has(rows: {Model.Row}, name: string): boolean
  local plain = name:match("^(.+/.+):[%w%-]+$") or name
  for _, row in ipairs(rows) do
    if row.name == name or row.name == plain then return true end
  end
  return false
end

--- Whether one of `rows` is the model `model` of `provider`.
function Model.names(rows: {Model.Row}, model: string, provider: string): boolean
  for _, row in ipairs(rows) do
    if row.model == model and row.provider == provider then return true end
  end
  return false
end

--- The names of `rows` that hold `text`, as words for a person who named no model by it; "" where none does.
function Model.like(rows: {Model.Row}, text: string): string
  local found: mut {string} = {}
  local more = 0
  local part = text:lower()
  for _, row in ipairs(rows) do
    if row.name:lower():find(part, 1, true) ~= nil or row.model:lower():find(part, 1, true) ~= nil then
      if #found < MOST_LIKE then found[#found + 1] = row.name else more = more + 1 end
    end
  end
  if #found == 0 then return "" end
  return table.concat(found, ", ") .. (if more > 0 then ", and " .. tostring(more) .. " more" else "" end)
end

return Model
