--- The client of a service with conversations. Each test runs with the files of a service in this program, and with the same ones in a folder.

local Client = require("cosmic.agent.client")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Files = require("cosmic.agent.srv")
local Poll = require("cosmic.poll")
local type Runner = require("cosmic.agent.runner")
local Sessions = require("cosmic.agent.sessions")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Answers the text in its own way: `fail`, `ask` for a yes, `wait` for a stop, or else with two pieces.
local function answers(turn: Runner.Turn): (true) | (nil, Failure)
  -- The second time.
  if turn.resumes and turn.memory == "" then
    assert(turn:remember("paused"))
    turn:pauses()
    return true
  end
  if turn.resumes then return turn:reply("to the end") end
  if turn.text == "pause" then
    assert(turn:reply("half, "))
    turn:pauses()
    return true
  end
  if turn.text == "fail" then return nil, Failure.new("no agent today") end
  if turn.text == "ask" then
    local verdict, why = turn:question("c1", "shell", { command = "ls" })
    if verdict == nil then return nil, why end
    return turn:reply(tostring(verdict.allowed) .. ": " .. verdict.words)
  end
  while turn.text == "wait" do
    local woken, why = Poll.notifier():wait()
    if woken == nil then return nil, why end
  end
  assert(turn:reply("by " .. (turn.settings["model"] or "") .. ", "))
  return turn:reply(turn.text)
end

--- Runs `body` with the files of a service in this program, then with those in a folder.
local function each_way(tmp: string, body: function(where: Client.Where, db: string))
  for _, mounts in ipairs({ false, true }) do
    Poll.run(function()
      local path = tmp .. "/" .. tostring(mounts) .. ".db"
      local agents <close> = assert(Files.open({ db = assert(Sessions.open(path)), cwd = "/home", runners = { echo = { answers = answers, unfinished = function(_: string): boolean
        return true
      end } } }))
      if mounts then
        local _served <close> = assert(Directory.serve(tmp .. "/agent", agents.at))
        body(tmp .. "/agent", path)
      else
        body(agents.at, path)
      end
    end)
  end
end

--- Has `talk` keep its lines, each as its kind and its words, in the list that this returns.
local function keeps(talk: Client.Talk): mut {string}
  local lines: mut {string} = {}
  talk.on = function(line: Client.Line)
    lines[#lines + 1] = tostring(line.turn) .. " " .. line.kind .. (if line.text ~= "" then " " .. line.text else "" end)
  end
  return lines
end

local function same(lines: {string}, want: string)
  local said = table.concat(lines, "; ")
  assert(said == want, said)
end

local function test_a_conversation(tmp: string)
  each_way(tmp, function(where: Client.Where)
    local talk = assert(Client.begin(where, { model = "echo/tiny" }))
    local _talk <close> = Defer.new(function() talk:close() end)
    local lines = keeps(talk)
    assert(talk:ask("hello\nyou"))
    same(lines, "1 ask hello\nyou; 1 reply by tiny, ; 1 reply hello\nyou; 1 end")
    assert(talk:ctl("model echo/large"))
    assert(talk:ask("again"))
    assert(lines[6] == "2 reply by large, " and #lines == 8, table.concat(lines, "; "))
    local done, why = talk:ask("fail")
    assert(done == nil and tostring(why):find("no agent today", 1, true) ~= nil, tostring(why))
    assert(lines[#lines] == "3 end")
    local none, empty = talk:ask("")
    assert(none == nil and tostring(empty):find("empty", 1, true) ~= nil, tostring(empty))
    assert(talk:ask("last", true))
    assert(lines[#lines - 1] == "4 reply last", table.concat(lines, "; "))
    -- Another client hears only what comes from then on.
    local other = assert(Client.open(where, talk.id))
    local _other <close> = Defer.new(function() other:close() end)
    local heard = keeps(other)
    assert(other:ask("more"))
    same(heard, "5 ask more; 5 reply by large, ; 5 reply more; 5 end")
  end)
end

local function test_what_the_service_refuses(tmp: string)
  each_way(tmp, function(where: Client.Where)
    local none, why = Client.begin(where, { color = "red" })
    assert(none == nil and tostring(why):find("no such command", 1, true) ~= nil, tostring(why))
    local gone, missing = Client.open(where, "nobody")
    assert(gone == nil and missing.errno == sys.ENOENT, tostring(missing))
    local talk = assert(Client.begin(where))
    local _talk <close> = Defer.new(function() talk:close() end)
    local done, unready = talk:ask("hello")
    assert(done == nil and tostring(unready):find("nobody answers yet", 1, true) ~= nil, tostring(unready))
  end)
end

local function test_a_question_and_a_stop_while_a_task_asks(tmp: string)
  each_way(tmp, function(where: Client.Where)
    local talk = assert(Client.begin(where, { model = "echo/tiny" }))
    local _talk <close> = Defer.new(function() talk:close() end)
    local said: mut {string} = {}
    talk.on = function(line: Client.Line)
      if line.kind == "question" then
        Poll.spawn(function() assert(talk:decide("c1", false, "not\ntoday")) end)
      elseif line.kind == "ask" and line.text == "wait" then
        Poll.spawn(function() assert(talk:ctl("stop")) end)
      elseif line.kind == "reply" then
        said[#said + 1] = line.text
      end
    end
    assert(talk:ask("ask"))
    same(said, "false: not today")
    local done, why = talk:ask("wait")
    assert(done == nil and tostring(why):find("stopped", 1, true) ~= nil, tostring(why))
  end)
end

local function test_an_answer_goes_on_after_a_pause(tmp: string)
  each_way(tmp, function(where: Client.Where)
    local talk = assert(Client.begin(where, { model = "echo/tiny" }))
    local _talk <close> = Defer.new(function() talk:close() end)
    local lines = keeps(talk)
    local done, why = talk:ask("pause")
    assert(done == nil and tostring(why):find("the answer is paused", 1, true) ~= nil, tostring(why))
    done, why = talk:resume()
    assert(done == nil and tostring(why):find("the answer is paused again", 1, true) ~= nil, tostring(why))
    assert(talk:resume())
    same(lines, "1 ask pause; 1 reply half, ; 1 pause; 1 resume; 1 pause; 1 resume; 1 reply to the end; 1 end")
  end)
end

local function test_a_file(tmp: string)
  each_way(tmp, function(where: Client.Where, db: string)
    local talk = assert(Client.begin(where, { model = "echo/tiny" }))
    local _talk <close> = Defer.new(function() talk:close() end)
    assert(talk:keep_file("a.bin", "\0bytes\n"))
    local kept <close> = assert(Sessions.open(db))
    local bytes, unread = Sessions.read_file(kept, talk.id, "a.bin")
    assert(bytes == "\0bytes\n", tostring(unread))
  end)
end
