--- Conversations as files, answered by a module that is a function here. What each real module does is in runner_test.tl.

local agent_fixture = require("internal.build.agent_fixture")
local Channel = require("cosmic.channel")
local Client = require("cosmic.agent.client")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Entries = require("cosmic.service.entries")
local Failure = require("cosmic.failure")
local Files = require("cosmic.agent.srv")
local Fs = require("cosmic.fs")
local Image = require("cosmic.image")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local type Runner = require("cosmic.agent.runner")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Tools = require("cosmic.agent.tools")

Test.policy{ loopback = { "127.0.0.1" } }

local type Answers = function(turn: Runner.Turn): (true) | (nil, Failure)

--- A machine with its conversations.
local record Machine
  --- Where the conversations are.
  at: string
  --- Starts the machine again: `meanwhile` runs while it is gone.
  again: function(meanwhile: function())
end

--- Runs `body` with a machine whose agent `echo` answers with `answer`.
local function machine(tmp: string, answer: Answers, body: function(Machine), tools?: {Tools.Tool})
  Poll.run(function()
    local function start(): Files.Set, Directory.Served
      local agents = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/home", tools = tools,
        runners = { echo = { answers = answer, tools = { "own", "machine" } } } }))
      return agents, assert(Directory.serve(tmp .. "/agent", agents.at))
    end
    local agents, served = start()
    body({
      at = tmp .. "/agent",
      again = function(meanwhile: function())
        served:close()
        agents:close()
        meanwhile()
        agents, served = start()
      end,
    })
    served:close()
    agents:close()
  end)
end

--- Begins a conversation with `model`, and returns its directory.
local function begin(at: string, model: string): string
  local ctl = assert(sys.open(at .. "/clone", sys.O_RDWR))
  assert(sys.write(ctl, if model ~= "" then "model " .. model .. "\n" else "dir /\n" end))
  local said = assert(sys.read(ctl, 100))
  assert(sys.close(ctl))
  return at .. "/" .. assert(said:match("^(%w+)\n"))
end

--- Checks that the file at `path` says `want`.
local function has(path: string, want: string)
  local said = assert(Fs.read(path))
  assert(said == want, path .. " says:\n" .. said)
end

--- Returns the transcript of `talk` without its times.
local function body_of(talk: string): string
  return (assert(Fs.read(talk .. "/body")):gsub("%d+%-%d%d%-%d%dT%d%d:%d%d:%d%dZ\n\n", ""))
end

--- Checks that the transcript of `talk` is `want`, without its times.
local function says(talk: string, want: string)
  local said = body_of(talk)
  assert(said == want, said)
end

--- Waits until the file at `path` says `want`.
local function comes(path: string, want: string)
  while Fs.read(path) ~= want do
    assert(Clock.sleep(Clock.ms(1)))
  end
end

--- Returns whether the file at `path` has the line `want`.
local function has_line(path: string, want: string): boolean
  return ("\n" .. assert(Fs.read(path))):find("\n" .. want .. "\n", 1, true) ~= nil
end

--- What `status` says of a conversation with no answer to give, after `turns` texts.
local function idle(turns: integer): string
  return ('{"state":"idle","turn":%d,"waiting":0}\n'):format(turns)
end

--- The same while a call of the text `turn` waits for a yes, and `waiting` texts wait behind it.
local function asks(turn: integer, waiting: integer): string
  return ('{"state":"waits","turn":%d,"waiting":%d}\n'):format(turn, waiting)
end

local ask = agent_fixture.ask

