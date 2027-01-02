--- The person's keys, as `cosmic agent` uses them: from the database, and in a machine from its files.
local Directory = require("cosmic.directory")
local Factotum = require("cosmic.factotum.srv")
local Fs = require("cosmic.fs")
local Keys = require("cosmic.agent.keys")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local GEMINI <const> = "AIzaSy0123456789_-abc"
local OPENAI <const> = "sk-proj-0123456789abcdef"
local CLAUDE <const> = "sk-ant-api03-0123456789"

local function environment(held: {string: string}): function(string): string?
  return function(name: string): string? return held[name] end
end

local function test_a_key_is_added_once_and_deleted(tmp: string)
  local path = tmp .. "/config/cosmic/keys.db"
  assert(next(assert(Keys.listed(path))) == nil)
  assert(Keys.delete(path, "a.example"))
  assert(Fs.stat(path) == nil, "a question made the database")
  assert(Keys.add(path, "api.openai.com", OPENAI))
  assert(Keys.add(path, "api.anthropic.com", CLAUDE))
  local again, why = Keys.add(path, "api.openai.com", OPENAI .. "2")
  assert(again == nil and tostring(why):find("api.openai.com has a key already", 1, true) ~= nil, tostring(why))
  assert(assert(Keys.listed(path))["api.openai.com"] == "header" and Keys.place(path) == path)
  assert(Keys.delete(path, "API.openai.com"))
  local left = assert(Keys.unset(path, environment({})))
  assert(left["OPENAI_API_KEY"] == nil and left["ANTHROPIC_API_KEY"] == CLAUDE)
end

local function test_a_credential_of_the_environment_comes_first(tmp: string)
  local path = tmp .. "/keys.db"
  assert(Keys.add(path, "api.openai.com", OPENAI))
  assert(Keys.add(path, "api.anthropic.com", CLAUDE))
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

--- Claude Code gets the token of a subscription under a name, and only if it has no other credential.
local function test_claude_code_gets_the_name_of_its_token(tmp: string)
  local path = tmp .. "/keys.db"
  Poll.run(function()
    local function given(env: {string: string}): {string: string}
      local more, ended = Keys.claude(path, environment(env))
      assert(more ~= nil)
      local trusted = more["NODE_EXTRA_CA_CERTS"]
      assert(trusted == nil or Fs.stat(trusted) ~= nil)
      ended()
      assert(trusted == nil or Fs.stat(trusted) == nil, "the certificates of the proxy stay")
      return more
    end
    assert(next(given({})) == nil and Fs.stat(path) == nil)
    assert(given({ CLAUDE_CODE_OAUTH_TOKEN = "key:claude.ai" })["CLAUDE_CODE_OAUTH_TOKEN"] == "", "the name of a token that is gone")
    assert(Keys.add(path, "api.anthropic.com", CLAUDE))
    assert(next(given({})) == nil, "the key of the API is not for Claude Code")
    assert(Keys.add(path, "claude.ai", "sk-ant-oat01-0123456789"))
    local more = given({})
    assert(more["CLAUDE_CODE_OAUTH_TOKEN"] == "key:claude.ai" and more["https_proxy"] ~= nil and more["NODE_EXTRA_CA_CERTS"] ~= nil)
    assert(given({ CLAUDE_CODE_OAUTH_TOKEN = "key:claude.ai" })["CLAUDE_CODE_OAUTH_TOKEN"] == "key:claude.ai")
    for _, name in ipairs({ "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN" }) do
      assert(next(given({ [name] = "mine" })) == nil, name)
    end
    assert(next(given({ ANTHROPIC_BASE_URL = "http://127.0.0.1:1" })) == nil)
  end)
end

--- In a machine, a program gets a name in place of each key, and can delete only what its own home has.
local function test_a_program_of_a_machine_gets_names(tmp: string)
  Poll.run(function()
    local keys = assert(Factotum.open(tmp .. "/computer.db"))
    local files <close> = assert(Directory.serve(Keys.FILES, keys.at))
    local path = tmp .. "/machine.db"
    assert(Keys.add(path, "openrouter.ai", "sk-or-v1-0123456789"))
    assert(keys:find("openrouter.ai") == "sk-or-v1-0123456789" and Fs.stat(path) == nil)
    assert(Keys.place(path) == Keys.FILES and assert(Keys.listed(path))["openrouter.ai"] == "header")
    local unset = assert(Keys.unset(path, environment({})))
    assert(unset["OPENROUTER_API_KEY"] == "key:openrouter.ai")
    assert(next(assert(Keys.unset(path, environment({ OPENROUTER_BASE_URL = "http://127.0.0.1:1/v1" })))) == nil, "another host gets a name")
    assert(Keys.github(path) == "key:api.github.com")
    local home = assert(Keys.unset(path, environment({ OPENROUTER_BASE_URL = "https://OpenRouter.ai:443/api/v1" })))
    assert(home["OPENROUTER_API_KEY"] == "key:openrouter.ai")
    local gone, why = Keys.delete(path, "OpenRouter.ai:443")
    assert(gone == nil and tostring(why):find("outside of the machine", 1, true) ~= nil, tostring(why))
    assert(Keys.delete(tmp .. "/computer.db", "openrouter.ai"))
    files:close()
    assert(keys:close())
  end)
end
