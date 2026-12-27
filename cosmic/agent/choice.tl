--- @public
--- The model that `cosmic agent model` keeps, for the runs that name none with `--model`. It is the line
--- `agent: model NAME` in the file `settings`, beside the keys ([`cosmic.agent.keys`]), where the defaults of a desktop's windows are
--- too ([`cosmic.settings`]): a name as `--model` takes it. So `opus` stays the latest Opus.
---
---     local path = assert(Choice.path(Env.get))
---     assert(Choice.keep(path, "haiku"))
---     local name, why = Choice.read(path)
---     assert(name ~= nil, why)
---     print(if name is string then name else "none" end)

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Gemini = require("cosmic.agent.gemini")
local Keys = require("cosmic.agent.keys")
local OpenAI = require("cosmic.agent.openai")
local Settings = require("cosmic.settings")

local record Choice
end

--- The provider that a model named `name` is of, by its form: maker/model is one of OpenRouter's. Nil for a name that
--- says none.
function Choice.provider(name: string): string?
  if name:find("/", 1, true) ~= nil then return "openrouter" end
  if name == "opus" or name == "sonnet" or name == "haiku" or name:sub(1, 7) == "claude-" then
    return "anthropic"
  end
  if Gemini.MODELS[name] ~= nil or name:sub(1, 7) == "gemini-" then return "gemini" end
  return if OpenAI.MODELS[name] ~= nil or name:sub(1, 4) == "gpt-" then "openai" else nil end
end

--- Whether the choice `name` is for the provider that COSMIC_AGENT_PROVIDER names as `env` reads it, where it names one.
--- Behind another root of OpenAI's API a model may have any name.
function Choice.fits(name: string, env: function(string): string?, provider?: string): boolean
  local named = provider or env("COSMIC_AGENT_PROVIDER") or ""
  if named == "" then return true end
  if named == "openai" and (env("OPENAI_BASE_URL") or "") ~= "" then return true end
  return (Choice.provider(name) or "openai") == named
end

--- The file of the choice, beside that of [`Keys.path`]; nil where that is.
function Choice.path(env: function(string): string?): string?
  local keys = Keys.path(env)
  return if keys == nil then nil else Fs.dirname(keys) .. "/settings" end
end

--- What a model may be named: no option of a command line, and nothing that a terminal would take for more than text.
local function is_name(name: string): boolean
  return #name <= 200 and name:find("^%w[%w%-._~:/]*$") ~= nil
end

--- The text of the file `path`, "" where there is none.
local function text_of(path: string): (string) | (nil, Failure)
  local status, why = Fs.status(path)
  if status == nil then return nil, why end
  if status.stat == nil then return "" end
  return Fs.read(path)
end

--- The model in the file `path`, or false where none is chosen. Nil and why where the file cannot be read, or names none.
function Choice.read(path: string): (string | false) | (nil, Failure)
  local text, why = text_of(path)
  if text == nil then return nil, why end
  local name = Settings.kept(text, "agent", "model")
  if name == nil then return false end
  if not is_name(name) then
    return nil, Failure.new("the line agent: model of " .. path .. " does not hold the name of a model")
  end
  return name
end

--- Keeps the model `name` in the file `path`, or with none forgets the one there. Its other lines stay.
function Choice.keep(path: string, name?: string): (true) | (nil, Failure)
  if name ~= nil and not is_name(name) then return nil, Failure.new("not the name of a model") end
  local text, why = text_of(path)
  if text == nil then return nil, why end
  local now = Settings.keep(text, "agent", "model", name)
  if now == text then return true end
  local made, made_why = Fs.mkdirs(Fs.dirname(path), 0x1c0)
  if made == nil then return nil, made_why end
  -- The person may keep it elsewhere, behind a link, and lets others read it or not.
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
