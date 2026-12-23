--- Two listeners that would replace one stale socket file at once
--- (`stale = "replace"`, [`Net.ListenOptions`]): the second waits for the
--- lock the first holds on its directory.
local unix_socket = require("internal.build.unix_socket")
local child_lua_fixture = require("internal.build.child_lua_fixture")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" } }

--- Takes the lock of the directory `...` names, says so, and lets it go
--- once its stdin ends, having printed the bits of the socket file there.
local HOLDER <const> = [[
local sys = require("cosmic.sys")
local dir = assert((...))
local fd = assert(sys.open(dir, sys.O_RDONLY))
assert(sys.flock(fd, "exclusive"))
print("held")
assert(sys.read(0, 1) == "")
print(assert(sys.lstat(dir .. "/s.sock")).mode & 0x1ff)
]]

--- A stale socket file at `path`, of the mode 0700: nothing listens at it.
local function stale_at(tmp: string, path: string)
  local aside = tmp .. "/aside.sock"
  do
    -- Moved aside while it listened, so that its close leaves it.
    local _server <close> = assert(Net.listen(Net.unix(path), { mode = 0x1c0 }))
    assert(sys.rename(path, aside))
  end
  assert(sys.rename(aside, path))
end

--- While another holds the lock, the stale file is left as it is, and the
--- other tasks of the run go on; the name is taken once it is let go.
local function test_replace_waits_for_another_at_it(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  stale_at(tmp, path)
  local start = child_lua_fixture.lua(HOLDER, { tmp },
    { stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(30) })
  local holder <close> = assert(Child.start(start.argv, start.options))
  local said = assert(holder.stdout_stream)
  assert(said:read() == "held\n")
  Poll.run(function()
    local listened = false
    local waited = Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(50)))
      assert(not listened, "it listened while another had the lock")
      assert(assert(holder.stdin_stream):close())
    end)
    local server <close> = assert(Net.listen(Net.unix(path), { stale = "replace", mode = 0x180 }))
    listened = true
    assert(waited:join())
    assert((assert(sys.lstat(path)).mode & 0x1ff) == 0x180)
    local bits = assert(Stream.read_all(said))
    assert(bits == tostring(0x1c0) .. "\n", bits)
    local _conn <close> = assert(Net.connect(server.address))
    local _accepted <close> = assert(server:accept())
  end)
  assert(assert(holder:wait()).ok)
end

--- A cancel ends the wait, and the stale file is left as it is.
local function test_a_cancel_ends_the_wait_for_another(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  stale_at(tmp, path)
  local fd = assert(sys.open(tmp, sys.O_RDONLY))
  assert(sys.flock(fd, "exclusive"))
  Poll.run(function()
    local listening = Poll.spawn(function()
      local none, why = Net.listen(Net.unix(path), { stale = "replace", mode = 0x180 })
      assert(none == nil and why.kind == "cancelled" and tostring(why):sub(1, #path) == path, tostring(why))
    end)
    assert(Clock.sleep(Clock.ms(1)))
    listening:cancel()
    assert(listening:join())
  end)
  assert(sys.close(fd))
  assert((assert(sys.lstat(path)).mode & 0x1ff) == 0x1c0)
end

--- Outside a task a caught signal ends the wait too, and no name is
--- taken without the lock.
local function test_a_signal_ends_the_wait_for_another(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  stale_at(tmp, path)
  local fd = assert(sys.open(tmp, sys.O_RDONLY))
  assert(sys.flock(fd, "exclusive"))
  local guard <close> = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local none, why = Net.listen(Net.unix(path), { stale = "replace" })
  assert(assert(guard:release()) == sys.SIGTERM)
  assert(none == nil and why.kind == "cancelled" and why.message == path .. ": " .. Poll.INTERRUPTED, tostring(why))
  assert(sys.close(fd))
end

--- A signal while a server waits for the lock stops the server cleanly,
--- as one at any other time does, once it has the lock.
local function test_a_signal_while_a_server_waits_for_another_is_a_clean_stop(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  stale_at(tmp, path)
  local fd = assert(sys.open(tmp, sys.O_RDONLY))
  assert(sys.flock(fd, "exclusive"))
  local outer <close> = assert(Signal.guard())
  assert(Net.serve{
    listeners = { Net.unix(path) }, listen = { stale = "replace" },
    serve = function(_conn: Net.Conn) end,
    on_start = function(): (true) | (nil, Failure)
      Poll.spawn(function()
        assert(sys.kill(sys.getpid(), sys.SIGTERM))
        assert(Clock.sleep(Clock.ms(20)))
        assert(sys.close(fd))
      end)
      return true
    end,
  })
  assert(assert(outer:release()) == sys.SIGTERM)
end
