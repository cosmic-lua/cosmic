local Array = require("cosmic.array")
local Signal = require("cosmic.signal")
local unix_socket = require("internal.build.unix_socket")
local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local await = require("internal.build.await_fixture").await

-- Each case gives [`Net.serve`] its listeners, and `on_ready` gets one address per
-- listener, so `Array.at(addresses, n)` reads the nth listener the case named.

--- The servers listen on the worker's own loopback, or at a socket file where
--- a case is about one.
Test.policy{ loopback = { "127.0.0.1" } }

--- Writes back each line until the peer ends what it sends.
local function echo(conn: Net.Conn)
  local lines = Stream.lines(conn)
  for line in lines:each() do
    assert(conn:write(line .. "\n"))
  end
  assert(lines:failure() == nil, lines:failure())
end

--- The address a server listens at: a socket file at `path`, or, with none,
--- the loopback at a port the kernel chooses.
local function listener_at(path: string?): Net.Address
  if path ~= nil then return Net.unix(path) end
  return Net.tcp("127.0.0.1", 0)
end

--- Whether the listener that was at `address` is closed: its socket file is
--- gone, or a connection to its port is refused. A listener still open takes the probe
--- connection, which is closed at once.
local function released(address: Net.Address): boolean
  if address.kind == "unix" then return not assert(Fs.status(assert(address.path))).exists end
  local conn, why = Net.connect(address, { timeout_ns = Clock.seconds(1) })
  if conn == nil then return why.kind ~= "timeout" end
  local _, _ = conn:close()
  return false
end

--- A client of `address`, and the lines it reads.
local class Client
  conn: Net.Conn
  lines: Stream.Lines

  function __close(self)
    local _, _ = self.conn:close()
  end
end

local function client(address: Net.Address): Client
  local conn = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
  local made: Client = { conn = conn, lines = Stream.lines(conn) }
  return made
end

--- Connections are served at once, each in a task of its own: the last
--- to connect gets its reply while the first still waits to be read.
local function test_several_connections_are_served_at_once()
  local answers: mut {string} = {}
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    serve = echo,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local first <close> = client(Array.at(addresses, 1))
      local second <close> = client(Array.at(addresses, 1))
      local third <close> = client(Array.at(addresses, 1))
      for i, c in ipairs({ third, second, first }) do
        assert(c.conn:write("line " .. tostring(i) .. "\n"))
        local appended = Test.line(c.lines)
        answers[#answers + 1] = appended
      end
      server:stop()
    end,
  })
  assert(table.concat(answers, ",") == "line 1,line 2,line 3", table.concat(answers, ","))
end

--- What a protocol raises closes its own connection alone: it goes to
--- on_error with where it was raised, and the others, and the
--- listener, are served on.
local function test_an_error_in_one_connection_leaves_the_others_served()
  local troubles: mut {string} = {}
  local later: string = ""
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    serve = function(conn: Net.Conn)
      local lines = Stream.lines(conn)
      for line in lines:each() do
        if line == "boom" then error("the protocol failed") end
        assert(conn:write(line .. "\n"))
      end
    end,
    on_error = function(trouble: string) troubles[#troubles + 1] = trouble end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local steady <close> = client(Array.at(addresses, 1))
      local failing <close> = client(Array.at(addresses, 1))
      assert(failing.conn:write("boom\n"))
      local gone, why = failing.lines:next()
      assert(gone == false, why)
      assert(steady.conn:write("still\n"))
      assert(Test.line(steady.lines) == "still")
      local fresh <close> = client(Array.at(addresses, 1))
      assert(fresh.conn:write("after\n"))
      later = Test.line(fresh.lines)
      server:stop()
    end,
  })
  assert(later == "after", later)
  assert(#troubles == 1, tostring(#troubles))
  assert(troubles[1]:find("net_serve_test:%d+: the protocol failed") ~= nil, troubles[1])
  assert(troubles[1]:find("stack traceback", 1, true) ~= nil, troubles[1])
end

--- At the limit the server accepts nothing more: a second client waits
--- in the backlog, neither accepted nor closed, until the first
--- closes, and is then served.
local function test_at_the_connection_limit_accepting_waits()
  local accepted: integer = 0
  local waiting_why: string = ""
  local answer: string = ""
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    limits = { connections = 1 },
    serve = function(conn: Net.Conn)
      accepted = accepted + 1
      echo(conn)
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local second: Client
      do
        local first <close> = client(Array.at(addresses, 1))
        assert(first.conn:write("one\n"))
        assert(Test.line(first.lines) == "one")
        second = client(Array.at(addresses, 1))
        assert(second.conn:write("two\n"))
        second.conn:set_timeout(Clock.ms(100))
        local nothing, waited = second.conn:read()
        assert(nothing == nil)
        waiting_why = waited.message
        assert(accepted == 1, tostring(accepted))
        second.conn:set_timeout(Clock.seconds(5))
      end
      answer = Test.line(second.lines)
      local _, _ = second.conn:close()
      server:stop()
    end,
  })
  assert(waiting_why == Poll.TIMEOUT, waiting_why)
  assert(answer == "two", answer)
  assert(accepted == 2, tostring(accepted))