local function test_a_conversation_is_kept_with_its_calls(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    assert(turn:reply("Let me "))
    assert(turn:reply("look."))
    assert(turn:call("c1", "run", { code = turn.text }))
    assert(turn:result("c1", "two\nfiles", false))
    return turn:reply("Two files, says " .. (turn.settings["model"] or "nobody"))
  end, function(m: Machine)
    local talk = begin(m.at, "echo/tiny")
    has(talk .. "/status", idle(0))
    assert(Fs.read(talk .. "/body") == "")
    assert(ask(talk, "What is\nhere?") == "Let me look.Two files, says tiny")
    local body = "> What is\n> here?\n\nLet me look.\n\n```call\nrun {\"code\":\"What is\\nhere?\"}\n```\n\n```result\ntwo\nfiles\n```\n\nTwo files, says tiny\n"
    for _ = 1, 2 do
      says(talk, body)
      comes(talk .. "/status", idle(1))
      local index = assert(Fs.read(m.at .. "/index"))
      assert(index:gsub('"began":"[^"]+",', "", 1) == '{"dir":"","id":"' .. talk:sub(-8) .. '","model":"echo/tiny","state":"idle","text":"What is\\nhere?"}\n', index)
      assert(Fs.read(talk .. "/cons") == "Let me look.Two files, says tiny")
      m.again(function() end)
    end
    assert(Fs.write(talk .. "/ctl", "model echo/large\n"))
    assert(ask(talk, "And now?") == "Let me look.Two files, says large")
    local _, why = Fs.write(talk .. "/ctl", "model claude/opus\n")
    assert(tostring(why):find("begin a new one for 'claude/opus'", 1, true) ~= nil, tostring(why))
    local names: mut {string} = { talk:sub(-8), "clone", "confirm", "event", "index", "README" }
    names[#names + 1] = "archive"
    table.sort(names)
    -- A new one is in the listing at once, and only until the next start if it gets no text.
    local id = assert(assert(Fs.read(m.at .. "/clone")):match("^(%w+)\n$"))
    has(m.at .. "/" .. id .. "/status", idle(0))
    assert(has_line(m.at .. "/index", '{"dir":"","id":"' .. id .. '","model":"","state":"idle"}'))
    assert(Fs.stat(m.at .. "/" .. id) ~= nil and #assert(Fs.list(m.at)) == #names + 1)
    m.again(function() end)
    assert(table.concat(assert(Fs.list(m.at)), " ") == table.concat(names, " "))
    local readme = assert(Fs.read(m.at .. "/README"))
    for _, name in ipairs({ "index", "clone", "archive/", "confirm", "event" }) do
      assert(readme:find("\n    " .. name .. " ", 1, true) ~= nil, name)
    end
    for _, name in ipairs(assert(Fs.list(talk))) do
      assert(readme:find("\n    ID/" .. name, 1, true) ~= nil, name)
    end
    -- What is archived is out of the listing, and its files are still there.
    assert(Fs.write(talk .. "/ctl", "archive\n"))
    comes(talk .. "/status", idle(2))
    for _ = 1, 2 do
      assert(table.concat(assert(Fs.list(m.at)), " ") == "README archive clone confirm event index")
      has(m.at .. "/index", "")
      has(m.at .. "/archive/" .. talk:sub(-8) .. "/status", idle(2))
      has(talk .. "/status", idle(2))
      m.again(function() end)
    end
    assert(ask(talk, "Back?") == "Let me look.Two files, says large")
    assert(#assert(Fs.list(m.at .. "/archive")) == 0 and #assert(Fs.list(m.at)) == 7)
  end)
end

--- `event` waits for more also while the agent is idle, so a program that only reads has what another one asks.
local function test_all_who_read_the_log_have_the_same_lines(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    assert(turn:reply("one "))
    assert(turn:call("c1", "run", turn.text))
    assert(Clock.sleep(Clock.ms(5)))
    assert(turn:result("c1", "ok", false))
    return turn:reply("two")
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    has(talk .. "/log", "")
    local event = assert(sys.open(talk .. "/event", sys.O_RDONLY))
    local log = assert(sys.open(talk .. "/log", sys.O_RDONLY))
    local got = ""
    for _, text in ipairs({ "first", "second" }) do
      local from = #got + 1
      local asking = Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(5)))
        assert(ask(talk, text) == "one two")
      end)
      while got:find('"kind":"end"}\n', from, true) == nil do
        local more = assert(sys.pread(log, 100, #got))
        got = got .. more
        if more == "" then
          local line = assert(sys.read(event, 100))
          assert(line:find('^{"file":"log","size":%d+}\n$') ~= nil or line == '{"file":"status"}\n', line)
        end
      end
      assert(got:find('"text":"' .. text .. '"', from, true) ~= nil, got)
      assert(asking:join())
    end
    assert(sys.close(event))
    assert(sys.close(log))
    has(talk .. "/log", got)
    m.again(function() end)
    has(talk .. "/log", got)
  end)
end

--- The time of an answer is that of its first line in the log, also while the answer comes and after a start of the machine.
--- A call and what it gave stay together.
local function test_the_transcript_has_the_times(tmp: string)
  local goes_on: mut {Channel.Queue<boolean>} = {}
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    assert(turn:usage({ model = "m" }))
    assert(Clock.sleep(Clock.ms(1100)))
    assert(turn:reply("one "))
    assert(goes_on[1]!:receive() == true)
    assert(turn:call("c1", "run", turn.text))
    assert(turn:result("c1", "ok", false))
    return turn:reply("two")
  end, function(m: Machine)
    goes_on[1] = Channel.new({ capacity = 1 })
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/cons", "count"))
    while assert(Fs.read(talk .. "/log")):find("one ", 1, true) == nil do
      assert(Clock.sleep(Clock.ms(1)))
    end
    local early = assert(Fs.read(talk .. "/body"))
    local times: mut {string} = {}
    for at in assert(Fs.read(talk .. "/log")):gmatch('"at":"([^".]*)') do
      times[#times + 1] = at .. "Z\n\n"
    end
    assert(early == times[1]! .. "> count\n\n" .. times[3]! .. "one \n", early)
    -- The seconds of the rest are others.
    assert(Clock.sleep(Clock.ms(1100)))
    assert(goes_on[1]!:send(true))
    comes(talk .. "/status", idle(1))
    local body = early .. "\n```call\nrun \"count\"\n```\n\n```result\nok\n```\n\ntwo\n"
    has(talk .. "/body", body)
    m.again(function() end)
    has(talk .. "/body", body)
  end)
end

local function test_a_failure_has_its_reason(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    assert(turn:reply("so far"))
    if turn.text == "raise" then error("a fault", 0) end
    return nil, Failure.new("no more words")
  end, function(m: Machine)
    -- Nobody answers without a model, or with one that no module has.
    local talk = begin(m.at, "")
    for model, says_why in pairs({ [""] = "write `model NAME` to ctl", ["gone/x"] = "or echo/MODEL" }) do
      assert(Fs.write(talk .. "/ctl", "model " .. model .. "\n"))
      local asked, unasked = Fs.write(talk .. "/cons", "hello")
      assert(asked == nil and tostring(unasked):find(says_why, 1, true) ~= nil, tostring(unasked))
      local _, nobody = Fs.read(talk .. "/cons")
      assert(tostring(nobody):find(says_why, 1, true) ~= nil, tostring(nobody))
    end
    assert(Fs.write(talk .. "/ctl", "model echo\n"))
    for i, one in ipairs({ { "hello", "no more words" }, { "raise", "a fault" } }) do
      assert(Fs.write(talk .. "/cons", one[1]!))
      local _, why = Fs.read(talk .. "/cons")
      assert(tostring(why):find(one[2]!, 1, true) ~= nil, tostring(why))
      comes(talk .. "/status", ('{"state":"idle","turn":%d,"waiting":0,"why":"%s"}\n'):format(i, one[2]!))
    end
    says(talk, "> hello\n\nso far\n\n> raise\n\nso far\n")
  end)
end

local function test_a_question_and_a_stop(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    local verdict, why = turn:question("c1", "run", { line = "ls", xs = Json.array({ 1, Json.null }) })
    if verdict == nil then return nil, why end
    return turn:reply(if verdict.allowed then "yes" else "no, " .. verdict.words end)
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/cons", "one"))
    comes(talk .. "/status", asks(1, 0))
    local id = talk:sub(-8)
    -- Only `confirm` says yes.
    local _, refused = Fs.write(talk .. "/ctl", "allow c1\n")
    assert(tostring(refused):find("no such command", 1, true) ~= nil, tostring(refused))
    for _, words in ipairs({ "allow c1", "allow " .. id .. " c2", "allow none1 c1", "allow " .. id }) do
      local other, unknown = Fs.write(m.at .. "/confirm", words .. "\n")
      assert(other == nil and tostring(unknown):find("no call waits at", 1, true) ~= nil, words)
    end
    local confirm = assert(sys.open(m.at .. "/confirm", sys.O_RDWR))
    local line = '{"id":"c1","input":{"line":"ls","xs":[1,null]},"name":"run","talk":"' .. id .. '"}\n'
    assert(sys.read(confirm, 1000) == line)
    -- A write begins it again, also where a part of a question was read.
    local both = assert(sys.open(m.at .. "/confirm", sys.O_RDWR))
    assert(sys.read(both, 10) == line:sub(1, 10))
    local decided, _ = sys.write(both, "allow none1 c1\n")
    assert(not decided)
    assert(sys.read(both, 1000) == line)
    -- It says again what was refused.
    local closed, _ = sys.close(both)
    assert(not closed)
    assert(sys.write(confirm, "deny " .. id .. " c1 not now\n"))
    has(talk .. "/cons", "no, not now")
    local _, none = Fs.write(m.at .. "/confirm", "allow " .. id .. " c1\n")
    assert(tostring(none):find("no call waits at", 1, true) ~= nil, tostring(none))
    -- A stop ends the answer that runs, and no text that waits.
    assert(Fs.write(talk .. "/cons", "two"))
    assert(Fs.write(talk .. "/cons", "three"))
    comes(talk .. "/status", asks(2, 1))
    assert(sys.read(confirm, 1000) == line)
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    assert(Fs.write(talk .. "/cons", "four"))
    comes(talk .. "/status", asks(3, 1))
    assert(sys.read(confirm, 1000) == line)
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    comes(talk .. "/status", asks(4, 0))
    assert(sys.read(confirm, 1000) == line)
    assert(sys.close(confirm))
    assert(Fs.write(m.at .. "/confirm", "allow " .. id .. " c1\n"))
    has(talk .. "/cons", "yes")
    comes(talk .. "/status", idle(4))
    says(talk, "> one\n\nno, not now\n\n> two\n\n> three\n\n> four\n\nyes\n")
    assert(Fs.write(talk .. "/cons", "five"))
    comes(talk .. "/status", asks(5, 0))
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    local _, stopped = Fs.read(talk .. "/cons")
    assert(tostring(stopped):find("stopped", 1, true) ~= nil, tostring(stopped))
    comes(talk .. "/status", '{"state":"idle","turn":5,"waiting":0,"why":"stopped"}\n')
    -- What is no UTF-8 leaves the other files whole.
    assert(Fs.write(begin(m.at, "echo") .. "/ctl", "dir /a\xff\n"))
    assert(assert(Fs.read(m.at .. "/index")):find("/a\u{FFFD}", 1, true) ~= nil)
  end)
end

--- Two calls can wait at once, and one can come while the answer to another one is on its way.
local function test_two_questions(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    local first = Poll.spawn(function()
      for _, id in ipairs({ "a1", "a2" }) do
        assert(turn:question(id, "run", id) ~= nil)
      end
    end)
    assert(turn:question("b1", "run", "b1") ~= nil)
    assert(first:join())
    return turn:reply("over")
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    local function waits_for(ids: string)
      while true do
        local got: mut {string} = {}
        local confirm = assert(sys.open(m.at .. "/confirm", sys.O_RDONLY))
        for id in assert(sys.read(confirm, 1000)):gmatch('"id":"(%w+)"') do
          got[#got + 1] = id
        end
        assert(sys.close(confirm))
        table.sort(got)
        if table.concat(got, " ") == ids then return end
        assert(Clock.sleep(Clock.ms(1)))
      end
    end
    assert(Fs.write(talk .. "/cons", "go"))
    waits_for("a1 b1")
    local allow = "allow " .. talk:sub(-8)
    assert(Fs.write(m.at .. "/confirm", allow .. " a1\n"))
    waits_for("a2 b1")
    assert(Fs.write(m.at .. "/confirm", allow .. " b1\n"))
    waits_for("a2")
    assert(Fs.write(m.at .. "/confirm", allow .. " a2\n"))
    has(talk .. "/cons", "over")
  end)
end

--- An agent can ask again with the same id.
local function test_a_question_again(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    for _ = 1, 3 do
      assert(turn:question("c1", "run", turn.text) ~= nil)
    end
    return turn:reply("over")
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/cons", "go"))
    local confirm = assert(sys.open(m.at .. "/confirm", sys.O_RDONLY))
    for _ = 1, 3 do
      assert(assert(sys.read(confirm, 1000)):find("c1", 1, true) ~= nil)
      assert(Fs.write(m.at .. "/confirm", "allow " .. talk:sub(-8) .. " c1\n"))
    end
    assert(sys.close(confirm))
    has(talk .. "/cons", "over")
  end)
end

local function test_a_question_that_waits_comes_again_after_a_write(tmp: string)
  Poll.run(function()
    local agents <close> = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/", runners = { echo = {
      answers = function(turn: Runner.Turn): (true) | (nil, Failure)
        local verdict, why = turn:question("c1", "run", "ls")
        if verdict == nil then return nil, why end
        return true
      end } } }))
    local function opened(path: string): Directory.Open
      return assert(assert(agents.at(path, "")).open!({ reads = true, writes = true, appends = false, empties = false }))
    end
    local ctl = opened("clone")
    assert(assert(ctl.write)("model echo\n"))
    local id = assert(assert(ctl.read)(0, 100)):match("^(%w+)")!
    local confirm = opened("confirm")
    local more = assert(confirm.next)
    local cons = opened(id .. "/cons")
    assert(assert(cons.write)("go"))
    assert(assert(cons.close)(true))
    local line = assert(more(1000))
    assert(line:find(id, 1, true) ~= nil and line:sub(-1) == "\n", line)
    -- Nothing is new, so the next read waits.
    local late = ""
    local reader = Poll.spawn(function()
      local got = more(1000)
      late = got or "cancelled"
    end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(late == "")
    reader:cancel()
    local _, _ = reader:join()
    -- After a write it has what waits still.
    assert(assert(confirm.write)("allow " .. id .. " none\n") == nil)
    assert(more(1000) == line)
  end)
