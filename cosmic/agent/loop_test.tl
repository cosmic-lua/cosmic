--- The tools of a conversation in a program of its own, which has the file `loop`.

local type Agent = require("cosmic.agent")
local agent_fixture = require("internal.build.agent_fixture")
local AgentService = require("cosmic.agent.service")
local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Files = require("cosmic.agent.srv")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Loop = require("cosmic.agent.loop")
local Poll = require("cosmic.poll")
local Sessions = require("cosmic.agent.sessions")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local type Tools = require("cosmic.agent.tools")

Test.policy{ env = { "TMPDIR" }, loopback = { "127.0.0.1" } }

local type Answers = function(turn: AgentService.Turn): (true) | (nil, Failure)

--- What a test has.
local record Machine
  at: string
  --- What the API of a model was sent.
  sent: {{string: Json.Value}}
  --- Runs the loop of the conversation `id` as the program `name`, until `ends`, the function that it returns, is called.
  window: function(id: string, name: string): function()
  --- The programs that began a loop, in order.
  began: mut {string}
end

--- A tool that says which program runs it. With `wait`, it goes on until it is stopped.
local function who(name: string): Tools.Tool
  return { name = "who", snippet = "", guidelines = {}, description = "", schema = { type = "object" },
    run = function(input: Tools.Object, context: Tools.Context): Tools.Result
      local answer = Json.string_of(input["answer"])
      if answer ~= nil then return { text = "", is_error = false, answer = answer } end
      while input["wait"] == true and not context.stopped!() do
        assert(Clock.sleep(Clock.ms(1)))
      end
      return { text = name, is_error = false }
    end }
end

local function machine(tmp: string, replies: {Json.Value}, answers: Answers, body: function(Machine), slow?: integer, alone?: boolean)
  Poll.run(function()
    local api = agent_fixture.api(replies)
    local at <const> = tmp .. "/agent"
    local began: mut {string} = {}
    local function run(id: string, name: string, leaves: boolean, ready?: function()): (true) | (nil, Failure)
      local db <close> = assert(Sessions.open(tmp .. "/agents.db"))
      return Loop.hold(at, { id = id, db = db, cwd = "/", tools = { who(name) }, leaves = leaves,
        instructions = function(): string return "You are in the " .. name .. "." end }, function()
          began[#began + 1] = name
          if ready ~= nil then ready() end
        end)
    end
    local talks = assert(AgentService.new({ answers = answers, tools = { "machine" } }, tmp .. "/kept.db"))
    local service <close> = assert(Directory.serve(tmp .. "/n", talks.at))
    local agents <close> = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/", tools = { who("own") },
      api = function(_: string, model: string): (Agent.Options) | (nil, Failure)
        return { model = model, sign = agent_fixture.keyed("k"), base_url = "https://api.test", system = "", where = "", cwd = "/",
          send = api.send }
      end,
      loop = if alone == true then nil else function(id: string): (true) | (nil, Failure)
        if slow ~= nil and Clock.sleep(Clock.ms(slow)) == nil then
          return nil, Failure.cancelled()
        end
        return run(id, "service", true)
      end end,
      service = function(_: string): string return tmp .. "/n" end }))
    local served <close> = assert(Directory.serve(at, agents.at))
    body({ at = at, began = began, sent = api.sent, window = function(id: string, name: string): function()
      local has = false
      local task = Poll.spawn(function()
        assert(run(id, name, false, function() has = true end))
      end)
      while not has do
        assert(Clock.sleep(Clock.ms(1)))
      end
      return function()
        task:cancel()
        local _, _ = task:join()
      end
    end })
    assert(not service.closed and not served.closed)
    talks.close()
  end)
end

local function begin(at: string, settings: string): string
  local ctl = assert(sys.open(at .. "/clone", sys.O_RDWR))
  assert(sys.write(ctl, settings))
  local id = assert(assert(sys.read(ctl, 100)):match("^(%w+)\n"))
  assert(sys.close(ctl))
  return id
end

local function says(talk: string, text: string, want: string)
  assert(Fs.write(talk .. "/cons", text))
  local said, why = Fs.read(talk .. "/cons")
  assert((said or tostring(why)):find(want, 1, true) ~= nil, said or tostring(why))
end