end

--- A connection's reads and writes wait at most the spec's timeout_ns.
local function test_timeout_ns_bounds_each_connection()
  local why: string = ""
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    timeout_ns = Clock.ms(20),
    serve = function(conn: Net.Conn)
      local data, failed = conn:read()
      assert(data == nil)
      why = failed.message
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local idle <close> = client(Array.at(addresses, 1))
      local ended, reason = idle.lines:next()
      assert(ended == false, reason)
      server:stop()
    end,
  })
  assert(why == Poll.TIMEOUT, why)
end

--- Stopping closes the listener, removing its socket file, at once; a
--- connection in flight finishes, and one still open at grace_ns has
--- its task killed, its protocol never resumed, before Net.serve
--- returns.
local function stop_drains_then_kills_after_grace_ns_at(path: string?)
  local started: integer = 0
  local stuck_why: string = ""
  local answer: string = ""
  local returned_at = 0
  local stopped_at: integer = 0
  local stuck: Client? = nil
  assert(Net.serve{
    listeners = { listener_at(path) },
    grace_ns = Clock.ms(200),
    serve = function(conn: Net.Conn)
      started = started + 1
      local lines = Stream.lines(conn)
      local line, why = lines:next()
      if line == nil then
        stuck_why = tostring(why)
        return
      end
      if line == false then return end
      assert(Clock.sleep(Clock.ms(50)))
      assert(conn:write(line .. "\n"))
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local slow <close> = client(Array.at(addresses, 1))
      stuck = client(Array.at(addresses, 1))
      assert(slow.conn:write("slow\n"))
      while started < 2 do assert(Clock.sleep(Clock.ms(1))) end
      stopped_at = Clock.monotonic_ns()
      server:stop()
      assert(released(Array.at(addresses, 1)), "the listener was left")
      local refused, why = Net.connect(Array.at(addresses, 1))
      assert(refused == nil and tostring(why):find(if path ~= nil then "No such file" else "Connection refused" end, 1, true) ~= nil, why)
      answer = Test.line(slow.lines)
    end,
  })
  returned_at = Clock.monotonic_ns()
  local ended, why = assert(stuck, "the server was ready").lines:next()
  assert(ended == false, why)
  local _, _ = assert(stuck, "the server was ready").conn:close()
  assert(answer == "slow", answer)
  assert(stuck_why == "", stuck_why)
  assert(returned_at - stopped_at >= Clock.ms(200), tostring(returned_at - stopped_at))
end

local function test_stop_drains_then_kills_after_grace_ns()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  stop_drains_then_kills_after_grace_ns_at(nil)
end

