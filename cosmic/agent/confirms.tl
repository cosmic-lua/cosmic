--- The questions about calls that wait for a yes, as the file `confirm` of [`cosmic.agent.srv`] has them.

local type Directory = require("cosmic.directory")
local type Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")

--- A question that waits for its answer.
local record Question
  --- Its place among all that were asked.
  number: integer
  --- The line that `confirm` has for it.
  line: string
  --- What was decided, nil before that.
  mut allowed?: boolean
  --- The words after `deny`.
  mut words: string
  --- Wakes the task that asked.
  answered: Poll.Notifier
end

--- The questions of all conversations.
local class Set
  --- Those that wait, in the order in which they came.
  mut waiting: mut {Question}
  --- The number of the last one.
  mut last: integer
  --- Wakes those who read `confirm`.
  grown: Poll.Notifier

  --- Returns a new question with the line `line`, which waits from now on. Wake the readers once the log has it.
  function add(self, line: string): Question
    self.last = self.last + 1
    local question: Question = { number = self.last, line = line, allowed = nil, words = "", answered = Poll.notifier() }
    self.waiting[#self.waiting + 1] = question
    return question
  end

  --- Takes `question` away, if it is there.
  function remove(self, question: Question)
    for i, one in ipairs(self.waiting) do
      if one == question then
        table.remove(self.waiting, i)
        return
      end
    end
  end

  --- Opens `confirm` for one program. It gives the questions that wait, and then each new one. A read at the offset of
  --- the last one gives the same again. After a write it starts again with those that still wait. `takes` takes what is written.
  function open(self, takes: function(data: string): (true) | (nil, Failure)): Directory.Open
    local seen = 0
    -- What is still to be given, and what the last read gave, at which offset.
    local left, gave = "", ""
    local gave_at = -1
    return {
      read = function(at: integer, count: integer): (string) | (nil, Failure)
        -- A read that was cancelled as the reply came did not get it, and its offset did not move.
        if at == gave_at then left = gave .. left end
        gave, gave_at = "", -1
        while left == "" do
          for _, question in ipairs(self.waiting) do
            if question.number > seen then
              seen = question.number
              left = left .. question.line
            end
          end
          if left == "" then
            local woken, why = self.grown:wait()
            if woken == nil then return nil, why end
          end
        end
        gave, gave_at = left:sub(1, count), at
        left = left:sub(count + 1)
        return gave
      end,
      write = function(data: string): (true) | (nil, Failure)
        seen, left, gave, gave_at = 0, "", "", -1
        return takes(data)
      end,
    }
  end
end

local record Confirms
  type Question = Question
  type Set = Set
end

--- Returns a `confirm` with no questions.
function Confirms.new(): Confirms.Set
  return { waiting = {}, last = 0, grown = Poll.notifier() }
end

return Confirms