local function call(input: {string: Json.Value}): Json.Value
  return { content = { { type = "tool_use", id = "t", name = "who", input = input } }, stop_reason = "tool_use" }
end
local NOTHING <const>: {string: Json.Value} = {}

local function test_a_window_has_the_loop_and_else_the_service_starts_one(tmp: string)
  local text_reply = agent_fixture.text_reply
  machine(tmp, { call(NOTHING), text_reply("one"), call({ answer = "done" }), call({ wait = true }), call(NOTHING), text_reply("two"), call(NOTHING), text_reply("three") },
    function(_: AgentService.Turn): (true) | (nil, Failure)
      return nil, Failure.new("nobody asks this")
    end, function(m: Machine)
      local id = begin(m.at, "model opus\ntools machine\n")
      local talk <const> = m.at .. "/" .. id
      local ends = m.window(id, "window")
      -- Another program cannot have it too.
      local fd, why = sys.open(talk .. "/loop", sys.O_RDWR)
      assert(fd == nil, tostring(why))
      says(talk, "a", "one")
      assert(assert(Fs.read(talk .. "/log")):find('"id":"t","text":"window"', 1, true) ~= nil)
      assert(assert(Json.encode(m.sent[1]!["system"]!)):find("You are in the window.", 1, true) ~= nil)
      -- A tool that answers the person ends the turn, as in this program.
      says(talk, "e", "done")
      -- The window goes away in the middle of an answer: that call fails, and the next one is for a program that the service starts.
      assert(Fs.write(talk .. "/cons", "b"))
      while assert(Fs.read(talk .. "/log")):find('"input":{"wait":true}', 1, true) == nil do
        assert(Clock.sleep(Clock.ms(1)))
      end
      ends()
      assert(Fs.read(talk .. "/cons") == "two")
      local log = assert(Fs.read(talk .. "/log"))
      assert(log:find('"is_error":true', 1, true) ~= nil and log:find('"id":"t","text":"service"', 1, true) ~= nil, log)
      -- The one that the service started has ended, so a window can have it again.
      ends = m.window(id, "again")
      says(talk, "d", "three")
      ends()
      assert(table.concat(m.began, " ") == "window service again", table.concat(m.began, " "))
    end)
end

--- An agent that answers elsewhere has the tools of the window too, and goes on when the window closes.
local function test_an_agent_elsewhere_has_the_tools_of_the_window(tmp: string)
  local calls, lost = 0, 0
  machine(tmp, {}, function(turn: AgentService.Turn): (true) | (nil, Failure)
    local input: {string: Json.Value} = { wait = turn.text == "wait" and lost == 0 }
    while true do
      calls = calls + 1
      local got, _ = turn:mcp({ jsonrpc = "2.0", id = 1, method = "tools/call", params = { name = "who", arguments = input } })
      if got ~= nil then return turn:reply(assert(Json.encode(got["result"]!))) end
      lost, input = lost + 1, NOTHING
      if Clock.sleep(Clock.ms(1)) == nil then return nil, Failure.cancelled() end
    end
  end, function(m: Machine)
    local id = begin(m.at, "model echo\ntools machine\n")
    local talk <const> = m.at .. "/" .. id
    local ends = m.window(id, "window")
    says(talk, "go", '"text":"window"')
    assert(Fs.write(talk .. "/cons", "wait"))
    while calls < 2 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(Clock.sleep(Clock.ms(20)))
    ends()
    local said = assert(Fs.read(talk .. "/cons"))
    assert(said:find('"text":"service"', 1, true) ~= nil and lost > 0, said)
  end)
end

--- The text of the window comes after what the server itself says of the tools.
local function test_an_agent_elsewhere_is_told_the_instructions(tmp: string)
  machine(tmp, {}, function(turn: AgentService.Turn): (true) | (nil, Failure)
    local got = assert(turn:mcp({ jsonrpc = "2.0", id = 1, method = "initialize", params = NOTHING }))
    return turn:reply(assert(Json.string_of(assert(Json.object_of(got["result"]))["instructions"])))
  end, function(m: Machine)
    local id = begin(m.at, "model echo\ntools machine\n")
    local ends = m.window(id, "window")
    says(m.at .. "/" .. id, "go", "Host.reply does not end your turn.\n\nYou are in the window.")
    ends()
  end)
end