--- As the case above, on a socket file, which the stop removes.
local function test_stop_drains_then_kills_after_grace_ns_on_a_socket_file(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  unix_socket.skip_if_refused(tmp)
  stop_drains_then_kills_after_grace_ns_at(tmp .. "/s.sock")
end

--- A listener that cannot listen fails the whole server, having closed
--- the ones that could and called nothing.
local function test_a_listener_that_cannot_listen_fails_the_server(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local called: boolean = false
  local ok, why = Net.serve{
    listeners = { Net.unix(tmp .. "/a.sock"), Net.unix(tmp .. "/missing/b.sock") },
    serve = echo,
    on_ready = function() called = true end,
  }
  assert(not ok and tostring(why):find(tmp .. "/missing/b.sock: ", 1, true) == 1, why)
  assert(not called)
  assert(not assert(Fs.status(tmp .. "/a.sock")).exists, "the first listener's file was left")
end

--- A spec with a value the server cannot take raises, naming the field; so
--- does a server started in a task of another run.
local function test_a_spec_with_a_bad_value_raises_naming_the_field(tmp: string)
  local address = Net.unix(tmp .. "/s.sock")
  local function refused(spec: Net.ServeSpec, field: string)
    Test.raises(function() local _, _ = Net.serve(spec) end, "net: " .. field)
  end
  refused({ listeners = {}, serve = echo }, "spec.listeners must be")
  refused({ listeners = { address, Net.unix("") }, serve = echo },
    "spec.listeners[2] must be a unix address whose path")
  refused({ listeners = { Net.tcp("127.0.0.1", 65536) }, serve = echo },
    "spec.listeners[1] must be a tcp address")
  refused({ listeners = { address }, serve = echo, limits = { connections = 0 } },
    "spec.limits.connections must be")
  refused({ listeners = { address }, serve = echo, grace_ns = -1 }, "spec.grace_ns must be")
  refused({ listeners = { address }, serve = echo, grace_ns = Poll.MOST_NS + 1 },
    "spec.grace_ns must be")
  Poll.run(function()
    local ok, why = pcall(function()
      local _, _ = Net.serve({ listeners = { address }, serve = echo })
    end)
    assert(not ok and tostring(why):find("net: serve starts its own Poll.run", 1, true) ~= nil and
        tostring(why):find("or use `Net.with_loopback`", 1, true) ~= nil,
      tostring(why))
  end)
  assert(not assert(Fs.status(tmp .. "/s.sock")).exists)
end

--- A value that runs `on_close` when a `<close>` variable holding it goes out of scope.
local class Closer
  on_close: function()

  function __close(self)
    self.on_close()
  end
end

local function closer(on_close: function()): Closer
  local made: Closer = { on_close = on_close }
  return made
end

--- A protocol that ignores every failure and waits on, on its
--- connection or on time, is killed at grace_ns, and Net.serve returns:
--- its `<close>` variables are closed, its connection with them, and
--- nothing is reported of it.
local function test_a_protocol_ignoring_failures_is_killed_at_grace_ns()
  local failures: mut {string} = {}
  local errors: mut {string} = {}
  local started: integer = 0
  local closed: integer = 0
  local held: mut {Client} = {}
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    grace_ns = Clock.ms(20),
    serve = function(conn: Net.Conn)
      local _ <close> = closer(function() closed = closed + 1 end)
      started = started + 1
      local reads = started == 1
      while true do
        local _, why: any, (string | Failure)?
        if reads then _, why = conn:read() else _, why = Clock.sleep(Clock.seconds(60)) end -- checked: any_use*2
        local said = tostring(why)
        failures[#failures + 1] = said
        -- A bound, so a regression fails the assertion below rather
        -- than looping until the test times out.
        if #failures == 100 then return end
      end
    end,
    on_error = function(trouble: string) errors[#errors + 1] = trouble end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local first = client(Array.at(addresses, 1))
      held[#held + 1] = first
      local second = client(Array.at(addresses, 1))
      held[#held + 1] = second
      while started < 2 do assert(Clock.sleep(Clock.ms(1))) end
      server:stop()
    end,
  })
  for _, c in ipairs(held) do
    local ended, why = c.lines:next()
    assert(ended == false, why)
    local _, _ = c.conn:close()
  end
  assert(closed == 2, "closed " .. tostring(closed) .. " of 2")
  assert(#failures == 0, table.concat(failures, ","))
  assert(#errors == 0, table.concat(errors, "\n"))
end

--- What a killed protocol's `<close>` handler raises is reported, and
--- the rest are served on to their end.
local function test_a_killed_protocols_close_error_is_reported()
  local errors: mut {string} = {}
  local started: boolean = false
  local held: Client? = nil
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    grace_ns = 0,
    serve = function(_conn: Net.Conn)
      local _ <close> = closer(function() error("broken close", 0) end)
      started = true
      assert(Clock.sleep(Clock.seconds(60)))
    end,
    on_error = function(trouble: string) errors[#errors + 1] = trouble end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      held = client(Array.at(addresses, 1))
      while not started do assert(Clock.sleep(Clock.ms(1))) end
      server:stop()
    end,
  })
  local ended, why = assert(held, "the server was ready").lines:next()
  assert(ended == false, why)
  local _, _ = assert(held, "the server was ready").conn:close()
  assert(#errors == 1 and errors[1] == "broken close", table.concat(errors, "\n"))
end

--- A killed protocol's `<close>` handler meets its connection closed:
--- a write there fails at once, where it would otherwise wait on a peer
--- that reads nothing, and another wait raises, reported; Net.serve
--- returns soon after grace_ns.
local function test_a_killed_protocols_close_cannot_wait()
  local errors: mut {string} = {}
  local wrote: string = ""
  local started: boolean = false
  local returned_at = 0
  local stopped_at: integer = 0
  local held: Client? = nil
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    grace_ns = Clock.ms(50),
    serve = function(conn: Net.Conn)
      local _ <close> = closer(function()
        local _, why = conn:write(string.rep("x", 8 * 1024 * 1024))
        wrote = tostring(why)
        assert(Poll.notifier():wait(0))
      end)
      started = true
      while true do local _, _ = Clock.sleep(Clock.seconds(60)) end
    end,
    on_error = function(trouble: string) errors[#errors + 1] = trouble end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      held = client(Array.at(addresses, 1))
      while not started do assert(Clock.sleep(Clock.ms(1))) end
      stopped_at = Clock.monotonic_ns()
      server:stop()
    end,
  })
  returned_at = Clock.monotonic_ns()
  local _, _ = assert(held, "the server was ready").conn:close()
  assert(wrote == "net: the connection is closed", wrote)
  assert(#errors == 1 and errors[1]:find("while its task is killed", 1, true) ~= nil,
    table.concat(errors, "\n"))
  assert(returned_at - stopped_at < Clock.seconds(5), tostring(returned_at - stopped_at))
end

--- The limit counts connections across listeners: while one listener's
--- connection holds the only place, another listener accepts nothing.
local function test_the_connection_limit_is_shared_by_every_listener()
  local waiting_why: string = ""
  local answer: string = ""
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0), Net.tcp("127.0.0.1", 0) },
    limits = { connections = 1 },
    serve = echo,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local second: Client
      do
        local first <close> = client(Array.at(addresses, 1))
        assert(first.conn:write("one\n"))
        assert(Test.line(first.lines) == "one")
        second = client(Array.at(addresses, 2))
        assert(second.conn:write("two\n"))
        second.conn:set_timeout(Clock.ms(100))
        local nothing, waited = second.conn:read()
        assert(nothing == nil)
        waiting_why = waited.message
        second.conn:set_timeout(Clock.seconds(5))
      end
      answer = Test.line(second.lines)
      local _, _ = second.conn:close()
      server:stop()
    end,
  })
  assert(waiting_why == Poll.TIMEOUT, waiting_why)
  assert(answer == "two", answer)
end

--- A connection's protocol may stop the server it is served by, and
--- still finish its own reply.
local function a_protocol_stops_its_server_at(path: string?)
  local answer: string = ""
  local serving: Net.Server? = nil
  local bound: Net.Address? = nil
  assert(Net.serve{
    listeners = { listener_at(path) },
    serve = function(conn: Net.Conn)
      if Test.line(Stream.lines(conn)) == "stop" then
        assert(serving, "the server was ready"):stop()
      end
      assert(conn:write("bye\n"))
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      serving = server
      bound = Array.at(addresses, 1)
      local c <close> = client(Array.at(addresses, 1))
      assert(c.conn:write("stop\n"))
      answer = Test.line(c.lines)
    end,
  })
  assert(answer == "bye", answer)
  assert(released((assert(bound, "the server was ready"))), "the listener was left")
end

local function test_a_protocol_stops_its_server()
  a_protocol_stops_its_server_at(nil)
end

--- As the case above, on a socket file, which the stop removes.
local function test_a_protocol_stops_its_server_on_a_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  a_protocol_stops_its_server_at(tmp .. "/s.sock")
end

--- A server stopped before it accepts anything returns at once, its
--- protocol never run; stopping it again does nothing.
local function a_server_stopped_twice_before_accepting_returns_at(path: string?)
  local served: boolean = false
  local bound: Net.Address? = nil
  assert(Net.serve{
    listeners = { listener_at(path) },
    serve = function(_conn: Net.Conn) served = true end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      bound = Array.at(addresses, 1)
      server:stop()
      server:stop()
    end,
  })
  assert(not served)
  assert(released((assert(bound, "the server was ready"))), "the listener was left")
end

local function test_a_server_stopped_twice_before_accepting_returns()
  a_server_stopped_twice_before_accepting_returns_at(nil)
end

--- As the case above, on a socket file, which the stop removes.
local function test_a_server_stopped_twice_before_accepting_returns_on_a_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  a_server_stopped_twice_before_accepting_returns_at(tmp .. "/s.sock")
end

--- Waits, in a task, until the listener at `address` is closed
--- ([`released`]) -- the server that listened there has stopped --
--- failing if it never is.
local function until_released(address: Net.Address)
  await("the server to stop", function(): boolean return released(address) end)
end

--- SIGTERM stops a server as `stop` does: the listener closes at once,
--- and the connection in flight finishes before Net.serve returns true.
--- The server releases its guard, so the signal is not delivered again;
--- a guard of the caller's around the call sees it.
local function sigterm_stops_the_server_and_it_drains_at(path: string?)
  local started: boolean = false
  local answer: string = ""
  -- Closed only where an assertion fails first, which delivers the
  -- signal: released below otherwise.
  local outer <close> = assert(Signal.guard())
  local ok, why = Net.serve{
    listeners = { listener_at(path) },
    serve = function(conn: Net.Conn)
      local line = Test.line(Stream.lines(conn))
      started = true
      assert(Clock.sleep(Clock.ms(50)))
      assert(conn:write(line .. "\n"))
    end,
    on_ready = function(addresses: {Net.Address}, _server: Net.Server)
      local c <close> = client(Array.at(addresses, 1))
      assert(c.conn:write("slow\n"))
      while not started do assert(Clock.sleep(Clock.ms(1))) end
      assert(sys.kill(sys.getpid(), sys.SIGTERM))
      until_released(Array.at(addresses, 1))
      answer = Test.line(c.lines)
    end,
  }
  assert(ok and why == nil, why)
  assert(answer == "slow", answer)
  assert(outer:cancelled() == sys.SIGTERM)
  do
    local got, _ = outer:release()
    assert(got == sys.SIGTERM)
  end
end

local function test_sigterm_stops_the_server_and_it_drains()
  sigterm_stops_the_server_and_it_drains_at(nil)
end

--- As the case above, on a socket file, which the stop removes.
local function test_sigterm_stops_the_server_and_it_drains_on_a_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  sigterm_stops_the_server_and_it_drains_at(tmp .. "/s.sock")
end

--- A second signal while the server drains ends the grace at once,
--- though it has no bound: the connection still open is killed. The
--- first is SIGINT, to stop on either kind: a worker started with
--- SIGINT ignored, whose guard leaves it so, fails this case.
local function a_second_signal_ends_the_grace_at(path: string?)
  local started: boolean = false
  local stuck_why: string = ""
  local stuck: Client? = nil
  -- Closed only where an assertion fails first: released below otherwise.
  local outer <close> = assert(Signal.guard())
  assert(Net.serve{
    listeners = { listener_at(path) },
    serve = function(conn: Net.Conn)
      started = true
      local line, why = conn:read()
      if line == nil then stuck_why = tostring(why) end
    end,
    on_ready = function(addresses: {Net.Address}, _server: Net.Server)
      stuck = client(Array.at(addresses, 1))
      while not started do assert(Clock.sleep(Clock.ms(1))) end
      assert(sys.kill(sys.getpid(), sys.SIGINT))
      until_released(Array.at(addresses, 1))
      assert(sys.kill(sys.getpid(), sys.SIGTERM))
    end,
  })
  local _, _ = assert(stuck, "the server was ready").conn:close()
  assert(stuck_why == "", stuck_why)
  do
    local got, _ = outer:release()
    assert(got == sys.SIGTERM)
  end
end

local function test_a_second_signal_ends_the_grace()
  a_second_signal_ends_the_grace_at(nil)
end

--- As the case above, on a socket file, which the stop removes.
local function test_a_second_signal_ends_the_grace_on_a_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  a_second_signal_ends_the_grace_at(tmp .. "/s.sock")
end

--- The longest `grace_ns` a wait can last drains as a short one does:
--- the connection open finishes, and the server returns true.
local function test_the_longest_grace_drains_the_connections_open()
  local answer: string = ""
  local ok, why = Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    grace_ns = Poll.MOST_NS,
    serve = function(conn: Net.Conn)
      local line = Test.line(Stream.lines(conn))
      assert(Clock.sleep(Clock.ms(50)))
      assert(conn:write(line .. "\n"))
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local c <close> = client(Array.at(addresses, 1))
      assert(c.conn:write("slow\n"))
      assert(Clock.sleep(Clock.ms(10)))
      server:stop()
      answer = Test.line(c.lines)
    end,
  }
  assert(ok and why == nil, why)
  assert(answer == "slow", answer)
