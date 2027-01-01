--- Tests running a command at the other end of a connection.

local Channel = require("cosmic.channel")
local Clock = require("cosmic.clock")
local command_call = require("internal.cosmic.command_call")
local Commands = require("cosmic.child.srv")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

local WAIT <const> = Clock.seconds(20)

--- Input that gives `first`, and then stays open.
local class Typing is Stream.Reader
  first: string
  mut times: integer
  silent: Poll.Notifier

  function read(self, _?: integer): (string | false) | (nil, Failure)
    if self.times > 0 then
      self.times = self.times - 1
      return self.first
    end
    local _, why = self.silent:wait()
    return nil, why or Failure.new("woken")
  end

  function close(self): (true) | (nil, Failure)
    self.times = 0
    return true
  end
end

local function typing(first: string, times: integer): Stream.Reader
  local made: Typing = { first = first, times = times, silent = Poll.notifier(), skip = nil }
  return made
end

--- Runs `script` at the port `far`, and returns its status, what it wrote and why it failed.
local function run(far: integer, script: string, input?: Stream.Reader, refuse?: string): (integer?, string, string?)
  local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", far), { timeout_ns = WAIT }))
  local wrote: mut {string} = {}
  local status, why = command_call.run(conn, {
    words = { "cosmic", "sh", "-c", script }, input = input, signals = Channel.new({ capacity = 1 }),
    output = function(_: integer, bytes: string): (true) | (nil, Failure)
      wrote[#wrote + 1] = bytes
      if refuse ~= nil then return nil, Failure.new(refuse) end
      return true
    end,
  })
  return status, table.concat(wrote), if why ~= nil then tostring(why) else nil end
end

local function test_commands_share_a_folder()
  local commands = Commands.open()
  Net.with_loopback(function(conn: Net.Conn) Directory.answer(conn, commands) end, function(far: integer)
    -- The input stays open as the command ends.
    local status, wrote, why = run(far, "read a; echo $a; exit 3", typing("hi\n", 1))
    assert(status == 3 and wrote == "hi\n", why or wrote)
    -- Two at a time.
    local said: mut {integer: string} = {}
    local tasks: mut {Poll.Task} = {}
    for i = 1, 2 do
      tasks[i] = Poll.spawn(function()
        local _, text = run(far, "sleep 0.1; echo " .. tostring(i))
        said[i] = text
      end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join(WAIT))
    end
    assert(said[1] == "1\n" and said[2] == "2\n")
    -- What it writes is more than is read ahead.
    local all, bytes = run(far, "head -c 3000000 /dev/zero")
    assert(all == 0 and #bytes == 3000000, tostring(#bytes))
    -- Two reads wait there at a time, and what they give comes in order.
    local _, counted = run(far, "seq 1 400000; echo end >&2")
    local wanted: mut {string} = {}
    for i = 1, 400000 do
      wanted[i] = tostring(i)
    end
    assert(counted:gsub("end\n", "") == table.concat(wanted, "\n") .. "\n", tostring(#counted))
  end)
end

--- The output fails while the command reads none of an input that is too much for its pipe.
local function test_a_call_that_fails_ends_its_command()
  Net.with_loopback(function(conn: Net.Conn) Directory.answer(conn, Commands.open()) end, function(far: integer)
    local status, _, why = run(far, "sleep 0.2; echo hi; sleep 60", typing(("x"):rep(1 << 20), 8), "no space")
    assert(status == nil and why == "no space", why)
    local long, _, too = run(far, ("x"):rep(1 << 20))
    assert(long == nil and too == "the command is longer than 1 MiB", too)
    local bad, _, unworded = run(far, "echo \xff")
    assert(bad == nil and unworded ~= nil and unworded:find("UTF-8", 1, true) ~= nil, unworded)
  end)
end

--- The reads of its output are on their way before the command is refused, and the refusal is what is told.
local function test_a_command_that_cannot_start()
  Net.with_loopback(function(conn: Net.Conn) Directory.answer(conn, Commands.open()) end, function(far: integer)
    local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", far), { timeout_ns = WAIT }))
    local status, why = command_call.run(conn, {
      words = { "no-such-program" }, signals = Channel.new({ capacity = 1 }),
      output = function(_: integer, _: string): (true) | (nil, Failure) return true end,
    })
    assert(status == nil and tostring(why):find("no-such-program", 1, true) ~= nil, tostring(why))
  end)
end

local function test_a_connection_that_ends()
  Net.with_loopback(function(conn: Net.Conn)
    local task = Poll.spawn(function() Directory.answer(conn, Commands.open()) end)
    local _, _ = task:join(Clock.ms(300))
    local _, _ = conn:close()
    task:cancel()
  end, function(far: integer)
    local status, _, why = run(far, "sleep 60", typing("", 0))
    assert(status == nil and why == "the connection ended before the command did", why)
  end)
end

local function test_a_connection_to_another_program()
  Net.with_loopback(function(conn: Net.Conn) local _, _ = conn:write("SSH-2.0-other\r\n") end, function(far: integer)
    local status, _, why = run(far, "true")
    assert(status == nil and why == "no machine answers there", why)
  end)
end
