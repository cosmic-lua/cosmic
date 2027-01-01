--- The Unix sockets of a computer as files ([`cosmic.net.unix.srv`]).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Entries = require("cosmic.service.entries")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Unix = require("cosmic.net.unix.srv")
local sys = require("cosmic.sys")
local unix_socket = require("internal.build.unix_socket")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

local PATIENCE <const> = Clock.seconds(30)

--- Opens a new id, and returns its `ctl` and its folder.
local function clone(unix: string): integer, string
  local ctl = assert(sys.open(unix .. "/clone", sys.O_RDWR))
  local id = assert(sys.read(ctl, 100))
  assert(#id == 9, id)
  return ctl, unix .. "/" .. id:sub(1, 8)
end

--- Runs `does` with the files at a path, and a listener at the socket file `at`.
local function served(tmp: string, does: function(unix: string, listener: Net.Listener, at: string))
  unix_socket.skip_if_refused(tmp)
  local at = tmp .. "/far.sock"
  Poll.run(function()
    local files <close> = assert(Directory.serve(tmp .. "/unix", Unix.open()))
    local listener <close> = assert(Net.listen(Net.unix(at)))
    does(tmp .. "/unix", listener, at)
    files:close()
  end)
end

local function test_carries_both_directions_and_their_ends(tmp: string)
  served(tmp, function(unix: string, listener: Net.Listener, at: string)
    local ctl, one = clone(unix)
    assert(assert(Json.decode_object(assert(Fs.read(one .. "/status"))))["state"] == "open")
    local readme = assert(Fs.read(unix .. "/README"))
    for _, name in ipairs({ "clone", "ID/ctl", "ID/data", "ID/status" }) do
      assert(readme:find("\n    " .. name .. " ", 1, true) ~= nil, name)
    end
    local early, _ = sys.open(one .. "/data", sys.O_RDONLY)
    assert(early == nil, "data opens before connect")
    assert(sys.write(ctl, "connect " .. at .. "\n"))
    local status = assert(Json.decode_object(assert(Fs.read(one .. "/status"))))
    assert(status["state"] == "connected" and status["path"] == at)
    local far <close> = assert(listener:accept(PATIENCE))
    local data, asks = assert(sys.open(one .. "/data", sys.O_RDONLY)), assert(sys.open(one .. "/data", sys.O_WRONLY))
    assert(sys.write(asks, "a question"))
    assert(sys.close(asks))
    -- The far end sees the end, and can still answer.
    assert(assert(Stream.read_all(far)) == "a question")
    local answers = Poll.spawn(function()
      assert(far:write(("answer"):rep(50000)))
      assert(far:close())
    end)
    assert(assert(Stream.read_all(Stream.from_fd(data))) == ("answer"):rep(50000))
    assert(answers:join())
    assert(sys.close(data))
    assert(sys.close(ctl))
    assert(Fs.stat(one) == nil, "the id is still there")
  end)
end

local function test_the_last_close_ends_the_connection(tmp: string)
  served(tmp, function(unix: string, listener: Net.Listener, at: string)
    local ctl = clone(unix)
    assert(sys.write(ctl, "connect " .. at .. "\n"))
    local far <close> = assert(listener:accept(PATIENCE))
    far:set_timeout(PATIENCE)
    assert(sys.close(ctl))
    assert(far:read() == false)
  end)
end

local function test_refuses_what_it_cannot_do(tmp: string)
  served(tmp, function(unix: string, _: Net.Listener, at: string)
    for _, line in ipairs({ "connect far.sock", "connect " .. tmp .. "/none.sock", "announce " .. at }) do
      local ctl = clone(unix)
      local put, _ = sys.write(ctl, line .. "\n")
      assert(put == nil, line)
      local _, _ = sys.close(ctl)
    end
    local ctl = clone(unix)
    assert(sys.write(ctl, "connect " .. at .. "\n"))
    local twice, why = sys.write(ctl, "connect " .. at .. "\n")
    assert(twice == nil, why)
    local _, _ = sys.close(ctl)
  end)
end

--- Runs `does` with a relay program from a new socket to `at`, which a signal then ends. Returns what it wrote to standard
--- error.
local function relayed(tmp: string, unix: string, at: string, does: function(near: Net.Conn)): string
  local near_at = tmp .. "/near.sock"
  assert(Fs.write(tmp .. "/relay.tl", 'local Unix = require("cosmic.net.unix.srv")\n' ..
      ("assert(Unix.relay(%q, %q, %q))\n"):format(near_at, unix, at)))
  local started = Test.cosmic({ tmp .. "/relay.tl" }, { cwd = tmp, stderr = "capture", timeout_ns = PATIENCE })
  local relay = assert(Child.start(started.argv, started.options))
  local last = Clock.monotonic_ns() + Clock.seconds(8)
  local near, why = Net.connect(Net.unix(near_at))
  while near == nil and Clock.monotonic_ns() < last do
    assert(Clock.sleep(Clock.ms(5)))
    near, why = Net.connect(Net.unix(near_at))
  end
  if near ~= nil then
    local _ <close> = near
    near:set_timeout(PATIENCE)
    does(near)
    -- The connection is still open here: the signal ends it too.
    assert(sys.kill(relay.pid, sys.SIGTERM))
  else
    local _, _ = sys.kill(relay.pid, sys.SIGTERM)
  end
  local ended = assert(relay:wait())
  assert(near ~= nil, tostring(why) .. ": " .. tostring(ended.stderr))
  assert(ended.ok, ended.stderr)
  return ended.stderr or ""
end

local function test_a_relay_is_a_socket_again(tmp: string)
  served(tmp, function(unix: string, listener: Net.Listener, at: string)
    local said = relayed(tmp, unix, at, function(near: Net.Conn)
      assert(near:write("one"))
      local far <close> = assert(listener:accept(PATIENCE))
      assert(far:read() == "one")
      assert(far:write("two"))
      assert(near:read() == "two")
      assert(near:shutdown("write"))
      assert(far:read() == false)
      assert(far:write("three"))
      assert(far:close())
      assert(assert(Stream.read_all(near)) == "three")
    end)
    assert(said == "", said)
  end)
end

--- The far end can say that it has no more and still take what comes, and a signal ends a relay with an open connection.
local function test_a_relay_goes_on_after_the_far_end_is_silent(tmp: string)
  served(tmp, function(unix: string, listener: Net.Listener, at: string)
    local far: Net.Conn? = nil
    local said = relayed(tmp, unix, at, function(near: Net.Conn)
      local other = assert(listener:accept(PATIENCE))
      far = other
      other:set_timeout(PATIENCE)
      assert(other:shutdown("write"))
      assert(near:read() == false)
      assert(near:write("late"))
      assert(other:read() == "late")
    end)
    assert(said == "", said)
    assert(assert(far):read() == false)
    assert(assert(far):close())
  end)
end

--- A signal ends a relay whose far end takes no bytes.
local function test_a_relay_ends_as_it_waits_to_write(tmp: string)
  served(tmp, function(unix: string, listener: Net.Listener, at: string)
    local far: Net.Conn? = nil
    local said = relayed(tmp, unix, at, function(near: Net.Conn)
      far = assert(listener:accept(PATIENCE))
      near:set_timeout(Clock.seconds(1))
      assert(near:write(("x"):rep(8 << 20)) == nil, "somebody takes the bytes")
    end)
    assert(said == "", said)
    assert(assert(far):close())
  end)
end

--- A write that the far end does not take ends as it does at the socket itself, and the program still has its answer. Linux
--- refuses such a write, and macOS throws the bytes away.
local function test_a_relay_says_that_nobody_reads(tmp: string)
  served(tmp, function(unix: string, listener: Net.Listener, at: string)
    --- Writes to `near`, whose other end takes nothing. Returns if the write was refused.
    local function refused(near: Net.Conn, far: Net.Conn): boolean
      assert(far:shutdown("read"))
      local put, why = near:write(("x"):rep(8 << 20))
      if put ~= nil then return false end
      assert(why.kind ~= "timeout", tostring(why))
      return true
    end
    local straight <close> = assert(Net.connect(Net.unix(at)))
    straight:set_timeout(Clock.seconds(5))
    local there <close> = assert(listener:accept(PATIENCE))
    local expected = refused(straight, there)
    local said = relayed(tmp, unix, at, function(near: Net.Conn)
      local far <close> = assert(listener:accept(PATIENCE))
      assert(refused(near, far) == expected, "the socket itself: " .. tostring(expected))
      assert(far:write("answer"))
      assert(near:read() == "answer")
    end)
    assert(said == "", said)
  end)
end

--- An answer that is cut off is not a whole one.
local function test_a_relay_says_that_the_files_are_gone(tmp: string)
  unix_socket.skip_if_refused(tmp)
  Poll.run(function()
    local files <close> = assert(Directory.serve(tmp .. "/unix", Unix.open()))
    local listener <close> = assert(Net.listen(Net.unix(tmp .. "/far.sock")))
    local said = relayed(tmp, tmp .. "/unix", tmp .. "/far.sock", function(near: Net.Conn)
      local far <close> = assert(listener:accept(PATIENCE))
      assert(far:write("part"))
      assert(near:read() == "part")
      files:close()
      assert(near:read() == false)
    end)
    assert(said:find("^unix: ") ~= nil, said)
  end)
end

local function test_a_relay_says_why_nobody_answers(tmp: string)
  served(tmp, function(unix: string, _: Net.Listener, _: string)
    local said = relayed(tmp, unix, tmp .. "/none.sock", function(near: Net.Conn)
      assert(near:read() == false)
    end)
    assert(said:find("none.sock", 1, true) ~= nil, said)
  end)
end

local function test_hangup_ends_the_connection(tmp: string)
  served(tmp, function(unix: string, listener: Net.Listener, at: string)
    local ctl = clone(unix)
    assert(sys.write(ctl, "connect " .. at .. "\n"))
    local far <close> = assert(listener:accept(PATIENCE))
    far:set_timeout(PATIENCE)
    assert(sys.write(ctl, "hangup\n"))
    assert(far:read() == false)
    assert(sys.close(ctl))
  end)
end

local function test_the_last_writer_ends_the_direction(tmp: string)
  served(tmp, function(unix: string, listener: Net.Listener, at: string)
    local ctl, one = clone(unix)
    assert(sys.write(ctl, "connect " .. at .. "\n"))
    local far <close> = assert(listener:accept(PATIENCE))
    far:set_timeout(PATIENCE)
    local first, second = assert(sys.open(one .. "/data", sys.O_WRONLY)), assert(sys.open(one .. "/data", sys.O_WRONLY))
    assert(sys.close(first))
    assert(sys.write(second, "more"))
    assert(far:read() == "more")
    assert(sys.close(second))
    assert(far:read() == false)
    local late, _ = sys.open(one .. "/data", sys.O_WRONLY)
    assert(late == nil, "data opens to write after its end")
    assert(sys.close(ctl))
  end)
end

local function test_its_entries_are_as_in_each_service(tmp: string)
  served(tmp, function(unix: string, _: Net.Listener, _: string)
    Entries.check(unix, {})
  end)
end
