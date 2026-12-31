--- The conversations of [`cosmic.agent.service`], with an agent that is a function here.

local AgentService = require("cosmic.agent.service")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")

--- Answers by the first word of the text: "wait" until it is stopped, "fail" with a Failure, "raise" with an error, "tool" with
--- a call that it asks about, "count" with how often it was asked, and all else with the text.
local function answers(turn: AgentService.Turn): (true) | (nil, Failure)
  if turn.text == "wait" then
    assert(turn:reply("so far"))
    local slept, why = Clock.sleep(Clock.minutes(1))
    if slept == nil then return nil, why end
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

--- Runs `body` with the conversations served at `tmp`/n, and kept in `tmp`/kept.
local function served(tmp: string, body: function(string))
  Poll.run(function()
    local made = AgentService.new({ answers = answers, tools = { "own" }, settings = { tools = "own" } }, tmp .. "/kept")
    local files <close> = assert(Directory.serve(tmp .. "/n", made.at))
    body(tmp .. "/n")
    made.close()
    files:close()
  end)
end

local function begun(at: string): string
  local ctl = assert(Fs.read(at .. "/new/ctl"))
  local id = ctl:match("^id (%l[%l%d]*)\n")
  assert(id ~= nil and #id == 8 and id:find("%d") ~= nil, ctl)
  return at .. "/" .. id
end

--- Returns the kinds in the log, with the text or the reason of each.
local function told(tmp: string, talk: string): string
  local out: mut {string} = {}
  local number = 0
  -- A conversation that nobody has written to has no log yet.
  local whole = Fs.read(tmp .. "/kept/" .. talk:match("[^/]+$")! .. "/log") or ""
  for text in whole:gmatch("([^\n]*)\n") do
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

local function test_a_text_has_an_answer_and_a_log(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(assert(Fs.read(talk .. "/ctl")):find("\nmodel\neffort\ntools own\ndir\n", 1, true) ~= nil)
    assert(Fs.append(talk .. "/ctl", "model !\n"))
    assert(Fs.append(talk .. "/cons", "hello"))
    assert(Fs.read(talk .. "/cons") == "You said: hello!")
    assert(told(tmp, talk) == "ask:hello reply:You said:  reply:hello! end", told(tmp, talk))
    assert(#assert(Fs.list(at)) == 2)
  end)
end

local function test_texts_wait_for_their_turn_and_stop_drops_them(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(Fs.append(talk .. "/cons", "one"))
    assert(Fs.append(talk .. "/cons", "wait"))
    assert(Fs.append(talk .. "/cons", "never"))
    has(tmp, talk, "so far")
    assert(Fs.append(talk .. "/ctl", "stop\n"))
    assert(Fs.read(talk .. "/cons") == "")
    has(tmp, talk, "end:stopped")
    assert(told(tmp, talk) == "ask:one reply:You said:  reply:one end ask:wait reply:so far end:stopped", told(tmp, talk))
    assert(Fs.append(talk .. "/cons", "two"))
    assert(Fs.read(talk .. "/cons") == "You said: two")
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

local function test_a_question_waits_for_ctl(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    for words, result in pairs({ ["allow c1"] = "a b", ["deny c1 not now"] = "not now" }) do
      assert(Fs.append(talk .. "/cons", "tool"))
      has(tmp, talk, "question:c1")
      assert(Fs.append(talk .. "/ctl", words .. "\n"))
      assert(Fs.read(talk .. "/cons") == "")
      assert(told(tmp, talk) == "ask:tool call:c1 question:c1 result:" .. result .. " end", told(tmp, talk))
      local again, why = Fs.append(talk .. "/ctl", words .. "\n")
      assert(again == nil and tostring(why):find("no call waits", 1, true) ~= nil)
      talk = begun(at)
    end
  end)
end

local function test_usage_has_only_what_the_agent_knows(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    assert(Fs.append(talk .. "/cons", "used"))
    assert(Fs.read(talk .. "/cons") == "")
    local log = assert(Fs.read(tmp .. "/kept/" .. talk:match("[^/]+$")! .. "/log"))
    assert(log:find('"kind":"usage","model":"m","input":2,"cost_usd":0.5}\n', 1, true) ~= nil, log)
  end)
end

local function test_ctl_refuses_what_it_does_not_know(tmp: string)
  served(tmp, function(at: string)
    local talk = begun(at)
    for line, words in pairs({ ["sing"] = "no such command: sing", ["tools machine"] = "no tools 'machine'", ["dir here"] = "not an absolute path" }) do
      local taken, why = Fs.append(talk .. "/ctl", line .. "\n")
      assert(taken == nil and tostring(why):find(words, 1, true) ~= nil, tostring(why))
    end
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
  local log = tmp .. "/kept/" .. id .. "/log"
  local before = assert(Fs.read(log)):gsub("[^\n]*\n$", "")
  assert(Fs.write(log, before))
  served(tmp, function(at: string)
    local talk = at .. "/" .. id
    assert(assert(Fs.read(talk .. "/ctl")):find("model m\n", 1, true) ~= nil)
    assert(told(tmp, id):find("end:the service ended$") ~= nil, told(tmp, id))
    assert(assert(Fs.read(log)):sub(1, #before) == before)
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "1")
    assert(Fs.append(talk .. "/ctl", "clear\n"))
    assert(Fs.append(talk .. "/cons", "count"))
    assert(Fs.read(talk .. "/cons") == "0")
  end)
end