end

--- on_stop is called once, however often the server is stopped, in a
--- task of the run with the server, once the listener is closed and
--- before the connection in flight has finished.
local function on_stop_runs_once_at_stop_at(path: string?)
  local calls: integer = 0
  local finished: boolean = false
  local seen: mut {string} = {}
  local serving: Net.Server? = nil
  local bound: Net.Address? = nil
  assert(Net.serve{
    listeners = { listener_at(path) },
    serve = function(conn: Net.Conn)
      local line = Test.line(Stream.lines(conn))
      assert(serving, "the server was ready"):stop()
      assert(Clock.sleep(Clock.ms(50)))
      assert(conn:write(line .. "\n"))
      finished = true
    end,
    on_stop = function(server: Net.Server)
      calls = calls + 1
      table.insert(seen, tostring(server == serving))
      table.insert(seen, tostring(Poll.in_task()))
      table.insert(seen, tostring(released((assert(bound, "the server was ready")))))
      table.insert(seen, tostring(finished))
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      serving = server
      bound = Array.at(addresses, 1)
      local c <close> = client(Array.at(addresses, 1))
      assert(c.conn:write("slow\n"))
      assert(Test.line(c.lines) == "slow")
      server:stop()
    end,
  })
  assert(calls == 1, tostring(calls))
  assert(table.concat(seen, ",") == "true,true,true,false", table.concat(seen, ","))
