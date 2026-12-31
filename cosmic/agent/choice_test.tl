--- The model `cosmic agent model` keeps: where, and what is taken for a name.
local Choice = require("cosmic.agent.choice")
local Models = require("cosmic.agent.models")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Test = require("cosmic.test")

Test.policy{}

local function test_a_choice_is_kept_and_forgotten(tmp: string)
  local path = assert(Choice.path(function(name: string): string?
    return if name == "XDG_CONFIG_HOME" then tmp else nil end
  end))
  assert(path == tmp .. "/cosmic/settings")
  assert(Choice.path(function(_: string): string? return nil end) == nil)
  assert(Choice.read(path) == false)
  assert(Choice.keep(path))
  assert(Choice.keep(path, "openai/gpt-6-luna:free"))
  assert(Choice.read(path) == "openai/gpt-6-luna:free")
  for _, bad in ipairs({ "", "--effort", "a b", "a\nb", "x\27[2J", ("x"):rep(201) }) do
    assert(Choice.keep(path, bad) == nil, bad)
  end
  assert(Choice.read(path) == "openai/gpt-6-luna:free")
  assert(Choice.keep(path))
  assert(Choice.read(path) == false)
  for _, bad in ipairs({ "", "--effort", "a b" }) do
    assert(Fs.write(path, "agent: model " .. bad .. "\n"))
    local none, why = Choice.read(path)
    assert(none == nil and tostring(why):find("settings", 1, true) ~= nil, bad)
  end
end

local function test_other_lines_and_comments_stay(tmp: string)
  local path = tmp .. "/settings"
  assert(Fs.write(path, "agent: effort high\nagent : model  haiku   # cheap\n# agent: model none\nagent: model sonnet\n*: model none"))
  -- The last line that names a model counts.
  assert(Choice.read(path) == "sonnet")
  assert(Choice.keep(path, "opus"))
  assert(Choice.read(path) == "opus")
  assert(assert(Fs.read(path)) == "agent: effort high\nagent: model opus   # cheap\n# agent: model none\n*: model none\n")
  assert(Choice.keep(path))
  assert(Choice.read(path) == false)
  assert(assert(Fs.read(path)) == "agent: effort high\n# agent: model none\n*: model none\n")
end

local function test_a_file_behind_a_link_stays_there(tmp: string)
  local real, path = tmp .. "/dotfiles", tmp .. "/settings"
  assert(Fs.write(real, "# mine\neditor: wrap off", 0x1a4))
  assert(Fs.symlink(real, path))
  assert(Choice.keep(path, "haiku"))
  assert(assert(Fs.read(real)) == "# mine\neditor: wrap off\nagent: model haiku\n")
  assert(assert(Fs.lstat(path)).kind == "link" and (assert(Fs.stat(real)).mode & 0x1ff) == 0x1a4)
  assert(Fs.remove(real))
  local none, why = Choice.keep(path, "opus")
  assert(none == nil and tostring(why):find("not there", 1, true) ~= nil and assert(Fs.lstat(path)).kind == "link")
end

--- Returns a reader of the environment `set`.
local function reading(set: {string: string}): function(string): string?
  return function(name: string): string? return set[name] end
end

local function test_a_name_gives_its_provider_and_model()
  local env = reading({ ANTHROPIC_API_KEY = "a", OPENAI_API_KEY = "o", GEMINI_API_KEY = "g", OPENROUTER_API_KEY = "r",
    ANTHROPIC_BASE_URL = "http://localhost:1/" })
  local cases: {string: string} = { ["sonnet"] = "anthropic claude-sonnet-5-6 http://localhost:1", ["claude-opus-5-5"] = "anthropic claude-opus-5-5 http://localhost:1",
    ["sol"] = "openai gpt-6.2-sol https://api.openai.com/v1", ["gpt-9"] = "openai gpt-9 https://api.openai.com/v1",
    ["lite"] = "gemini gemini-3.5-flash-lite https://generativelanguage.googleapis.com/v1beta", ["a/b:free"] = "openrouter a/b:free https://openrouter.ai/api/v1" }
  for name, wants in pairs(cases) do
    local on = assert(Choice.backend(env, { model = name }))
    assert(on.provider.name .. " " .. on.model .. " " .. on.base_url == wants, name)
  end
  -- Another root of OpenAI's API may serve a model by any name, also by a short one of another provider.
  local served = reading({ OPENAI_API_KEY = "o", OPENAI_BASE_URL = "http://localhost:1" })
  assert(assert(Choice.backend(served, { provider = "openai", model = "lite" })).model == "lite")
  -- With no name, the first provider with a credential answers with its first model.
  assert(table.concat(Choice.signed(env), " ") == "anthropic openai gemini openrouter")
  assert(assert(Choice.backend(reading({ GEMINI_API_KEY = "g" }), {})).model == "gemini-helium")
  assert(assert(Choice.backend(env, { otherwise = "openai" })).model == "gpt-6.2-sol")
  assert(assert(Choice.backend(env, { provider = "openrouter" })).model == Models.FIRST["openrouter"])
  assert(assert(Choice.backend(env, { model = "luna", kept = "claude-opus-5-5" })).model == "gpt-6-luna")
