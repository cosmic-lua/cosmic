--- @public
--- The models that have a short name, such as `opus` or `sol`. This is the only list of them: `cosmic agent --model`,
--- [`cosmic.agent.choice`] and a program that offers models all read it. The list loads no provider.
---
---     for _, model in ipairs(Models.of("anthropic")) do print(model.name, model.model) end
---     print(Models.id("sonnet"))
---     print(Models.FIRST["gemini"])

local record Models
  --- One model.
  record Model
    --- The short name, or the whole name where a model has no short one.
    name: string
    --- The model, as the provider names it.
    model: string
    --- The provider, as [`cosmic.agent.provider`] names it.
    provider: string
  end
  --- The latest model of each family. The models of one provider stand together, the most able first.
  ALL: {Model}
  --- The name of the model that each provider answers with when none is chosen.
  FIRST: {string: string}
  --- The name of the model that is cheap and quick enough to judge each act of an agent, by provider
  --- ([`cosmic.agent.judge`]).
  SMALL: {string: string}
  --- The providers that are a program with its own sign-in in place of an API, and the name of each.
  PROGRAMS: {string: string}
end

Models.ALL = {
  { name = "opus", model = "claude-opus-5-6", provider = "anthropic" },
  { name = "sonnet", model = "claude-sonnet-5-6", provider = "anthropic" },
  { name = "haiku", model = "claude-haiku-5-5", provider = "anthropic" },
  { name = "astra", model = "gpt-6.3-astra", provider = "openai" },
  { name = "sol", model = "gpt-6.2-sol", provider = "openai" },
  { name = "terra", model = "gpt-6.1-terra", provider = "openai" },
  { name = "luna", model = "gpt-6-luna", provider = "openai" },
  { name = "carbon", model = "gemini-4-carbon", provider = "gemini" },
  { name = "neon", model = "gemini-4-neon", provider = "gemini" },
  { name = "helium", model = "gemini-helium", provider = "gemini" },
  { name = "lite", model = "gemini-3.5-flash-lite", provider = "gemini" },
}
Models.FIRST = { anthropic = "opus", openai = "sol", gemini = "helium", openrouter = "anthropic/claude-sonnet-5.6",
  claude = "claude/opus", antigravity = "antigravity/helium" }
Models.SMALL = { anthropic = "haiku", openai = "luna", gemini = "lite", openrouter = "anthropic/claude-haiku-5.5",
  claude = "claude/haiku", antigravity = "antigravity/helium" }

Models.PROGRAMS = { claude = "Claude Code", antigravity = "Antigravity" }

--- Returns the models of `provider` that have a short name, the most able first.
function Models.of(provider: string): {Models.Model}
  local out: mut {Models.Model} = {}
  for _, one in ipairs(Models.ALL) do
    if one.provider == provider then out[#out + 1] = one end
  end
  return out
end

--- Returns the model with the short name `name`, or nil if there is none.
function Models.find(name: string): Models.Model?
  for _, one in ipairs(Models.ALL) do
    if one.name == name then return one end
  end
  return nil
end

--- Returns `name` as the provider names the model. A name that is not a short one is returned as it is.
function Models.id(name: string): string
  local found = Models.find(name)
  return if found ~= nil then found.model else name end
end

return Models