end

local function test_on_stop_runs_once_at_stop()
  on_stop_runs_once_at_stop_at(nil)
end

--- As the case above, on a socket file, which the stop removes.
local function test_on_stop_runs_once_at_stop_on_a_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  on_stop_runs_once_at_stop_at(tmp .. "/s.sock")
end

--- SIGTERM calls on_stop as `stop` does, once.
local function on_stop_runs_once_at_sigterm_at(path: string?)
  local calls: integer = 0
  -- Closed only where an assertion fails first: released below otherwise.
  local outer <close> = assert(Signal.guard())
  assert(Net.serve{
    listeners = { listener_at(path) },
    serve = echo,
    on_stop = function(_server: Net.Server) calls = calls + 1 end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      assert(sys.kill(sys.getpid(), sys.SIGTERM))
      until_released(Array.at(addresses, 1))
      server:stop()
    end,
  })
  assert(calls == 1, tostring(calls))
  do
    local got, _ = outer:release()
    assert(got == sys.SIGTERM)
  end
end

local function test_on_stop_runs_once_at_sigterm()
  on_stop_runs_once_at_sigterm_at(nil)
end

--- As the case above, on a socket file, which the stop removes.
local function test_on_stop_runs_once_at_sigterm_on_a_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  on_stop_runs_once_at_sigterm_at(tmp .. "/s.sock")
end

