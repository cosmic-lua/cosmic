--- Conversations as files, answered by an agent service.

local agent_fixture = require("internal.build.agent_fixture")
local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Entries = require("cosmic.service.entries")
local Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local Files = require("cosmic.agent.srv")
local Fs = require("cosmic.fs")
local Image = require("cosmic.image")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local AgentService = require("cosmic.agent.service")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Tools = require("cosmic.agent.tools")
local _ = require("internal.build.agent_srv_child_fake")

Test.policy{ loopback = { "127.0.0.1" } }

local type Answers = function(turn: AgentService.Turn): (true) | (nil, Failure)

--- A machine with its service.
local record Machine
  --- Where the conversations are.
  at: string
  --- Starts the machine again: `meanwhile` runs while it is gone.
  again: function(meanwhile: function())
  --- Ends the service, and starts it again.
  restart: function()
  --- The same, but what the first one did at its end is not kept, as when it is killed.
  kill: function()
  --- The same, but the new one knows no conversation.
  forget: function()
end

--- Runs `body` with a machine whose agent `echo` answers with `answer`.
local function machine(tmp: string, answer: Answers, body: function(Machine), tools?: {Tools.Tool})
  Poll.run(function()
    local socket = Net.unix(tmp .. "/s.sock")
    local kept = tmp .. "/kept.db"
    local function serve(): AgentService.Conversations, Directory.Served
      local talks = assert(AgentService.new({ answers = answer, tools = { "machine" } }, kept))
      return talks, assert(Directory.listen(socket, talks.at))
    end
    local talks, service = serve()
    local mount <close> = assert(Directory.mount(tmp .. "/n", socket))
    local function start(): Files.Set, Directory.Served
      local agents = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/home", tools = tools, service = function(_: string): string
        return tmp .. "/n"
      end }))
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
      restart = function()
        service:close()
        talks.close()
        talks, service = serve()
      end,
      kill = function()
        service:close()
        local db <close> = assert(Sqlite.open(kept))
        assert(db:run("VACUUM INTO ?1", { tmp .. "/killed.db" }))
        kept = tmp .. "/killed.db"
        talks.close()
        talks, service = serve()
      end,
      forget = function()
        service:close()
        talks.close()
        for _, name in ipairs(assert(Fs.list(tmp))) do
          if name:find("^kept%.db") ~= nil then assert(Fs.remove(tmp .. "/" .. name)) end
        end
        talks, service = serve()
      end,
    })
    served:close()
    agents:close()
    service:close()
    talks.close()
    assert(not mount.closed)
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

--- What `status` says of a conversation that has no text yet.
local NEW <const> = '{"state":"idle","turn":0,"waiting":0}\n'
--- What `status` says of a conversation that has no answer to give.
local IDLE <const> = '{"state":"idle","waiting":0}\n'

local ask = agent_fixture.ask

