--- The questions of `cosmic agent chat` about hosts no grant names ([`cmd.cosmic.agent_ask`]).

local Ask = require("cmd.cosmic.agent_ask")
local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")

--- Waits until `asker` shows a question whose text holds `target`, or fails.
local function wait_for(asker: Ask.Asker, target: string)
  local ends = Clock.monotonic_ns() + Clock.seconds(20)
  while (asker:open() or ""):find(target, 1, true) == nil do
    assert(Clock.monotonic_ns() < ends, "not asked about " .. target .. ": " .. tostring(asker:open()))
    assert(Clock.sleep(Clock.ms(5)))
  end
end

--- A target is asked about once, by however many connections: its answer, yes or no, holds for the later ones, and
--- for that host and port alone. A line that is neither yes nor no answers nothing.
local function test_each_target_is_asked_about_once()
  local shown: mut {string} = {}
  local asker = Ask.new(function(text: string) shown[#shown + 1] = text end)
  local got: mut {string} = {}
  local function connect(name: string, host: string, port: integer): Poll.Task
    return Poll.spawn(function()
      local said = name .. "=" .. tostring(asker:decide(host, port))
      got[#got + 1] = said
    end)
  end
  Poll.run(function()
    local first, second = connect("a1", "a.test", 443), connect("a2", "a.test", 443)
    local other = connect("b", "::1", 80)
    wait_for(asker, "a.test:443. ")
    assert(not asker:answer("yesterday") and not asker:answer(""), "a line that is no answer was taken")
    assert(asker:answer(" Yes "))
    assert(first:join() and second:join())
    wait_for(asker, "[::1]:80. ")
    assert(asker:answer("n"))
    assert(other:join())
    assert(asker:open() == nil and not asker:answer("y"), "a question stayed open")
    assert(asker:decide("a.test", 443) == "run" and asker:decide("::1", 80) == nil)
    local port = connect("port", "a.test", 80)
    wait_for(asker, "a.test:80. ")
    assert(asker:answer("no"))
    assert(port:join())
  end)
  table.sort(got)
  assert(table.concat(got, " ") == "a1=run a2=run b=nil port=nil", table.concat(got, " "))
  assert(#shown == 3, table.concat(shown, "\n"))
end

--- A connection that ends takes its question back, once no other waits for it, and the next is asked anew.
local function test_a_connection_that_ends_takes_its_question_back()
  local asker = Ask.new()
  Poll.run(function()
    local one = Poll.spawn(function() local _ = asker:decide("a.test", 443) end)
    local two = Poll.spawn(function() local _ = asker:decide("a.test", 443) end)
    wait_for(asker, "a.test:443. ")
    assert(Clock.sleep(Clock.ms(5)))
    one:cancel()
    assert(one:join())
    assert(asker:open() ~= nil, "the question went with one of the two that wait")
    two:cancel()
    assert(two:join())
    assert(asker:open() == nil, "the question stayed")
    local again = Poll.spawn(function() assert(asker:decide("a.test", 443) == "run") end)
    wait_for(asker, "a.test:443. ")
    assert(asker:answer("y"))
    assert(again:join())
  end)
end
