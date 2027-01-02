--- The conversations of [`cosmic.agent.service`], with an agent that is a function here.

local AgentService = require("cosmic.agent.service")
local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Directory = require("cosmic.directory")
local Entries = require("cosmic.service.entries")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Answers by the first word of the text: "wait" until it is stopped, "linger" too, and then it takes a while to end, "fail" with a Failure, "raise" with an error, "tool" with
--- a call that it asks about, "count" with how often it was asked, and all else with the text.
local function answers(turn: AgentService.Turn): (true) | (nil, Failure)
  if turn.text == "wait" then
    assert(turn:reply("so far"))
    local slept, why = Clock.sleep(Clock.minutes(1))
    if slept == nil then return nil, why end
  elseif turn.text == "linger" then
    assert(turn:reply("so far"))
    local _, _ = Clock.sleep(Clock.minutes(1))
    Poll.shielded(function() assert(Clock.sleep(Clock.ms(100))) end)
    assert(turn:remember("||||"))
    return nil, Failure.new("cancelled")
  elseif turn.text == "fail" then
    return nil, Failure.new("no answer today")
  elseif turn.text == "raise" then
    error("a fault", 0)
  elseif turn.text == "tool" then
    assert(turn:call("c1", "run", { line = "ls" }))
    local verdict = turn:question("c1", "run", { line = "ls" })
    if verdict == nil then return nil, Failure.new("cancelled") end
    return turn:result("c1", if verdict.allowed then "a b" else verdict.words end, not verdict.allowed)
  elseif turn.text == "used" then
    return turn:usage({ model = "m", input = 2, cost_usd = 0.5 })
  elseif turn.text == "count" then
    assert(turn:remember(turn.memory .. "|"))
    return turn:reply(tostring(#turn.memory))
  end
  assert(turn:reply("You said: "))
  return turn:reply(turn.text .. (turn.settings["model"] or ""))
end

--- Runs `body` with the conversations served at `tmp`/n, and kept in `tmp`/kept.db.
local function served(tmp: string, body: function(string))
  Poll.run(function()
    local made = assert(AgentService.new({ answers = answers, tools = { "own" }, settings = { tools = "own" } }, tmp .. "/kept.db"))
    local files <close> = assert(Directory.serve(tmp .. "/n", made.at))
    body(tmp .. "/n")
    made.close()
    files:close()
  end)
end

local function begun(at: string): string
  local ctl = assert(Fs.read(at .. "/clone"))
  local id = ctl:match("^(%l[%l%d]*)\n")
  assert(id ~= nil and #id == 8 and id:find("%d") ~= nil, ctl)
  return at .. "/" .. id
end

--- Returns the log as the database has it, which the last tests read when no service runs.
local function log_of(tmp: string, talk: string): string
  local db <close> = assert(Sqlite.open(tmp .. "/kept.db"))
  local pieces = assert(db:map("SELECT bytes FROM pieces WHERE entry = ?1 ORDER BY at", { talk:match("[^/]+$")! },
    function(row: Sqlite.Row): string return row:bytes(1) end))
  return table.concat(pieces)
end

--- Returns the kinds in the log, with the text or the reason of each.
local function told(tmp: string, talk: string): string
  local out: mut {string} = {}
  local number = 0
  for text in log_of(tmp, talk):gmatch("([^\n]*)\n") do
    local line = assert(Json.decode_object(text))
    number = number + 1
    assert(line["line"] == number, text)
    assert(assert(Json.string_of(line["at"])):find("^%d+%-%d%d%-%d%dT%d%d:%d%d:%d%d%.%d%d%dZ$") ~= nil, text)
    local what = Json.string_of(line["text"]) or Json.string_of(line["why"]) or Json.string_of(line["id"])
    out[#out + 1] = assert(Json.string_of(line["kind"])) .. (if what ~= nil then ":" .. what else "" end)
  end
  return table.concat(out, " ")
end

--- Waits until the log of `talk` has `words`.
local function has(tmp: string, talk: string, words: string)
  while told(tmp, talk):find(words, 1, true) == nil do
    assert(Clock.sleep(Clock.ms(1)))
  end
end

--- The `state`, `turn` and `waiting` of a conversation.
local function status_of(talk: string): string
  local text = assert(Fs.read(talk .. "/status"))
  assert(text:find("^[^\n]+\n$") ~= nil, "it is one line")
  local status = assert(Json.decode_object(text))
  return ("%s %d %d"):format(tostring(status["state"]), assert(math.tointeger(status["turn"])), assert(math.tointeger(status["waiting"])))
end

local function test_a_text_has_an_answer_and_a_log(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(assert(Fs.read(talk .. "/ctl")):find("\nmodel\neffort\ntools own\ndir\n", 1, true) ~= nil)
    assert(Fs.append(talk .. "/ctl", "model !\n"))
    assert(Fs.append(talk .. "/cons", "hello"))
    assert(Fs.read(talk .. "/cons") == "You said: hello!")
    assert(told(tmp, talk) == "ask:hello reply:You said:  reply:hello! end", told(tmp, talk))
  end)
end

local function test_stop_ends_the_answer_and_the_texts_that_wait(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(Fs.append(talk .. "/cons", "one"))
    assert(Fs.append(talk .. "/cons", "wait"))
    has(tmp, talk, "so far")
    -- Each writer reads the answer to its own text.
    local function writer(text: string): function(): string
      local fd = assert(sys.open(talk .. "/cons", sys.O_RDWR))
      assert(sys.write(fd, text))
      local said = ""
      local task = Poll.spawn(function()
        local got, why = sys.read(fd, 100)
        said = got or why!
        local _, _ = sys.close(fd)
      end)
      return function(): string
        assert(task:join())
        return said
      end
    end
    local second, third = writer("second"), writer("third")
    assert(Clock.sleep(Clock.ms(20)))
    assert(Fs.append(talk .. "/ctl", "stop\n"))
    assert(second():find("stopped", 1, true) ~= nil, second())
    assert(third():find("stopped", 1, true) ~= nil, third())
    local log = told(tmp, talk)
    assert(log == "ask:one reply:You said:  reply:one end ask:wait reply:so far end:stopped ask:second end:stopped ask:third end:stopped", log)
    assert(Fs.append(talk .. "/cons", "two"))
    assert(Fs.read(talk .. "/cons") == "You said: two")
  end)
end

local function test_clear_forgets_what_the_ending_answer_remembers(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "0")
    assert(Fs.append(talk .. "/cons", "linger"))
    has(tmp, talk, "so far")
    assert(Fs.append(talk .. "/ctl", "clear\n"))
    -- The answer still ends, and this text comes meanwhile.
    assert(told(tmp, talk):find("end:stopped", 1, true) == nil, "clear does not wait")
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "0")
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "1")
  end)
end

local function test_a_clear_that_cannot_be_kept_forgets_nothing(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  served(tmp, function(at: string)
    local talk = begun(at)
    local db <close> = assert(Sqlite.open(tmp .. "/kept.db", { writable = true }))
    local function fails()
      assert(db:exec("CREATE TRIGGER full BEFORE UPDATE OF state ON entries BEGIN SELECT RAISE(ABORT, 'the disk is full'); END"))
      local cleared, why = Fs.append(talk .. "/ctl", "clear\n")
      assert(cleared == nil and tostring(why):find("the disk is full", 1, true) ~= nil, tostring(why))
      assert(db:exec("DROP TRIGGER full"))
    end
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "0")
    fails()
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "1")
    -- Nor does it stop the answer.
    assert(Fs.append(talk .. "/cons", "linger"))
    has(tmp, talk, "so far")
    fails()
    assert(Clock.sleep(Clock.ms(200)))
    assert(told(tmp, talk):find("end:stopped", 1, true) == nil, "it was stopped")
    assert(Fs.append(talk .. "/ctl", "stop\n"))
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "4")
  end)