local function test_a_conversation_is_kept_with_its_calls(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    assert(turn:reply("Let me "))
    assert(turn:reply("look."))
    assert(turn:call("c1", "run", { code = turn.text }))
    assert(turn:result("c1", "two\nfiles", false))
    return turn:reply("Two files, says " .. (turn.settings["model"] or "nobody"))
  end, function(m: Machine)
    local talk = begin(m.at, "echo/tiny")
    has(talk .. "/status", NEW)
    assert(Fs.read(talk .. "/body") == "")
    assert(ask(talk, "What is\nhere?") == "Let me look.Two files, says tiny")
    local body = "> What is\n> here?\n\nLet me look.\n\n```call\nrun {\"code\":\"What is\\nhere?\"}\n```\n\n```result\ntwo\nfiles\n```\n\nTwo files, says tiny\n"
    for _ = 1, 2 do
      says(talk, body)
      has(talk .. "/status", IDLE)
      local index = assert(Fs.read(m.at .. "/index"))
      assert(index:gsub('"began":"[^"]+",', "", 1) == '{"dir":"","id":"' .. talk:sub(-8) .. '","model":"echo/tiny","state":"idle","text":"What is\\nhere?"}\n', index)
      assert(Fs.read(talk .. "/cons") == "Let me look.Two files, says tiny")
      m.again(function() end)
    end
    assert(Fs.write(talk .. "/ctl", "model echo/large\n"))
    assert(ask(talk, "And now?") == "Let me look.Two files, says large")
    local _, why = Fs.write(talk .. "/ctl", "model claude/opus\n")
    assert(tostring(why):find("begin a new one for claude/opus", 1, true) ~= nil, tostring(why))
    local names: mut {string} = { talk:sub(-8), "clone", "confirm", "event", "index", "README" }
    names[#names + 1] = "archive"
    table.sort(names)
    -- A new one is in the listing at once, and only until the next start if it gets no text.
    local id = assert(assert(Fs.read(m.at .. "/clone")):match("^(%w+)\n$"))
    has(m.at .. "/" .. id .. "/status", NEW)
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
    for _ = 1, 2 do
      assert(table.concat(assert(Fs.list(m.at)), " ") == "README archive clone confirm event index")
      has(m.at .. "/index", "")
      has(m.at .. "/archive/" .. talk:sub(-8) .. "/status", IDLE)
      has(talk .. "/status", IDLE)
      m.again(function() end)
    end
    assert(ask(talk, "Back?") == "Let me look.Two files, says large")
    assert(#assert(Fs.list(m.at .. "/archive")) == 0 and #assert(Fs.list(m.at)) == 7)
  end)
end

--- The log is that of the service, byte for byte, over a start of the machine in the middle of an answer. `event` waits for
--- more also while the agent is idle, so a program that only reads has what another one asks.
local function test_all_who_read_the_log_have_the_same_lines(tmp: string)
  local goes_on: mut {Channel.Queue<boolean>} = {}
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    assert(turn:reply("one "))
    assert(turn:reply("two "))
    assert(turn:call("c1", "run", turn.text))
    assert(turn:reply("three "))
    assert(goes_on[1]!:receive() == true)
    assert(turn:result("c1", "ok", false))
    return turn:reply("four")
  end, function(m: Machine)
    goes_on[1] = Channel.new({ capacity = 2 })
    local talk = begin(m.at, "echo")
    has(talk .. "/log", "")
    local event = assert(sys.open(talk .. "/event", sys.O_RDONLY))
    local log = assert(sys.open(talk .. "/log", sys.O_RDONLY))
    local got = ""
    --- Reads on until there is `want`.
    local function follows(want: string)
      while got:find(want, 1, true) == nil do
        local more = assert(sys.pread(log, 100, #got))
        got = got .. more
        if more == "" then
          local line = assert(sys.read(event, 100))
          assert(line:find('^{"file":"log","size":%d+}\n$') ~= nil or line == '{"file":"status"}\n', line)
        end
      end
    end
    for _, text in ipairs({ "first", "second" }) do
      local asks = Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(5)))
        assert(goes_on[1]!:send(true))
        assert(ask(talk, text) == "one two three four")
      end)
      follows('"text":"' .. text .. '"')
      follows('"kind":"end"}\n')
      got = got:gsub('"kind":"end"', '"kind":"END"')
      assert(asks:join())
    end
    got = got:gsub('"kind":"END"', '"kind":"end"')
    has(talk .. "/log", got)
    assert(sys.close(event))
    assert(sys.close(log))
    local theirs: mut {string} = {}
    for _, name in ipairs(assert(Fs.list(tmp .. "/n"))) do
      if name:find("%d") ~= nil then theirs[#theirs + 1] = name end
    end
    assert(#theirs == 1)
    -- Now with a start of the machine, when a part of the lines is not kept yet.
    assert(Fs.write(talk .. "/cons", "third"))
    while assert(Fs.read(talk .. "/log")):find("three ", #got + 1, true) == nil do
      assert(Clock.sleep(Clock.ms(1)))
    end
    local part = assert(Fs.read(talk .. "/log"))
    m.again(function() end)
    event = assert(sys.open(talk .. "/event", sys.O_RDONLY))
    local lets = Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(5)))
      assert(goes_on[1]!:send(true))
    end)
    -- A reader goes on where it stopped.
    while #assert(Fs.read(talk .. "/log")) == #part do
      assert(assert(sys.read(event, 100)) ~= "")
    end
    assert(assert(Fs.read(talk .. "/log")):sub(#part + 1):find('^{"line":%d+,"turn":3,') ~= nil)
    assert(lets:join())
    assert(sys.close(event))
    assert(Fs.read(talk .. "/cons") == "one two three four")
    comes(talk .. "/status", IDLE)
    has(talk .. "/log", assert(Fs.read(tmp .. "/n/" .. theirs[1]! .. "/log")))
  end)
end

--- The time of an answer is that of its first line in the log, also while the answer comes and after a start of the machine.
--- A call and what it gave stay together.
local function test_the_transcript_has_the_times(tmp: string)
  local goes_on: mut {Channel.Queue<boolean>} = {}
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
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
    m.again(function() assert(Clock.sleep(Clock.ms(1100))) end)
    assert(goes_on[1]!:send(true))
    comes(talk .. "/status", IDLE)
    has(talk .. "/body", early .. "\n```call\nrun \"count\"\n```\n\n```result\nok\n```\n\ntwo\n")
  end)
end

--- What a reader of the log has seen stays there, also if this program is gone in the middle of an answer and the service then
--- has the conversation no more.
local function test_the_log_keeps_what_was_read(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    for i = 1, 20 do
      assert(turn:reply("piece " .. tostring(i) .. " "))
    end
    local slept, why = Clock.sleep(Clock.seconds(30))
    if slept == nil then return nil, why end
    return true
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/cons", "go"))
    while assert(Fs.read(talk .. "/log")):find("piece 20", 1, true) == nil do
      assert(Clock.sleep(Clock.ms(1)))
    end
    local seen = assert(Fs.read(talk .. "/log"))
    m.again(function() m.forget() end)
    while assert(Fs.read(talk .. "/status")):find('"idle"', 1, true) == nil do
      assert(Clock.sleep(Clock.ms(5)))
    end
    local all = assert(Fs.read(talk .. "/log"))
    assert(all:sub(1, #seen) == seen and all:sub(#seen + 1):find('^{[^\n]*"kind":"end","why":"the conversation at echo[^\n]*}\n$') ~= nil, all)
    assert(body_of(talk):find("piece 20", 1, true) ~= nil)
  end)
end

--- Who waits on `event` has what another program sends to the service itself, also after a start when nothing goes on.
local function test_event_tells_what_the_service_was_sent(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    return turn:reply("said " .. turn.text)
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(ask(talk, "one") == "said one")
    comes(talk .. "/status", IDLE)
    m.again(function() end)
    local before = #assert(Fs.read(talk .. "/log"))
    local event = assert(sys.open(talk .. "/event", sys.O_RDONLY))
    local reads = Poll.spawn(function()
      local got = ""
      while got:find('"kind":"end"', 1, true) == nil do
        assert(assert(sys.read(event, 100)) ~= "")
        got = assert(Fs.read(talk .. "/log")):sub(before + 1)
      end
      assert(got:find("said two", 1, true) ~= nil, got)
    end)
    for _, name in ipairs(assert(Fs.list(tmp .. "/n"))) do
      if name:find("%d") ~= nil then assert(Fs.write(tmp .. "/n/" .. name .. "/cons", "two")) end
    end
    assert(reads:join())
    assert(sys.close(event))
  end)
end

--- What an agent does while the machine is gone is there once, also what it said in part before.
local function test_the_machine_stops_in_the_middle_of_an_answer(tmp: string)
  local goes_on: mut {Channel.Queue<boolean>} = {}
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    assert(turn:reply("one "))
    assert(turn:call("c1", "run", turn.text))
    assert(turn:result("c1", "ok", false))
    assert(turn:reply("two "))
    assert(goes_on[1]!:receive() == true)
    return turn:reply("three")
  end, function(m: Machine)
    goes_on[1] = Channel.new({ capacity = 2 })
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/cons", "count"))
    assert(Fs.write(talk .. "/cons", "again"))
    while assert(Fs.read(talk .. "/body")):find("two", 1, true) == nil do
      assert(Clock.sleep(Clock.ms(1)))
    end
    m.again(function()
      assert(goes_on[1]!:send(true))
      assert(Clock.sleep(Clock.ms(20)))
    end)
    assert(assert(Fs.read(talk .. "/status")):find('"state":"works"', 1, true) ~= nil)
    assert(goes_on[1]!:send(true))
    while Fs.read(talk .. "/status") ~= IDLE do
      assert(Clock.sleep(Clock.ms(1)))
    end
    local answer = "one \n\n```call\nrun \"%s\"\n```\n\n```result\nok\n```\n\ntwo three"
    local want = "> count\n\n" .. answer:format("count") .. "\n\n> again\n\n" .. answer:format("again") .. "\n"
    says(talk, want)
    has(talk .. "/cons", "one two three")
  end)
end

local function test_a_failure_has_its_reason(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    assert(turn:reply("so far"))
    if turn.text == "wait" then
      local slept, why = Clock.sleep(Clock.seconds(30))
      if slept == nil then return nil, why end
    end
    return nil, Failure.new("no more words")
  end, function(m: Machine)
    -- Nobody answers without a model.
    local talk = begin(m.at, "")
    local asked, unasked = Fs.write(talk .. "/cons", "hello")
    assert(asked == nil and tostring(unasked):find("write `model NAME` to ctl", 1, true) ~= nil, tostring(unasked))
    local _, nobody = Fs.read(talk .. "/cons")
    assert(tostring(nobody):find("write `model NAME` to ctl", 1, true) ~= nil, tostring(nobody))
    assert(Fs.write(talk .. "/ctl", "model echo\n"))
    assert(Fs.write(talk .. "/cons", "hello"))
    local _, why = Fs.read(talk .. "/cons")
    assert(tostring(why):find("no more words", 1, true) ~= nil, tostring(why))
    has(talk .. "/status", '{"state":"idle","waiting":0,"why":"no more words"}\n')
    says(talk, "> hello\n\nso far\n")
    -- A service that has the conversation no more.
    assert(Fs.write(talk .. "/cons", "wait"))
    local cons = assert(Fs.open_read(talk .. "/cons"))
    assert(cons:read(100) == "so far")
    m.forget()
    local _, lost = cons:read(100)
    assert(tostring(lost):find("the conversation at echo", 1, true) ~= nil, tostring(lost))
    assert(cons:close())
    local last = assert(assert(Fs.read(talk .. "/log")):match("([^\n]*)\n$"))
    assert(last:find('"kind":"end","why":"the conversation at echo', 1, true) ~= nil, last)
    local body = body_of(talk)
    assert(body:sub(-#"> wait\n\nso far\n") == "> wait\n\nso far\n", body)
  end)
end

local ASKS <const> = '{"state":"waits","waiting":0}\n'

local function test_a_question_and_a_stop(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    local verdict, why = turn:question("c1", "run", { line = "ls", xs = Json.array({ 1, Json.null }) })
    if verdict == nil then return nil, why end
    return turn:reply(if verdict.allowed then "yes" else "no, " .. verdict.words end)
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/cons", "one"))
    comes(talk .. "/status", ASKS)
    -- The question is there again after a start.
    m.again(function() end)
    comes(talk .. "/status", ASKS)
    local id = talk:sub(-8)
    -- Only `confirm` says yes, and it has the conversation's id here.
    local _, refused = Fs.write(talk .. "/ctl", "allow c1\n")
    assert(tostring(refused):find("no such command", 1, true) ~= nil, tostring(refused))
    local confirm = assert(sys.open(m.at .. "/confirm", sys.O_RDWR))
    local line = '{"id":"c1","input":{"line":"ls","xs":[1,null]},"name":"run","talk":"' .. id .. '"}\n'
    assert(sys.read(confirm, 1000) == line)
    assert(sys.write(confirm, "deny " .. id .. " c1 not now\n"))
    has(talk .. "/cons", "no, not now")
    local _, none = Fs.write(m.at .. "/confirm", "allow " .. id .. " c1\n")
    assert(tostring(none):find("no call waits at", 1, true) ~= nil, tostring(none))
    -- A stop ends the answer and the texts that wait, but not one that comes right after it.
    assert(Fs.write(talk .. "/cons", "two"))
    assert(Fs.write(talk .. "/cons", "three"))
    comes(talk .. "/status", '{"state":"waits","waiting":1}\n')
    assert(sys.read(confirm, 1000) == line)
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    assert(Fs.write(talk .. "/cons", "four"))
    while assert(Fs.read(talk .. "/body")):find("> four", 1, true) == nil do
      assert(Clock.sleep(Clock.ms(1)))
    end
    comes(talk .. "/status", ASKS)
    assert(sys.read(confirm, 1000) == line)
    assert(sys.close(confirm))
    assert(Fs.write(m.at .. "/confirm", "allow " .. id .. " c1\n"))
    has(talk .. "/cons", "yes")
    comes(talk .. "/status", IDLE)
    says(talk, "> one\n\nno, not now\n\n> two\n\n> three\n\n> four\n\nyes\n")
    assert(Fs.write(talk .. "/cons", "five"))
    comes(talk .. "/status", ASKS)
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    local _, stopped = Fs.read(talk .. "/cons")
    assert(tostring(stopped):find("stopped", 1, true) ~= nil, tostring(stopped))
    comes(talk .. "/status", '{"state":"idle","waiting":0,"why":"stopped"}\n')
    -- What is no UTF-8 leaves the other files whole.
    assert(Fs.write(m.at .. "/" .. begin(m.at, "echo"):sub(-8) .. "/ctl", "dir /a\xff\n"))
    assert(assert(Fs.read(m.at .. "/index")):find("/a\u{FFFD}", 1, true) ~= nil)
  end)
end

--- A service keeps the texts that wait only while it runs.
local function test_a_service_that_starts_again_drops_what_waits(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    if turn.text == "slow" then
      local slept, why = Clock.sleep(Clock.seconds(30))
      if slept == nil then return nil, why end
    end
    return turn:reply("said " .. turn.text)
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/cons", "slow"))
    assert(Fs.write(talk .. "/cons", "two"))
    m.restart()
    local _, why = Fs.read(talk .. "/cons")
    assert(tostring(why):find("the service ended", 1, true) ~= nil, tostring(why))
    has(talk .. "/status", '{"state":"idle","waiting":0,"why":"the service ended"}\n')
    -- A text that is no UTF-8 has its answer too.
    assert(ask(talk, "a\xffb") == "said a\u{FFFD}b")
    -- The same text again, over a start of the machine.
    assert(Fs.write(talk .. "/cons", "slow"))
    assert(Fs.write(talk .. "/cons", "yes"))
    m.again(function() end)
    comes(talk .. "/status", '{"state":"works","waiting":1}\n')
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    comes(talk .. "/status", '{"state":"idle","waiting":0,"why":"stopped"}\n')
    assert(ask(talk, "yes") == "said yes")
  end)
end

--- Two calls can wait at once, and one can come while the answer to another one is on its way.
local function test_two_questions(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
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
    m.again(function() end)
    waits_for("a2")
    local event <close> = assert(Fs.open_read(m.at .. "/event"))
    assert(Fs.write(m.at .. "/confirm", allow .. " a2\n"))
    has(talk .. "/cons", "over")
    -- `event` tells of an answer to a question from before the start.
    for _, state in ipairs({ "works", "idle" }) do
      local line = assert(sys.read(event.fd, 4096))
      assert(line == ('{"id":"%s","op":"state","state":"%s"}\n'):format(talk:sub(-8), state), line)
    end
  end)
end

--- A service that was killed ends its open answer when it next looks at the conversation. That is not the end of a text that
--- comes then.
local function test_a_service_that_was_killed(tmp: string)
  local function slow(turn: AgentService.Turn): (true) | (nil, Failure)
    if turn.text == "slow" then
      local slept, why = Clock.sleep(Clock.seconds(30))
      if slept == nil then return nil, why end
    end
    return turn:reply("said " .. turn.text)
  end
  machine(tmp, slow, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/cons", "slow"))
    while assert(Fs.read(talk .. "/body")) == "" do
      assert(Clock.sleep(Clock.ms(1)))
    end
    m.kill()
    assert(ask(talk, "new") == "said new")
  end)
end

--- An agent that asks again with the same id has each question in `confirm`, and one that was decided at the service itself
--- goes from there too.
local function test_a_question_again_and_one_decided_elsewhere(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    for _ = 1, 4 do
      assert(turn:question("c1", "run", turn.text) ~= nil)
    end
    return turn:reply(if Clock.sleep(Clock.seconds(30)) == nil then "stopped" else "over" end)
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/cons", "go"))
    local confirm = assert(sys.open(m.at .. "/confirm", sys.O_RDONLY))
    for _ = 1, 3 do
      assert(assert(sys.read(confirm, 1000)):find("c1", 1, true) ~= nil)
      assert(Fs.write(m.at .. "/confirm", "allow " .. talk:sub(-8) .. " c1\n"))
    end
    assert(assert(sys.read(confirm, 1000)):find("c1", 1, true) ~= nil)
    assert(sys.close(confirm))
    local there = assert(sys.open(tmp .. "/n/confirm", sys.O_RDWR))
    local id = assert(assert(sys.read(there, 1000)):match('"talk":"(%w+)"'))
    assert(sys.write(there, "allow " .. id .. " c1\n"))
    assert(sys.close(there))
    comes(talk .. "/status", '{"state":"works","waiting":0}\n')
    assert(Fs.write(talk .. "/ctl", "stop\n"))
  end)
end

--- A program that was killed between its note of a text and the sending of it: no line of the log ends that text.
local function test_a_text_that_was_never_sent(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    return turn:reply("said " .. turn.text)
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(ask(talk, "one") == "said one")
    local function lose()
      m.again(function()
        local db <close> = assert(Sessions.open(tmp .. "/agents.db"))
        assert(Sessions.serve(db, { ...assert(Sessions.served(db))[1]!, asked = { { text = "lost", by = "" } } }))
      end)
    end
    lose()
    has(talk .. "/status", '{"state":"works","waiting":1}\n')
    -- Who reads its answer is told, once another text has its turn.
    local cons <close> = assert(Fs.open_read(talk .. "/cons"))
    local reads = Poll.spawn(function()
      local got, why = cons:read(100)
      assert(got == nil and tostring(why):find("did not get the text", 1, true) ~= nil, tostring(why))
    end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(ask(talk, "two") == "said two")
    assert(reads:join())
    lose()
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    has(talk .. "/status", IDLE)
    assert(ask(talk, "three") == "said three")
  end)
end

--- A conversation that is deleted is gone here and at the service, also in the middle of an answer.
local function test_a_conversation_is_deleted(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    assert(turn:reply("so far"))
    local verdict, why = turn:question("c1", "run", turn.text)
    if verdict == nil then return nil, why end
    return true
  end, function(m: Machine)
    local talk, other = begin(m.at, "echo"), begin(m.at, "echo")
    assert(Fs.write(other .. "/cons", "one"))
    comes(other .. "/status", ASKS)
    assert(Fs.write(talk .. "/cons", "one"))
    assert(Fs.write(talk .. "/cons", "two"))
    comes(talk .. "/status", '{"state":"waits","waiting":1}\n')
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
    for _ = 1, 2 do
      assert(Fs.read(talk .. "/body") == nil)
      assert(table.concat(assert(Fs.list(m.at)), " "):find(talk:sub(-8), 1, true) == nil)
      local confirm = assert(sys.open(m.at .. "/confirm", sys.O_RDONLY))
      local waits = assert(sys.read(confirm, 1000))
      assert(waits:find(other:sub(-8), 1, true) ~= nil and waits:find(talk:sub(-8), 1, true) == nil, waits)
      assert(sys.close(confirm))
      m.again(function() end)
    end
    local there = assert(Fs.list(tmp .. "/n"))
    -- A conversation that cannot begin leaves nothing at the service: this agent has no tools.
    local none = begin(m.at, "echo/tiny")
    assert(Fs.write(none .. "/ctl", "tools own\n"))
    local _, refused = Fs.write(none .. "/cons", "hello")
    assert(tostring(refused):find("has no tools", 1, true) ~= nil, tostring(refused))
    there = assert(Fs.list(tmp .. "/n"))
    assert(#there == 7, table.concat(there, " "))
    assert(Fs.write(other .. "/ctl", "stop\n"))
  end)
end

--- What is closed while a text is on its way leaves no task: else the run would not end, or the next one would have all twice.
local function test_a_close_while_a_text_is_sent(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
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
    comes(talk .. "/status", IDLE)
    local body = body_of(talk)
    for i = 0, 5 do
      local _, count = body:gsub("> text " .. tostring(i) .. "\n", "")
      assert(count == 1, body)
    end
  end)
end

--- As above, with the machine as a program that is killed.
local function test_a_machine_that_is_killed(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.agent_srv_child_fake"))
  Poll.run(function()
    local goes_on: Channel.Queue<boolean> = Channel.new({ capacity = 1 })
    local talks = assert(AgentService.new({ answers = function(turn: AgentService.Turn): (true) | (nil, Failure)
      assert(turn:reply("before"))
      assert(goes_on:receive() == true)
      return turn:reply(" after")
    end }, tmp .. "/kept.db"))
    local service <close> = assert(Directory.listen(Net.unix(tmp .. "/s.sock"), talks.at))
    local first <close> = assert(Child.start({ program, tmp .. "/agents.db", tmp .. "/agent", tmp .. "/s.sock", "ask" }, { stdout = "stream", timeout_ns = Clock.seconds(30) }))
    local lines = Stream.lines(assert(first.stdout_stream))
    local id, _ = lines:next()
    assert(lines:next() == "before")
    assert(first:stop(sys.SIGKILL))
    assert(goes_on:send(true))
    local second = assert(Child.run({ program, tmp .. "/agents.db", tmp .. "/agent", tmp .. "/s.sock", "read" }, { stdout = "capture", timeout_ns = Clock.seconds(30) }))
    local shown = second.stdout!:gsub("%d+%-%d%d%-%d%dT%d%d:%d%d:%d%dZ\n\n", "")
    assert(shown == tostring(id) .. "\n> tell me\n\nbefore after\n\n", shown)
    service:close()
    talks.close()
  end)
end

--- Asks the machine by MCP, as an agent does, and returns the text of what the tool gave.
local function called(turn: AgentService.Turn, id: string, name: string, input: Json.Value): (string) | (nil, Failure)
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
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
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
    -- A service that starts again gets the tools again.
    m.restart()
    assert(ask(talk, "go") == "done")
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
    assert(lost == nil and tostring(why_lost):find("the machine with the tools is gone", 1, true) ~= nil, tostring(why_lost))
    assert(ask(talk, "go") == "done")
  end, tools_that(log))
end

--- A stop ends the call that runs and the one that waits for it. The second one never begins.
local function test_a_stopped_call_that_waits_does_not_run(tmp: string)
  local log: mut {string} = {}
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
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

--- The tools come and go with the setting, with a machine that starts again, and with another program that takes them.
local function test_the_machine_holds_its_tools_while_they_are_of_use(tmp: string)
  local log: mut {string} = {}
  local goes_on: mut {string: boolean} = {}
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    if turn.text == "never" then
      for _ = 1, 50 do
        assert(Clock.sleep(Clock.ms(1)))
        assert(turn:mcp({ jsonrpc = "2.0", id = 1, method = "ping" }) == nil)
      end
      return turn:reply("never")
    end
    if turn.text == "later" then
      while goes_on[turn.text] == nil do
        if Clock.sleep(Clock.ms(1)) == nil then return nil, Failure.cancelled() end
      end
      goes_on[turn.text] = nil
      -- A machine that starts again opens its tools without a new text.
      while turn:mcp({ jsonrpc = "2.0", id = 1, method = "ping" }) == nil do
        if Clock.sleep(Clock.ms(1)) == nil then return nil, Failure.cancelled() end
      end
    end
    local said, why = called(turn, "c", if turn.text == "wait" then "wait" else "say" end, { word = "hi", slow = turn.text == "slow" })
    if said == nil then return nil, why end
    return turn:reply("done")
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    -- Without the setting, a machine that starts again gives no tools.
    assert(Fs.write(talk .. "/cons", "never"))
    m.again(function() end)
    comes(talk .. "/status", IDLE)
    assert(assert(Fs.read(talk .. "/cons")) == "never")
    -- For a text that waits already.
    assert(Fs.write(talk .. "/cons", "later"))
    assert(Fs.write(talk .. "/cons", "go"))
    assert(Fs.write(talk .. "/ctl", "tools machine\n"))
    goes_on["later"] = true
    comes(talk .. "/status", IDLE)
    assert(assert(Fs.read(talk .. "/cons")) == "done")
    assert(Fs.write(talk .. "/cons", "later"))
    m.again(function() goes_on["later"] = true end)
    comes(talk .. "/status", IDLE)
    assert(assert(Fs.read(talk .. "/cons")) == "done")
    -- What the running answer has does not depend on what comes after it.
    for _, line in ipairs({ "archive\n", "tools none\n" }) do
      assert(Fs.write(talk .. "/ctl", "tools machine\n"))
      assert(Fs.write(talk .. "/cons", "later"))
      assert(Fs.write(talk .. "/ctl", line))
      m.again(function() goes_on["later"] = true end)
      comes(talk .. "/status", IDLE)
      assert(assert(Fs.read(talk .. "/cons")) == "done")
    end
    -- Another program has the file for a time.
    local theirs = ""
    for _, name in ipairs(assert(Fs.list(tmp .. "/n"))) do
      if Fs.stat(tmp .. "/n/" .. name .. "/mcp") ~= nil then
        theirs = tmp .. "/n/" .. name .. "/mcp"
      end
    end
    assert(Fs.write(talk .. "/ctl", "tools machine\n"))
    assert(Fs.write(talk .. "/cons", "wait"))
    while #log == 0 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    local fd = assert(sys.open(theirs, sys.O_RDWR))
    assert(sys.close(fd))
    local taken, untaken = Fs.read(talk .. "/cons")
    assert(taken == nil and tostring(untaken):find("another program opened mcp", 1, true) ~= nil, tostring(untaken))
    -- The call that was lost still ends, while the next answer makes a call.
    assert(ask(talk, "slow") == "done")
    -- With no use for them, the machine lets them go.
    assert(Fs.write(talk .. "/ctl", "tools none\n"))
    local none, why: string?, Failure? = "done", nil
    while none ~= nil do
      assert(Fs.write(talk .. "/cons", "go"))
      none, why = Fs.read(talk .. "/cons")
    end
    assert(tostring(why):find("no machine has the tools", 1, true) ~= nil, tostring(why))
  end, tools_that(log))
end

--- A null in the input of a call stays, and an output that the machine kept is there once, whatever the settings are.
local function test_a_call_is_kept_as_it_was(tmp: string)
  local set: mut {string: boolean} = {}
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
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
      comes(talk .. "/status", IDLE)
      assert(assert(Fs.read(talk .. "/cons")) == "done")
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
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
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
    -- Another program gives the service an image itself.
    local theirs = ""
    for _, one in ipairs(assert(Fs.list(tmp .. "/n"))) do
      if Fs.stat(tmp .. "/n/" .. one .. "/files") ~= nil then theirs = tmp .. "/n/" .. one end
    end
    assert(Fs.write(theirs .. "/files/other.png", shot))
    assert(ask(theirs, "![](files/other.png)") == "1")
    while assert(Fs.read(talk .. "/body")):find("other.png", 1, true) == nil do
      assert(ask(talk, "go on") == "0")
    end
    comes(talk .. "/status", IDLE)
    local body = assert(Fs.read(talk .. "/body"))
    assert(body:find("\n![](files/..%2Fstatus)\n", 1, true) == nil, body)
    local name = body:match("seen\n!%[%]%(files/(%w+%.png)%)\n```\n\n!%[%]%(files/%1%)\n")!
    -- The machine has them all without the service, and after a new start.
    m.forget()
    m.again(function() end)
    assert(Fs.read(talk .. "/files/" .. name) == "PNG" and Fs.read(talk .. "/files/one.png") == shot)
    local there = " " .. table.concat(assert(Fs.list(talk .. "/files")), " ") .. " "
    for _, one in ipairs({ drawn, "one.png", "two.png", "three (1).png", "other.png" }) do
      assert(there:find(" " .. one .. " ", 1, true) ~= nil, there)
    end
    assert(there:find("status", 1, true) == nil, there)
  end)
end

--- An image whose copy fails is copied later: after a lost connection, and after the program ended during the copy.
local function test_an_image_is_copied_later(tmp: string)
  local function draws(turn: AgentService.Turn): (true) | (nil, Failure)
    return turn:reply(assert(turn:keep_image({ type = "image", source = { type = "base64", media_type = "image/png", data = "UE5H" } })))
  end
  Poll.run(function()
    local talks = assert(AgentService.new({ answers = draws }, tmp .. "/kept.db"))
    local how = "lost"
    local waits = false
    local service <close> = assert(Directory.serve(tmp .. "/n", function(path: string): Directory.File?
      local file = talks.at(path, "")
      if file == nil or path:find("/files/", 1, true) == nil or how == "" then return file end
      return { read = function(): (string) | (nil, Failure)
        if how == "lost" then return nil, Failure.system(sys.ECONNRESET, path) end
        waits = true
        local _, why = Clock.sleep(Clock.seconds(60))
        return nil, why or Failure.new("it did not end")
      end }
    end))
    local function start(): Files.Set, Directory.Served
      local agents = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/home", service = function(_: string): string
        return tmp .. "/n"
      end }))
      return agents, assert(Directory.serve(tmp .. "/agent", agents.at))
    end
    local agents, served = start()
    local talk = begin(tmp .. "/agent", "echo")
    local first = ask(talk, "one"):match("files/(%w+%.png)")!
    comes(talk .. "/status", IDLE)
    how = "slow"
    assert(Fs.write(talk .. "/cons", "two"))
    while not waits do
      assert(Clock.sleep(Clock.ms(1)))
    end
    served:close()
    agents:close()
    how = ""
    agents, served = start()
    comes(talk .. "/status", IDLE)
    local second = assert(Fs.read(talk .. "/cons")):match("files/(%w+%.png)")!
    local there = table.concat(assert(Fs.list(talk .. "/files")), " ")
    assert(second ~= first and there:find(first, 1, true) ~= nil and there:find(second, 1, true) ~= nil, there)
    assert(not service.closed)
    served:close()
    agents:close()
    talks.close()
  end)
end

local function test_its_entries_are_as_in_each_service(tmp: string)
  machine(tmp, function(_: AgentService.Turn): (true) | (nil, Failure) return true end, function(m: Machine)
    Entries.check(m.at, { text = "dir /\n", closes = "archive" })
  end)
end

local function test_two_deletions_at_once_are_one(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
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
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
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
    local asks = Poll.spawn(function() assert(ask(talk, "go") == "true") end)
    becomes('{"state":"works","waiting":0}\n')
    tells("works")
    assert(goes_on[1]!:send(true))
    becomes(ASKS)
    tells("waits")
    assert(Fs.write(m.at .. "/confirm", "allow " .. id .. " c1\n"))
    becomes(IDLE)
    tells("works")
    tells("idle")
    assert(asks:join())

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
    becomes('{"loop":true,"state":"idle","waiting":0}\n')
    assert(sys.close(loop))
    becomes(IDLE)
    -- A loop that came and went between two reads: the reader can have seen `status` meanwhile.
    loop = assert(sys.open(talk .. "/loop", sys.O_RDWR))
    assert(sys.close(loop))
    while assert(Fs.read(talk .. "/status")) ~= IDLE do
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
  machine(tmp, function(_: AgentService.Turn): (true) | (nil, Failure) return true end, function(m: Machine)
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

--- A name goes to the service with its text, and comes back in the log.
local function test_a_name_is_passed_on(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    return turn:reply("said " .. turn.text)
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/as/ann", "one"))
    has(talk .. "/as/ann", "said one")
    assert(ask(talk, "two") == "said two")
    has(talk .. "/as/ann", "said one")
    local log = assert(Fs.read(talk .. "/log"))
    assert(log:find('"text":"one","by":"ann"}', 1, true) ~= nil, log)
  end)
end
