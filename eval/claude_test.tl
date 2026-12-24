--- [`claude.tl`]: how Claude Code is started, what it is held to, and what its transcript says a run spent. It is not
--- started here.
local Claude = require("eval.claude")
local Json = require("cosmic.json")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")

Test.policy{}

local function test_it_runs_with_its_usual_tools_but_the_web()
  local argv = Claude.command("/opt/claude", "haiku", "low", 0.25, "do it")
  assert(table.concat(argv, " ") == "/opt/claude -p do it --model claude-haiku-5-5 --output-format stream-json --verbose " ..
      "--dangerously-skip-permissions --disallowedTools WebSearch,WebFetch --strict-mcp-config --max-budget-usd 0.2500 " ..
      "--effort low", table.concat(argv, " "))
end

local function test_openrouter_signs_it_and_names_its_other_models()
  local own = Claude.environment({ OPENROUTER_API_KEY = "o", ANTHROPIC_API_KEY = "k", HOME = "/h", HTTPS_PROXY = "http://p" }, "anthropic/m", true)
  assert(own["HTTPS_PROXY"] == nil)
  assert(own["ANTHROPIC_BASE_URL"] == "https://openrouter.ai/api" and own["ANTHROPIC_AUTH_TOKEN"] == "o")
  assert(own["ANTHROPIC_API_KEY"] == "" and own["OPENROUTER_API_KEY"] == nil and own["HOME"] == "/h")
  assert(own["ANTHROPIC_DEFAULT_HAIKU_MODEL"] == "anthropic/m")
  local plain = Claude.environment({ ANTHROPIC_API_KEY = "k" }, "m", false)
  assert(plain["ANTHROPIC_API_KEY"] == "k" and plain["ANTHROPIC_DEFAULT_HAIKU_MODEL"] == nil)
end

local function test_it_reaches_the_api_alone_and_changes_the_run_alone()
  local policy = assert(Claude.policy("/r", { reads = { "/opt/claude" }, path = {} }, { HOME = "/r/home" },
    function(_: string): boolean return true end))
  local sound = Sandbox.check(policy)
  assert(sound.ok, sound.why)
  assert(table.concat(Sandbox.connects(policy), " ") == "api.anthropic.com:443")
  local written: mut {string} = {}
  for _, grant in ipairs(Sandbox.paths(policy)) do
    assert(grant.path:find("oauth", 1, true) == nil, "a run is signed in by its environment")
    if grant.letters:find("c", 1, true) ~= nil then written[#written + 1] = grant.path end
  end
  table.sort(written)
  assert(table.concat(written, " ") == "/r/home /r/work /tmp", table.concat(written, " "))
  local none, why = Claude.policy("/r", { reads = {}, path = {} }, { ANTHROPIC_BASE_URL = "x" }, function(_: string): boolean
    return true
  end)
  assert(none == nil and why:find("ANTHROPIC_BASE_URL", 1, true) ~= nil)
end

local function lines(events: {Json.Value}): string
  local out: mut {string} = {}
  for _, event in ipairs(events) do
    out[#out + 1] = assert(Json.encode(event))
  end
  return table.concat(out, "\n") .. "\n"
end

--- A call of `name` by the message `id`, and its answer.
local function called(id: string, model: string, call: string, name: string, input: {string: Json.Value}, answer: Json.Value,
                      failed: boolean): (Json.Value, Json.Value)
  local usage: {string: Json.Value} = { input_tokens = 5, cache_read_input_tokens = 3000, cache_creation_input_tokens = 12000, output_tokens = 1 }
  local use: {string: Json.Value} = { type = "tool_use", id = call, name = name, input = input }
  local result: {string: Json.Value} = { type = "tool_result", tool_use_id = call, content = answer, is_error = failed }
  local asks: {string: Json.Value} = { type = "assistant", message = { id = id, model = model, usage = usage, content = { use } } }
  local says: {string: Json.Value} = { type = "user", message = { role = "user", content = { result } } }
  return asks, says
end

local function conversation(): {Json.Value}
  local a, b = called("m1", "claude-sonnet-5-6", "t1", "Bash", { command = "bin/cosmic test x_test.tl" }, ("x"):rep(40), true)
  -- A message with two calls comes as two events of one id.
  local c, d = called("m1", "claude-sonnet-5-6", "t2", "Read", { file_path = "/w/AGENTS.md" }, { { type = "text", text = "abcd" } }, false)
  local e, f = called("m2", "claude-haiku-5-5", "t3", "Grep", { pattern = "x" }, "ab", false)
  return { { type = "system", subtype = "init", model = "claude-sonnet-5-6" }, a, b, { type = "system", subtype = "compact_boundary" }, c, d, e, f }
end

local function test_a_transcript_says_what_the_run_and_its_subagents_spent()
  local events: mut {Json.Value} = {}
  for _, event in ipairs(conversation()) do
    events[#events + 1] = event
  end
  -- The main conversation has half of its model's tokens; the rest, and another model's, are its subagents'.
  events[#events + 1] = { type = "result", total_cost_usd = 0.5, duration_api_ms = 2500,
    usage = { input_tokens = 10, output_tokens = 100, cache_read_input_tokens = 1000, cache_creation_input_tokens = 50 },
    modelUsage = { ["claude-sonnet-5-6"] = { inputTokens = 20, outputTokens = 200, cacheReadInputTokens = 2000,
      cacheCreationInputTokens = 100, costUSD = 0.4, canonicalModel = "claude-sonnet-5-6" },
      ["claude-haiku-5-5"] = { inputTokens = 1, outputTokens = 2, cacheReadInputTokens = 3, cacheCreationInputTokens = 4, costUSD = 0.1 } } }
  local spent = assert(Claude.spent(lines(events), 1))
  assert(spent.cost == 0.5 and math.abs(spent.subagents - 0.3) < 1e-9, tostring(spent.subagents))
  assert(spent.requests == 2 and spent.tools == 3 and spent.runs == 1 and spent.refused == 1 and spent.seconds == 2.5)
  assert(spent.input == 21 and spent.output == 202 and spent.cache_read == 2003 and spent.cache_write == 104)
  assert(spent.start == 15005 and spent.first_read == 3000 and spent.compactions == 1)
  assert(spent.printed["cosmic test"] == 40 and spent.printed["files"] == 6)
end

local function test_a_main_model_the_result_does_not_name_gives_its_subagents_nothing()
  local events: mut {Json.Value} = {}
  for _, event in ipairs(conversation()) do
    events[#events + 1] = event
  end
  events[#events + 1] = { type = "result", total_cost_usd = 0.5, modelUsage = { other = { outputTokens = 2, costUSD = 0.5 } } }
  local spent = assert(Claude.spent(lines(events), 1))
  assert(spent.cost == 0.5 and spent.subagents == 0)
end

local function test_a_run_with_no_result_is_taken_to_have_spent_its_budget()
  local spent = assert(Claude.spent(lines(conversation()), 0.75))
  assert(spent.cost == 0.75 and spent.subagents == 0 and spent.requests == 2)
  assert(spent.output == 2 and spent.cache_read == 6000)
  assert(Claude.spent("not json\n", 1) == nil)
end

local function test_a_refused_sign_in_is_no_run()
  local message: {string: Json.Value} = { id = "x", model = "<synthetic>", content = { { type = "text", text = "Invalid API key" } } }
  assert(Claude.spent(lines({ { type = "assistant", message = message }, { type = "result", total_cost_usd = 0 } }), 1) == nil)
end
