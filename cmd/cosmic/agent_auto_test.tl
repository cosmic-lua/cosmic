--- The judge of auto mode beside the person ([`cmd.cosmic.agent_auto`]).

local Agent = require("cosmic.agent")
local Ask = require("cmd.cosmic.agent_ask")
local Auto = require("cmd.cosmic.agent_auto")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local OpenRouter = require("cosmic.agent.openrouter")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")

--- A session whose snippet is `code` and whose judge says `answer`, both to be changed, and what it was asked and told.
local class Stage
  mut code: string
  mut answer: string
  mut asked: integer
  notes: mut {string}

  function judged(self, person?: Ask.Asker): Auto.Judged
    return Auto.new(function(): (Auto.Talk) | (nil, Failure)
      return { messages = { { role = "user", content = "go" }, { role = "assistant", content = Json.array({
        { type = "tool_use", id = "a", name = "run", input = { code = self.code } } }) } },
        judge = { provider = OpenRouter.provider, model = "m",
          sign = function(): ({string: string}) | (nil, Failure) return {} end,
          send = function(_: string, _: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
            self.asked = self.asked + 1
            local here, gone = Clock.sleep(Clock.ms(5))
            if here == nil then return nil, gone end
            local chunk = assert(Json.encode({ choices = Json.array({ { index = 0, finish_reason = "stop",
              delta = { content = '{"why": "W", "answer": "' .. self.answer .. '"}' } } }),
              usage = { prompt_tokens = 1, completion_tokens = 1 } }))
            return { status = 200, headers = {}, body = Stream.from_string("data: " .. chunk .. "\n\ndata: [DONE]\n\n") }
          end } }
    end, function(note: Auto.Note)
      local said = tostring(note.allowed) .. " " .. note.does
      self.notes[#self.notes + 1] = said
    end, person)
  end
end

local function stage(answer: string): Stage
  return { code = "one", answer = answer, asked = 0, notes = {} }
end

--- A yes is for the target in the code that ran: many connections of it are judged once, and other code anew.
local function test_a_yes_holds_for_one_piece_of_code()
  local s = stage("yes")
  local judged = s:judged()
  Poll.run(function()
    local tasks: mut {Poll.Task} = {}
    for n = 1, 5 do
      tasks[n] = Poll.spawn(function() assert(judged:decide("a.test", 443) == "once") end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
    assert(s.asked == 1 and #s.notes == 1, tostring(s.asked))
    assert(judged:decide("a.test", 80) == "once" and s.asked == 2)
    s.code, s.answer = "two", "no"
    assert(judged:decide("a.test", 443) == nil and s.asked == 3)
  end)
end

--- A connection that ends while the judge thinks leaves the next one its own answer.
local function test_a_connection_that_ends_leaves_the_question_to_the_next()
  local s = stage("yes")
  local judged = s:judged()
  Poll.run(function()
    local gone = Poll.spawn(function() local _ = judged:decide("a.test", 443) end)
    local stays = Poll.spawn(function() assert(judged:decide("a.test", 443) == "once") end)
    assert(Clock.sleep(Clock.ms(1)))
    gone:cancel()
    assert(gone:join())
    assert(stays:join())
    assert(s.asked == 2 and #s.notes == 1, table.concat(s.notes, "\n"))
  end)
end

--- The person is asked where the judge is not sure, and once it refused three times in a row; the person's answer holds
--- for other code too.
local function test_the_person_is_asked_where_the_judge_is_not_sure()
  local s = stage("ask")
  local person = Ask.new()
  local judged = s:judged(person)
  local function answered(host: string, line: string): string?
    local got: string? = nil
    local task = Poll.spawn(function() got = judged:decide(host, 443) end)
    local ends = Clock.monotonic_ns() + Clock.seconds(20)
    while person:open() == nil do
      assert(Clock.monotonic_ns() < ends, "the person was not asked")
      assert(Clock.sleep(Clock.ms(5)))
    end
    assert(Clock.sleep(Clock.seconds(1)))
    assert(person:answer(line))
    assert(task:join())
    return got
  end
  Poll.run(function()
    assert(answered("a.test", "y") == "once")
    s.code = "two"
    assert(judged:decide("a.test", 443) == "once" and s.asked == 1)
    s.answer = "no"
    for n = 1, 3 do
      assert(judged:decide("n" .. tostring(n) .. ".test", 443) == nil)
    end
    assert(s.asked == 4 and person:open() == nil)
    assert(answered("b.test", "n") == nil and s.asked == 4)
  end)
end
