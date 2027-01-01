--- The Unix sockets of a computer as files ([`cosmic.service.unix`]).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Unix = require("cosmic.service.unix")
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

local function test_a_relay_is_a_socket_again(tmp: string)
  served(tmp, function(unix: string, listener: Net.Listener, at: string)
    local near_at = tmp .. "/near.sock"
    assert(Fs.write(tmp .. "/relay.tl", 'local Unix = require("cosmic.service.unix")\n' ..
        ("assert(Unix.relay(%q, %q, %q))\n"):format(near_at, unix, at)))
    local started = Test.cosmic({ tmp .. "/relay.tl" }, { cwd = tmp, timeout_ns = PATIENCE })
    local relay = assert(Child.start(started.argv, started.options))
    while Fs.stat(near_at) == nil do
      assert(Clock.sleep(Clock.ms(5)))
    end
    local near <close> = assert(Net.connect(Net.unix(near_at)))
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
    assert(sys.kill(relay.pid, sys.SIGTERM))
    local ended = assert(relay:wait())
    assert(ended.ok, ended.stderr)
  end)
end
