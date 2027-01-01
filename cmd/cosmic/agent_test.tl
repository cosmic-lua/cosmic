--- `cosmic agent` (cmd/cosmic/agent.tl), run in this process against a
--- stand-in Messages API ([`internal.build.agent_fixture`]), its standard streams,
--- environment and data directory stood in for. A run that names no
--- --sandbox runs its tools with none: a sandbox nested in the worker
--- needs the whole system in the test's key, and
--- cosmic/agent/policy_test.tl holds the tools to one already.

local bare_fixture = require("internal.build.bare_fixture")
local Agent = require("cosmic.agent")
local Models = require("cosmic.agent.models")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Clock = require("cosmic.clock")
local type Http = require("cosmic.http")
local Image = require("cosmic.image")
local Json = require("cosmic.json")
local Test = require("cosmic.test")
local agent = require("cmd.cosmic.agent")
local agent_fixture = require("internal.build.agent_fixture")
local Factotum = require("cosmic.factotum.srv")
local Keys = require("cosmic.agent.keys")
local Sandbox = require("cosmic.sandbox")
local Sessions = require("cosmic.agent.sessions")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local Worker = require("cosmic.agent.worker")
--- What the `cosmic agent worker` run's calls start loads, which the store of this module's run must hold.
local type _ = require("cmd.cosmic.verb_list")
local sys = require("cosmic.sys")

-- No test here starts a host program: run's worker is cosmic itself.
Test.policy{ profiles = { "cosmic" }, env = { "PATH", "TMPDIR" } }

local type Api = agent_fixture.Api

--- A call `id` of run with `code`.
local function run_call(id: string, code: string): Json.Value
  return { type = "tool_use", id = id, name = "run", input = { code = code } }
end
local said = agent_fixture.said
local scratch = agent_fixture.scratch
local sent = agent_fixture.sent
local text_reply = agent_fixture.text_reply

-- The directory that stands in for HOME, and holds the data and cache
-- directories under it: each test's own, made as it starts.
local home = ""

--- What answers [`cli`]'s requests in place of the stand-in Messages API, or nil.
local answering: Agent.Send? = nil

--- Whether [`cli`]'s writes to standard output fail, as on a full disk.
local lost = false

local KEYED <const>: {string: string} = { ANTHROPIC_API_KEY = "k", ANTHROPIC_BASE_URL = "https://api.test" }

--- How a run waits for each line typed: `wait` returns the next of `answers` at each call
--- (true where a line came), and moves `now` on by what it waited.
local record Waited
  answers: {boolean}
  mut now: integer
  mut asked: integer
end

--- The count of rows `query` finds in the sessions.db of `home`.
local function kept_count(query: string): integer
  local db = assert(Sessions.open(home .. "/.local/share/cosmic/agent/sessions.db"))
  local rows = assert(db:rows(query))
  local n = assert(rows[1]):integer(1)
  local _, _ = db:close()
  return n
end