end

local function test_a_backend_that_cannot_be_had_says_why()
  local env = reading({ ANTHROPIC_API_KEY = "a" })
  local function refused(wanted: Choice.Wanted, part: string, unsigned?: boolean)
    local on, why, only_key = Choice.backend(env, wanted)
    assert(on == nil, part)
    assert(why.message:find(part, 1, true) ~= nil and only_key == (unsigned == true), why.message)
  end
  refused({ model = "sol" }, "OPENAI_API_KEY", true)
  refused({ model = "mythos" }, "no provider has the model mythos: anthropic has opus, sonnet, haiku and claude-...; openai has astra")
  refused({ model = "sol", provider = "anthropic" }, "belongs to the provider openai")
  refused({ model = "sol", provider = "openrouter" }, "use vendor/name")
  refused({ provider = "acme" }, "not acme")
  refused({ kept = "gpt-9", provider = "anthropic" }, "belongs to the provider openai")
  refused({ kept = "mine" }, "no known provider")
end

--- A name that starts with `claude/` is a model of Claude Code, which needs no key.
local function test_claude_code()
  assert(Choice.provider("claude/opus") == "claude")
  local held = function(name: string): string?
    return if name == "COSMIC_AGENT_HELD" then "1" else nil end
  end
  local on, why, unsigned = Choice.backend(held, { model = "claude/opus" })
  assert(on == nil and unsigned == false and tostring(why):find("sandbox", 1, true) ~= nil, tostring(why))
  on, why = Choice.backend(held, { provider = "claude", model = "opus" })
  assert(on == nil and tostring(why):find("claude/opus", 1, true) ~= nil, tostring(why))
end

--- A socket agent-NAME of the machine is the provider NAME, which takes the Messages API there and needs no key.
local function test_a_socket_agent_name_is_a_provider(tmp: string)
  local env = reading({ OPENROUTER_API_KEY = "r" })
  assert(Env.with("COSMIC_SOCKETS", tmp .. "/agent-team.sock:" .. tmp .. "/anthropic.sock", function()
    local agents = Choice.agents()
    assert(agents["team"] == tmp .. "/agent-team.sock" and agents["anthropic"] == nil)
    assert(Choice.provider("team/default") == "team" and Choice.provider("acme/default") == "openrouter")
    local on = assert(Choice.backend(env, { model = "team/claude-opus-5-5" }))
    assert(on.provider.name == "team" and on.model == "claude-opus-5-5", on.model)
    assert(not on.provider.warms and not on.provider.diagnoses)
    local signed = assert(on.sign())
    assert(next(signed) == nil)
    assert(on.base_url == "http://api.anthropic.com", on.base_url)
    -- The provider alone answers with its default; a model of another provider is not its own.
    assert(assert(Choice.backend(env, { provider = "team" })).model == "default")
    assert(assert(Choice.backend(env, { kept = "team/x" })).model == "x")
    local none, why = Choice.backend(env, { provider = "team", model = "sonnet" })
    assert(none == nil and tostring(why):find("use team/MODEL", 1, true) ~= nil, tostring(why))
  end))
  assert(Choice.agents()["team"] == nil)
end

--- A socket agent keeps the conversation: a request says the state of the last reply that kept one, and how many
--- messages came after it. The agent never sums its conversation up.
local function test_a_socket_agent_resumes_from_its_state(tmp: string)
  local env = reading({})
  assert(Env.with("COSMIC_SOCKETS", tmp .. "/agent-team.sock", function()
    local on = assert(Choice.backend(env, { model = "team/default" }))
    assert(on.provider.compact_at == math.maxinteger)
    local function body(messages: {Json.Value}): {string: Json.Value}
      return on.provider.body({ model = "default", effort = "medium", system = "S", where = "", tools = Json.array({}),
        messages = messages, max_tokens = 100, stream = true, session = "k1" })
    end
    local first = body({ { role = "user", content = "hi" } })
    assert(first["resume"] == nil and first["conversation"] == "k1")
    local later = body({ { role = "user", content = "hi" },
      { role = "assistant", content = "a", reasoning_details = { team = { session = "s1", cursor = "c1" } } },
      { role = "user", content = "more" }, { role = "assistant", content = "b" }, { role = "user", content = "again" } })
    local resume = assert(Json.object_of(later["resume"]))
    local state = assert(Json.object_of(resume["state"]))
    assert(state["session"] == "s1" and state["cursor"] == "c1" and resume["after"] == 3, assert(Json.encode(resume)))
    -- The messages go whole, without the state.
    local sent = assert(Json.array_of(later["messages"]))
    assert(#sent == 5 and (Json.object_of(sent[2]) or {})["reasoning_details"] == nil)
  end))
end