local function idle(talk: string)
  while assert(Fs.read(talk .. "/status")):find('"idle"', 1, true) == nil do
    assert(Clock.sleep(Clock.ms(1)))
  end
end

--- A program that the service starts can come late: after a stop, or after a window.
local function test_a_program_that_comes_late(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local text_reply = agent_fixture.text_reply
  local called = false
  machine(tmp, { call(NOTHING), text_reply("one"), text_reply("two") }, function(turn: AgentService.Turn): (true) | (nil, Failure)
    called = true
    local got, why = turn:mcp({ jsonrpc = "2.0", id = 1, method = "tools/call", params = { name = "who", arguments = NOTHING } })
    if got == nil then return nil, why end
    return turn:reply("done")
  end, function(m: Machine)
    -- Stopped before the program is there: the model never gets the text, and the program leaves.
    local id = begin(m.at, "model opus\ntools machine\n")
    local talk <const> = m.at .. "/" .. id
    assert(Fs.write(talk .. "/cons", "never"))
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    idle(talk)
    assert(Clock.sleep(Clock.ms(100)))
    assert(assert(Fs.read(talk .. "/body")):find("never", 1, true) == nil)
    -- A window that comes first keeps the loop.
    assert(Fs.write(talk .. "/cons", "a"))
    local ends = m.window(id, "window")
    local said = assert(Fs.read(talk .. "/cons"))
    assert(said == "one", said)
    assert(Clock.sleep(Clock.ms(100)))
    says(talk, "b", "two")
    assert(table.concat(m.began, " ") == "service window", table.concat(m.began, " "))
    ends()
    -- The same for an agent that answers elsewhere.
    local other = begin(m.at, "model echo\ntools machine\n")
    assert(Fs.write(m.at .. "/" .. other .. "/cons", "go"))
    while not called do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(Fs.write(m.at .. "/" .. other .. "/ctl", "stop\n"))
    idle(m.at .. "/" .. other)
    assert(Clock.sleep(Clock.ms(100)))
    m.window(other, "last")()
  end, 60)
end

--- Returns the names of the tools in a request.
local function names(request: {string: Json.Value}): string
  local out: mut {string} = {}
  for i, tool in ipairs(Json.array_of(request["tools"]) or {}) do
    out[i] = Json.string_of(assert(Json.object_of(tool))["name"]) or "?"
  end
  return table.concat(out, " ")
end

local function test_a_model_with_the_tools_of_both_computers(tmp: string)
  local text_reply = agent_fixture.text_reply
  local there: Json.Value = { content = { { type = "tool_use", id = "u", name = "machine_who", input = NOTHING } }, stop_reason = "tool_use" }
  machine(tmp, { call(NOTHING), there, text_reply("one"), there, text_reply("two"), text_reply("three") }, function(_: AgentService.Turn): (true) | (nil, Failure)
    return nil, Failure.new("nobody asks this")
  end, function(m: Machine)
    local id = begin(m.at, "model opus\ntools own machine\n")
    local talk <const> = m.at .. "/" .. id
    local ends = m.window(id, "window")
    says(talk, "a", "one")
    local log = assert(Fs.read(talk .. "/log"))
    assert(log:find('"id":"t","text":"own"', 1, true) ~= nil and log:find('"id":"u","text":"window"', 1, true) ~= nil, log)
    assert(names(m.sent[1]!) == "who machine_who", names(m.sent[1]!))
    local system = assert(Json.encode(m.sent[1]!["system"]!))
    assert(system:find("begin with machine_", 1, true) ~= nil and system:find("without machine_.\\n\\nYou are in the window.", 1, true) ~= nil, system)
    ends()
    -- Nothing here can start another program, so the model has what this computer has.
    says(talk, "b", "two")
    assert(names(m.sent[4]!) == "who", names(m.sent[4]!))
    assert(Fs.write(talk .. "/ctl", "tools machine\n"))
    says(talk, "c", "three")
    assert(names(m.sent[6]!) == "who", names(m.sent[6]!))
    local index = assert(Json.decode_object(assert(Fs.read(m.at .. "/index"))))
    assert(index["text"] == "a" and (Json.string_of(index["began"]) or ""):match("^%d%d%d%d%-") ~= nil)
    assert(#m.began == 1)
  end, nil, true)
end

--- The program that the service starts never comes, or comes after a stop.
local function test_a_stop_while_a_program_starts(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local text_reply = agent_fixture.text_reply
  machine(tmp, { call({ wait = true }), call({ answer = "done" }), text_reply("two") }, function(_: AgentService.Turn): (true) | (nil, Failure)
    return nil, Failure.new("nobody asks this")
  end, function(m: Machine)
    local id = begin(m.at, "model opus\ntools machine\n")
    local talk <const> = m.at .. "/" .. id
    local ends = m.window(id, "window")
    assert(Fs.write(talk .. "/cons", string.rep("long ", 20000)))
    while assert(Fs.read(talk .. "/log")):find('"input":{"wait":true}', 1, true) == nil do
      assert(Clock.sleep(Clock.ms(1)))
    end
    -- The call that the new program gets ends the turn there too.
    ends()
    assert(Fs.read(talk .. "/cons") == "done")
    local index = assert(Json.decode_object(assert(Fs.read(m.at .. "/index"))))
    assert(#(Json.string_of(index["text"]) or "") == 200)
    assert(Fs.write(talk .. "/cons", "b"))
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    local began <const> = Clock.monotonic_ns()
    idle(talk)
    assert(Clock.monotonic_ns() - began < Clock.ms(450), "the stop waits for the program")
    says(talk, "c", "two")
    assert(table.concat(m.began, " ") == "window service service", table.concat(m.began, " "))
  end, 500)
end

--- A start that fails after a stop is no answer for the next text.
local function test_a_start_that_fails_after_a_stop(tmp: string)
  local starts = 0
  Poll.run(function()
    local agents <close> = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/",
      api = function(_: string, _: string): (Agent.Options) | (nil, Failure)
        return { model = "opus", sign = agent_fixture.keyed("k"), base_url = "https://api.test", system = "", where = "", cwd = "/" }
      end,
      loop = function(_: string): (true) | (nil, Failure)
        starts = starts + 1
        assert(Clock.sleep(Clock.ms(60)))
        return nil, Failure.new("start " .. tostring(starts))
      end,
      service = function(name: string): (string) | (nil, Failure) return nil, Failure.new(name) end }))
    local served <close> = assert(Directory.serve(tmp .. "/agent", agents.at))
    local talk <const> = tmp .. "/agent/" .. begin(tmp .. "/agent", "model opus\ntools machine\n")
    assert(Fs.write(talk .. "/cons", "a"))
    while starts == 0 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    idle(talk)
    assert(Clock.sleep(Clock.ms(100)))
    assert(Fs.write(talk .. "/cons", "b"))
    local none, why = Fs.read(talk .. "/cons")
    assert(none == nil and tostring(why):find("start 2", 1, true) ~= nil, tostring(why))
    assert(not served.closed)
  end)
end

--- Another program has the database for a time, while an answer ends and a setting changes.
local function test_a_database_that_another_program_has(tmp: string)
  local replies: mut {Json.Value} = {}
  for i = 1, 10 do
    replies[i] = agent_fixture.text_reply("ok")
  end
  machine(tmp, replies, function(_: AgentService.Turn): (true) | (nil, Failure)
    return nil, Failure.new("nobody asks this")
  end, function(m: Machine)
    local id = begin(m.at, "model opus\n")
    local talk <const> = m.at .. "/" .. id
    local ends = m.window(id, "window")
    local db <close> = assert(Sessions.open(tmp .. "/agents.db"))
    for i = 1, 10 do
      assert(Fs.write(talk .. "/cons", "go"))
      local writes: mut {Poll.Task} = {}
      for _, effort in ipairs({ "low", "high", "low" }) do
        writes[#writes + 1] = Poll.spawn(function()
          assert(Fs.write(talk .. "/ctl", "effort " .. effort .. "\n"))
        end)
      end
      assert(db:transact(function(): true
        assert(Clock.sleep(Clock.ms(5)))
        return true
      end))
      for _, task in ipairs(writes) do
        assert(task:join())
      end
      assert(assert(Fs.read(talk .. "/cons")) == "ok", tostring(i))
      assert(Fs.read(talk .. "/status") == ('{"loop":true,"state":"idle","turn":%d,"waiting":0}\n'):format(i), assert(Fs.read(talk .. "/status")))
    end
    local kept = assert(Sessions.served(db))[1]!
    assert(not kept.open and #kept.asked == 0)
    ends()
  end)
end
