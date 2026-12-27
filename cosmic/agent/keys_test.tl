--- The keys `cosmic agent key` keeps: where, how, and when one is used.
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Keys = require("cosmic.agent.keys")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy{}

local GEMINI <const> = "AIzaSy0123456789_-abc"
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
  assert(Keys.fault("openai", OPENAI) == nil and Keys.fault("gemini", GEMINI) == nil and
      Keys.fault("gemini", "AQ.Ab8_0123456789-x") == nil and Keys.fault("gemini", OPENAI) ~= nil and Keys.fault("anthropic", CLAUDE) == nil and
      Keys.fault("openrouter", "sk-or-v1-0123456789") == nil)
  for key, provider in pairs({ [CLAUDE] = "openai", ["sk-or-v1-0123456789"] = "openai", [OPENAI] = "anthropic",
      ["sk-or-short"] = "openrouter", ["sk-ant-0123456789 0123"] = "anthropic" }) do
    assert(Keys.fault(provider, key) ~= nil, key)
  end
end

--- What changes a key sees the one there now, with the file locked for any other process.
local function test_a_key_is_changed_under_a_lock(tmp: string)
  local path = tmp .. "/agent-keys.json"
  assert(Keys.keep(path, "openai", OPENAI))
  assert(Keys.change(path, "openai", function(had: string): (string) | (nil, Failure)
    assert(had == OPENAI)
    local fd = assert(sys.open(path .. ".lock", sys.O_RDWR))
    local free, _ = sys.flock(fd, "exclusive", 0)
    local _, _ = sys.close(fd)
    assert(not free, "another could change it")
    return OPENAI .. "2"
  end))
  assert(assert(Keys.read(path))["openai"] == OPENAI .. "2")
  local kept, why = Keys.change(path, "openai", function(_: string): (string) | (nil, Failure)
    return nil, Failure.new("refused")
  end)
  assert(kept == nil and tostring(why) == "refused" and assert(Keys.read(path))["openai"] == OPENAI .. "2")
end