end

local function test_a_conversation_is_deleted(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    assert(turn:reply("so far"))
    local verdict, why = turn:question("c1", "run", turn.text)
    if verdict == nil then return nil, why end
    return true
  end, function(m: Machine)
    local talk, other = begin(m.at, "echo"), begin(m.at, "echo")
    assert(Fs.write(other .. "/cons", "one"))
    comes(other .. "/status", asks(1, 0))
    assert(Fs.write(talk .. "/cons", "one"))
    assert(Fs.write(talk .. "/cons", "two"))
    comes(talk .. "/status", asks(1, 1))
    local cons <close> = assert(Fs.open_read(talk .. "/cons"))
    local event <close> = assert(Fs.open_read(talk .. "/event"))
    assert(Fs.remove_tree(talk))
    local _, why = cons:read(100)
    assert(tostring(why):find("the conversation was deleted", 1, true) ~= nil, tostring(why))
    -- Who waits finds the end.
    repeat
      local more = event:read(100000)
      assert(more ~= nil)
    until more == false
    local confirm = assert(sys.open(m.at .. "/confirm", sys.O_RDONLY))
    local waits = assert(sys.read(confirm, 1000))
    assert(waits:find(other:sub(-8), 1, true) ~= nil and waits:find(talk:sub(-8), 1, true) == nil, waits)
    assert(sys.close(confirm))
    for _ = 1, 2 do
      assert(Fs.read(talk .. "/body") == nil)
      assert(table.concat(assert(Fs.list(m.at)), " "):find(talk:sub(-8), 1, true) == nil)
      m.again(function() end)
    end
  end)