end

local function test_a_killed_service_leaves_the_texts_that_waited(tmp: string)
  local id = ""
  served(tmp, function(at: string)
    local talk = begun(at)
    id = talk:match("[^/]+$")!
    assert(Fs.append(talk .. "/cons", "wait"))
    has(tmp, talk, "so far")
    assert(Fs.append(talk .. "/cons", "second"))
    assert(Fs.append(talk .. "/as/ann", "third"))
    -- What the disk has if the service is killed now.
    local db <close> = assert(Sqlite.open(tmp .. "/kept.db"))
    assert(db:run("VACUUM INTO ?1", { tmp .. "/killed.db" }))
  end)
  assert(Fs.mkdirs(tmp .. "/after"))
  assert(Fs.write(tmp .. "/after/kept.db", assert(Fs.read(tmp .. "/killed.db"))))
  -- The first use cannot write. The texts are not lost with it.
  served(tmp .. "/after", function(at: string)
    local db <close> = assert(Sqlite.open(tmp .. "/after/kept.db", { writable = true }))
    assert(db:exec("CREATE TRIGGER full BEFORE INSERT ON pieces WHEN new.at > 300 BEGIN SELECT RAISE(ABORT, 'the disk is full'); END"))
    local before = log_of(tmp .. "/after", id)
    for _ = 1, 2 do
      assert(Fs.read(at .. "/" .. id .. "/log") == nil)
      assert(log_of(tmp .. "/after", id) == before, "a part of it is there")
    end
    assert(db:exec("DROP TRIGGER full"))
    assert(assert(Fs.read(at .. "/" .. id .. "/log")):find('"text":"third"', 1, true) ~= nil)
  end)
  for _ = 1, 2 do
    served(tmp .. "/after", function(at: string)
      assert(Fs.read(at .. "/" .. id .. "/ctl"))
      local log = told(tmp .. "/after", id)
      assert(log == "ask:wait reply:so far end:the service ended ask:second end:the service ended ask:third end:the service ended", log)
      assert(assert(Fs.read(at .. "/" .. id .. "/log")):find('"turn":3,[^\n]*"text":"third","by":"ann"}') ~= nil)
    end)
  end