--- Runs `cosmic agent` with `argv`, `env` (and HOME), the API's
--- `replies`, the lines `typed` at each prompt, and the lines
--- `meanwhile` typed while the model works (standard input a terminal
--- where it is given).
local function cli(argv: {string}, env: {string: string}, replies: {Json.Value}, typed?: {string},
                   meanwhile?: {string}, waited?: Waited): bare_fixture.Ran, Api
  if home == "" then home = scratch() end
  local a = agent_fixture.api(replies)
  local early: mut {string} = {}
  for _, line in ipairs(meanwhile or {}) do
    early[#early + 1] = line
  end
  local at = 0
  local full: mut {string} = { "agent" }
  local named = false
  for _, word in ipairs(argv) do
    full[#full + 1] = word
    if word == "--sandbox" then named = true end
  end
  local runs = { ask = true, chat = true, resume = true, rpc = true }
  if not named and runs[argv[1] or ""] == true then full[#full + 1] = "--sandbox=off" end
  local got = bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return agent.run(full, {
      out = if lost then function(_: string): boolean, string return false, "No space left on device" end else io.out end,
      err = io.err,
      read_line = function(_: string): string?
        at = at + 1
        return (typed or {})[at]
      end,
      read_all = function(): string?, string return "from stdin", "" end,
      typed = function(): string? return table.remove(early, 1) end,
      hold = function(): agent.Hold
        return { caught = function(): integer return 0 end, release = function() end }
      end,
      tty = function(): boolean return meanwhile ~= nil end,
      wait = if waited == nil then nil else function(ns: integer): boolean
        waited.asked = waited.asked + 1
        local came = waited.answers[waited.asked]
        if came ~= true then waited.now = waited.now + ns end
        return came == true
      end end,
      now = if waited == nil then nil else function(): integer return waited.now end end,
      env = function(name: string): string?
        if name == "HOME" then return home end
        return env[name]
      end,
      send = answering or a.send,
      -- `cosmic agent worker` of this program, as a test starts it: the core run on, its artifact handed it.
      worker = function(): Worker.Set
        local started = Test.cosmic({ "agent", "worker" }, { env = Test.environment(), timeout_ns = -1 })
        return Worker.new(started.argv, started.options)
      end,
    })
  end)
  -- Lines as the tests read them: the last without its newline.
  return { code = got.code, out = (got.out:gsub("\n$", "")), err = (got.err:gsub("\n$", "")) }, a
end

--- While chat waits for a line, a warm request goes out every 4.5
--- minutes, asking for nothing, and none after an hour idle.
local function test_chat_keeps_the_cache_warm_while_it_waits()
  local warm: Json.Value = { id = "msg_w", model = "m", content = Json.array(), stop_reason = "max_tokens",
    usage = { input_tokens = 0, output_tokens = 0, cache_read_input_tokens = 10 } }
  -- The first wait after a turn sees two warm requests, then a line; the
  -- second sees no line, and warm requests stop at the hour: 13 of them.
  local replies: mut {Json.Value} = { text_reply("one"), warm, warm, text_reply("two") }
  for _ = 1, 13 do
    replies[#replies + 1] = warm
  end
  local answers: mut {boolean} = { false, false, true }
  for _ = 1, 20 do
    answers[#answers + 1] = false
  end
  local waited: Waited = { answers = answers, now = Clock.now_ns(), asked = 0 }
  local r, a = cli({ "chat" }, KEYED, replies, { "first", "second" }, nil, waited)
  assert(r.code == 0 and r.out == "one\ntwo" and r.err == "", r.out .. r.err)
  -- Before the first prompt nothing was sent, so nothing waited.
  assert(#a.sent == 17 and waited.asked == 3 + 14, tostring(#a.sent) .. " " .. tostring(waited.asked))
  for _, i in ipairs({ 2, 3, 5, 17 }) do
    local w = sent(a, i)
    local messages = assert(Json.to_array(w["messages"]))
    assert(w["max_tokens"] == 0 and w["stream"] == false, said(a, i))
    -- To the user's last word: the model's reply is left out.
    assert(#messages == (if i < 4 then 1 else 3 end), said(a, i))
  end
  -- --keep-warm 0 sends none; a value not whole minutes is refused.
  r, a = cli({ "chat", "--keep-warm", "0" }, KEYED, { text_reply("one") }, { "first" }, nil,
    { answers = { false }, now = Clock.now_ns(), asked = 0 })
  assert(r.code == 0 and #a.sent == 1, r.err)
  assert(cli({ "chat", "--keep-warm", "1.5" }, KEYED, {}).code == Flags.REFUSED)
  -- rpc tells each warm request as a request event.
  r, a = cli({ "rpc" }, KEYED, { text_reply("one"), warm }, { '{"type":"prompt","text":"first"}' }, nil,
    { answers = { false, true }, now = Clock.now_ns(), asked = 0 })
  assert(r.code == 0 and #a.sent == 2 and r.out:find('"warm":true', 1, true) ~= nil, r.out .. r.err)
  -- A warm request the API refuses is said, and no more are sent.
  r, a = cli({ "chat" }, KEYED, { text_reply("one"), "400 bad" }, { "first" }, nil,
    { answers = { false, false }, now = Clock.now_ns(), asked = 0 })
  assert(r.code == 0 and #a.sent == 2 and r.err:find("chat: keeping the cache warm: HTTP 400: 400 bad", 1, true) ~= nil,
    r.err)
end

--- --budget caps each turn; a limit it cannot read is refused before any request.
local function test_budget_ends_a_turn()
  local r, a = cli({ "ask", "--budget", "turns=1,cost=2.5,time=10m,tokens=1000000", "go" }, KEYED, {
    { content = { run_call("t1", "local _ = 1") }, stop_reason = "tool_use" }, text_reply("never") })
  assert(r.code ~= 0 and #a.sent == 1 and r.err:find("the turn's budget is spent: 1 request, of 1", 1, true) ~= nil,
    r.err)
  assert(r.err:find("continue with `cosmic agent ask %-%-session %w+ 'go on'` and a larger %-%-budget") ~= nil, r.err)
  -- A prompt with a budget is kept as blocks, and the sessions list still shows its words.
  local listed = cli({ "sessions" }, KEYED, {})
  assert(listed.out:find("%$0%.000%s+go\n?$") ~= nil, listed.out)
  local rows = cli({ "sessions", "--json" }, KEYED, {})
  local _, sessions = listed.out:gsub("\n", "")
  local _, objects = rows.out:gsub('{"context":%d+,"cost":[%d.]+,"first":"[^\n]*","id":"%w+",[^\n]+}\n', "")
  assert(rows.code == 0 and objects == sessions - 1, rows.out)
  lost = true
  for _, words in ipairs({ { "sessions" }, { "sessions", "--json" } }) do
    local cut = cli(words, KEYED, {})
    assert(cut.code == Flags.UNDONE and cut.err:find("standard output: No space", 1, true) ~= nil, cut.err)
  end
  lost = false
  for _, bad in ipairs({ "", "turns=0", "turns=1.5", "cost=-1", "cost=x", "time=10d", "time=0", "speed=1",
      "turns=1,turns=2", "turns" }) do
    r, a = cli({ "ask", "--budget", bad, "go" }, KEYED, {})
    assert(r.code ~= 0 and #a.sent == 0 and r.err:find("--budget", 1, true) ~= nil, bad .. ": " .. r.err)
  end
end

local function test_ask_and_chat()
  home = scratch()
  local r = cli({ "ask", "hello" }, {}, {})
  assert(r.code == Flags.UNDONE and r.err:find("ANTHROPIC_API_KEY") ~= nil, r.err)
  local a: Api
  r, a = cli({ "ask", "--effort", "low", "hello", "there" }, KEYED, {
    { content = { run_call("t", "print(1)") }, stop_reason = "tool_use" },
    text_reply("hi back"),
  })
  assert(r.code == 0 and r.out == "hi back", r.out .. r.err)
  assert(r.err:find("```teal\nprint(1)\n```\n", 1, true) ~= nil, r.err)
  -- Run's code shows as `cosmic fix` lays it out, and as written where it does not parse.
  r = cli({ "ask", "x" }, KEYED, {
    { content = { { type = "tool_use", id = "a", name = "run", input = { code = "for i = 1, 2 do if i > 1 then print(i) end end" } },
      { type = "tool_use", id = "b", name = "run", input = { code = "print((" } } }, stop_reason = "tool_use" },
    text_reply("done"),
  })
  assert(r.err:find("```teal\nfor i = 1, 2 do\n  if i > 1 then print(i) end\nend\n```\n", 1, true) ~= nil, r.err)
  assert(r.err:find("```teal\nprint((\n```\n", 1, true) ~= nil, r.err)
  assert(said(a, 1):find('"hello there"', 1, true) ~= nil, said(a, 1))
  r, a = cli({ "ask" }, KEYED, { text_reply("ok") })
  assert(r.code == 0 and said(a, 1):find("from stdin", 1, true) ~= nil)
  -- A word `-` is standard input, in its place among the words.
  r, a = cli({ "ask", "read this:", "-" }, KEYED, { text_reply("ok") })
  assert(r.code == 0 and said(a, 1):find('"read this: from stdin"', 1, true) ~= nil, said(a, 1))
  -- Each `-` is the same input, read once.
  r, a = cli({ "ask", "-", "and", "-" }, KEYED, { text_reply("ok") })
  assert(r.code == 0 and said(a, 1):find('"from stdin and from stdin"', 1, true) ~= nil, said(a, 1))
  r = cli({ "ask", "--effort", "lots", "x" }, KEYED, {})
  assert(r.code == Flags.REFUSED and r.err:find("--effort") ~= nil, r.err)
  r = cli({ "ask", "x" }, KEYED, { text_reply("no", "refusal") })
  assert(r.code == Flags.UNDONE and r.err:find("refused") ~= nil, r.err)
  r = cli({ "ask", "x" }, KEYED, { { content = { run_call("t", "print(Fs.read(\"/no/such/file\")!)") },
    stop_reason = "tool_use" }, text_reply("gone") })
  assert(r.code == 0 and r.err:find("```error\n", 1, true) ~= nil, r.err)
  -- run is the one tool, and it names Host.bash only with --commands.
  r, a = cli({ "ask", "x" }, KEYED, { text_reply("ok") })
  local body = assert(a.bodies[1])
  assert(r.code == 0 and body:find('"name":"run"', 1, true) ~= nil and body:find("Host.bash", 1, true) == nil, body)
  r, a = cli({ "ask", "--commands", "x" }, KEYED, { text_reply("ok") })
  body = assert(a.bodies[1])
  assert(r.code == 0 and body:find("Host.bash", 1, true) ~= nil, body)
  r, a = cli({ "ask", "--tools", "run", "x" }, KEYED, {})
  assert(r.code ~= 0 and #a.sent == 0, r.err)
  r, a = cli({ "chat" }, KEYED, { text_reply("one"), "down", text_reply("three") },
    { "first", "", "second", "third", "/exit", "never" })
  assert(r.code == 0 and r.out == "one\nthree" and r.err:find("HTTP 500") ~= nil, r.out .. r.err)
  assert(#a.sent == 3)
  assert(cli({ "chat", "words" }, KEYED, {}).code == Flags.REFUSED)
  -- With no sandbox there is nothing that auto mode could judge.
  r, a = cli({ "chat" }, KEYED, {}, { "/auto", "/exit" })
  assert(r.code == 0 and #a.sent == 0 and r.err:find("this chat has none to judge", 1, true) ~= nil, r.err)
  assert(cli({ "chat" }, {}, {}).code == Flags.UNDONE)
end

local function test_json_rpc_and_resume_on_the_command_line()
  home = scratch()
  local r = cli({ "ask", "--json", "hi" }, KEYED, { { content = { run_call("t", "print(1)") }, stop_reason = "tool_use" },
    text_reply("there") })
  local lines: mut {string} = {}
  for line in (r.out .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  assert(r.code == 0 and assert(lines[1]):find('^{"id":"%w+","type":"session"}$') ~= nil, r.out)
  assert(r.out:find('{"input":{"code":"print(1)"},"name":"run","type":"tool"}', 1, true) ~= nil, r.out)
  assert(r.out:find('{"is_error":false,"name":"run","type":"result"}', 1, true) ~= nil, r.out)
  assert(lines[#lines] == '{"ok":true,"type":"end"}', r.out)
  assert(r.out:find('"error":""', 1, true) == nil, r.out)
  assert(r.err == "" and r.out:find('"type":"request"', 1, true) ~= nil, r.err)
  -- A run that fails leaves its turn to resume.
  r = cli({ "ask", "fails" }, KEYED, { "down" })
  assert(r.code == Flags.UNDONE)
  local a: Api
  r, a = cli({ "resume" }, KEYED, { text_reply("resumed") })
  assert(r.code == 0 and r.out == "resumed" and said(a, 1):find('"fails"', 1, true) ~= nil, r.out .. r.err)
  r = cli({ "resume" }, KEYED, {})
  assert(r.code == 0 and r.err:find("no unfinished turn") ~= nil, r.err)
  assert(cli({ "resume", "x" }, KEYED, {}).code == Flags.REFUSED)
  -- ask --continue finishes the unfinished turn first.
  assert(cli({ "ask", "fails again" }, KEYED, { "down" }).code == Flags.UNDONE)
  r, a = cli({ "ask", "--continue", "next" }, KEYED, { text_reply("one"), text_reply("two") })
  assert(r.code == 0 and r.out == "one\ntwo" and #a.sent == 2, r.out .. r.err)
  -- rpc: commands on stdin, events on stdout.
  r, a = cli({ "rpc" }, KEYED, { { content = { run_call("t1", "print(\"a\")"), run_call("t2", "print(\"b\")") },
    stop_reason = "tool_use" }, text_reply("steered"), text_reply("followed") },
    { '{"type":"prompt","text":"go"}', "", "nonsense", '{"type":"nothing"}' },
    { '{"type":"steer","text":"stop that"}', '{"type":"follow_up","text":"then this"}' })
  assert(r.code == 0 and #a.sent == 3, r.out .. r.err)
  assert(said(a, 2):find('"stop that"', 1, true) ~= nil and said(a, 3):find('"then this"', 1, true) ~= nil)
  assert(r.out:find('"unfinished":false', 1, true) ~= nil and r.out:find("not a JSON object", 1, true) ~= nil)
  assert(r.out:find("not a command", 1, true) ~= nil, r.out)
  r, a = cli({ "rpc" }, KEYED, {}, { '{"type":"prompt","text":" "}' })
  assert(#a.sent == 0 and r.out:find("not a command", 1, true) ~= nil, r.out)
  r, a = cli({ "rpc" }, KEYED, { { content = { run_call("t1", "print(\"a\")"), run_call("t2", "print(\"b\")") },
    stop_reason = "tool_use" } }, { '{"type":"prompt","text":"go"}' }, { '{"type":"abort"}' })
  assert(r.code == 0 and #a.sent == 0 and r.out:find('"error":"stopped by the user","ok":false', 1, true) ~= nil,
    r.out)
  -- A stop keeps what waits, and a steer that came too late goes first.
  r, a = cli({ "rpc" }, KEYED, { text_reply("one"), text_reply("two") }, { '{"type":"prompt","text":"go"}' },
    { '{"type":"follow_up","text":"then"}', '{"type":"steer","text":"late"}', '{"type":"abort"}' })
  assert(#a.sent == 2 and said(a, 1):find('"late"', 1, true) ~= nil and said(a, 1):find('"then"', 1, true) == nil and
      said(a, 2):find('"then"', 1, true) ~= nil, r.out)
  r = cli({ "rpc", "--continue" }, KEYED, { text_reply("x") }, { '{"type":"resume"}' })
  assert(r.out:find('"error":"no unfinished turn"', 1, true) ~= nil, r.out)
  -- What was said so far, for a program that shows it: before a turn of this run, and after one.
  r = cli({ "rpc", "--continue" }, KEYED, { text_reply("more") },
    { '{"type":"history"}', '{"type":"prompt","text":"then"}', '{"type":"history"}' })
  local before, after = r.out:match('"messages":(%d+),"type":"history".*"messages":(%d+),"type":"history"')
  assert(before ~= nil and tonumber(after) == tonumber(before)! + 2, r.out)
  assert(select(2, r.out:gsub('"past":true', "")) == tonumber(before)! + tonumber(after)!, r.out)
  assert(cli({ "rpc", "x" }, KEYED, {}).code == Flags.REFUSED)
  -- A prompt and a follow_up carry files as base64; one that cannot be read is an error event, and no turn.
  local png, wav = Codec.base64("\137PNG\r\n\26\nrest"), Codec.base64("RIFF\0\0\0\0WAVEfmt ")
  r, a = cli({ "rpc" }, KEYED, { text_reply("one"), text_reply("two"), text_reply("three") },
    { '{"type":"prompt","text":"look","attachments":["' .. png .. '"]}',
      '{"type":"follow_up","text":"and this","attachments":["' .. png .. '"]}',
      '{"type":"prompt","text":"words","attachments":[]}',
      '{"type":"prompt","text":"hear","attachments":["' .. wav .. '"]}',
      '{"type":"prompt","text":"x","attachments":["bm90IGFuIGltYWdl"]}',
      '{"type":"prompt","text":"x","attachments":["*"]}',
      '{"type":"prompt","text":"x","attachments":[1]}',
      '{"type":"prompt","text":"x","attachments":"' .. png .. '"}',
      '{"type":"steer","text":"x","attachments":["' .. png .. '"]}' })
  assert(r.code == 0 and #a.sent == 3, r.out .. r.err)
  local _, images = assert(Json.encode(sent(a, 2))):gsub(png, "")
  assert(images == 2, tostring(images))
  for _, why in ipairs({ "does not support audio", "attachment 1: neither an image", "attachment 1 is not base64",
      "attachment 1 is not a base64 string", "attachments must be a list", "steer takes no attachments" }) do
    assert(r.out:find(why, 1, true) ~= nil, why .. " in " .. r.out)
  end
  -- A steer with files is refused during a turn too, not taken without them.
  r, a = cli({ "rpc" }, KEYED, { { content = { run_call("t1", "local _ = 1") }, stop_reason = "tool_use" },
    text_reply("done") }, { '{"type":"prompt","text":"go"}' },
    { '{"type":"steer","text":"see this","attachments":["' .. png .. '"]}' })
  assert(#a.sent == 2 and said(a, 2):find("see this", 1, true) == nil, r.out)
  assert(r.out:find("steer takes no attachments", 1, true) ~= nil, r.out)
  -- chat at a terminal: a line typed meanwhile steers; /later waits for the turn.
  r, a = cli({ "chat" }, KEYED, { { content = { run_call("t1", "local _ = 1") }, stop_reason = "tool_use" },
    text_reply("one"), text_reply("two") }, { "first" }, { "steer it", "/later after", "/exit" })
  assert(r.code == 0 and #a.sent == 3, r.out .. r.err)
  assert(said(a, 2):find('"steer it"', 1, true) ~= nil and said(a, 3):find('"after"', 1, true) ~= nil, said(a, 3))
end

local function test_sessions_are_kept_and_go_on()
  home = scratch()
  local none = cli({ "ask", "--continue", "x" }, KEYED, {})
  assert(none.code == Flags.UNDONE and none.err:find("no session in ", 1, true) ~= nil, none.err)
  local r, a = cli({ "ask", "--model", "sonnet", "first" }, KEYED, { text_reply("one") })
  assert(r.code == 0, r.err)
  assert(sent(a, 1)["model"] == "claude-sonnet-5-6" and sent(a, 1)["output_config"] ~= nil)
  r, a = cli({ "ask", "--continue", "second" }, KEYED, { text_reply("two") })
  assert(r.code == 0, r.err)
  local again, _ = Json.to_array(sent(a, 1)["messages"])
  assert(again ~= nil and #again == 3 and said(a, 1):find('"first"', 1, true) ~= nil, said(a, 1))
  local list = cli({ "sessions" }, KEYED, {})
  assert(list.code == 0 and list.out:find("claude%-sonnet%-5%-6%s+4%s+0%s+%$0%.000%s+first") ~= nil, list.out)
  assert(list.out:find("^%s*id%s+started%s+model%s+msgs%s+context%s+cost%s+first prompt\n") ~= nil, list.out)
  local id = list.out:match("\n(%w+)")
  assert(id ~= nil)
  r, a = cli({ "ask", "--session", id, "third" }, KEYED, { text_reply("three") })
  local third, _ = Json.to_array(sent(a, 1)["messages"])
  assert(r.code == 0 and third ~= nil and #third == 5)
  assert(cli({ "ask", "--session", "999", "x" }, KEYED, {}).err:find("no session 999") ~= nil)
  assert(cli({ "ask", "--session", "../x", "x" }, KEYED, {}).code == Flags.REFUSED)
  assert(cli({ "ask", "--model", "mythos", "x" }, KEYED, {}).err:find("opus, sonnet, haiku and claude", 1, true) ~= nil)
  assert(cli({ "sessions", "x" }, KEYED, {}).code == Flags.REFUSED)
  -- show prints a kept session as Markdown: by --session, or the newest here.
  local shown = cli({ "show", "--session", id }, KEYED, {})
  local time = "%*%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d[+-]%d%d:%d%d%*"
  assert(shown.code == 0 and shown.out:find("^" .. time .. "\n\n> first\n\none\n\n> second\n\ntwo\n\n> third\n\nthree$") == 1, shown.out)
  local lines = cli({ "show", "--session", id, "--json" }, KEYED, {})
  local reply, _ = Json.decode(assert(lines.out:match("^[^\n]*\n([^\n]*)\n")))
  local second = Json.object_of(reply) or {}
  assert(second["type"] == "message" and second["model"] == "claude-sonnet-5-6" and tostring(second["at"]):find("^20%d%d%-.*Z$") == 1, lines.out)
  assert(cli({ "show" }, KEYED, {}).code == 0)
  assert(cli({ "show", "--session", "999" }, KEYED, {}).err:find("no session 999", 1, true) ~= nil)
  assert(cli({ "show", "--session", "../x" }, KEYED, {}).code == Flags.REFUSED)
  assert(cli({ "show", "x" }, KEYED, {}).code == Flags.REFUSED)
  -- --continue goes on with the newest session and says so; ask alone starts one; --fork copies one.
  r, a = cli({ "ask", "--continue", "fourth" }, KEYED, { text_reply("four") })
  assert(r.code == 0, r.err)
  local went_on, _ = Json.to_array(sent(a, 1)["messages"])
  assert(r.code == 0 and went_on ~= nil and #went_on == 7, r.err)
  assert(r.err:find("continuing session " .. id .. " (6 messages, claude-sonnet-5-6)", 1, true) ~= nil, r.err)
  r, a = cli({ "ask", "fifth" }, KEYED, { text_reply("five") })
  assert(r.code == 0, r.err)
  local fresh, _ = Json.to_array(sent(a, 1)["messages"])
  assert(r.code == 0 and fresh ~= nil and #fresh == 1 and r.err == "", r.err)
  r, a = cli({ "ask", "--fork", "--session", id, "sixth" }, KEYED, { text_reply("six") })
  assert(r.code == 0, r.err)
  local forked, _ = Json.to_array(sent(a, 1)["messages"])
  assert(r.code == 0 and forked ~= nil and #forked == 9 and r.err:find("forked from session " .. id, 1, true) ~= nil,
    r.err)
  r, a = cli({ "ask", "--session", id, "seventh" }, KEYED, { text_reply("seven") })
  assert(r.code == 0, r.err)
  local kept_apart, _ = Json.to_array(sent(a, 1)["messages"])
  assert(kept_apart ~= nil and #kept_apart == 9, "the fork's turn stays out of the session it copied")
  -- The refusal of --new says what a run does without it.
  for _, sub in ipairs({ "ask", "chat", "rpc" }) do
    local gone = cli({ sub, "--new" }, KEYED, {})
    assert(gone.code == Flags.REFUSED and gone.err:find("no such option: --new; a run starts a fresh session by itself, " ..
        "and --continue goes on with the newest", 1, true) ~= nil, gone.err)
  end
  local resumed = cli({ "resume", "--new" }, KEYED, {})
  assert(resumed.code == Flags.REFUSED and resumed.err:find("resume goes on with a session", 1, true) ~= nil,
    resumed.err)
  -- chat and rpc start a session too, and go on with the newest under --continue.
  for _, sub in ipairs({ "chat", "rpc" }) do
    local line = if sub == "rpc" then '{"type":"prompt","text":"eighth"}' else "eighth" end
    r, a = cli({ sub }, KEYED, { text_reply("eight") }, { line })
    local alone, _ = Json.to_array(sent(a, 1)["messages"])
    assert(r.code == 0 and alone ~= nil and #alone == 1 and r.err:find("continuing", 1, true) == nil, r.err)
    r, a = cli({ sub, "--continue" }, KEYED, { text_reply("eight") }, { line })
    local went, _ = Json.to_array(sent(a, 1)["messages"])
    assert(r.code == 0 and went ~= nil and #went == 3 and r.err:find("continuing session", 1, true) ~= nil, r.err)
  end
  -- A session another run holds is left alone by a fresh run, and refused when asked for.
  local newest = assert(cli({ "sessions" }, KEYED, {}).out:match("\n(%w+)"))
  local lock = assert(sys.open(home .. "/.local/share/cosmic/agent/held-" .. newest .. ".lock",
    sys.O_RDWR | sys.O_CREAT, 0x180))
  assert(sys.flock(lock, "exclusive", 0))
  r, a = cli({ "ask", "ninth" }, KEYED, { text_reply("nine") })
  assert(r.code == 0, r.err)
  local apart, _ = Json.to_array(sent(a, 1)["messages"])
  assert(r.code == 0 and apart ~= nil and #apart == 1, r.err)
  assert(r.err == "", r.err)
  local busy = cli({ "ask", "--session", newest, "tenth" }, KEYED, {})
  assert(busy.code == Flags.UNDONE and busy.err:find("is in use by another run", 1, true) ~= nil, busy.err)
  local busy_fork = cli({ "ask", "--fork", "--session", newest, "tenth" }, KEYED, {})
  assert(busy_fork.code == Flags.UNDONE and busy_fork.err:find("is in use by another run", 1, true) ~= nil,
    busy_fork.err)
  assert(sys.close(lock))
  -- Every tool's output is kept, and a later session finds it.
  r = cli({ "ask", "run it" }, KEYED, { { content = { run_call("t", "print(\"kept-output-marker\")") },
    stop_reason = "tool_use" }, text_reply("ran") })
  assert(r.code == 0, r.err)
  local found = kept_count("SELECT count(*) FROM outputs_fts WHERE outputs_fts MATCH '\"kept-output-marker\"'")
  assert(found == 1, tostring(found))
end

--- A name or an address of the person's that no variable can hold, or that is no person's by its length, does not stop
--- the start: the commands have none then.
local function test_a_name_that_no_variable_holds_stops_no_start()
  home = scratch()
  assert(Env.with("GIT_AUTHOR_EMAIL", "a@example.com", function()
    for _, name in ipairs({ "A\tB", ("x"):rep(5000), "Ann" }) do
      assert(Env.with("GIT_AUTHOR_NAME", name, function()
        local seen = cli({ "policy" }, KEYED, {})
        assert(seen.code == 0, seen.err)
      end))
    end
  end))
end

local function test_the_sandbox_on_the_command_line()
  home = scratch()
  local outside = scratch()
  assert(cli({ "ask", "--grant", "/tmp:rwu", "x" }, KEYED, {}).err:find("letters", 1, true) ~= nil)
  assert(cli({ "ask", "--sandbox", "off", "--network", "x" }, KEYED, {}).err:find("--sandbox off", 1, true) ~= nil)
  local seen = cli({ "policy", "--network", "--grant", outside .. ":rw" }, KEYED, {})
  assert(seen.code == 0 and seen.out:find("network: *:*", 1, true) ~= nil, seen.out .. seen.err)
  assert(seen.out:find("rw    " .. assert(Fs.absolute(outside)), 1, true) ~= nil, seen.out)
  -- What PATH names and the tools are not given is told of, by `policy` and as a session starts.
  assert(Fs.symlink(assert(Fs.absolute(scratch())), outside .. "/tools"))
  local linked: {string: string} = { ANTHROPIC_API_KEY = "k", PATH = "/usr/bin:" .. outside .. "/tools" }
  local listed = cli({ "policy", "--grant", outside .. ":rw" }, linked, {})
  assert(listed.code == 0 and listed.out:find("PATH's " .. outside .. "/tools is left out: ", 1, true) ~= nil, listed.out)
  local started = cli({ "ask", "--sandbox", "read", "--grant", outside .. ":rw", "--model", "none", "x" }, linked, {})
  assert(started.err:find("PATH's " .. outside .. "/tools is left out: ", 1, true) ~= nil, started.err)
  assert(Fs.mkdirs(outside .. "/a:b"))
  local colon = cli({ "policy", "--grant", outside .. "/a:b:rw" }, KEYED, {})
  assert(colon.out:find("rw    " .. assert(Fs.absolute(outside .. "/a:b")), 1, true) ~= nil, colon.out .. colon.err)
  local local_one = cli({ "policy", "--connect", "127.0.0.1:8123", "--connect", "[::1]:*" }, KEYED, {})
  assert(local_one.out:find("network: 127.0.0.1:8123 [::1]:*", 1, true) ~= nil, local_one.out .. local_one.err)
  local bad = cli({ "policy", "--connect", "*.example.com:443" }, KEYED, {})
  assert(bad.code ~= 0 and bad.err:find("--connect *.example.com:443: ", 1, true) ~= nil, bad.err)
  assert(cli({ "ask", "--sandbox", "off", "--connect", "127.0.0.1:1", "x" }, KEYED, {}).err:find("--sandbox off", 1,
    true) ~= nil)
  assert(seen.out:find("home: ", 1, true) ~= nil, seen.out)
  assert(cli({ "policy", "--sandbox", "off" }, KEYED, {}).out:find("no sandbox", 1, true) ~= nil)
  assert(cli({ "policy", "what" }, KEYED, {}).code == Flags.REFUSED)
  assert(cli({ "policy", "--json" }, KEYED, {}).code == Flags.REFUSED)
  local cleared = cli({ "policy", "clear-home" }, KEYED, {})
  assert(cleared.code == 0 and cleared.out:find("removed ", 1, true) ~= nil, cleared.out .. cleared.err)
  assert(not assert(Fs.status(home .. "/.cache/cosmic/agent/home")).exists)
  assert(cli({ "ask", "--sandbox", "loose", "x" }, KEYED, {}).code == Flags.REFUSED)
  assert(cli({ "ask", "--grant", "/no/such/path", "x" }, KEYED, {}).err:find("--grant", 1, true) ~= nil)
  -- A working directory that holds the sessions is refused a sandbox, and
  -- starts no session.
  local held = cli({ "policy" }, { XDG_DATA_HOME = assert(Fs.absolute(".")) .. "/data" }, {})
  assert(held.code == Flags.REFUSED and held.err:find("keeps its sessions", 1, true) ~= nil, held.err)
  assert(not assert(Fs.status(assert(Fs.absolute(".")) .. "/data/cosmic")).exists, "a refused run makes no data directory")
  local before = cli({ "sessions" }, KEYED, {})
  local refused = cli({ "ask", "--grant", "/no/such/path", "x" }, KEYED, {})
  assert(refused.code == Flags.REFUSED and cli({ "sessions" }, KEYED, {}).out == before.out, refused.err)
  -- policy says what runs.
  local shown = cli({ "policy" }, KEYED, {})
  assert(shown.out:find("^programs: none without %-%-commands") ~= nil, shown.out)
  local with_bash = cli({ "policy", "--commands" }, KEYED, {})
  assert(with_bash.out:find("^programs: Host.bash runs") ~= nil, with_bash.out)
  -- On macOS a run under --sandbox write marks the processes of its
  -- commands, and its end takes the mark away; one a run left behind (a
  -- killed agent's) the next run ends, and one a live run holds it leaves.
  local locks = home .. "/.local/share/cosmic/agent"
  local function marks(): {string}
    local found: mut {string} = {}
    for _, name in ipairs(assert(Fs.list(locks))) do
      if name:find("^cosmic%.mark%.") ~= nil then found[#found + 1] = name end
    end
    return found
  end
  local left, live = assert(Sandbox.mark()), assert(Sandbox.mark())
  assert(Fs.write(locks .. "/" .. left, ""))
  assert(Fs.write(locks .. "/" .. live, ""))
  local live_fd = assert(sys.open(locks .. "/" .. live, sys.O_RDWR))
  assert(sys.flock(live_fd, "exclusive", 0))
  local asked = cli({ "ask", "--sandbox", "write", "x" }, KEYED, { text_reply("ok") })
  assert(asked.code == 0, asked.err)
  local after = marks()
  if Sandbox.on_macos() then
    assert(#after == 1 and after[1] == live, table.concat(after, " "))
  else
    assert(#after == 2, "a mark is made only on macOS: " .. table.concat(after, " "))
  end
  local _, _ = sys.close(live_fd)
end

local function test_the_provider_is_chosen_and_its_refusals_say_what_to_do()
  home = scratch()
  local keyed: {string: string} = { OPENROUTER_API_KEY = "k" }
  local alias = cli({ "ask", "--provider", "openrouter", "--model", "haiku", "x" }, keyed, {})
  assert(alias.code == Flags.REFUSED and alias.err:find("is not a model of OpenRouter", 1, true) ~= nil, alias.err)
  local keyless = cli({ "ask", "--model", "anthropic/claude-haiku-4.5", "x" }, {}, {})
  assert(keyless.code ~= 0 and keyless.err:find("OPENROUTER_API_KEY", 1, true) ~= nil, keyless.err)
  local unknown = cli({ "ask", "--provider", "mythos", "x" }, keyed, {})
  assert(unknown.code == Flags.REFUSED, unknown.err)
end

--- `key` keeps a key it reads and never shows, says which are set, and refuses what is another provider's.
local function test_key_keeps_a_key_and_says_which_are_set()
  home = scratch()
  local secret <const> = "sk-proj-0123456789abcdef"
  local kept = cli({ "key", "openai" }, {}, {}, { " " .. secret .. " " })
  assert(kept.code == 0 and kept.out:find("keys.db", 1, true) ~= nil and not (kept.out .. kept.err):find(secret, 1, true),
    kept.out .. kept.err)
  -- A host has one key, which nothing replaces.
  local again = cli({ "key", "openai" }, {}, {}, { secret .. "9" })
  assert(again.code == Flags.UNDONE and again.err:find("cosmic agent key openai --clear", 1, true) ~= nil, again.err)
  assert(assert(Keys.unset(home .. "/.config/cosmic/keys.db", function(_: string): string?
    return nil
  end))["OPENAI_API_KEY"] == secret)
  local listed = cli({ "key" }, KEYED, {})
  assert(listed.out == "anthropic: set by ANTHROPIC_API_KEY\nopenai: kept in " .. home ..
      "/.config/cosmic/keys.db\ngemini: none\nopenrouter: none\ngithub: none", listed.out)
  assert(cli({ "key", "openai", "--clear" }, {}, {}).code == 0)
  -- A key of another host is for the programs of a machine.
  assert(cli({ "key", "Api.example.com:443" }, {}, {}, { "a-key-of-any-form" }).code == 0)
  local hosts = cli({ "key" }, {}, {}).out
  assert(hosts:find("github: none\napi.example.com: kept in ", 1, true) ~= nil, hosts)
  assert(cli({ "key", "Api.example.com:443" }, {}, {}, {}).err:find("has a key already", 1, true) ~= nil)
  assert(cli({ "key", "api.example.com", "--clear" }, {}, {}).code == 0)
  -- The key for Tailscale's control server is one that no program can send as `key:HOST`.
  assert(cli({ "key", "controlplane.tailscale.com" }, {}, {}, { "tskey-auth-1234567890" }).code == 0)
  assert(cli({ "key" }, {}, {}).out:find("controlplane.tailscale.com", 1, true) ~= nil)
  assert(cli({ "key", "controlplane.tailscale.com", "--clear" }, {}, {}).code == 0)
  local short = cli({ "key", "api.example.com" }, {}, {}, { "short" })
  assert(short.code == Flags.UNDONE and short.err:find("it is not 16 to", 1, true) ~= nil, short.err)
  assert(cli({ "key" }, {}, {}).out == "anthropic: none\nopenai: none\ngemini: none\nopenrouter: none\ngithub: none")
  for _, bad in ipairs({ { "key", "openai", secret }, { "key", "mine" }, { "key", "--clear" },
      { "key", "github", "--app", "my app" }, { "key", "openai", "--app", "Iv23liExample" } }) do
    local refused = cli(bad, {}, {}, { secret })
    assert(refused.code == Flags.REFUSED and not refused.err:find(secret, 1, true), refused.err)
  end
  local other = cli({ "key", "anthropic" }, {}, {}, { secret })
  assert(other.code == Flags.UNDONE and not other.err:find(secret, 1, true) and not other.err:find("usage:", 1, true), other.err)
  assert(cli({ "key", "openai" }, {}, {}).code == Flags.UNDONE, "the input ended")
end

--- `model` lists the models there are a key for, and what it keeps answers fresh sessions alone.
local function test_model_chooses_who_answers_fresh_sessions()
  home = scratch()
  assert(cli({ "model" }, {}, {}).code == Flags.UNDONE, "no key")
  local r, a = cli({ "model" }, KEYED, {})
  assert(r.code == 0 and r.out:find("* opus  claude-opus-5-6  anthropic\n  sonnet  ", 1, true) == 1, r.out .. r.err)
  r, a = cli({ "ask", "x" }, KEYED, { text_reply("ok") })
  assert(a.sent[1]!["model"] == "claude-opus-5-6")
  r = cli({ "model", "haiku" }, KEYED, {})
  assert(r.code == 0 and r.out:find("New sessions use claude-haiku-5-5", 1, true) == 1, r.out .. r.err)
  assert(assert(Fs.read(home .. "/.config/cosmic/settings")) == "agent: model haiku\n")
  r = cli({ "model", "--json" }, KEYED, {})
  assert(r.out:find('{"fresh":true,"model":"claude-haiku-5-5","name":"haiku","provider":"anthropic"}', 1, true) ~= nil and
      r.out:find('{"fresh":false,"model":"claude-opus-5-6"', 1, true) ~= nil, r.out)
  -- A session goes on with its own model, and a fresh one asks the choice, but for what its line names.
  r, a = cli({ "ask", "--continue", "x" }, KEYED, { text_reply("ok") })
  assert(a.sent[1]!["model"] == "claude-opus-5-6", r.err)
  r, a = cli({ "ask", "x" }, KEYED, { text_reply("ok") })
  assert(a.sent[1]!["model"] == "claude-haiku-5-5", r.err)
  r, a = cli({ "ask", "--model", "sonnet", "x" }, KEYED, { text_reply("ok") })
  assert(a.sent[1]!["model"] == "claude-sonnet-5-6", r.err)
  -- Its key is gone: that is said, and nobody else is asked. A provider that is named has its own.
  r, a = cli({ "ask", "x" }, { OPENAI_API_KEY = "k" }, {})
  assert(r.code == Flags.UNDONE and #a.sent == 0 and r.err:find("you chose haiku", 1, true) ~= nil, r.err)
  local other = ""
  answering = function(url: string, _: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    other = url
    return { status = 500, headers = {}, body = Stream.from_string("") }
  end
  r = cli({ "ask", "--provider", "openai", "x" }, { OPENAI_API_KEY = "k" }, {})
  answering = nil
  assert(other:find("api.openai.com", 1, true) ~= nil and r.err:find("gpt-6.2-sol answers", 1, true) ~= nil, r.err)
  -- With nothing chosen, a key of any provider helps. With a provider named, only its own does.
  assert(cli({ "model", "--clear" }, {}, {}).code == 0)
  r = cli({ "ask", "x" }, {}, {})
  assert(r.code == Flags.UNDONE and r.err:find("or OPENAI_API_KEY, GEMINI_API_KEY", 1, true) ~= nil, r.err)
  r = cli({ "ask", "--provider", "openai", "x" }, {}, {})
  assert(r.code == Flags.UNDONE and r.err:find("set OPENAI_API_KEY", 1, true) ~= nil and r.err:find("GEMINI", 1, true) == nil, r.err)
  assert(cli({ "model", "haiku" }, KEYED, {}).code == 0)
  r = cli({ "model", "mythos" }, KEYED, {})
  assert(r.code == Flags.REFUSED and assert(Fs.read(home .. "/.config/cosmic/settings")) == "agent: model haiku\n", r.err)
  r = cli({ "model", "haik" }, KEYED, {})
  assert(r.code == Flags.REFUSED and r.err:find("do you mean haiku?", 1, true) ~= nil, r.err)
  r = cli({ "model", "gpt-9" }, KEYED, {})
  assert(r.code == Flags.UNDONE and r.err:find("OPENAI_API_KEY", 1, true) ~= nil, r.err)
  for _, bad in ipairs({ { "model", "a", "b" }, { "model", "--clear", "haiku" }, { "model", "--json", "haiku" } }) do
    assert(cli(bad, KEYED, {}).code == Flags.REFUSED)
  end
  assert(cli({ "model", "--clear" }, KEYED, {}).code == 0)
  assert(cli({ "model" }, KEYED, {}).out:find("* opus", 1, true) == 1)
end

--- A session that is started again, and one that changes its model, stay at the root of OpenAI's API that the line named.
local function test_a_model_of_any_name_stays_at_its_root()
  home = scratch()
  local env: mut {string: string} = { OPENAI_API_KEY = "k", OPENROUTER_API_KEY = "k", OPENAI_BASE_URL = "https://proxy.test/v1" }
  local asked: mut {string} = {}
  answering = function(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    local body = opts.body
    if body is string then
      local text = url .. " " .. tostring(assert(Json.decode_object(body))["model"])
      asked[#asked + 1] = text
    end
    return { status = 500, headers = {}, body = Stream.from_string("") }
  end
  cli({ "chat", "--provider", "openai", "--model", "meta/llama" }, env, {}, { "one", "/model meta/other", "two" })
  local id = cli({ "sessions", "--json" }, KEYED, {}).out:match('"id":"(%w+)"')
  env["COSMIC_AGENT_HELD"], env["COSMIC_AGENT_GOES_ON"] = "1", assert(id) .. " off"
  cli({ "chat", "--provider", "openai", "--model", "meta/llama" }, env, {}, { "three" })
  answering = nil
  assert(#asked >= 3, table.concat(asked, "\n"))
  for at, line in ipairs(asked) do
    assert(line:find("^https://proxy.test/v1/") ~= nil and line:find(if at == 1 then "meta/llama" else "meta/other" end, 1, true) ~= nil,
      table.concat(asked, "\n"))
  end
end

--- A choice that only another root of OpenAI's API takes is named where it is refused, and one that COSMIC_AGENT_PROVIDER
--- sets aside is said to be.
local function test_a_choice_that_does_not_fit_is_said()
  home = scratch()
  local any = { OPENAI_API_KEY = "k", COSMIC_AGENT_PROVIDER = "openai" }
  assert(cli({ "model", "llama3" }, any, {}).code == 0)
  local r = cli({ "ask", "x" }, KEYED, {})
  assert(r.code == Flags.REFUSED and r.err:find("you chose llama3", 1, true) ~= nil, r.err)
  local a: Api
  r, a = cli({ "ask", "--provider", "anthropic", "x" }, KEYED, { text_reply("ok") })
  assert(r.code == 0 and a.sent[1]!["model"] == "claude-opus-5-6", r.err)
  local both = { ANTHROPIC_API_KEY = "k", OPENAI_API_KEY = "k", COSMIC_AGENT_PROVIDER = "openai" }
  assert(cli({ "model", "haiku" }, both, {}).out:find("COSMIC_AGENT_PROVIDER sets another", 1, true) ~= nil)
end

--- A prompt over rpc has the model that it names answer from then on, and one whose model cannot be had goes to no other.
local function test_a_prompt_over_rpc_names_its_model()
  home = scratch()
  local r, a = cli({ "rpc" }, KEYED, { text_reply("ok"), text_reply("ok") }, { '{"type":"prompt","text":"a","model":"mythos"}',
    '{"type":"prompt","text":"b","model":"sol"}', '{"type":"steer","text":"c","model":"haiku"}', '{"type":"prompt","text":"d","model":1}',
    '{"type":"prompt","text":"e","model":"haiku"}', '{"type":"prompt","text":"f"}' })
  assert(#a.sent == 2 and a.sent[1]!["model"] == "claude-haiku-5-5" and a.sent[2]!["model"] == "claude-haiku-5-5", r.out)
  for _, part in ipairs({ "no provider has the model mythos", "no credential: set OPENAI_API_KEY", "no attachments and no model", "model must be a string naming a model",
      '{"model":"claude-haiku-5-5","type":"model"}' }) do
    assert(r.out:find(part, 1, true) ~= nil, part .. " is not in " .. r.out)
  end
  local _, ends = r.out:gsub('"ok":false', "")
  assert(ends == 2, r.out)
end

--- OpenRouter's models are read from its list, with no key, and a name that is not there is refused.
local function test_model_reads_the_list_of_openrouter()
  home = scratch()
  local env = { OPENROUTER_API_KEY = "k", OPENROUTER_BASE_URL = "https://router.test" }
  local list = '{"data":[{"id":"moon/kimi-k3"},{"id":"moon/kimi-k3:batch"},{"id":"moon/free:free"},{"id":"a b/\\u001b[2J"}]}'
  local status, asked = 200, ""
  answering = function(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
    asked = url
    assert(next(opts.headers or {}) == nil)
    return { status = status, headers = {}, body = Stream.from_string(list) }
  end
  local r = cli({ "model" }, env, {})
  assert(asked:find("https://router.test/models?", 1, true) == 1, asked)
  assert(r.out == "* anthropic/claude-sonnet-5.6  openrouter\n  moon/kimi-k3  openrouter\n  moon/free:free  openrouter", r.out .. r.err)
  r = cli({ "model", "kimi" }, env, {})
  assert(r.code == Flags.REFUSED and r.err:find("do you mean moon/kimi-k3?", 1, true) ~= nil, r.err)
  r = cli({ "model", "moon/kimi-k4" }, env, {})
  assert(r.code == Flags.REFUSED and r.err:find("no model moon/kimi-k4", 1, true) ~= nil, r.err)
  assert(cli({ "model", "moon/kimi-k3:nitro" }, env, {}).code == 0)
  -- With no list, a name is taken as it is.
  status = 500
  r = cli({ "model", "moon/kimi-k4" }, env, {})
  assert(r.code == 0 and r.err:find("HTTP 500", 1, true) ~= nil, r.err)
  answering = nil
end

--- `/model` in a chat has another model answer from the next prompt on, which the session keeps.
local function test_a_chat_changes_its_model()
  home = scratch()
  local r, a = cli({ "chat", "--model", "sonnet" }, KEYED, { text_reply("one"), text_reply("two") },
    { "/model", "first", "/model haiku", "/model mythos", "second", "/exit" })
  assert(r.code == 0 and #a.sent == 2, r.err)
  assert(a.sent[1]!["model"] == "claude-sonnet-5-6" and a.sent[2]!["model"] == "claude-haiku-5-5", r.err)
  assert(r.err:find("claude-sonnet-5-6 answers, by anthropic", 1, true) ~= nil and
      r.err:find("now uses claude-haiku-5-5", 1, true) ~= nil and r.err:find("/model: no provider has the model mythos", 1, true) ~= nil, r.err)
  r = cli({ "rpc", "--continue" }, KEYED, {})
  assert(r.out:find('"model":"claude-haiku-5-5","type":"session"', 1, true) ~= nil, r.out)
end

--- `/clear` in a chat, and clear by rpc, begin anew in the same session, which still tells all.
local function test_a_chat_begins_anew()
  home = scratch()
  local r, a = cli({ "chat" }, KEYED, { text_reply("one"), text_reply("two") }, { "first", "/clear", "second", "/exit" })
  assert(r.code == 0 and #a.sent == 2 and r.err:find("begins anew", 1, true) ~= nil, r.err)
  assert(said(a, 2):find("first", 1, true) == nil and said(a, 2):find("second", 1, true) ~= nil, said(a, 2))
  r, a = cli({ "rpc", "--continue" }, KEYED, { text_reply("three") },
    { '{"type":"clear"}', '{"type":"prompt","text":"third"}', '{"type":"history"}' })
  assert(#a.sent == 1 and said(a, 1):find("second", 1, true) == nil, said(a, 1))
  assert(select(2, r.out:gsub('"type":"clear"', "")) == 3 and r.out:find('"past":true,"type":"clear"', 1, true) ~= nil, r.out)
  -- What is typed after a clear while a turn runs waits for it, and an abort leaves the clear.
  r, a = cli({ "chat" }, KEYED, { text_reply("one"), text_reply("two") }, { "old", "/exit" }, { "/clear", "new" })
  assert(#a.sent == 2 and said(a, 2):find("old", 1, true) == nil and said(a, 2):find("new", 1, true) ~= nil, r.err)
  r = cli({ "rpc" }, KEYED, {}, { '{"type":"prompt","text":"go"}' }, { '{"type":"clear"}', '{"type":"abort"}' })
  assert(r.out:find('"type":"clear"', 1, true) ~= nil, r.out)
  local ids: mut {string} = {}
  for id in cli({ "sessions", "--json" }, KEYED, {}).out:gmatch('"id":"(%w+)"') do
    ids[#ids + 1] = id
  end
  -- The newest is first.
  r = cli({ "show", "--session", ids[#ids]! }, KEYED, {})
  assert(r.out:find("> first\n\none\n\n---\n\n*The agent begins anew here.*\n\n> second\n", 1, true) ~= nil, r.out)
end

--- What `key github` keeps is the token of a run whose environment names no credential of GitHub.
local function test_a_kept_sign_in_to_github_is_a_runs_token()
  home = scratch()
  local path = assert(Factotum.path(function(name: string): string?
    return if name == "HOME" then home else nil end
  end))
  local function keep(secret: string)
    Poll.within(function()
      assert(assert(Factotum.open(path)):close())
    end)
    local db <close> = assert(Sqlite.open(path, { writable = true }))
    assert(db:run("INSERT OR REPLACE INTO keys (host, proto, secret) VALUES ('github.com', 'oauth', ?1)", { secret }))
  end
  keep('{"client":"Iv23liExample","token":"ghu_0123456789","refresh":"ghr_0123456789"}')
  local listed = cli({ "key" }, {}, {})
  assert(listed.out:find("github: signed in, kept in ", 1, true) ~= nil and listed.out:find("ghu_", 1, true) == nil, listed.out)
  local by_env = cli({ "key" }, { GITHUB_TOKEN = "t" }, {})
  assert(by_env.out:find("github: set by GITHUB_TOKEN", 1, true) ~= nil, by_env.out)
  -- `cosmic machine` gives its programs the name of the token.
  local named = cli({ "key" }, { GITHUB_TOKEN = "key:api.github.com" }, {})
  assert(named.out:find("github: signed in", 1, true) ~= nil, named.out)
  local told = cli({ "prompt" }, {}, {})
  assert(told.code == 0 and told.out:find("Host.git_push", 1, true) ~= nil and told.err == "", told.out .. told.err)
  -- The environment's App comes first, and is not mixed with it.
  local own = cli({ "prompt" }, { GITHUB_APP_CLIENT_ID = "c" }, {})
  assert(own.code == Flags.UNDONE and own.err:find("GITHUB_APP_KEY_FILE", 1, true) ~= nil, own.err)
  -- One that ended is told, and the run goes on without.
  keep('{"client":"Iv23liExample","token":"ghu_0123456789","ends":1000}')
  local ended = cli({ "prompt" }, {}, {})
  assert(ended.code == 0 and ended.out:find("Host.git_push", 1, true) == nil and
      ended.err:find("cosmic agent key github", 1, true) ~= nil, ended.err)
  assert(cli({ "key" }, {}, {}).out:find("github: none", 1, true) ~= nil, "what has ended stays")
  keep('{"client":"Iv23liExample","token":"ghu_0123456789"}')
  local again = cli({ "key", "github" }, {}, {})
  assert(again.code == Flags.UNDONE and again.err:find("github has a key already", 1, true) ~= nil, again.err)
  assert(cli({ "key", "github", "--clear" }, {}, {}).code == 0)
  assert(cli({ "key" }, {}, {}).out:find("github: none", 1, true) ~= nil)
end

--- The model's name says the provider; with no name, the first whose key is set answers, and where more than one is, a
--- line says which.
local function test_the_model_or_the_keys_choose_the_provider()
  home = scratch()
  local both: {string: string} = { ANTHROPIC_API_KEY = "k", OPENAI_API_KEY = "o" }
  local wire = 'data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","content":[' ..
    '{"type":"output_text","text":"by gpt"}]}}\n\ndata: {"type":"response.completed","response":{"status":"completed"}}\n\n'
  local function asked(args: {string}, env: {string: string}): string, string, string
    local url, by = "", ""
    answering = function(to: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
      -- OpenRouter is asked what the model takes, which this one does not say.
      if opts.method == "GET" then
        return { status = 404, headers = {}, body = Stream.from_string("") }
      end
      local headers, body = opts.headers or {}, opts.body
      url, by = to, (headers["authorization"] or headers["x-api-key"] or headers["x-goog-api-key"] or "") .. " " ..
        tostring(assert(Json.decode_object(if body is string then body else "" end))["model"])
      return { status = 200, headers = {}, body = Stream.from_string(wire) }
    end
    local r = cli(args, env, {})
    answering = nil
    return url, by, r.err
  end
  local url, by, err = asked({ "ask", "x" }, { OPENAI_API_KEY = "o" })
  assert(url == "https://api.openai.com/v1/responses" and by == "Bearer o gpt-6.2-sol", url .. " " .. by .. err)
  assert(err:find("gpt-6.2-sol answers, by openai (use --model to override, or cosmic agent model to choose one)", 1, true) ~= nil, err)
  url, by, err = asked({ "ask", "x" }, both)
  assert(by == "k " .. Models.id("opus") and err:find(Models.id("opus") .. " answers, by anthropic", 1, true) ~= nil, by .. err)
  url, by = asked({ "ask", "x" }, { OPENROUTER_API_KEY = "r" })
  assert(url == "https://openrouter.ai/api/v1/chat/completions" and by == "Bearer r " .. Models.FIRST["openrouter"]!, url .. " " .. by)
  local google = "https://generativelanguage.googleapis.com/v1beta/models/"
  url, by = asked({ "ask", "x" }, { GEMINI_API_KEY = "g" })
  assert(url == google .. "gemini-helium:streamGenerateContent?alt=sse" and by == "g nil", url .. " " .. by)
  url = asked({ "ask", "--model", "gemini-9", "x" }, { GEMINI_API_KEY = "g", OPENAI_API_KEY = "o" })
  assert(url == google .. "gemini-9:streamGenerateContent?alt=sse", url)
  url, by, err = asked({ "ask", "--model", "luna", "x" }, both)
  assert(by == "Bearer o gpt-6-luna" and not err:find("answers", 1, true), by .. err)
  url, by = asked({ "ask", "--continue", "x" }, both)
  assert(by == "Bearer o gpt-6-luna" and url == "https://api.openai.com/v1/responses", by .. url)
  local other = cli({ "ask", "--continue", "--provider", "anthropic", "x" }, KEYED, {})
  assert(other.code == Flags.REFUSED and other.err:find("belongs to the provider openai", 1, true) ~= nil, other.err)
  -- A model whose name says no provider is sent to none by a guess.
  asked({ "ask", "--provider", "openai", "--model", "mine", "x" }, both)
  local unsaid = cli({ "ask", "--continue", "x" }, KEYED, {})
  assert(unsaid.code == Flags.REFUSED and unsaid.err:find("model mine has no known provider", 1, true) ~= nil, unsaid.err)
  url, by = asked({ "ask", "--continue", "--provider", "openai", "x" }, both)
  assert(by == "Bearer o mine" and url == "https://api.openai.com/v1/responses", by .. url)

  -- A kept key signs too, after any that the environment holds, and no program that the tools start is given it.
  for provider, key in pairs({ anthropic = "sk-ant-0123456789abcdef", openrouter = "sk-or-v1-0123456789abcdef" }) do
    assert(Keys.add(home .. "/.config/cosmic/keys.db", Keys.HOSTS[provider]!, key))
  end
  url, by = asked({ "ask", "x" }, {})
  assert(by == "sk-ant-0123456789abcdef " .. Models.id("opus"), by)
  url, by, err = asked({ "ask", "x" }, { OPENAI_API_KEY = "o" })
  assert(by == "Bearer o gpt-6.2-sol", by .. err)
  -- A session held is handed it, and takes it out of the environment that what it starts inherits.
  assert(Env.with("ANTHROPIC_API_KEY", "sk-ant-handed", function()
    url, by = asked({ "ask", "x" }, { OPENAI_API_KEY = "o", COSMIC_AGENT_HELD = "1", COSMIC_AGENT_KEPT = "anthropic" })
    assert(by == "Bearer o gpt-6.2-sol", by)
    assert(Env.get("ANTHROPIC_API_KEY") == nil)
  end))
  -- No grant gives the tools the file, nor the one that a link in its place leads to.
  local elsewhere = scratch()
  assert(cli({ "policy", "--grant", elsewhere .. ":r" }, {}, {}).code == 0)
  assert(Fs.rename(home .. "/.config/cosmic/keys.db", elsewhere .. "/keys.json"))
  assert(Fs.symlink(elsewhere .. "/keys.json", home .. "/.config/cosmic/keys.db"))
  for _, dir in ipairs({ home .. "/.config", elsewhere }) do
    local policed = cli({ "policy", "--grant", dir .. ":r" }, {}, {})
    assert(policed.code ~= 0, policed.out)
  end
  -- Nor one of a secret that the environment names, where it lies outside the working directory.
  local secrets = scratch()
  assert(Fs.write(secrets .. "/app.pem", "key"))
  for _, name in ipairs({ "GITHUB_APP_KEY_FILE", "ANTHROPIC_IDENTITY_TOKEN_FILE" }) do
    for _, path in ipairs({ secrets, secrets .. "/app.pem" }) do
      assert(cli({ "policy", "--grant", path .. ":r" }, {}, {}).code == 0, path)
      assert(cli({ "policy", "--grant", path .. ":r" }, { [name] = secrets .. "/app.pem" }, {}).code ~= 0, name .. " " .. path)
    end
    -- By a link to it, and where it is not there yet.
    assert(Fs.symlink(secrets .. "/app.pem", elsewhere .. "/" .. name))
    assert(cli({ "policy", "--grant", secrets .. ":r" }, { [name] = elsewhere .. "/" .. name }, {}).code ~= 0, name)
    assert(cli({ "policy", "--grant", secrets .. ":r" }, { [name] = secrets .. "/later.pem" }, {}).code ~= 0, name)
    -- One in the working directory stops no session there.
    assert(cli({ "policy" }, { [name] = "app.pem" }, {}).code == 0, name)
  end
  local keyless = cli({ "ask", "--model", "gpt-6-luna", "x" }, KEYED, {})
  assert(keyless.code == Flags.UNDONE and keyless.err:find("set OPENAI_API_KEY", 1, true) ~= nil, keyless.err)
end

local function test_ask_sends_its_images_and_refuses_a_bad_one()
  home = scratch()
  local dir = scratch()
  local png = dir .. "/shot.png"
  assert(Fs.write(png, "\137PNG\r\n\26\nrest"))
  local text = dir .. "/notes.txt"
  assert(Fs.write(text, "words"))
  local r, a = cli({ "ask", "--image", png, "--image", png, "what is this?" }, KEYED, { text_reply("a shot") })
  assert(r.code == 0 and r.out == "a shot", r.out .. r.err)
  local body = assert(Json.encode(sent(a, 1)))
  local _, count = body:gsub('"type":"image"', "")
  assert(count == 2 and body:find('"media_type":"image/png"', 1, true) ~= nil, body)
  local bad = cli({ "ask", "--image", text, "x" }, KEYED, {})
  assert(bad.code == Flags.UNDONE and bad.err:find("not an image", 1, true) ~= nil and
      bad.err:find(text, 1, true) ~= nil, bad.err)
  local gone = cli({ "ask", "--image", dir .. "/none.png", "x" }, KEYED, {})
  assert(gone.code == Flags.UNDONE and gone.err:find("none.png", 1, true) ~= nil, gone.err)
  -- Standard input holds one image at most, and not where it is the prompt.
  local twice = cli({ "ask", "--image", "-", "--image", "-", "x" }, KEYED, {})
  assert(twice.code == Flags.UNDONE, twice.err)
  local stdin = cli({ "ask", "--image", "-", "x" }, KEYED, {})
  assert(stdin.code == Flags.UNDONE and stdin.err:find("standard input: not an image", 1, true) ~= nil, stdin.err)
  -- Five large images pass what a session keeps: refused before the session starts.
  local large = dir .. "/large.png"
  assert(Fs.write(large, "\137PNG\r\n\26\n" .. string.rep("x", 3800000)))
  local many = cli({ "ask", "--json", "--image", large, "--image", large, "--image", large, "--image", large,
    "--image", large, "x" }, KEYED, {})
  assert(many.code == Flags.UNDONE and many.out == "" and many.err:find("send fewer", 1, true) ~= nil,
    many.out .. many.err)
  -- Only ask takes the option.
  assert(cli({ "chat", "--image", png }, KEYED, {}).code == Flags.REFUSED)
end

--- A chat's line sends the pictures it names, and one typed while the model works waits for the turn's end.
local function test_a_chats_line_sends_the_pictures_it_names()
  home = scratch()
  local dir = scratch()
  local png, text = dir .. "/my shot.png", dir .. "/words.png"
  assert(Fs.write(png, assert(Image.encode({ width = 1, height = 1, rgba = "\1\2\3\255" }))))
  -- A PNG's first bytes alone, which the provider would refuse again with every later prompt.
  assert(Fs.write(text, "\137PNG\r\n\26\nrest"))
  local function images(a: Api, i: integer): integer
    local _, count = assert(Json.encode(assert(Json.to_array(sent(a, i)["messages"])))):gsub('"type":"image"', "")
    return count
  end
  local r, a = cli({ "chat" }, KEYED, { text_reply("one"), text_reply("two"), text_reply("three") },
    { "make a logo.png", "what is in " .. png:gsub(" ", "\\ ") .. "?", "and in '" .. text .. "'?" })
  assert(r.code == 0 and #a.sent == 3, r.out .. r.err)
  assert(images(a, 1) == 0 and images(a, 2) == 1 and images(a, 3) == 1, r.err)
  assert(r.err:find("attached picture " .. png, 1, true) ~= nil, r.err)
  assert(r.err:find("sending prompt without picture: " .. text .. ": ", 1, true) ~= nil and
      r.err:find("logo.png", 1, true) == nil, r.err)
  r, a = cli({ "chat" }, KEYED, { { content = { run_call("t1", "local _ = 1") }, stop_reason = "tool_use" },
    text_reply("one"), text_reply("two") }, { "first" }, { "see '" .. png .. "'", "/exit" })
  assert(r.code == 0 and #a.sent == 3 and images(a, 2) == 0 and images(a, 3) == 1, r.out .. r.err)
  assert(r.err:find("a line with a picture waits", 1, true) ~= nil, r.err)
  -- A name with no file steers, and a picture that the model refuses is told of.
  r, a = cli({ "chat" }, KEYED, { { content = { run_call("t1", "local _ = 1") }, stop_reason = "tool_use" },
    text_reply("one") }, { "first" }, { "stop, keep logo.png", "/exit" })
  assert(r.code == 0 and #a.sent == 2 and said(a, 2):find("stop, keep logo.png", 1, true) ~= nil, r.out .. r.err)
  r = cli({ "chat" }, KEYED, { "400 no pictures" }, { "see '" .. png .. "'" })
  assert(r.err:find("start a new chat", 1, true) ~= nil, r.err)
end

--- `--run-text` gives the model the file's words for the run tool, and `prompt` shows them.
local function test_a_run_text_file_is_what_the_model_reads_of_run()
  home = scratch()
  local file = home .. "/run.txt"
  assert(Fs.write(file, "my words of run"))
  local r, a = cli({ "ask", "--run-text", file, "hi" }, KEYED, { text_reply("ok") })
  assert(r.code == 0, r.err)
  local tools = assert(Json.encode(sent(a, 1)["tools"]!))
  assert(tools:find('"description":"my words of run"', 1, true) ~= nil and tools:find("Host", 1, true) == nil, tools)
  local shown = cli({ "prompt", "--commands", "--run-text", file }, {}, {})
  assert(shown.out:find('<tool name="run">\nmy words of run\n</tool>', 1, true) ~= nil, shown.out)
  assert(Fs.write(file, "\n"))
  for _, sub in ipairs({ "ask", "prompt" }) do
    local words = if sub == "ask" then { sub, "--run-text", file, "hi" } else { sub, "--run-text", file } end
    local empty = cli(words, KEYED, {})
    assert(empty.code == Flags.UNDONE and empty.err:find("file is empty", 1, true) ~= nil, empty.err)
  end
  local gone = cli({ "ask", "--run-text", file .. ".none", "hi" }, KEYED, {})
  assert(gone.code == Flags.UNDONE and gone.err:find("--run-text", 1, true) ~= nil, gone.err)
end

--- A file the agent itself reads is not read through a link that a command may have left, with a sandbox or without
--- one: a link beneath a writable grant that leads out of it.
local function test_the_agent_reads_no_file_through_a_planted_link()
  home = scratch()
  local open, away = assert(Fs.absolute(scratch())), assert(Fs.absolute(scratch()))
  assert(Fs.write(away .. "/file", '{"servers": {}}'))
  assert(Fs.symlink(away .. "/file", open .. "/link"))
  local link = open .. "/link"
  local function refused(what: string, argv: {string}, env: {string: string})
    local words: mut {string} = { table.unpack(argv) }
    for _, word in ipairs({ "--grant", open .. ":rw", "--sandbox", "read" }) do
      words[#words + 1] = word
    end
    local ran = cli(words, env, {})
    assert(ran.code == Flags.REFUSED and ran.err:find(what .. " " .. link .. ": reached through the link", 1, true) ~= nil,
      what .. ": " .. ran.err)
  end
  refused("--mcp", { "ask", "hi", "--mcp", link }, KEYED)
  refused("--run-text", { "ask", "hi", "--run-text", link }, KEYED)
  refused("GITHUB_APP_KEY_FILE", { "ask", "hi" }, { ANTHROPIC_API_KEY = "k", GITHUB_APP_KEY_FILE = link })
  refused("ANTHROPIC_IDENTITY_TOKEN_FILE", { "ask", "hi" }, { ANTHROPIC_IDENTITY_TOKEN_FILE = link })
  -- The commands' kept home, whose links are held with no sandbox too.
  local kept = home .. "/.cache/cosmic/agent/home"
  assert(Fs.mkdirs(kept, 0x1c0))
  assert(Fs.symlink(away .. "/file", kept .. "/link"))
  local off = cli({ "ask", "--sandbox", "off", "--mcp", kept .. "/link", "hi" }, KEYED, {})
  assert(off.code == Flags.REFUSED and off.err:find("--mcp " .. kept .. "/link: reached", 1, true) ~= nil, off.err)
end

local function test_ask_refuses_audio_on_the_messages_api_and_a_bad_clip()
  home = scratch()
  local dir = scratch()
  local wav = dir .. "/memo.wav"
  assert(Fs.write(wav, "RIFF\0\0\0\0WAVEfmt "))
  local text = dir .. "/notes.txt"
  assert(Fs.write(text, "words"))
  local refused, a = cli({ "ask", "--audio", wav, "what is said?" }, KEYED, { text_reply("never") })
  assert(refused.code ~= 0 and refused.err:find("does not support audio", 1, true) ~= nil, refused.err)
  assert(#a.sent == 0)
  -- Refused before the session starts: --json shows no session event that no end event follows.
  local json = cli({ "ask", "--json", "--audio", wav, "x" }, KEYED, {})
  assert(json.code == Flags.REFUSED and json.out == "" and json.err:find("does not support audio", 1, true) ~= nil,
    json.out .. json.err)
  -- A session already started on the Messages API is refused alike, and keeps going without the clip.
  assert(cli({ "ask", "hi" }, KEYED, { text_reply("hello") }).code == 0)
  local kept = cli({ "ask", "--json", "--audio", wav, "x" }, KEYED, {})
  assert(kept.code == Flags.REFUSED and kept.out == "" and kept.err:find("does not support audio", 1, true) ~= nil,
    kept.out .. kept.err)
  local bad = cli({ "ask", "--audio", text, "x" }, KEYED, {})
  assert(bad.code == Flags.UNDONE and bad.err:find("not audio", 1, true) ~= nil and
      bad.err:find(text, 1, true) ~= nil, bad.err)
  -- Standard input is shared with the images: one reader only.
  local both = cli({ "ask", "--image", "-", "--audio", "-", "x" }, KEYED, {})
  assert(both.code == Flags.UNDONE, both.err)
  assert(cli({ "chat", "--audio", wav }, KEYED, {}).code == Flags.REFUSED)
end

local function test_the_command_line_is_refused_where_it_should_be()
  home = scratch()
  local none = cli({}, KEYED, {})
  assert(none.code == Flags.REFUSED and none.err:find("needs a command: ask, chat", 1, true) ~= nil, none.err)
  assert(cli({ "nope" }, KEYED, {}).err:find("no such command: nope; usage: cosmic agent ask [prompt...] | <chat|", 1,
    true) ~= nil)
  assert(cli({ "serve", "codex" }, KEYED, {}).err:find("serve: takes one word, claude or agent", 1, true) ~= nil)
  assert(cli({ "serve", "--port", "0" }, KEYED, {}).code == Flags.REFUSED)
  assert(cli({ "sessions", "--jsn" }, KEYED, {}).err:find("sessions: no such option: --jsn", 1, true) ~= nil)
  assert(cli({ "chat", "--json" }, KEYED, {}).code == Flags.REFUSED)
  assert(cli({ "ask", "--chek", "x" }, KEYED, {}).code == Flags.REFUSED)
  local effort = cli({ "ask", "--effort", "huge", "x" }, KEYED, {})
  assert(effort.err:find("ask: --effort takes low, medium, high, xhigh or max, not huge", 1, true) ~= nil, effort.err)
  local model = cli({ "chat", "--model", "mythos" }, KEYED, {})
  assert(model.err:find("chat: no provider has the model mythos: anthropic has opus", 1, true) ~= nil, model.err)
  local haiku, ha = cli({ "ask", "--model", "haiku", "x" }, KEYED, { text_reply("h") })
  assert(haiku.code == 0, haiku.err)
  assert(sent(ha, 1)["model"] == "claude-haiku-5-5", haiku.err)
  local p = cli({ "prompt" }, {}, {})
  assert(p.code == 0 and p.out:find("<cwd>", 1, true) ~= nil and p.out:find("cosmic agent", 1, true) ~= nil, p.out)
  -- By default the model is told no program runs; --commands names Host.bash.
  assert(p.out:find("- run: ", 1, true) ~= nil and p.out:find("Host.bash", 1, true) == nil, p.out)
  local every = cli({ "prompt", "--commands" }, {}, {})
  assert(every.code == 0 and every.out:find("Host.bash", 1, true) ~= nil, every.out)
  -- The run tool's text is there, and what a session here would add: the GitHub rule and the MCP servers.
  assert(p.out:find('<tool name="run">\nRun a program in cosmic', 1, true) ~= nil and
      p.out:find("Host.git_push", 1, true) == nil, p.out)
  local mcp = scratch() .. "/mcp.json"
  assert(Fs.write(mcp, '{"servers": {"docs": {"url": "https://docs.example.com/mcp", "description": "the docs"}}}'))
  local whole = cli({ "prompt", "--mcp", mcp }, { GITHUB_TOKEN = "t" }, {})
  assert(whole.code == 0 and whole.out:find("Host.git_push", 1, true) ~= nil and
      whole.out:find("the docs", 1, true) ~= nil, whole.out .. whole.err)
  assert(cli({ "prompt", "--mcp", mcp .. ".none" }, {}, {}).code == Flags.UNDONE)
  local both = cli({ "prompt" }, { GITHUB_TOKEN = "t", GITHUB_APP_CLIENT_ID = "c" }, {})
  assert(both.code == Flags.UNDONE and both.err:find("prompt: ", 1, true) ~= nil, both.err)
  local extra = cli({ "prompt", "x" }, {}, {})
  assert(extra.code == Flags.REFUSED and extra.err:find("prompt: takes no words; usage: cosmic agent prompt", 1, true) ~=
      nil, extra.err)
  local chat = cli({ "chat", "--json" }, KEYED, {})
  assert(chat.err:find("; usage: cosmic agent chat [options]", 1, true) ~= nil, chat.err)
  -- The sessions database is the data directory's, its owner's alone.
  assert(cli({ "sessions" }, KEYED, {}).code == 0)
  assert((assert(Fs.stat(home .. "/.local/share/cosmic/agent/sessions.db")).mode & 0x1ff) == 0x180)
end
