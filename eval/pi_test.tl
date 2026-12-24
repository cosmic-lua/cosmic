--- [`pi.tl`]: how Pi is started, what it finds in its home, and what its events say a run spent. It is not started here.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Pi = require("eval.pi")
local Test = require("cosmic.test")

Test.policy{}

local function test_it_runs_with_its_own_tools_and_the_model_of_cosmic_agent()
  local argv = Pi.command("/opt/pi/pi", "haiku", "medium", "-do it")
  assert(table.concat(argv, " ") == "/opt/pi/pi --mode json --no-session --provider anthropic --model claude-haiku-5-5 " ..
      "--thinking medium -- -do it", table.concat(argv, " "))
  local own = Pi.environment({ ANTHROPIC_API_KEY = "k", HTTPS_PROXY = "http://p", HOME = "/h" })
  assert(own["HTTPS_PROXY"] == nil and own["ANTHROPIC_API_KEY"] == "k" and own["HOME"] == "/h" and own["PI_OFFLINE"] == "1")
end

local function test_its_home_says_where_the_api_is_and_what_it_may_spend(tmp: string)
  assert(Pi.settle(tmp .. "/a", {}, 0.25))
  assert(assert(Fs.read(tmp .. "/a/.pi/agent/extensions/budget.js")):find("if (spent >= 0.2500) ctx.abort();", 1, true) ~= nil)
  assert(not assert(Fs.status(tmp .. "/a/.pi/agent/models.json")).exists)
  assert(Pi.settle(tmp .. "/b", { ANTHROPIC_BASE_URL = "http://127.0.0.1:9" }, 0.25))
  assert(assert(Fs.read(tmp .. "/b/.pi/agent/models.json")) == '{"providers":{"anthropic":{"baseUrl":"http://127.0.0.1:9"}}}')
end

local function reply(usage: {string: Json.Value}, content: {Json.Value}): {string: Json.Value}
  return { type = "message_end", message = { role = "assistant", usage = usage, content = content, durationMs = 1500 } }
end

local function answer(id: string, text: string, failed: boolean): {string: Json.Value}
  return { type = "message_end", message = { role = "toolResult", toolCallId = id, isError = failed,
    content = { { type = "text", text = text } } } }
end

--- The line of `event`, its type first, as Pi writes it.
local function line(event: {string: Json.Value}): string
  local rest: mut {string: Json.Value} = {}
  for name, value in pairs(event) do
    if name ~= "type" then rest[name] = value end
  end
  local kind = event["type"]
  assert(kind is string)
  return '{"type":"' .. kind .. '",' .. assert(Json.encode(rest)):sub(2) .. "\n"
end

local function test_its_events_say_what_the_run_spent()
  local usage: {string: Json.Value} = { input = 10, output = 50, cacheRead = 100, cacheWrite = 4000, totalTokens = 4160, cost = { total = 0.25 } }
  local none: {string: Json.Value} = { input = 0, output = 0, cacheRead = 0, cacheWrite = 0, totalTokens = 0, cost = { total = 0 } }
  local first = reply(usage, { { type = "toolCall", id = "t1", name = "bash", arguments = { command = "bin/cosmic test x_test.tl" } },
    { type = "toolCall", id = "t2", name = "read", arguments = { path = "a" } } })
  local events = '{"type":"session","version":3}\n{"type":"message_update","usage":{"input":10}}\n' .. line(first) ..
    line(answer("t1", ("x"):rep(40), true)) .. line(answer("t2", "abcd", false)) ..
    line({ type = "turn_end", message = first["message"]! }) .. line({ type = "compaction_end", result = { usage = usage } }) ..
    line(reply(usage, { { type = "text", text = "done" } })) .. line(reply(none, {}))
  local spent = assert(Pi.spent(events))
  assert(spent.requests == 2 and spent.tools == 2 and spent.runs == 1 and spent.refused == 1 and spent.compactions == 1)
  assert(spent.input == 30 and spent.output == 150 and spent.cache_read == 300 and spent.cache_write == 12000)
  assert(spent.cost == 0.75 and spent.seconds == 3 and spent.start == 4110 and spent.first_read == 100)
  assert(spent.printed["cosmic test"] == 40 and spent.printed["files"] == 4)
  assert(Pi.words(events):find("message_update", 1, true) == nil and Pi.words(events):find("turn_end", 1, true) == nil)
end

local function test_a_refused_sign_in_is_no_run()
  local none: {string: Json.Value} = { totalTokens = 0, cost = { total = 0 } }
  assert(Pi.spent(line(reply(none, {})) .. "not json\n") == nil)
end