--- How long a server takes to return once stopped with one client
--- connected and idle, its protocol tracking the connections waiting
--- for a line and, where `closing`, closing them in on_stop; and what
--- the idle client read at the end.
local function stopped_with_an_idle_client(closing: boolean, grace_ns: integer): integer, string
  local idle: mut {Net.Conn: boolean} = {}
  local stopped_at: integer = 0
  local idle_client: Client? = nil
  local spec: Net.ServeSpec = {
    listeners = { Net.tcp("127.0.0.1", 0) },
    grace_ns = grace_ns,
    serve = function(conn: Net.Conn)
      local lines = Stream.lines(conn)
      while true do
        idle[conn] = true
        local line, _ = lines:next()
        idle[conn] = nil
        if line == nil or line == false then return end
        assert(conn:write(line .. "\n"))
      end
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local made = client(Array.at(addresses, 1))
      idle_client = made
      assert(made.conn:write("hello\n"))
      assert(Test.line(made.lines) == "hello")
      stopped_at = Clock.monotonic_ns()
      server:stop()
    end,
  }
  if closing then
    spec.on_stop = function(_server: Net.Server)
      for conn in pairs(idle) do
        local _, _ = conn:close()
      end
    end
  end
  assert(Net.serve(spec))
  local took = Clock.monotonic_ns() - stopped_at
  local ended, why = assert(idle_client, "the server was ready").lines:next()
  local _, _ = assert(idle_client, "the server was ready").conn:close()
  return took, tostring(ended) .. "," .. tostring(why)
end

--- A protocol that closes its idle connections in on_stop lets the
--- server return at once with an idle client connected, though its
--- grace is long; without it the idle client holds the drain for all
--- of grace_ns.
local function test_on_stop_closing_idle_connections_ends_the_drain_at_once()
  local took, ended = stopped_with_an_idle_client(true, Clock.seconds(10))
  assert(took < Clock.seconds(2), tostring(took))
  assert(ended == "false,nil", ended)
  took, ended = stopped_with_an_idle_client(false, Clock.ms(200))
  assert(took >= Clock.ms(200), tostring(took))
  assert(ended == "false,nil", ended)
end

