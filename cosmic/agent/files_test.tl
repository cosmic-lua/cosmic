--- Conversations as files, answered by an agent service.

local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local Files = require("cosmic.agent.files")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local AgentService = require("cosmic.agent.service")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local _ = require("internal.build.agent_files_child_fake")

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
local function machine(tmp: string, answer: Answers, body: function(Machine))
  Poll.run(function()
    local socket = Net.unix(tmp .. "/s.sock")
    local kept = tmp .. "/kept.db"
    local function serve(): AgentService.Conversations, Directory.Served
      local talks = assert(AgentService.new({ answers = answer }, kept))
      return talks, assert(Directory.listen(socket, talks.at))
    end
    local talks, service = serve()
    local mount <close> = assert(Directory.mount(tmp .. "/n", socket))
    local function start(): Files.Set, Directory.Served
      local agents = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/home", service = function(_: string): string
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
  local ctl = assert(sys.open(at .. "/new/ctl", sys.O_RDWR))
  assert(sys.write(ctl, if model ~= "" then "model " .. model .. "\n" else "dir /\n" end))
  local said = assert(sys.read(ctl, 100))
  assert(sys.close(ctl))
  return at .. "/" .. assert(said:match("^id (%w+)\n"))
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

--- What `status` says of a conversation that has no answer to give.
local IDLE <const> = '{"state":"idle","waiting":0}\n'

local function ask(talk: string, text: string): string
  assert(Fs.write(talk .. "/cons", text))
  return assert(Fs.read(talk .. "/cons"))
end

local function test_a_conversation_is_kept_with_its_calls(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    assert(turn:reply("Let me "))
    assert(turn:reply("look."))
    assert(turn:call("c1", "run", { code = turn.text }))
    assert(turn:result("c1", "two\nfiles", false))
    return turn:reply("Two files, says " .. (turn.settings["model"] or "nobody"))
  end, function(m: Machine)
    local talk = begin(m.at, "echo/tiny")
    has(talk .. "/status", IDLE)
    assert(Fs.read(talk .. "/body") == "")
    assert(ask(talk, "What is\nhere?") == "Let me look.Two files, says tiny")
    local body = "> What is\n> here?\n\nLet me look.\n\n```call\nrun {\"code\":\"What is\\nhere?\"}\n```\n\n```result\ntwo\nfiles\n```\n\nTwo files, says tiny\n"
    for _ = 1, 2 do
      says(talk, body)
      has(talk .. "/status", IDLE)
      has(m.at .. "/index", '{"dir":"","id":"' .. talk:sub(-8) .. '","model":"echo/tiny","state":"idle"}\n')
      assert(Fs.read(talk .. "/cons") == "Let me look.Two files, says tiny")
      m.again(function() end)
    end
    assert(Fs.write(talk .. "/ctl", "model echo/large\n"))
    assert(ask(talk, "And now?") == "Let me look.Two files, says large")
    local _, why = Fs.write(talk .. "/ctl", "model claude/opus\n")
    assert(tostring(why):find("begin a new one for claude/opus", 1, true) ~= nil, tostring(why))
    local names: mut {string} = { talk:sub(-8), "confirm", "index", "new" }
    names[#names + 1] = "archive"
    table.sort(names)
    -- To read in new/ leaves nothing in the listing, but the id is good.
    local id = assert(assert(Fs.read(m.at .. "/new/ctl")):match("^id (%w+)\n$"))
    has(m.at .. "/" .. id .. "/status", IDLE)
    assert(table.concat(assert(Fs.list(m.at)), " ") == table.concat(names, " "))
    -- What is archived is out of the listing, and its files are still there.
    assert(Fs.write(talk .. "/ctl", "archive\n"))
    for _ = 1, 2 do
      assert(table.concat(assert(Fs.list(m.at)), " ") == "archive confirm index new")
      has(m.at .. "/index", "")
      has(m.at .. "/archive/" .. talk:sub(-8) .. "/status", IDLE)
      has(talk .. "/status", IDLE)
      m.again(function() end)
    end
    assert(ask(talk, "Back?") == "Let me look.Two files, says large")
    assert(#assert(Fs.list(m.at .. "/archive")) == 0 and #assert(Fs.list(m.at)) == 5)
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
          assert(assert(sys.read(event, 100)):find('^{"file":"log","size":%d+}\n$') ~= nil)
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
    assert(assert(Fs.read(talk .. "/status")):find('"state":"busy"', 1, true) ~= nil)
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

local ASKS <const> = '{"state":"asking","waiting":0}\n'

local function test_a_question_and_a_stop(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    local verdict, why = turn:question("c1", "run", { line = "ls" })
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
    assert(tostring(refused):find("no such command: allow", 1, true) ~= nil, tostring(refused))
    local confirm = assert(sys.open(m.at .. "/confirm", sys.O_RDWR))
    local line = '{"id":"c1","input":{"line":"ls"},"name":"run","talk":"' .. id .. '"}\n'
    assert(sys.read(confirm, 1000) == line)
    assert(sys.write(confirm, "deny " .. id .. " c1 not now\n"))
    has(talk .. "/cons", "no, not now")
    local _, none = Fs.write(m.at .. "/confirm", "allow " .. id .. " c1\n")
    assert(tostring(none):find("no call waits at", 1, true) ~= nil, tostring(none))
    -- A stop ends the answer and the texts that wait, but not one that comes right after it.
    assert(Fs.write(talk .. "/cons", "two"))
    assert(Fs.write(talk .. "/cons", "three"))
    comes(talk .. "/status", '{"state":"asking","waiting":1}\n')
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
    comes(talk .. "/status", '{"state":"busy","waiting":1}\n')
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
    assert(Fs.write(m.at .. "/confirm", allow .. " a2\n"))
    has(talk .. "/cons", "over")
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
    comes(talk .. "/status", '{"state":"busy","waiting":0}\n')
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
        assert(Sessions.serve(db, { ...assert(Sessions.served(db))[1]!, asked = { "lost" } }))
      end)
    end
    lose()
    has(talk .. "/status", '{"state":"busy","waiting":1}\n')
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
    comes(talk .. "/status", '{"state":"asking","waiting":1}\n')
    local cons <close> = assert(Fs.open_read(talk .. "/cons"))
    local event <close> = assert(Fs.open_read(talk .. "/event"))
    local _, worded = Fs.write(talk .. "/ctl", "delete it all\n")
    assert(tostring(worded):find("delete takes no words", 1, true) ~= nil, tostring(worded))
    assert(Fs.write(talk .. "/ctl", "delete\n"))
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
    assert(#there == 4, table.concat(there, " "))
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
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.agent_files_child_fake"))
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
