--- The keys `cosmic agent key` keeps: where, how, and when one is used.
local Fs = require("cosmic.fs")
local Keys = require("cosmic.agent.keys")
local Test = require("cosmic.test")

Test.policy{}

local OPENAI <const> = "sk-proj-0123456789abcdef"
local CLAUDE <const> = "sk-ant-api03-0123456789"

local function environment(held: {string: string}): function(string): string?
  return function(name: string): string? return held[name] end
end

local function test_a_key_is_kept_for_its_user_alone_and_forgotten(tmp: string)
  assert(Keys.path(environment({ HOME = "/h" })) == "/h/.config/cosmic/agent-keys.json")
  assert(Keys.path(environment({ HOME = "/h", XDG_CONFIG_HOME = "/c" })) == "/c/cosmic/agent-keys.json")
  assert(Keys.path(environment({})) == nil)
  local path = tmp .. "/config/cosmic/agent-keys.json"
  assert(next(assert(Keys.read(path))) == nil)
  assert(Keys.keep(path, "openai", OPENAI))
  assert(Keys.keep(path, "anthropic", CLAUDE))
  local file, dir = assert(Fs.status(path)).stat!, assert(Fs.status(Fs.dirname(path))).stat!
  assert((file.mode & 0x1ff) == 0x180 and (dir.mode & 0x1ff) == 0x1c0)
  local keys = assert(Keys.read(path))
  assert(keys["openai"] == OPENAI and keys["anthropic"] == CLAUDE)
  assert(Keys.keep(path, "openai"))
  keys = assert(Keys.read(path))
  assert(keys["openai"] == nil and keys["anthropic"] == CLAUDE)

  -- Through a link, the file it leads to is changed, and the link stays.
  local link = tmp .. "/link.json"
  assert(Fs.symlink(path, link))
  assert(Keys.keep(link, "anthropic"))
  assert(next(assert(Keys.read(path))) == nil and Fs.readlink(link) == path)

  assert(Fs.write(path, '{"openai":"x"}', 0x1a4))
  local none, why = Keys.read(path)
  assert(none == nil and tostring(why):find("may be read by others", 1, true) ~= nil, tostring(why))
end

local function test_a_credential_of_the_environment_comes_first(tmp: string)
  local path = tmp .. "/agent-keys.json"
  assert(Keys.keep(path, "openai", OPENAI))
  assert(Keys.keep(path, "anthropic", CLAUDE))
  local unset = assert(Keys.unset(path, environment({})))
  assert(unset["OPENAI_API_KEY"] == OPENAI and unset["ANTHROPIC_API_KEY"] == CLAUDE)
  unset = assert(Keys.unset(path, environment({ OPENAI_API_KEY = "o", ANTHROPIC_AUTH_TOKEN = "t" })))
  assert(next(unset) == nil, "a token signs for Anthropic too")
end

local function test_a_key_of_another_provider_is_refused()
  assert(Keys.fault("openai", OPENAI) == nil and Keys.fault("anthropic", CLAUDE) == nil and
      Keys.fault("openrouter", "sk-or-v1-0123456789") == nil)
  for key, provider in pairs({ [CLAUDE] = "openai", ["sk-or-v1-0123456789"] = "openai", [OPENAI] = "anthropic",
      ["sk-or-short"] = "openrouter", ["sk-ant-0123456789 0123"] = "anthropic" }) do
    assert(Keys.fault(provider, key) ~= nil, key)
  end
end