--- What on_stop raises goes to on_error, with its stack, and the
--- server stops all the same.
local function a_raising_on_stop_reaches_on_error_and_the_server_stops_at(path: string?)
  local troubles: mut {string} = {}
  local bound: Net.Address? = nil
  local ok, why = Net.serve{
    listeners = { listener_at(path) },
    serve = echo,
    on_stop = function(_server: Net.Server) error("on_stop failed") end,
    on_error = function(trouble: string) troubles[#troubles + 1] = trouble end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      bound = Array.at(addresses, 1)
      server:stop()
    end,
  }
  assert(ok and why == nil, why)
  assert(#troubles == 1, tostring(#troubles))
  assert(troubles[1]:find("net_serve_test:%d+: on_stop failed") ~= nil, troubles[1])
  assert(troubles[1]:find("stack traceback", 1, true) ~= nil, troubles[1])
  assert(released((assert(bound, "the server was ready"))), "the listener was left")
end

local function test_a_raising_on_stop_reaches_on_error_and_the_server_stops()
  a_raising_on_stop_reaches_on_error_and_the_server_stops_at(nil)
end

--- As the case above, on a socket file, which the stop removes.
local function test_a_raising_on_stop_reaches_on_error_and_the_server_stops_on_a_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  a_raising_on_stop_reaches_on_error_and_the_server_stops_at(tmp .. "/s.sock")
end

--- A second signal cancels a wait on_stop makes, as it ends the grace,
--- and the server returns.
local function a_second_signal_cancels_on_stops_wait_at(path: string?)
  local waited: string = ""
  -- Closed only where an assertion fails first: released below otherwise.
  local outer <close> = assert(Signal.guard())
  assert(Net.serve{
    listeners = { listener_at(path) },
    serve = echo,
    on_stop = function(_server: Net.Server)
      local _, why = Clock.sleep(Clock.seconds(30))
      waited = if why ~= nil then why.message else "" end
    end,
    on_ready = function(addresses: {Net.Address}, _server: Net.Server)
      assert(sys.kill(sys.getpid(), sys.SIGINT))
      until_released(Array.at(addresses, 1))
      assert(sys.kill(sys.getpid(), sys.SIGTERM))
    end,
  })
  assert(waited == Poll.CANCELLED, waited)
  do
    local got, _ = outer:release()
    assert(got == sys.SIGTERM)
  end
end

local function test_a_second_signal_cancels_on_stops_wait()
  a_second_signal_cancels_on_stops_wait_at(nil)
end

--- As the case above, on a socket file, which the stop removes.
local function test_a_second_signal_cancels_on_stops_wait_on_a_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  a_second_signal_cancels_on_stops_wait_at(tmp .. "/s.sock")
end

--- A server with on_stop stops from a coroutine a task made, as one
--- without does: on_stop is called and Net.serve returns.
local function test_on_stop_runs_when_stopped_from_a_coroutine()
  local calls: integer = 0
  local stopped: string = ""
  local serving: Net.Server? = nil
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    serve = function(conn: Net.Conn)
      local _ = Test.line(Stream.lines(conn))
      local ok, why: boolean, any = pcall(coroutine.wrap(function()
        assert(serving, "the server was ready"):stop()
      end))
      stopped = tostring(ok) .. "," .. tostring(why)
    end,
    on_stop = function(_server: Net.Server) calls = calls + 1 end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      serving = server
      Poll.spawn(function()
        local c <close> = client(Array.at(addresses, 1))
        assert(c.conn:write("stop\n"))
        local _, _ = c.lines:next()
      end)
    end,
  })
  assert(stopped == "true,nil", stopped)
  assert(calls == 1, tostring(calls))
end

--- The grace begins once on_stop returns: a connection that finishes
--- after on_stop's wait, within the grace from there, is not killed,
--- though it outlasts the grace counted from the stop.
local function test_the_grace_begins_once_on_stop_returns()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local answer: string = ""
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    grace_ns = Clock.ms(400),
    serve = function(conn: Net.Conn)
      local line = Test.line(Stream.lines(conn))
      assert(Clock.sleep(Clock.ms(500)))
      assert(conn:write(line .. "\n"))
    end,
    on_stop = function(_server: Net.Server) assert(Clock.sleep(Clock.ms(300))) end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local c <close> = client(Array.at(addresses, 1))
        assert(c.conn:write("slow\n"))
        assert(Clock.sleep(Clock.ms(10)))
        server:stop()
        answer = Test.line(c.lines)
      end)
    end,
  })
  assert(answer == "slow", answer)
end

