--- The questions of `cosmic agent chat` about hosts no grant names ([`cmd.cosmic.agent_ask`]).

local Ask = require("cmd.cosmic.agent_ask")
local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Env = require("cosmic.env")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" }, env = { "https_proxy" } }

--- How long a question is there before a line answers it.
local READ_NS <const> = Clock.seconds(1)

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
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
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
    assert(not asker:answer("y"), "a yes was taken before the question could be read")
    assert(Clock.sleep(READ_NS))
    assert(not asker:answer("yesterday") and asker:answer(" Yes "))
    assert(first:join() and second:join())
    wait_for(asker, "[::1]:80. ")
    assert(not asker:answer("y"), "a yes to one question was taken for the next")
    assert(Clock.sleep(READ_NS))
    assert(asker:answer("n"))
    assert(other:join())
    assert(asker:open() == nil and not asker:answer("y"), "a question stayed open")
    assert(asker:decide("a.test", 443) == "run" and asker:decide("::1", 80) == nil)
    local port = connect("port", "a.test", 80)
    wait_for(asker, "a.test:80. ")
    assert(Clock.sleep(READ_NS))
    assert(asker:answer("no"))
    assert(port:join())
  end)
  table.sort(got)
  assert(table.concat(got, " ") == "a1=run a2=run b=nil port=nil", table.concat(got, " "))
  assert(#shown == 3, table.concat(shown, "\n"))
end

--- A connection that ends takes its question back, once no other waits for it, and the next is asked anew.
local function test_a_connection_that_ends_takes_its_question_back()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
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
    assert(Clock.sleep(READ_NS))
    assert(asker:answer("y"))
    assert(again:join())
  end)
end

--- The relay a held session goes through says no by 403. Any other answer came after a yes: a target that is down is
--- the session's relay's to tell.
local function test_only_a_403_of_the_starters_relay_is_a_no()
  local asked: mut {string} = {}
  Poll.run(function()
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local server = Poll.spawn(function()
      while true do
        local conn, _ = listener:accept()
        if conn == nil then return end
        local head, _ = conn:read(4096)
        local line = if head is string then head:match("^[^\r]*") or "" else "" end
        asked[#asked + 1] = line
        local code = line:match("CONNECT %a+(%d+)") or "500"
        local _, _ = conn:write("HTTP/1.1 " .. code .. " said\r\n\r\n")
        local _, _ = conn:close()
      end
    end)
    assert(Env.set("https_proxy", "http://127.0.0.1:" .. tostring(assert(listener.address.port))))
    assert(Ask.through("a200", 443) == "run" and Ask.through("a502", 443) == "run" and Ask.through("a403", 443) == nil)
    server:cancel()
    assert(server:join())
    assert(listener:close())
  end)
  assert(table.concat(asked, "|") == "CONNECT a200:443 HTTP/1.1|CONNECT a502:443 HTTP/1.1|CONNECT a403:443 HTTP/1.1",
    table.concat(asked, "|"))
end

--- A yes to what the agent wants to do is for that one time: the next request is asked again.
local function test_a_yes_to_one_act_is_for_one_time()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local asker = Ask.new()
  Poll.run(function()
    for _, line in ipairs({ "y", "n" }) do
      local task = Poll.spawn(function()
        assert(asker:once("the agent wants to read X", "Allow it this once?", "W") == (line == "y"))
      end)
      wait_for(asker, "the agent wants to read X (W). Allow it this once? [y/n]")
      assert(Clock.sleep(READ_NS))
      assert(asker:answer(line))
      assert(task:join())
    end
  end)
end
