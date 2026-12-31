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
  --- Ends the service, and starts another one, which knows no conversation.
  forget: function()
end

--- Runs `body` with a machine whose agent `echo` answers with `answer`.
local function machine(tmp: string, answer: Answers, body: function(Machine))
  Poll.run(function()
    local socket = Net.unix(tmp .. "/s.sock")
    local function serve(): AgentService.Conversations, Directory.Served
      local talks = AgentService.new({ answers = answer }, tmp .. "/kept")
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
      forget = function()
        service:close()
        assert(Fs.remove_tree(tmp .. "/kept"))
        talks.close()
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
  local talk = at .. "/" .. assert(assert(Fs.read(at .. "/new/ctl")):match("^id (%w+)\n$"))
  assert(Fs.write(talk .. "/ctl", "model " .. model .. "\n"))
  return talk
end

--- Checks that the file at `path` says `want`.
local function has(path: string, want: string)
  local said = assert(Fs.read(path))
  assert(said == want, path .. " says:\n" .. said)
end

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
    assert(Fs.read(talk .. "/status") == "waits\n")
    assert(Fs.read(talk .. "/body") == "")
    assert(ask(talk, "What is\nhere?") == "Let me look.Two files, says tiny")
    local body = "> What is\n> here?\n\nLet me look.\n\n```call\nrun {\"code\":\"What is\\nhere?\"}\n```\n\n```result\ntwo\nfiles\n```\n\nTwo files, says tiny\n"
    for _ = 1, 2 do
      has(talk .. "/body", body)
      assert(Fs.read(talk .. "/status") == "done\n")
      has(m.at .. "/index", talk:sub(-8) .. " echo/tiny done /home\n")
      assert(Fs.read(talk .. "/cons") == "Let me look.Two files, says tiny")
      m.again(function() end)
    end
    assert(Fs.write(talk .. "/ctl", "model echo/large\n"))
    assert(ask(talk, "And now?") == "Let me look.Two files, says large")
    local _, why = Fs.write(talk .. "/ctl", "model claude/opus\n")
    assert(tostring(why):find("begin a new one for claude/opus", 1, true) ~= nil, tostring(why))
    local names: mut {string} = { talk:sub(-8), "index", "new" }
    table.sort(names)
    assert(table.concat(assert(Fs.list(m.at)), " ") == table.concat(names, " "))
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
    has(talk .. "/status", "works\n")
    assert(goes_on[1]!:send(true))
    while Fs.read(talk .. "/status") ~= "done\n" do
      assert(Clock.sleep(Clock.ms(1)))
    end
    local answer = "one \n\n```call\nrun \"%s\"\n```\n\n```result\nok\n```\n\ntwo three"
    local want = "> count\n\n" .. answer:format("count") .. "\n\n> again\n\n" .. answer:format("again") .. "\n"
    has(talk .. "/body", want)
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
    local talk = m.at .. "/" .. assert(assert(Fs.read(m.at .. "/new/ctl")):match("^id (%w+)"))
    assert(Fs.write(talk .. "/cons", "hello"))
    local _, nobody = Fs.read(talk .. "/cons")
    assert(tostring(nobody):find("write `model NAME` to ctl", 1, true) ~= nil, tostring(nobody))
    assert(Fs.write(talk .. "/ctl", "model echo\n"))
    assert(Fs.write(talk .. "/cons", "hello"))
    local _, why = Fs.read(talk .. "/cons")
    assert(tostring(why):find("no more words", 1, true) ~= nil, tostring(why))
    has(talk .. "/status", "failed no more words\n")
    has(talk .. "/body", "> hello\n\nso far\n")
    -- A service that has the conversation no more.
    assert(Fs.write(talk .. "/cons", "wait"))
    local cons = assert(Fs.open_read(talk .. "/cons"))
    assert(cons:read(100) == "so far")
    m.forget()
    local _, lost = cons:read(100)
    assert(tostring(lost):find("the conversation at echo", 1, true) ~= nil, tostring(lost))
    assert(cons:close())
    local body = assert(Fs.read(talk .. "/body"))
    assert(body:sub(-#"> wait\n\nso far\n") == "> wait\n\nso far\n", body)
  end)
end

--- Waits until the file at `path` says `want`.
local function comes(path: string, want: string)
  while Fs.read(path) ~= want do
    assert(Clock.sleep(Clock.ms(1)))
  end
end

local function test_a_question_and_a_stop(tmp: string)
  machine(tmp, function(turn: AgentService.Turn): (true) | (nil, Failure)
    local allowed, words = turn:question("c1", "run", { line = "ls" })
    if allowed == nil then return nil, Failure.new("cancelled") end
    return turn:reply(if allowed then "yes" else "no, " .. words end)
  end, function(m: Machine)
    local talk = begin(m.at, "echo")
    assert(Fs.write(talk .. "/cons", "one"))
    comes(talk .. "/status", "asks c1 run {\"line\":\"ls\"}\n")
    -- The question is there again after a start.
    m.again(function() end)
    comes(talk .. "/status", "asks c1 run {\"line\":\"ls\"}\n")
    assert(Fs.write(talk .. "/ctl", "deny c1 not now\n"))
    has(talk .. "/cons", "no, not now")
    -- A stop ends the answer, and drops what waits.
    assert(Fs.write(talk .. "/cons", "two"))
    assert(Fs.write(talk .. "/cons", "three"))
    comes(talk .. "/status", "asks c1 run {\"line\":\"ls\"}\n")
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    has(talk .. "/cons", "")
    comes(talk .. "/status", "stopped\n")
    assert(Fs.write(talk .. "/cons", "four"))
    comes(talk .. "/status", "asks c1 run {\"line\":\"ls\"}\n")
    assert(Fs.write(talk .. "/ctl", "allow c1\n"))
    has(talk .. "/cons", "yes")
    comes(talk .. "/status", "done\n")
    has(talk .. "/body", "> one\n\nno, not now\n\n> two\n\n> four\n\nyes\n")
  end)
end

--- As above, with the machine as a program that is killed.
local function test_a_machine_that_is_killed(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.agent_files_child_fake"))
  Poll.run(function()
    local goes_on: Channel.Queue<boolean> = Channel.new({ capacity = 1 })
    local talks = AgentService.new({ answers = function(turn: AgentService.Turn): (true) | (nil, Failure)
      assert(turn:reply("before"))
      assert(goes_on:receive() == true)
      return turn:reply(" after")
    end }, tmp .. "/kept")
    local service <close> = assert(Directory.listen(Net.unix(tmp .. "/s.sock"), talks.at))
    local first <close> = assert(Child.start({ program, tmp .. "/agents.db", tmp .. "/agent", tmp .. "/s.sock", "ask" }, { stdout = "stream", timeout_ns = Clock.seconds(30) }))
    local lines = Stream.lines(assert(first.stdout_stream))
    local id, _ = lines:next()
    assert(lines:next() == "before")
    assert(first:stop(sys.SIGKILL))
    assert(goes_on:send(true))
    local second = assert(Child.run({ program, tmp .. "/agents.db", tmp .. "/agent", tmp .. "/s.sock", "read" }, { stdout = "capture", timeout_ns = Clock.seconds(30) }))
    assert(second.stdout == tostring(id) .. "\n> tell me\n\nbefore after\n\n", second.stdout)
    service:close()
    talks.close()
  end)
end
