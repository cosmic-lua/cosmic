--- [`pi.tl`]: how Pi is started, what it finds in its home, and what its session says a run spent. It is not started here.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Pi = require("eval.pi")
local Test = require("cosmic.test")

Test.policy{}

local function test_it_runs_with_its_own_tools_and_the_model_of_cosmic_agent()
  local argv = Pi.command("/opt/pi/pi", "/h", "haiku", "medium", "-do it")
  assert(table.concat(argv, " ") == "/opt/pi/pi --print --session-dir /h/.pi/sessions/ --provider anthropic --model claude-haiku-5-5 " ..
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

local function test_its_release_alone_is_taken_and_reads_what_is_beside_it()
  local path, program = Pi.installed("/opt/pi/pi", { reads = { "/opt/pi/pi" }, path = {} })
  assert(path == "/opt/pi/pi" and program is table and table.concat(program.reads, " ") == "/opt/pi")
  local none, why = Pi.installed("/n/cli.js", { reads = { "/n", "/bin/node" }, path = { "/bin" } })
  assert(none == nil and why is string and why:find("GitHub release", 1, true) ~= nil)
end

local function test_its_session_says_what_the_run_spent(tmp: string)
  local usage: {string: Json.Value} = { input = 10, output = 50, cacheRead = 100, cacheWrite = 4000, totalTokens = 4160, cost = { total = 0.25 } }
  local none: {string: Json.Value} = { input = 0, output = 0, cacheRead = 0, cacheWrite = 0, totalTokens = 0, cost = { total = 0 } }
  local function reply(paid: {string: Json.Value}, content: {Json.Value}): {string: Json.Value}
    return { type = "message", message = { role = "assistant", usage = paid, content = content, durationMs = 1500 } }
  end
  local function answer(id: string, text: string, failed: boolean): {string: Json.Value}
    return { type = "message", message = { role = "toolResult", toolCallId = id, isError = failed, content = { { type = "text", text = text } } } }
  end
  local events: {{string: Json.Value}} = { { type = "session", version = 3 },
    reply(usage, { { type = "toolCall", id = "t1", name = "bash", arguments = { command = "bin/cosmic test x_test.tl" } },
      { type = "toolCall", id = "t2", name = "read", arguments = { path = "a" } } }),
    { type = "usage", kind = "cache_warm", usage = usage }, answer("t1", ("x"):rep(40), true), answer("t2", "abcd", false),
    { type = "compaction", usage = usage }, reply(usage, { { type = "text", text = "done" } }), reply(none, {}) }
  local lines: mut {string} = {}
  for _, event in ipairs(events) do
    lines[#lines + 1] = assert(Json.encode(event))
  end
  assert(Pi.session(tmp) == "" and Pi.spent("") == nil)
  assert(Fs.mkdirs(Pi.sessions(tmp)))
  assert(Fs.write(Pi.sessions(tmp) .. "1.jsonl", table.concat(lines, "\n") .. "\n"))
  local spent = assert(Pi.spent(Pi.session(tmp)))
  assert(spent.requests == 2 and spent.tools == 2 and spent.runs == 1 and spent.refused == 1 and spent.compactions == 1)
  assert(spent.input == 40 and spent.output == 200 and spent.cache_read == 400 and spent.cache_write == 16000)
  assert(spent.cost == 1 and spent.seconds == 3 and spent.start == 4110 and spent.first_read == 100)
  assert(spent.printed["cosmic test"] == 40 and spent.printed["files"] == 4)
  -- A sign-in that is refused leaves a message of no tokens, and is no run.
  assert(Pi.spent(assert(Json.encode(reply(none, {}))) .. "\nnot json\n") == nil)
end
