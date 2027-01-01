--- The person's keys, as `cosmic agent` uses them: from the database, and in a machine from its files.
local Directory = require("cosmic.directory")
local Factotum = require("cosmic.service.factotum")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Keys = require("cosmic.agent.keys")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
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
  assert(next(assert(Keys.listed(path))) == nil and assert(Keys.sign_in(path)) == "")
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

--- What changes the sign-in sees the one there now, and no other process changes the keys meanwhile.
local function test_a_sign_in_is_changed_under_a_lock(tmp: string)
  local path = tmp .. "/keys.db"
  assert(Keys.change_sign_in(path, function(had: string): string
    assert(had == "")
    return "one"
  end))
  assert(Keys.change_sign_in(path, function(had: string): string
    assert(had == "one")
    local other <close> = assert(Sqlite.open(path, { writable = true, busy_timeout_ns = 0 }))
    assert(other:run("UPDATE keys SET secret = 'other'") == nil, "another could change it")
    return "two"
  end))
  local kept, why = Keys.change_sign_in(path, function(_: string): (string) | (nil, Failure)
    return nil, Failure.new("refused")
  end)
  assert(kept == nil and tostring(why):find("refused", 1, true) ~= nil and assert(Keys.sign_in(path)) == "two")
  assert(assert(Keys.unset(path, environment({})))["GITHUB_TOKEN"] == "two")
  assert(assert(Keys.unset(path, environment({ GITHUB_APP_CLIENT_ID = "c" })))["GITHUB_TOKEN"] == nil)
  -- It is no key for a request, and a key for its host does not replace it.
  assert(assert(Keys.listed(path))["github.com"] == "oauth")
  assert(Keys.add(path, "github.com", "a password") == nil)
  Poll.run(function()
    local keys = assert(Factotum.open(path))
    assert(keys:find("github.com") == false)
    assert(keys:close())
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
    local home = assert(Keys.unset(path, environment({ OPENROUTER_BASE_URL = "https://OpenRouter.ai:443/api/v1" })))
    assert(home["OPENROUTER_API_KEY"] == "key:openrouter.ai")
    local gone, why = Keys.delete(path, "OpenRouter.ai:443")
    assert(gone == nil and tostring(why):find("outside of the machine", 1, true) ~= nil, tostring(why))
    assert(Keys.delete(tmp .. "/computer.db", "openrouter.ai"))
    files:close()
    assert(keys:close())
  end)
end