end

--- What is closed while a text is on its way leaves no task: else the run would not end, or the next one would have all twice.
local function test_a_close_while_a_text_is_sent(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    return turn:reply("said " .. turn.text)
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    for i = 0, 5 do
      local writing = Poll.spawn(function()
        local _, _ = Fs.write(talk .. "/cons", "text " .. tostring(i))
      end)
      assert(Clock.sleep(Clock.ms(i)))
      m.again(function() end)
      assert(writing:join())
    end
    assert(assert(Fs.read(talk .. "/status")):find('"idle"', 1, true) ~= nil)
    local body = body_of(talk)
    for i = 0, 5 do
      local _, count = body:gsub("> text " .. tostring(i) .. "\n", "")
      assert(count == 1, body)
    end
  end)
end

local function test_a_text_that_cannot_be_kept_is_refused(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    return turn:reply("said " .. turn.text)
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(ask(talk, "one") == "said one")
    comes(talk .. "/status", idle(1))
    local log = assert(Fs.read(talk .. "/log"))
    local db <close> = assert(Sqlite.open(tmp .. "/agents.db", { writable = true }))
    assert(db:exec("CREATE TRIGGER full BEFORE UPDATE ON served BEGIN SELECT RAISE(ABORT, 'the disk is full'); END"))
    local written, why = Fs.write(talk .. "/cons", "two")
    assert(written == nil and tostring(why):find("the disk is full", 1, true) ~= nil, tostring(why))
    has(talk .. "/log", log)
    assert(assert(Fs.read(talk .. "/status")):find('"waiting":0', 1, true) ~= nil, "it does not wait either")
    for _, line in ipairs({ "effort low", "model echo/b" }) do
      assert(Fs.write(talk .. "/ctl", line .. "\n") == nil)
    end
    has(talk .. "/ctl", talk:sub(-8) .. "\nmodel echo\n")
    assert(db:exec("DROP TRIGGER full"))
    assert(ask(talk, "three") == "said three")
  end)
