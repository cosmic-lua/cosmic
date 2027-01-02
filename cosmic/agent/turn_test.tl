--- The agent's turn as it runs a tool: each output kept before it is shown, the note that names a cut output's
--- whole, and the user's stop and steer. The tool is the tests' own ([`agent_fixture.SAY`]).

local Agent = require("cosmic.agent")
local agent_fixture = require("internal.build.agent_fixture")
local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local type Failure = require("cosmic.failure")
local type Http = require("cosmic.http")
local Inbox = require("cosmic.agent.inbox")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local type Provider = require("cosmic.agent.provider")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

Test.policy{ env = { "TMPDIR" } }

local said = agent_fixture.said
local text_reply = agent_fixture.text_reply
local say_call = agent_fixture.say_call
local function kept(replies: {Json.Value}, messages?: {Json.Value}, model?: string): Agent.Session, Api,
                    Sqlite.Handle
  local k = agent_fixture.kept(replies, messages, model)
  return k.session, k.api, k.db
end
local type Api = agent_fixture.Api

--- A stream of the Messages API that fails before any piece of its reply is asked for once more, and its row kept; one
--- that fails past a piece is not.
local function test_a_stream_that_fails_at_its_start_is_asked_for_once_more()
  local start = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}\n\n"
  local overloaded = "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"," ..
    "\"message\":\"Overloaded\"}}\n\n"
  --- A session whose API answers with the stream `first`, then with a whole reply; and how many requests it was sent.
  local function broken_off(first: string): Agent.Session, Sqlite.Handle, function(): integer
    local s, _, db = kept({ text_reply("ok") })
    local times, send = 0, assert(s.send)
    s.send = function(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
      times = times + 1
      if times > 1 then return send(url, opts) end
      return { status = 200, headers = {}, body = Stream.from_string(first) }
    end
    return s, db, function(): integer return times end
  end
  local s, db, times = broken_off(start .. overloaded)
  assert(s:prompt("go"))
  assert(times() == 2 and #s.messages == 2)
  local rows = assert(db:rows("SELECT error, context FROM requests ORDER BY id"))
  assert(#rows == 2 and rows[1]!:text(1):find("Overloaded", 1, true) ~= nil and rows[1]!:null(2) and rows[2]!:null(1))
  local word = "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":" ..
    "{\"type\":\"text\",\"text\":\"\"}}\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_delta\"," ..
    "\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"wo\"}}\n\n"
  local late, _, late_times = broken_off(start .. word .. overloaded)
  assert(not late:prompt("go") and late_times() == 1)
end

local function test_each_output_is_kept_before_it_is_shown()
  local s, _, db = kept({ { content = { say_call("t1", "one") }, stop_reason = "tool_use" }, text_reply("ok") })
  local found, kept_messages = 0, 0
  s.on = function(e: Agent.Event)
    if e.kind == "result" then
      local answer = Sessions.answer(db, assert(s.id), "t1")
      assert(answer ~= nil and answer ~= false)
      assert(answer.text == "one", answer.text)
      found = found + 1
    elseif e.kind == "message" then
      local loaded = assert(Sessions.load(db, assert(s.id)))
      assert(#loaded.messages == #s.messages)
      kept_messages = kept_messages + 1
    end
  end
  assert(s:prompt("go"))
  assert(found == 1 and kept_messages == 4, tostring(kept_messages))
  -- A whole output too long to show is kept, with what the model read.
  local _: Api
  s, _, db = kept({ { content = { say_call("t2", string.rep("line\n", 3000)) }, stop_reason = "tool_use" }, text_reply("ok") })
  assert(s:prompt("go"))
  local answer = Sessions.answer(db, assert(s.id), "t2")
  assert(answer ~= nil and answer ~= false)
  assert(#answer.text < 11000, answer.text:sub(-100))
  local whole = assert(db:rows("SELECT length(text), call FROM outputs WHERE call = 't2'"))
  assert(assert(whole[1]):integer(1) > 13000)
  -- The note names the Host.output call that reads it in a snippet of run.
  local id = assert(assert(db:rows("SELECT id FROM outputs WHERE call = 't2'"))[1]):text(1)
  -- It comes first, where a model that reads only the top sees it.
  assert(answer.text:find("[The whole output is kept as output " .. id .. ": in run, Host.output(\"" ..
      id .. "\") returns its whole text; find or count in it there and print only what you need, since printed whole it " ..
      "is cut again.]\n", 1, true) == 1, answer.text:sub(1, 200))
  -- With no run tool, nothing reads it, so there is no note.
  s, _, db = kept({ { content = { say_call("t3", string.rep("line\n", 3000)) }, stop_reason = "tool_use" }, text_reply("ok") })
  s.tools = { agent_fixture.SAY }
  assert(s:prompt("go"))
  local bare = Sessions.answer(db, assert(s.id), "t3")
  assert(bare ~= nil and bare ~= false)
  assert(bare.text:find("kept as output", 1, true) == nil, bare.text:sub(-100))
end

--- A turn that is paused is left unfinished with its results kept, and goes on where it was, as often as it is paused.
local function test_a_paused_turn_is_left_to_be_resumed()
  local one: Json.Value = { content = { say_call("t1", "one") }, stop_reason = "tool_use" }
  local s, a, db = kept({ one, one, one, one, one, one, one, text_reply("done") })
  s.pausing = function(): boolean return true end
  local ok, why = s:prompt("go")
  for n = 1, 7 do
    assert(not ok and s.paused and not s.stopped and s:unfinished() and #a.sent == n, tostring(why))
    if n == 7 then s.pausing = nil end
    ok, why = s:resume()
  end
  assert(ok == true and not s.paused and #a.sent == 8, tostring(why))
  assert(#assert(Sessions.load(db, assert(s.id))).messages == 16)
end

--- The user's stop, and a spent budget, end the turn though it was to be paused.
local function test_a_stop_and_a_budget_go_before_a_pause()
  local one: Json.Value = { content = { say_call("t1", "one") }, stop_reason = "tool_use" }
  local s, a = kept({ one, text_reply("never") })
  local opened = false
  s.pausing = function(): boolean
    opened = true
    return true
  end
  s.stopping = function(): boolean return #a.sent == 1 end
  local ok, _ = s:prompt("go")
  assert(not ok and s.stopped and not s.paused and not opened and not s:unfinished() and #a.sent == 1)
  s, a = kept({ one, text_reply("never") })
  s.pausing = function(): boolean return true end
  s.budget = { turns = 1 }
  ok, _ = s:prompt("go")
  assert(not ok and s.spent and not s.paused and not s:unfinished() and #a.sent == 1)
end

--- What arrives while a tool runs that is then stopped is not lost in the stopped turn: it begins the next one.
local function test_a_stopped_tool_leaves_what_waits_to_the_next_turn()
  local s, a = kept({ { content = { say_call("t1", "", true) }, stop_reason = "tool_use" }, text_reply("done") })
  local inbox: Inbox.Queue<string> = Inbox.new()
  local stops = false
  s.steering = function(): {string} return inbox:steering() end
  s.stopping = function(): boolean return stops end
  s.on = function(e: Agent.Event)
    if e.kind ~= "tool" then return end
    inbox:add("not that", "steer")
    stops = true
  end
  local ok, _ = s:prompt("go")
  assert(not ok and s.stopped and #a.sent == 1 and inbox:count() == 1)
  stops = false
  assert(s:prompt(inbox:next()!))
  assert(#a.sent == 2 and said(a, 2):find("not that", 1, true) ~= nil and inbox:count() == 0)
end

local function test_the_user_stops_and_steers_a_turn()
  local two: Json.Value = { content = { say_call("t1", "one"), say_call("t2", "two") },
    stop_reason = "tool_use" }
  local s, a, db = kept({ two, text_reply("never") })
  local seen = agent_fixture.events()
  local ran = 0
  local typed: mut {string} = {}
  s.on = function(e: Agent.Event)
    seen.on(e)
    if e.kind == "result" then ran = ran + 1 end
  end
  s.stopping = function(): boolean return ran > 0 end
  local ok, why = s:prompt("go")
  assert(not ok and tostring(why) == "stopped by the user" and ran == 1 and #a.sent == 1, why)
  local third = s.messages[3]
  assert(third ~= nil)
  local answers = assert(Json.encode(third))
  assert(answers:find("Stopped: the user", 1, true) ~= nil, answers)
  assert(s.stopped and not s:unfinished() and assert(Sessions.load(db, assert(s.id))).ended)
  -- Steering goes to the model after the call running, and skips the rest.
  s, a = kept({ two, text_reply("steered"), text_reply("and more") })
  ran = 0
  local function steered(t: Agent.Session)
    t.on = function(e: Agent.Event)
      seen.on(e)
      if e.kind == "result" then
        ran = ran + 1
        typed[#typed + 1] = "do this instead"
      end
    end
    t.steering = function(): {string}
      local out: mut {string} = {}
      for _, x in ipairs(typed) do
        out[#out + 1] = x
      end
      typed = {}
      return out
    end
  end
  steered(s)
  assert(s:prompt("go"))
  local second = said(a, 2)
  assert(ran == 1 and second:find("Skipped: the user sent", 1, true) ~= nil, second)
  assert(second:find('{"text":"do this instead","type":"text"}', 1, true) ~= nil, second)
  assert(#a.sent == 2 and seen.texts[#seen.texts] == "steered")
  -- What comes while the model writes its last words is the next of the turn.
  s, a = kept({ text_reply("first"), text_reply("second") })
  typed = { "one more thing" }
  steered(s)
  assert(s:prompt("go"))
  assert(#a.sent == 2 and said(a, 2):find('"one more thing"', 1, true) ~= nil, said(a, 2))
end

--- A reply that begins, and then sends nothing for as long as a test may run.
local class Stalled is Stream.Reader
  --- What comes first; nil for nothing.
  mut first?: string
  mut closed: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local first = self.first
    self.first = nil
    if first ~= nil then return first end
    local slept, why = Clock.sleep(Clock.minutes(10))
    if not slept then return nil, why end
    return false
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end
end

function Stalled.new(first?: string): Stalled
  return { first = first, closed = false, skip = nil }
end

--- A stop ends a reply while the API sends nothing more, and what came of it stays in the conversation, before the
--- request's own event; the next prompt goes on from there.
local function test_a_stop_ends_a_reply_as_it_streams_and_keeps_its_words()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local wire = 'data: {"type":"message_start","message":{"role":"assistant"}}\n\n' ..
    'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n' ..
    'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"half a "}}\n\n' ..
    'data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}\n\n' ..
    'data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"word"}}\n\n'
  for _, silent in ipairs({ false, true }) do
    local s, a, db = kept({ text_reply("more") })
    local send = assert(s.send)
    local stalled = Stalled.new()
    local times = 0
    s.send = function(url: string, opts: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
      times = times + 1
      if times > 1 then return send(url, opts) end
      stalled = Stalled.new(if silent then nil else wire end)
      return { status = 200, headers = {}, body = stalled }
    end
    local order: mut {string} = {}
    s.on = function(e: Agent.Event) order[#order + 1] = e.kind end
    local asked = 0
    -- It says so once: that is enough.
    s.stopping = function(): boolean
      asked = asked + 1
      return asked == 3
    end
    local ok, why = s:prompt("go")
    assert(not ok and tostring(why) == "stopped by the user" and s.stopped and stalled.closed and not s:unfinished(), tostring(why))
    assert(table.concat(order, ",") == (if silent then "message,request" else "message,delta,delta,message,text,request" end),
      table.concat(order, ","))
    local rows = assert(db:rows("SELECT error FROM requests"))
    assert(#rows == 1 and rows[1]!:text(1) == "stopped by the user")
    s.stopping = nil
    assert(s:prompt("and now?"))
    local sent = said(a, 1)
    assert((sent:find([["half a \n\nword"]], 1, true) ~= nil) == (not silent), sent)
  end
end

--- What a request or `stopping` raises comes to the caller, and in a run of its own tasks too, which goes on after.
local function test_an_error_while_a_request_waits_is_the_callers()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local function raises(set: function(s: Agent.Session), check?: function())
    for _, inside in ipairs({ false, true }) do
      local s = kept({ text_reply("more") })
      s.stopping = function(): boolean return false end
      set(s)
      local after = false
      local function try()
        local fine, why = pcall(function() local _, _ = s:prompt("go") end)
        assert(not fine and tostring(why):find("it broke", 1, true) ~= nil, tostring(why))
        after = true
      end
      if inside then Poll.run(try) else try() end
      assert(after)
      if check ~= nil then check() end
    end
  end
  raises(function(s: Agent.Session)
    s.send = function(_: string, _: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
      error("it broke")
    end
  end)
  local stalled = Stalled.new()
  raises(function(s: Agent.Session)
    stalled = Stalled.new()
    s.send = function(_: string, _: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
      return { status = 200, headers = {}, body = stalled }
    end
    local asked = 0
    s.stopping = function(): boolean
      asked = asked + 1
      if asked > 2 then error("it broke") end
      return false
    end
  end, function() assert(stalled.closed) end)
end

--- The model's words reach `on` as they stream in, before the text event that holds them whole.
local function test_the_words_stream_to_on_before_the_whole_text()
  local s = kept({ text_reply("hello there") })
  local order: mut {string} = {}
  local pieces: mut {string} = {}
  s.on = function(e: Agent.Event)
    if e.kind == "delta" then
      order[#order + 1] = "delta"
      pieces[#pieces + 1] = e.text
    elseif e.kind == "text" then
      order[#order + 1] = "text"
    end
  end
  assert(s:prompt("go"))
  assert(table.concat(order, ",") == "delta,delta,text", table.concat(order, ","))
  assert(table.concat(pieces) == "hello there", table.concat(pieces, "|"))
end

local function test_a_call_cut_off_by_max_tokens_is_told_to_the_model()
  local cut: Json.Value = { type = "tool_use", id = "t1", name = "say", raw_input = '{"text":"a long thi' }
  local s, a = kept({ { content = { cut }, stop_reason = "max_tokens" }, text_reply("smaller then") })
  local ok, why = s:prompt("go")
  assert(ok, why)
  -- The call was not run, and the model read why, and what to do, in its result.
  local next_request = said(a, 2)
  assert(next_request:find('"tool_use_id":"t1"', 1, true) ~= nil and next_request:find("Not run", 1, true) ~= nil and
      next_request:find("max_tokens", 1, true) ~= nil and next_request:find('"is_error":true', 1, true) ~= nil,
    next_request)
  -- The conversation keeps the call with an empty input, which any provider takes back.
  assert(next_request:find('"input":{}', 1, true) ~= nil, next_request)
  -- A reply cut off with no broken call still ends the turn.
  local plain = kept({ text_reply("cut", "max_tokens") })
  local done, done_why = plain:prompt("go")
  assert(not done and tostring(done_why):find("max_tokens", 1, true) ~= nil, done_why)
end

local function test_a_providers_reasoning_is_kept_on_the_message()
  local thought = Json.array({ { type = "reasoning.text", text = "hm", index = 0 } })
  local s, a = kept({ { content = { say_call("t1", "one") }, stop_reason = "tool_use", reasoning_details = thought },
    text_reply("ok") })
  assert(s:prompt("go"))
  local answer = assert(Json.object_of(s.messages[2]))
  assert(assert(Json.encode(answer["reasoning_details"]!)) == '[{"index":0,"text":"hm","type":"reasoning.text"}]')
  assert(answer["reasoning_model"] == "m")
  -- The Messages API is not sent it.
  assert(not said(a, 2):find("reasoning_details", 1, true), said(a, 2))
end

local function test_a_broken_call_beside_a_whole_one_and_again_and_again()
  -- A malformed call is told; the whole one beside it runs.
  local bad: Json.Value = { type = "tool_use", id = "b1", name = "say", raw_input = '[1, 2]' }
  local s, a = kept({ { content = { bad, say_call("t2", "two") }, stop_reason = "tool_use" }, text_reply("ok") })
  local seen = agent_fixture.events()
  s.on = seen.on
  assert(s:prompt("go"))
  local next_request = said(a, 2)
  assert(next_request:find("Send it again, with its input as one JSON object", 1, true) ~= nil and
      next_request:find("max_tokens", 1, true) == nil and next_request:find('"content":"two"', 1, true) ~= nil,
    next_request)
  -- The broken call was never shown as one run.
  assert(table.concat(seen.tools, ",") == "say", table.concat(seen.tools, ","))
  -- A model that sends broken calls reply after reply has its turn ended.
  local cut: Json.Value = { type = "tool_use", id = "c", name = "say", raw_input = '{"text":"a lo' }
  local again = kept({ { content = { cut }, stop_reason = "max_tokens" }, { content = { cut }, stop_reason = "max_tokens" },
    { content = { cut }, stop_reason = "max_tokens" }, text_reply("never") })
  local ok, why = again:prompt("go")
  assert(not ok and tostring(why):find("3 replies in a row", 1, true) ~= nil and tostring(why):find("max_tokens", 1, true) ~= nil, why)
end

local function test_each_request_names_its_session_alike_and_says_nothing_of_it()
  local Anthropic = require("cosmic.agent.anthropic")
  local keys: mut {string} = {}
  local s, _, db = kept({ { content = { say_call("t1", "one") }, stop_reason = "tool_use" }, text_reply("ok") })
  s.provider = { ...Anthropic.provider, body = function(input: Provider.Input): {string: Json.Value}
    keys[#keys + 1] = input.session or ""
    local body: mut {string: Json.Value} = {}
    for k, v in pairs(Anthropic.provider.body(input)) do
      body[k] = v
    end
    body["session_id"] = input.session!
    return body
  end }
  assert(s:prompt("go"))
  assert(#keys == 2 and keys[1] == keys[2] and #keys[1] == 32, table.concat(keys, ","))
  -- The key is no part of the request's kept shape, which sessions share.
  local rows = assert(db:rows("SELECT body FROM shapes"))
  for _, row in ipairs(rows) do
    assert(not row:text(1):find("session_id", 1, true), row:text(1))
  end
end