--- A peer's bytes that are always there already: a task that reads them
--- never has to wait, and the others run all the same. A read of one byte
--- each makes the calls many where the bytes are few.
local function test_a_task_whose_reads_never_wait_lets_the_others_run()
  local size = 40000
  local read = 0
  local read_when_other_ran: integer? = nil
  Net.with_loopback(function(conn: Net.Conn)
    assert(conn:write(("x"):rep(size)))
    assert(conn:shutdown("write"))
  end, function(port: integer)
    local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(5) }))
    assert(conn:wait_gone(Clock.seconds(5)))
    local other = Poll.spawn(function() read_when_other_ran = read end)
    while true do
      local byte, why = conn:read(1)
      if byte == nil then error(tostring(why)) end
      if byte == false then break end
      read = read + 1
    end
    assert(other:join())
  end)
  assert(read == size, tostring(read))
  assert(assert(read_when_other_ran) < size, "the other task ran only once every byte was read")
end

--- A cancelled task whose reads never have to wait is told of its cancel
--- by the next one, which takes nothing; a shielded one reads on.
local function test_a_cancel_ends_a_task_whose_reads_never_wait()
  local size = 40000
  local reads, reads_at_cancel = 0, -1
  Net.with_loopback(function(conn: Net.Conn)
    assert(conn:write(("x"):rep(size)))
    assert(conn:shutdown("write"))
  end, function(port: integer)
    local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(5) }))
    assert(conn:wait_gone(Clock.seconds(5)))
    local shielded = ""
    local reader = Poll.spawn(function()
      while true do
        local byte, why = conn:read(1)
        if byte == nil then
          assert(why.kind == "cancelled", tostring(why))
          break
        end
        assert(byte ~= false, "the task read to the end")
        reads = reads + 1
      end
      Poll.shielded(function() shielded = Test.chunk(conn, 1) end)
    end)
    -- Lets the reader begin, which then gives this task its turns.
    while reads == 0 do assert(Clock.sleep(0)) end
    reads_at_cancel = reads
    reader:cancel()
    assert(reader:join())
    assert(shielded == "x", shielded)
    -- What the cancelled read left is all there.
    assert(#assert(Stream.read_all(conn)) == size - reads - 1)
  end)
  -- The read that gave way to the cancel had its byte already.
  assert(reads <= reads_at_cancel + 1, tostring(reads - reads_at_cancel) .. " reads after the cancel")
end

--- The same of writes a peer's buffer always has room for.
local function test_a_task_whose_writes_never_wait_lets_the_others_run()
  local size = 20000
  local written = 0
  local written_when_other_ran: integer? = nil
  Net.with_loopback(function(conn: Net.Conn)
    local got = assert(Stream.read_all(conn))
    assert(#got == size, tostring(#got))
  end, function(port: integer)
    local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(5) }))
    local other = Poll.spawn(function() written_when_other_ran = written end)
    for _ = 1, size do
      assert(conn:write("x"))
      written = written + 1
    end
    assert(other:join())
    assert(conn:shutdown("write"))
    assert(conn:read() == false)
  end)
  assert(assert(written_when_other_ran) < size, "the other task ran only once every byte was written")
end

--- The turn a call gives the others does not part a `set_timeout` from
--- the call after it: another task's `set_timeout` is for its own.
local function test_a_read_keeps_the_timeout_set_before_it_however_long_its_task_ran()
  Net.with_loopback(function(conn: Net.Conn)
    assert(#assert(Stream.read_all(conn)) == 1)
  end, function(port: integer)
    local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(5) }))
    local other = Poll.spawn(function() conn:set_timeout(Clock.seconds(2)) end)
    -- The write starts the clock the turns are counted by.
    assert(conn:write("x"))
    local begun = Clock.monotonic_ns()
    while Clock.monotonic_ns() - begun < Clock.ms(5) do end
    conn:set_timeout(Clock.ms(20))
    local data, why = conn:read()
    assert(data == nil and why.kind == "timeout", tostring(why))
    assert(Clock.monotonic_ns() - begun < Clock.seconds(1), "the read took the other task's timeout")
    assert(other:join())
    assert(conn:shutdown("write"))
  end)
end

--- A server stopped as it listens is never said to be ready.
local function test_a_server_stopped_in_on_listen_is_never_ready()
  local ready = false
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    serve = function(_conn: Net.Conn) end,
    on_listen = function(_a: {Net.Address}, server: Net.Server) server:stop() end,
    on_ready = function(_a: {Net.Address}, _s: Net.Server) ready = true end,
  })
  assert(not ready)
end
