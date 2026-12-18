--- The speed of a [`Poll.run`] turn, held to a ratio and never to a clock ([`lang.speed`]): a wait on one descriptor
--- costs about as much with hundreds of others waited on, idle, as with none. On Linux the run watches its
--- descriptors in an epoll set and a poll costs what is ready; a poll(2) over every descriptor each turn, as on macOS,
--- cost about ten times as much with 400 idle ones, so each connection a server held open slowed every request.
local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Speed = require("lang.speed")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ requires = { "os:linux" } }

--- How many idle pipes are waited on: 800 descriptors, under the 1024 a process may hold by default.
local IDLE <const> = 400

--- How many times a task writes a byte and another waits for it and reads it.
local ROUNDS <const> = 2000

--- A run of `ROUNDS` handoffs over one pipe while a task waits, for nothing, on each of `idle`.
local function handoffs(ping: sys.Pipe, idle: {integer}): function()
  return function()
    Poll.run(function()
      local waiting: mut {Poll.Task} = {}
      for _, fd in ipairs(idle) do
        waiting[#waiting + 1] = Poll.spawn(function() local _, _ = Poll.readable(fd) end)
      end
      for _ = 1, ROUNDS do
        assert(sys.write(ping.writer, "x") == 1)
        assert(Poll.readable(ping.reader, Clock.seconds(5)))
        assert(sys.read(ping.reader, 1) == "x")
      end
      for _, task in ipairs(waiting) do
        task:cancel()
      end
    end)
  end
end

local function test_a_wait_costs_about_the_same_with_hundreds_of_idle_descriptors_waited_on()
  local ping = assert(sys.pipe())
  local pipes: mut {sys.Pipe} = {}
  local idle: mut {integer} = {}
  for _ = 1, IDLE do
    local ends = assert(sys.pipe())
    pipes[#pipes + 1] = ends
    idle[#idle + 1] = ends.reader
  end
  local ok, why = Speed.within(handoffs(ping, {}), handoffs(ping, idle), 2)
  for _, ends in ipairs(pipes) do
    local _, _ = sys.close(ends.reader)
    local _, _ = sys.close(ends.writer)
  end
  local _, _ = sys.close(ping.reader)
  local _, _ = sys.close(ping.writer)
  assert(ok, ("a wait with %d idle descriptors waited on "):format(IDLE) .. why)
end
