--- The page of the desktop, as its own program speaks with it: a JSON object a line, `{id, ok, ...}` for what the page asked and
--- `{event, ...}` for the rest. A question is an event with a number that the page answers.

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")

local type Ask = {string: Json.Value}

--- `text` with "?" for each byte past ASCII, where it is not UTF-8.
local function plain(text: string): string
  if utf8.len(text) ~= nil then return text end
  return (text:gsub("[\x80-\xff]", "?"))
end

--- A question that the page has not answered yet, or its answer.
local record Asked
  mut value?: Ask
  mut why?: string
end

local class Page
  out: Stream.Writer
  --- Held while a line goes to the page.
  turn: Poll.Lock
  --- The questions the page holds, by number.
  asked: mut {integer: Asked}
  mut questions: integer
  answers: Poll.Waiters

  function send(self, value: Ask)
    local text = Json.encode(value)
    if text == nil then
      -- A site's or a machine's own bytes, which need not be UTF-8: never a reason to stop.
      local clean: mut {string: Json.Value} = {}
      for name, v in pairs(value) do
        clean[name] = if v is string then plain(v) else v end
      end
      text = Json.encode(clean)
    end
    if text == nil then
      local id = value["id"]
      if id == nil then return end
      text = assert(Json.encode({ id = if id is number then id else 0 end, error = "the answer has bytes that are not text" }))
    end
    if self.turn:acquire() then
      local _, _ = self.out:write(text .. "\n")
      self.turn:release()
    end
  end

  --- Tells the page of `name`, with `more`.
  function event(self, name: string, more: mut {string: Json.Value})
    more["event"] = name
    self:send(more)
  end

  --- Tells the page `event` with `more`, which it answers.
  function question(self, event: string, more: mut {string: Json.Value}): (Ask) | (nil, Failure)
    self.questions = self.questions + 1
    local number = self.questions
    local question: Asked = {}
    self.asked[number] = question
    more["ask"] = number
    self:event(event, more)
    while question.value == nil and question.why == nil do
      local ok, why = self.answers:wait()
      if ok == nil then
        self.asked[number] = nil
        return nil, why
      end
    end
    self.asked[number] = nil
    local value = question.value
    if value == nil then return nil, Failure.new(question.why or "no answer") end
    return value
  end

  --- Takes the page's answer to a question.
  function answered(self, ask: Ask): Ask
    local number, value, why = ask["ask"], Json.object_of(ask["value"]), ask["why"]
    local question = if number is integer then self.asked[number] else nil end
    if question ~= nil then
      question.value = value
      if value == nil then question.why = if why is string then why else "no answer" end end
      self.answers:wake()
    end
    return {}
  end
end

local record Module
  type Page = Page
  plain: function(text: string): string
end

Module.plain = plain

--- The page that reads `out`.
function Module.new(out: Stream.Writer): Page
  local page: Page = { out = out, turn = Poll.lock("tabos: outside its run"), asked = {}, questions = 0, answers = Poll.waiters("tabos: outside its run") }
  return page
end

return Module
