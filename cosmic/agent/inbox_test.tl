--- The rules for what arrives while the model works.
local Inbox = require("cosmic.agent.inbox")

--- Returns all that `inbox` gives after a turn, in order.
local function rest(inbox: Inbox.Queue<string>): string
  local out: mut {string} = {}
  while true do
    local item = inbox:next()
    if item == nil then return table.concat(out, " ") end
    out[#out + 1] = item
  end
end

local function test_a_steer_goes_into_the_turn_and_the_rest_waits()
  local inbox: Inbox.Queue<string> = Inbox.new()
  inbox:add("after", "later")
  inbox:add("model", "setting")
  inbox:add("a", "steer")
  inbox:add("b", "steer")
  assert(table.concat(inbox:steering(), " ") == "a b" and #inbox:steering() == 0 and inbox:count() == 2)
  assert(rest(inbox) == "after model" and inbox:next() == nil)
end

local function test_what_follows_a_clear_waits_for_it()
  local inbox: Inbox.Queue<string> = Inbox.new()
  inbox:add("a", "steer")
  inbox:add("clear", "clear")
  inbox:add("b", "steer")
  inbox:add("c", "steer")
  assert(table.concat(inbox:steering(), " ") == "a" and #inbox:steering() == 0)
  assert(rest(inbox) == "clear b c")
end

local function test_a_late_steer_goes_before_a_prompt_but_not_before_a_setting()
  local inbox: Inbox.Queue<string> = Inbox.new()
  inbox:add("after", "later")
  inbox:add("late", "steer")
  inbox:add("model", "setting")
  inbox:add("more", "later")
  inbox:add("last", "steer")
  assert(rest(inbox) == "late after model last more")
end
