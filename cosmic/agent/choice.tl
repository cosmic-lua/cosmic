--- @public
--- Stores the default model set by `cosmic agent model` for runs without `--model`. It is saved as
--- the line `agent: model NAME` in the `settings` file beside the keys ([`cosmic.agent.keys`]). The name uses the same
--- form as `--model`, so `opus` continues to track the latest Opus.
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
local String = require("cosmic.string")

local record Choice
end

--- Returns the provider implied by the form of `name` (for example, maker/model is OpenRouter), or nil if `name` does
--- not identify one.
function Choice.provider(name: string): string?
  if name:find("/", 1, true) ~= nil then return "openrouter" end
  if name == "opus" or name == "sonnet" or name == "haiku" or name:sub(1, 7) == "claude-" then
    return "anthropic"
  end
  if Gemini.MODELS[name] ~= nil or name:sub(1, 7) == "gemini-" then return "gemini" end
  return if OpenAI.MODELS[name] ~= nil or name:sub(1, 4) == "gpt-" then "openai" else nil end
end

--- Returns whether `name` matches the provider in COSMIC_AGENT_PROVIDER (read via `env`, or overridden by
--- `provider`), if one is set. When using a custom OpenAI API root, any model name is accepted.
function Choice.fits(name: string, env: function(string): string?, provider?: string): boolean
  local named = provider or env("COSMIC_AGENT_PROVIDER") or ""
  if named == "" then return true end
  if named == "openai" and (env("OPENAI_BASE_URL") or "") ~= "" then return true end
  return (Choice.provider(name) or "openai") == named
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