end

local function test_ctl_refuses_words_after_a_command(tmp: string)
  machine(tmp, function(_: Runner.Turn): (true) | (nil, Failure) return true end, function(m: Machine)
    local talk = begin(m.at, "echo")
    for line, words in pairs({ ["sing"] = "no such command. Use archive, auto, budget, clear, ", ["stop it"] = "stop takes nothing after it",
        ["clear the notes"] = "clear takes nothing after it", ["archive it"] = "archive takes nothing after it" }) do
      local taken, why = Fs.write(talk .. "/ctl", line .. "\n")
      assert(taken == nil and tostring(why):find(words, 1, true) ~= nil, tostring(why))
    end
    assert(#assert(Fs.list(m.at .. "/archive")) == 0)
  end)
end

--- The first line of the log can be longer than one read of it.
local function test_index_has_the_start_of_a_long_text(tmp: string)
  machine(tmp, function(_: Runner.Turn): (true) | (nil, Failure) return true end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(ask(talk, ("\u{e9}"):rep(50000)) == "")
    for _ = 1, 2 do
      local index = assert(Fs.read(m.at .. "/index"))
      assert(index:find('"text":"' .. ("\u{e9}"):rep(200) .. '"}\n', 1, true) ~= nil, index)
      m.again(function() end)
    end
  end)
end

--- Asks the machine by MCP, as an agent does, and returns the text of what the tool gave.
local function called(turn: Runner.Turn, id: string, name: string, input: Json.Value): (string) | (nil, Failure)
  local got, why = turn:mcp({ jsonrpc = "2.0", id = id, method = "tools/call",
    params = { name = name, arguments = input, _meta = { ["claudecode/toolUseId"] = id } } })
  if got == nil then return nil, why end
  assert(got["id"] == id)
  local result = assert(Json.object_of(got["result"]))
  return assert(Json.string_of(assert(Json.object_of(assert(Json.array_of(result["content"]))[1]))["text"]))
end

local NOTHING <const>: {string: Json.Value} = {}

--- A tool that says its word, and one that waits until it is stopped.
local function tools_that(log: mut {string}): {Tools.Tool}
  local function tool(name: string, run: function(input: Tools.Object, context: Tools.Context): Tools.Result): Tools.Tool
    return { name = name, snippet = "", guidelines = {}, description = "It is " .. name, schema = { type = "object" }, run = run }
  end
  return {
    tool("say", function(input: Tools.Object, context: Tools.Context): Tools.Result
      if input["slow"] == true then assert(Clock.sleep(Clock.ms(40))) end
      return { text = (Json.string_of(input["word"]) or "") .. " in " .. context.cwd, raw = "all of it", is_error = false }
    end),
    tool("wait", function(_: Tools.Object, context: Tools.Context): Tools.Result
      log[#log + 1] = "waits"
      while not context.stopped!() do
        if Clock.sleep(Clock.ms(1)) == nil then break end
      end
      log[#log + 1] = "stopped"
      -- As a program that takes a while to end.
      Poll.shielded(function() assert(Clock.sleep(Clock.ms(20))) end)
      return { text = "", is_error = true }
    end),
  }
end

local function test_an_agent_uses_the_tools_of_the_machine(tmp: string)
  local log: mut {string} = {}
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    if turn.text == "wait" then
      local _, why = called(turn, "c2", "wait", { word = "" })
      return nil, why or Failure.new("it did not wait")
    end
    local begun = assert(turn:mcp({ jsonrpc = "2.0", id = 0, method = "initialize", params = { protocolVersion = "2025-06-18" } }))
    assert(assert(Json.object_of(begun["result"]))["protocolVersion"] == "2025-06-18" and begun["id"] == 0)
    assert(turn:mcp({ jsonrpc = "2.0", method = "notifications/initialized" }))
    local listed = assert(Json.encode(assert(turn:mcp({ jsonrpc = "2.0", id = "l", method = "tools/list" }))))
    assert(listed:find('"It is say"', 1, true) ~= nil and listed:find('"inputSchema":{"type":"object"}', 1, true) ~= nil, listed)
    -- Longer than one message of the file protocol.
    local long = ("x"):rep(300000)
    assert(turn:call("c1", "say", { word = "long" }))
    local said, why = called(turn, "c1", "say", { word = long })
    if said == nil then return nil, why end
    assert(turn:result("c1", said, false))
    local output = said:match('^%[The whole output is kept as output (%w+)')
    assert(output ~= nil and said:sub(-#long - 9) == long .. " in /home", said:sub(1, 300))
    return turn:reply("done")
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/ctl", "tools machine\n"))
    assert(ask(talk, "go") == "done")
    assert(ask(talk, "go") == "done")
    -- The whole output is there once, and not also what the agent said of it.
    local db <close> = assert(Sqlite.open(tmp .. "/agents.db"))
    assert(assert(db:one("SELECT group_concat(text) FROM outputs")):text(1) == "all of it,all of it")
    assert(Fs.write(talk .. "/cons", "wait"))
    while #log == 0 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    local none, why = Fs.read(talk .. "/cons")
    assert(none == nil and tostring(why):find("stopped", 1, true) ~= nil, tostring(why))
    while #log < 2 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    -- The next call does not wait for the one that was stopped.
    assert(ask(talk, "go") == "done")
    -- The machine goes away in the middle of a call.
    assert(Fs.write(talk .. "/cons", "wait"))
    while #log < 3 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    m.again(function() end)
    local lost, why_lost = Fs.read(talk .. "/cons")
    assert(lost == nil and tostring(why_lost):find("the machine stopped", 1, true) ~= nil, tostring(why_lost))
    assert(ask(talk, "go") == "done")
  end, tools_that(log))
end

--- A stop ends the call that runs and the one that waits for it. The second one never begins.
local function test_a_stopped_call_that_waits_does_not_run(tmp: string)
  local log: mut {string} = {}
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    if turn.text == "next" then
      local said, why = called(turn, "c3", "say", { word = "hi" })
      if said == nil then return nil, why end
      return turn:reply("done")
    end
    local calls: mut {Poll.Task} = {}
    for i = 1, 2 do
      local task = Poll.spawn(function()
        local _, _ = called(turn, "c" .. tostring(i), "wait", NOTHING)
      end)
      calls[#calls + 1] = task
    end
    local _ended <close> = Defer.new(function()
      for _, task in ipairs(calls) do
        task:cancel()
      end
    end)
    -- The calls begin first, and the machine takes the lines in order.
    assert(Clock.sleep(Clock.ms(1)))
    assert(turn:mcp({ jsonrpc = "2.0", id = 1, method = "ping" }))
    log[#log + 1] = "both"
    local _, why = calls[1]!:join()
    return nil, why or Failure.new("it did not wait")
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/ctl", "tools machine\n"))
    assert(Fs.write(talk .. "/cons", "go"))
    while #log < 2 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    assert(ask(talk, "next") == "done")
    assert(table.concat(log, " ") == "waits both stopped", table.concat(log, " "))
  end, tools_that(log))
end

--- A null in the input of a call stays, and an output that the machine kept is there once, whatever the settings are.
local function test_a_call_is_kept_as_it_was(tmp: string)
  local set: mut {string: boolean} = {}
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    local input: Json.Value = { xs = Json.array({ 1, Json.null, 2 }), a = Json.null }
    assert(turn:call("c", "say", input))
    local said, why = called(turn, "c", "say", input)
    if said == nil then return nil, why end
    while set[turn.text] == nil do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(turn:result("c", said, false))
    return turn:reply("done")
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    for _, line in ipairs({ "tools machine\n", "archive\n", "tools none\n" }) do
      assert(Fs.write(talk .. "/ctl", "tools machine\n"))
      assert(Fs.write(talk .. "/cons", line))
      assert(Fs.write(talk .. "/ctl", line))
      set[line] = true
      assert(Fs.read(talk .. "/cons") == "done")
    end
    local body = assert(Fs.read(talk .. "/body"))
    local _, count = body:gsub('say {"a":null,"xs":%[1,null,2%]}', "")
    assert(count == 3, body)
    local db <close> = assert(Sqlite.open(tmp .. "/agents.db"))
    assert(assert(db:one("SELECT group_concat(text) FROM outputs")):text(1) == "all of it,all of it,all of it")
  end, tools_that({}))
end

--- An image goes to the agent with the text that links it, and the images of the agent come to the machine.
local function test_images_go_both_ways(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    local images = 0
    local content, why = turn:content()
    if content == nil then return nil, why end
    for _, block in ipairs(content) do
      if assert(Json.object_of(block))["type"] == "image" then images = images + 1 end
    end
    assert(turn:call("c", "look", NOTHING))
    local source: Json.Value = { type = "base64", media_type = "image/png", data = "UE5H" }
    assert(turn:result("c", "![](files/..%2Fstatus) seen\n" .. assert(turn:keep_image({ type = "image", source = source })), false))
    if turn.text == "draw" then
      -- A link can come in pieces.
      local link = assert(turn:keep_image({ type = "image", source = source }))
      assert(turn:reply(link:sub(1, 9)))
      return turn:reply(link:sub(10))
    end
    return turn:reply(tostring(images))
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    local shot = assert(Image.encode({ width = 1, height = 1, rgba = "\1\2\3\255" }))
    -- Before the first text, and after it.
    assert(Fs.write(talk .. "/files/one.png", shot))
    assert(Fs.read(talk .. "/files/one.png") == shot and table.concat(assert(Fs.list(talk .. "/files"))) == "one.png")
    assert(ask(talk, "see ![](files/one.png)") == "1")
    assert(Fs.write(talk .. "/files/two.png", shot))
    assert(Fs.write(talk .. "/files/three (1).png", shot))
    assert(ask(talk, '![a](files/three%20(1).png "x") ![](<files/three (1).png>)') == "2")
    assert(ask(talk, "![](files/one.png)![](files/two.png)![](files/none.png)![](files/..%2Fstatus)") == "2")
    local drawn = ask(talk, "draw"):match("^!%[%]%(files/(%w+%.png)%)$")!
    comes(talk .. "/status", idle(4))
    local body = assert(Fs.read(talk .. "/body"))
    assert(body:find("\n![](files/..%2Fstatus)\n", 1, true) == nil, body)
    local name = body:match("seen\n!%[%]%(files/(%w+%.png)%)\n```\n\n!%[%]%(files/%1%)\n")!
    m.again(function() end)
    assert(Fs.read(talk .. "/files/" .. name) == "PNG" and Fs.read(talk .. "/files/one.png") == shot)
    local there = " " .. table.concat(assert(Fs.list(talk .. "/files")), " ") .. " "
    for _, one in ipairs({ drawn, "one.png", "two.png", "three (1).png" }) do
      assert(there:find(" " .. one .. " ", 1, true) ~= nil, there)
    end
    assert(there:find("status", 1, true) == nil, there)
  end)
end

local function test_its_entries_are_as_in_each_service(tmp: string)
  machine(tmp, function(_: Runner.Turn): (true) | (nil, Failure) return true end, function(m: Machine)
    Entries.check(m.at, { text = "dir /\n", closes = "archive" })
  end)
end

local function test_two_deletions_at_once_are_one(tmp: string)
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    local _, _ = Clock.sleep(Clock.seconds(60))
    -- It takes a moment to end, and both deletions wait for that.
    Poll.shielded(function() assert(Clock.sleep(Clock.ms(200))) end)
    return turn:reply("late")
  end, function(m: Machine)
    local talk = begin(m.at, "echo/tiny")
    assert(Fs.write(talk .. "/cons", "hello"))
    local event <close> = assert(Fs.open_read(m.at .. "/event"))
    local gone = 0
    local deletions: mut {Poll.Task} = {}
    for i = 1, 2 do
      deletions[i] = Poll.spawn(function()
        local done, _ = sys.rmdir(talk)
        if done then gone = gone + 1 end
      end)
    end
    for _, one in ipairs(deletions) do
      assert(one:join())
    end
    assert(gone == 1, tostring(gone))
    local other = begin(m.at, "echo/tiny")
    local told = ""
    while told:find(other:sub(-8), 1, true) == nil do
      told = told .. assert(sys.read(event.fd, 4096))
    end
    assert(select(2, told:gsub('"del"', "")) == 1, told)
  end)
end

--- Who reads `event` needs no other way to learn of a new state, of a written file or of a loop that ends.
local function test_event_tells_the_state_and_the_files(tmp: string)
  local goes_on: mut {Channel.Queue<boolean>} = {}
  machine(tmp, function(turn: Runner.Turn): (true) | (nil, Failure)
    assert(goes_on[1]!:receive() == true)
    local said = assert(turn:question("c1", "run", "ls"))
    return turn:reply(tostring(said.allowed))
  end, function(m: Machine)
    goes_on[1] = Channel.new({ capacity = 2 })
    local talk = begin(m.at, "echo")
    local id = Fs.basename(talk)
    local all <close> = assert(Fs.open_read(m.at .. "/event"))
    local event <close> = assert(Fs.open_read(talk .. "/event"))
    --- Reads `event` of the conversation until `status` is `want` at a line that tells of it.
    local function becomes(want: string)
      while true do
        local line = assert(sys.read(event.fd, 4096))
        if line == '{"file":"status"}\n' and Fs.read(talk .. "/status") == want then return end
      end
    end
    --- The next line for all conversations.
    local function tells(state: string)
      local line = assert(sys.read(all.fd, 4096))
      assert(line == ('{"id":"%s","op":"state","state":"%s"}\n'):format(id, state), line)
    end
    local asking = Poll.spawn(function() assert(ask(talk, "go") == "true") end)
    becomes('{"state":"works","turn":1,"waiting":0}\n')
    tells("works")
    assert(goes_on[1]!:send(true))
    becomes(asks(1, 0))
    tells("waits")
    assert(Fs.write(m.at .. "/confirm", "allow " .. id .. " c1\n"))
    becomes(idle(1))
    tells("works")
    tells("idle")
    assert(asking:join())

    assert(Fs.write(talk .. "/files/todo", "- [ ] one\n"))
    assert(Fs.write(talk .. "/files/a b", "x"))
    assert(Fs.write(talk .. "/files/todo", "- [x] one\n"))
    local told = ""
    while told:find("todo", 1, true) == nil do
      local line = assert(sys.read(event.fd, 4096))
      -- Lines of the answer can be left: `status` can say `idle` before its line comes.
      if line:find('^{"file":"files/') ~= nil then told = told .. line end
    end
    -- One line for the two writes of a file, if they came before the read.
    assert(told == '{"file":"files/a b"}\n{"file":"files/todo"}\n', told)

    local loop = assert(sys.open(talk .. "/loop", sys.O_RDWR))
    becomes('{"loop":true,"state":"idle","turn":1,"waiting":0}\n')
    assert(sys.close(loop))
    becomes(idle(1))
    -- A loop that came and went between two reads: the reader can have seen `status` meanwhile.
    loop = assert(sys.open(talk .. "/loop", sys.O_RDWR))
    assert(sys.close(loop))
    while assert(Fs.read(talk .. "/status")) ~= idle(1) do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(sys.read(event.fd, 4096) == '{"file":"status"}\n')
    assert(sys.rmdir(talk))
    local line = assert(sys.read(all.fd, 4096))
    assert(line == ('{"id":"%s","op":"del"}\n'):format(id), line)
    assert(sys.read(event.fd, 4096) == "")
  end)
end

local function test_archive_as_the_first_command(tmp: string)
  machine(tmp, function(_: Runner.Turn): (true) | (nil, Failure) return true end, function(m: Machine)
    local event <close> = assert(Fs.open_read(m.at .. "/event"))
    local id = assert(Fs.read(m.at .. "/clone")):match("^(%w+)")!
    assert(Fs.write(m.at .. "/" .. id .. "/ctl", "archive\n"))
    local told = ""
    while told:find("\n.*\n") == nil do
      told = told .. assert(sys.read(event.fd, 4096))
    end
    assert(told == ('{"id":"%s","op":"new"}\n{"id":"%s","op":"closed"}\n'):format(id, id), told)
    assert(table.concat(assert(Fs.list(m.at .. "/archive"))) == id)
  end)
end

--- A conversation whose module is not here, such as one that a service of an older cosmic answered, is there to read. The log has the
--- end of its answer and the texts that waited.
local function test_a_conversation_whose_agent_is_gone(tmp: string)
  local db = assert(Sessions.open(tmp .. "/agents.db"))
  assert(Sessions.start(db, "/", "m", 1, "gone1"))
  local lines: mut {string} = {}
  for i, one in ipairs({ { "ask", "hi" }, { "reply", "half an answer" } }) do
    lines[i] = ('{"line":%d,"turn":1,"at":"2027-01-01T00:00:00.000Z","kind":"%s","text":"%s"}\n'):format(i, one[1]!, one[2]!)
  end
  assert(Sessions.add(db, "gone1", { role = "user", content = "hi" }, "m"))
  -- A line that was cut is no fault.
  table.insert(lines, 2, '{"line":2,"tu\n')
  assert(Sessions.log(db, "gone1", 0, table.concat(lines)))
  assert(Sessions.serve(db, { id = "gone1", module = "echo of an older cosmic", settled = #lines[1]!, open = true, asked = { { text = "second", by = "", later = false } },
    ending = nil, archived = false, settings = { model = "echo" }, memory = "", used = 7, by = "" }))
  assert(db:close())
  machine(tmp, function(_: Runner.Turn): (true) | (nil, Failure) return true end, function(m: Machine)
    local talk = m.at .. "/gone1"
    local ENDED <const> = '"kind":"end","why":"the machine stopped before the end of the answer"}\n'
    for _ = 1, 2 do
      says(talk, "> hi\n\nhalf an answer\n\n> second\n")
      local log = assert(Fs.read(talk .. "/log"))
      local _, ends = log:gsub(ENDED:gsub("%p", "%%%0"), "")
      assert(ends == 2 and log:find('{"line":4,"turn":2,[^\n]*"text":"second"}\n') ~= nil, log)
      m.again(function() end)
    end
    for path, text in pairs({ cons = "more", ctl = "tools own\n" }) do
      local done, why = Fs.write(talk .. "/" .. path, text)
      assert(done == nil and tostring(why):find("the agent of this conversation is not here: echo of an older cosmic", 1, true) ~= nil, tostring(why))
    end
    assert(Fs.remove_tree(talk))
  end)
end

--- Two programs with the same conversations. Each has its own locks, as flock counts them by the open file.
local function test_two_programs_share_the_conversations(tmp: string)
  local goes = false
  local function answers(turn: Runner.Turn): (true) | (nil, Failure)
    assert(turn:reply("so: "))
    while turn.text == "wait" and not goes do
      local slept, why = Clock.sleep(Clock.ms(1))
      if slept == nil then return nil, why end
    end
    return turn:reply(turn.text)
  end
  machine(tmp, answers, function(m: Machine)
    local function start(): Files.Set
      return assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/home", runners = { echo = { answers = answers } } }))
    end
    local talk = begin(m.at, "echo/tiny")
    local id = talk:sub(-8)
    local second <close> = start()
    assert(ask(talk, "one") == "so: one")
    assert(Fs.write(talk .. "/cons", "wait"))
    while not body_of(talk):find("so: \n$") do
      assert(Clock.sleep(Clock.ms(1)))
    end
    -- One that starts now leaves the answer alone too.
    local third <close> = start()
    for _, other in ipairs({ second, third }) do
      local function read(name: string): string
        local open = other.at(id .. "/" .. name, "")!
        local file = if open.open ~= nil then open.open!({ reads = true, writes = false, appends = false, empties = false }) else nil end
        return if file ~= nil then assert(file.read!(0, 65536)) else assert(open.read!()) end
      end
      assert(read("status") == '{"state":"works","turn":2,"waiting":0}\n', read("status"))
      local log = read("log")
      assert(log == assert(Fs.read(talk .. "/log")) and select(2, log:gsub('"kind":"end"', "")) == 1, log)
      local client = assert(Client.open(other.at, id))
      for _, done in ipairs({ function(): (true) | (nil, Failure) return client:ask("no") end, function(): (true) | (nil, Failure)
        return client:ctl("model echo/large")
      end,
          function(): (true) | (nil, Failure) return client:ctl("stop") end }) do
        local ok, why = done()
        assert(ok == nil and tostring(why):find("is in use by another run", 1, true) ~= nil, tostring(why))
      end
      client:close()
    end
    goes = true
    comes(talk .. "/status", idle(2))
    -- The next one goes on where that one ended, and the first one knows it.
    local client = assert(Client.open(second.at, id))
    while not client:ask("three") do
      -- The first one gives the conversation back soon after its answer.
      assert(Clock.sleep(Clock.ms(1)))
    end
    client:close()
    has(talk .. "/status", idle(3))
    assert(Fs.read(talk .. "/cons") == "so: three")
    assert(ask(talk, "four") == "so: four")
    local lines, number = assert(Fs.read(talk .. "/log")), 0
    for line in lines:gmatch('{"line":(%d+),') do
      number = number + 1
      assert(line == tostring(number), lines)
    end
    assert(number == 16, lines)
    -- What one begins or deletes is so for the other.
    local new = assert(Client.begin(second.at, { model = "echo/tiny" }))
    new:close()
    has(m.at .. "/" .. new.id .. "/ctl", new.id .. "\nmodel echo/tiny\n")
    while not Fs.remove_tree(talk) do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(second.at(id, "") == nil)
  end)
end