end

local function test_a_text_that_cannot_be_kept_is_refused(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    local db <close> = assert(Sqlite.open(tmp .. "/kept.db", { writable = true }))
    assert(db:exec("CREATE TRIGGER full BEFORE UPDATE OF state ON entries BEGIN SELECT RAISE(ABORT, 'the disk is full'); END"))
    local written, why = Fs.append(talk .. "/cons", "hello")
    assert(written == nil and tostring(why):find("the disk is full", 1, true) ~= nil, tostring(why))
    assert(log_of(tmp, talk) == "")
    assert(status_of(talk):find(" 0$") ~= nil, "it does not wait either")
    assert(Fs.append(talk .. "/ctl", "model b\n") == nil)
    assert(assert(Fs.read(talk .. "/ctl")):find("model b", 1, true) == nil, "a setting that was refused is not there")
    assert(db:exec("DROP TRIGGER full"))
    assert(Fs.append(talk .. "/cons", "hello"))
    assert(Fs.read(talk .. "/cons") == "You said: hello")
  end)
end

local function test_an_archived_conversation_comes_back_with_a_text(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    local id = talk:match("[^/]+$")!
    assert(Fs.append(talk .. "/ctl", "archive\n"))
    assert(table.concat(assert(Fs.list(at)), " ") == "README archive clone confirm event index")
    assert(table.concat(assert(Fs.list(at .. "/archive")), " ") == id)
    assert(assert(Fs.read(talk .. "/ctl")):find(id, 1, true) == 1)
    assert(Fs.append(talk .. "/cons", "hello"))
    assert(Fs.read(talk .. "/cons") == "You said: hello")
    assert(#assert(Fs.list(at .. "/archive")) == 0)
    assert(#assert(Fs.list(at)) == 7)
  end)
end

local function test_a_failed_answer_fails_the_read_and_says_why(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    for text, why in pairs({ fail = "no answer today", raise = "a fault" }) do
      assert(Fs.append(talk .. "/cons", text))
      local none, trouble = Fs.read(talk .. "/cons")
      assert(none == nil and tostring(trouble):find(why, 1, true) ~= nil, tostring(trouble))
      assert(told(tmp, talk):find("ask:" .. text .. " end:" .. why, 1, true) ~= nil)
    end
  end)
end

local function test_confirm_has_the_questions_of_all_and_decides(tmp: string)
  served(tmp, function(at: string)
    local one, two = begun(at), begun(at)
    local first, second = one:match("[^/]+$")!, two:match("[^/]+$")!
    local function line(id: string): string
      return '{"talk":"' .. id .. '","id":"c1","name":"run","input":{"line":"ls"}}\n'
    end
    local file <close> = assert(Fs.open_read(at .. "/confirm"))
    local got = ""
    local reader = Poll.spawn(function()
      while #got < 2 * #line(first) do
        local part = file:read(1000)
        if not (part is string) then error("confirm ended") end
        got = got .. part
      end
    end)
    assert(Clock.sleep(Clock.ms(10)))
    assert(got == "", "nothing waits")
    assert(Fs.append(one .. "/cons", "tool"))
    has(tmp, one, "question:c1")
    assert(Fs.append(two .. "/cons", "tool"))
    assert(reader:join())
    assert(got == line(first) .. line(second), got)
    assert(status_of(one) == "waits 1 0", status_of(one))
    -- One that opens later has what waits still.
    local function now(): string
      local late <close> = assert(Fs.open_read(at .. "/confirm"))
      local part = late:read(1000)
      return if part is string then part else "" end
    end
    assert(now() == got)
    local here, unheard = Fs.append(one .. "/ctl", "allow c1\n")
    assert(here == nil and tostring(unheard):find("no such command", 1, true) ~= nil, "ctl does not decide")
    for _, words in ipairs({ "allow c1", "allow " .. first .. " c2", "allow none1 c1", "allow " .. first }) do
      local other, unknown = Fs.append(at .. "/confirm", words .. "\n")
      assert(other == nil and tostring(unknown):find("no call waits", 1, true) ~= nil, words)
    end
    assert(Fs.append(at .. "/confirm", "allow " .. first .. " c1\n"))
    assert(Fs.read(one .. "/cons") == "")
    assert(told(tmp, one) == "ask:tool call:c1 question:c1 decision:c1 result:a b end", told(tmp, one))
    assert(now() == line(second))
    assert(Fs.append(at .. "/confirm", "deny " .. second .. " c1 not now\n"))
    assert(Fs.read(two .. "/cons") == "")
    assert(told(tmp, two) == "ask:tool call:c1 question:c1 decision:c1 result:not now end", told(tmp, two))
    local again, why = Fs.append(at .. "/confirm", "allow " .. first .. " c1\n")
    assert(again == nil and tostring(why):find("no call waits", 1, true) ~= nil)
    -- A stop takes its question back.
    assert(Fs.append(one .. "/cons", "tool"))
    while status_of(one):find("waits", 1, true) == nil do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(Fs.append(one .. "/ctl", "stop\n"))
    local none = Fs.read(one .. "/cons")
    assert(none == nil)
    assert(Fs.append(at .. "/confirm", "allow " .. first .. " c1\n") == nil)
  end)
end

local function test_a_question_whose_reply_was_lost_comes_again(tmp: string)
  Poll.run(function()
    local made = assert(AgentService.new({ answers = answers }, tmp .. "/kept.db"))
    local ctl = assert(assert(made.at("clone", "")).open!({ reads = true, writes = false, appends = false, empties = false }))
    local id = (assert(assert(ctl.read)(0, 100))):match("^(%w+)")!
    local confirm = assert(assert(made.at("confirm", "")).open!({ reads = true, writes = true, appends = false, empties = false }))
    local read = assert(confirm.read)
    local cons = assert(assert(made.at(id .. "/cons", "")).open!({ reads = false, writes = true, appends = false, empties = false }))
    assert(assert(cons.write)("tool"))
    assert(assert(cons.close)(true))
    local line = assert(read(0, 1000))
    assert(line:find(id, 1, true) ~= nil and line:sub(-1) == "\n", line)
    assert(read(0, 10) == line:sub(1, 10), "it did not get that")
    assert(read(10, 1000) == line:sub(11))
    -- Nothing is new, so the next read waits.
    local late = ""
    local reader = Poll.spawn(function()
      local got = read(#line, 1000)
      late = got or "cancelled"
    end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(late == "")
    reader:cancel()
    local _, _ = reader:join()
    -- After a write it has what waits still.
    assert(assert(confirm.write)("allow " .. id .. " none\n") == nil)
    assert(read(500, 1000) == line)
    made.close()
  end)
end

local function test_status_says_what_goes_on(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(status_of(talk) == "idle 0 0")
    assert(Fs.append(talk .. "/cons", "wait"))
    has(tmp, talk, "so far")
    assert(Fs.append(talk .. "/cons", "second"))
    assert(status_of(talk) == "works 1 1")
    assert(Fs.append(talk .. "/ctl", "stop\n"))
    assert(Fs.read(talk .. "/cons") == nil)
    assert(Clock.sleep(Clock.ms(5)))
    assert(status_of(talk) == "idle 2 0")
  end)
end

local function test_delete_ends_the_answer_and_removes_all(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(Fs.append(talk .. "/cons", "linger"))
    has(tmp, talk, "so far")
    local file <close> = assert(Fs.open_read(talk .. "/cons"))
    assert(Fs.remove_tree(talk))
    assert(Fs.stat(talk) == nil and #assert(Fs.list(at)) == 6)
    assert(log_of(tmp, talk) == "")
    local part, why = file:read(100)
    while part is string do
      part, why = file:read(100)
    end
    assert(part == nil and tostring(why):find("was deleted", 1, true) ~= nil, tostring(why))
  end)
end

local function test_each_name_has_its_own_answer(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(Fs.append(talk .. "/as/ann", "one"))
    assert(Fs.append(talk .. "/as/bob", "two"))
    assert(Fs.append(talk .. "/cons", "three"))
    assert(Fs.read(talk .. "/as/ann") == "You said: one")
    assert(Fs.read(talk .. "/as/bob") == "You said: two")
    assert(Fs.read(talk .. "/cons") == "You said: three")
    assert(table.concat(assert(Fs.list(talk .. "/as")), " ") == "ann bob")
    local turns: mut {string} = {}
    for text in assert(Fs.read(talk .. "/log")):gmatch("[^\n]+") do
      local line = assert(Json.decode_object(text))
      turns[#turns + 1] = tostring(line["turn"]) .. (Json.string_of(line["by"]) or "")
    end
    assert(table.concat(turns, " ") == "1ann 1 1 1 2bob 2 2 2 3 3 3 3", table.concat(turns, " "))
  end)
end

local function test_the_log_ends_and_only_ctl_begins(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(Fs.append(talk .. "/cons", "hello"))
    assert(Fs.read(talk .. "/cons") == "You said: hello")
    local log = assert(Fs.read(talk .. "/log"))
    assert(log == log_of(tmp, talk) and assert(Fs.stat(talk .. "/log")).size == #log)
    assert(table.concat(assert(Fs.list(talk)), " ") == "as cons ctl event files log mcp status")
    local readme = assert(Fs.read(at .. "/README"))
    for _, name in ipairs({ "index", "clone", "archive/", "confirm" }) do
      assert(readme:find("\n    " .. name .. " ", 1, true) ~= nil, name)
    end
    for _, name in ipairs(assert(Fs.list(talk))) do
      assert(readme:find("\n    ID/" .. name, 1, true) ~= nil, name)
    end
    local none = Fs.append(at .. "/clone/log", "x")
    assert(none == nil and #assert(Fs.list(at)) == 7)
  end)
end

local function test_usage_has_only_what_the_agent_knows(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(Fs.append(talk .. "/cons", "used"))
    assert(Fs.read(talk .. "/cons") == "")
    local log = log_of(tmp, talk)
    assert(log:find('"kind":"usage","model":"m","input":2,"cost_usd":0.5}\n', 1, true) ~= nil, log)
  end)
end

local function test_ctl_refuses_what_it_does_not_know(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    for line, words in pairs({ ["sing"] = "no such command. Use archive, clear, ", ["tools machine"] = "no tools 'machine'", ["dir here"] = "not an absolute path" }) do
      local taken, why = Fs.append(talk .. "/ctl", line .. "\n")
      assert(taken == nil and tostring(why):find(words, 1, true) ~= nil, tostring(why))
    end
    for _, name in ipairs({ "stop", "clear", "archive" }) do
      local done, why = Fs.append(talk .. "/ctl", name .. " the old notes\n")
      assert(done == nil and tostring(why):find(name .. " takes nothing after it", 1, true) ~= nil, tostring(why))
    end
    assert(#assert(Fs.list(at .. "/archive")) == 0 and assert(Fs.stat(talk)).kind == "dir")
    assert(Fs.append(talk .. "/ctl", "tools own own\n"))
    assert(assert(Fs.read(talk .. "/ctl")):find("\ntools own\n", 1, true) ~= nil)
    assert(Fs.append(talk .. "/ctl", "tools none\ndir /\n"))
    assert(assert(Fs.read(talk .. "/ctl")):find("tools none\ndir /\n", 1, true) ~= nil)
  end)
end

local function test_a_conversation_goes_on_in_another_service(tmp: string)
  local id = ""
  served(tmp, function(at: string)
    local talk = begun(at)
    id = talk:match("[^/]+$")!
    assert(Fs.append(talk .. "/ctl", "model m\n"))
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "0")
    assert(Fs.append(talk .. "/cons", "wait"))
    has(tmp, talk, "so far")
  end)
  assert(told(tmp, id):find("end:the service ended$") ~= nil, told(tmp, id))
  -- As a service that is killed leaves it.
  do
    local db <close> = assert(Sqlite.open(tmp .. "/kept.db", { writable = true }))
    assert(db:exec("DELETE FROM pieces WHERE at = (SELECT max(at) FROM pieces)"))
  end
  local before = log_of(tmp, id)
  served(tmp, function(at: string)
    local talk = at .. "/" .. id
    assert(assert(Fs.read(talk .. "/ctl")):find("model m\n", 1, true) ~= nil)
    assert(told(tmp, id):find("end:the service ended$") ~= nil, told(tmp, id))
    assert(log_of(tmp, id):sub(1, #before) == before)
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "1")
    assert(Fs.append(talk .. "/ctl", "clear\n"))
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "0")
  end)
end

local function test_its_entries_are_as_in_each_service(tmp: string)
  served(tmp, function(at: string)
    Entries.check(at, { text = "model m\n", closes = "archive" })
  end)
end

--- Returns the lines of `index`, without the times.
local function index_of(at: string): string
  return (assert(Fs.read(at .. "/index")):gsub('"began":"%d[^"]+Z"', '"began":T'))
end

local function test_index_has_a_line_for_each_conversation(tmp: string)
  local one, two = "", ""
  local long = ("\u{e9}"):rep(300)
  served(tmp, function(at: string)
    assert(index_of(at) == "")
    one, two = begun(at):match("[^/]+$")!, begun(at):match("[^/]+$")!
    assert(index_of(at) == ('{"dir":"","id":"%s","model":"","state":"idle"}\n{"dir":"","id":"%s","model":"","state":"idle"}\n'):format(one, two), index_of(at))
    assert(Fs.append(at .. "/" .. one .. "/ctl", "model m\ndir /tmp\n"))
    assert(Fs.append(at .. "/" .. one .. "/cons", long))
    assert(Fs.read(at .. "/" .. one .. "/cons"))
    assert(Fs.append(at .. "/" .. two .. "/cons", "fail"))
    assert(Fs.read(at .. "/" .. two .. "/cons") == nil)
  end)
  local first = ('{"began":T,"dir":"/tmp","id":"%s","model":"m","state":"idle","text":"%s"}\n'):format(one, ("\u{e9}"):rep(200))
  local function second(more: string): string
    return ('{"began":T,"dir":"","id":"%s","model":"","state":%s,"text":"fail"%s}\n'):format(two, if more == "" then '"works"' else '"idle"' end, more)
  end
  -- Another service reads it from the database.
  served(tmp, function(at: string)
    assert(index_of(at) == first .. second(',"why":"no answer today"'), index_of(at))
    assert(Fs.append(at .. "/" .. two .. "/cons", "wait"))
    has(tmp, two, "so far")
    assert(index_of(at) == first .. second(""), index_of(at))
    assert(Fs.append(at .. "/" .. two .. "/ctl", "stop\n"))
    assert(Fs.read(at .. "/" .. two .. "/cons") == nil)
    assert(index_of(at) == first .. second(',"why":"stopped"'), index_of(at))
    assert(Fs.append(at .. "/" .. two .. "/cons", "hello"))
    assert(Fs.read(at .. "/" .. two .. "/cons"))
    assert(index_of(at):find("why", 1, true) == nil, "the last answer did not fail")
    assert(Fs.append(at .. "/" .. one .. "/ctl", "archive\n"))
    assert(index_of(at):find(one, 1, true) == nil and index_of(at):find(two, 1, true) ~= nil)
  end)
end

local function test_index_has_a_line_for_one_that_cannot_be_read(tmp: string)
  local good, bad = "", ""
  served(tmp, function(at: string)
    good, bad = begun(at):match("[^/]+$")!, begun(at):match("[^/]+$")!
    -- The first line of the log is longer than one read of it.
    assert(Fs.append(at .. "/" .. good .. "/cons", ("x"):rep(100000)))
    assert(Fs.read(at .. "/" .. good .. "/cons"))
    assert(Fs.append(at .. "/" .. bad .. "/ctl", "model m\n"))
  end)
  do
    local db <close> = assert(Sqlite.open(tmp .. "/kept.db", { writable = true }))
    assert(db:run("UPDATE entries SET state = '{' WHERE id = ?1", { bad }))
  end
  served(tmp, function(at: string)
    local index = index_of(at)
    assert(index:find('"id":"' .. good .. '","model":"","state":"idle","text":"' .. ("x"):rep(200) .. '"}\n', 1, true) ~= nil, index)
    assert(index:find('"id":"' .. bad .. '","model":"","state":"idle","why":"', 1, true) ~= nil, index)
  end)
end

local function test_clone_lists_a_conversation_at_once(tmp: string)
  local blank, set, filed, away = "", "", "", ""
  served(tmp, function(at: string)
    local event <close> = assert(Fs.open_read(at .. "/event"))
    blank = begun(at):match("[^/]+$")!
    assert(event:read(200) == '{"id":"' .. blank .. '","op":"new"}\n')
    assert(table.concat(assert(Fs.list(at)), " "):find(blank, 1, true) ~= nil)
    set, filed = begun(at):match("[^/]+$")!, begun(at):match("[^/]+$")!
    away = begun(at):match("[^/]+$")!
    assert(Fs.append(at .. "/" .. away .. "/ctl", "archive\n"))
    assert(Fs.append(at .. "/" .. set .. "/ctl", "effort low\n"))
    assert(Fs.write(at .. "/" .. filed .. "/files/a.txt", "a"))
  end)
  served(tmp, function(at: string)
    assert(Fs.stat(at .. "/" .. blank) == nil, "nothing is left of one that nobody used")
    assert(Fs.stat(at .. "/archive/" .. away) ~= nil and Fs.stat(at .. "/" .. set) ~= nil and Fs.stat(at .. "/" .. filed) ~= nil)
  end)
end
