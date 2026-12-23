--- The route between a sandbox's relay and its starter
--- (internal/cosmic/relay_route.tl), both ends in this process: the
--- starter's `serve` on one end of a pair, the relay's `ask` on the
--- other, and a server of the test's own as the target.

local Clock = require("cosmic.clock")
local Connection = require("internal.cosmic.connection")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Route = require("internal.cosmic.relay_route")
local Testing = require("cosmic.clock.testing")
local type Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local raw = require("internal.cosmic.socket")
local sys = require("cosmic.sys")

Test.policy{ loopback = { "127.0.0.1" } }

--- An echo server on a port of 127.0.0.1, as a task of the run.
local function echo_server(): Net.Listener, Poll.Task
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local task = Poll.spawn(function()
    while true do
      local conn, _ = listener:accept()
      if conn == nil then return end
      Poll.spawn(function()
        while true do
          local data, _ = conn:read()
          if data == nil or data == false then break end
          local _, _ = conn:write(data)
        end
        local _, _ = conn:close()
      end)
    end
  end)
  return listener, task
end

--- A connection to `address`, as the route's dial gives it.
local function connected(address: Net.Address, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
  local conn, failure = Net.connect(address, { timeout_ns = timeout_ns })
  if conn == nil then return nil, failure end
  local duplex: Stream.Duplex = conn
  return duplex
end

--- Exactly `count` bytes of `conn`.
local function exactly(conn: Net.Conn, count: integer): string
  local got = ""
  while #got < count do
    local data, why = conn:read(count - #got)
    assert(data is string, "the connection ended: " .. tostring(why))
    got = got .. data
  end
  return got
end

--- A routed connection carries bytes both ways; a target the starter
--- refuses is refused, though not in the starter's words; and the serving
--- ends once the relay's end of the channel does.
local function test_a_route_carries_what_the_starter_dials_and_refuses_the_rest()
  Poll.run(function()
    local listener, server = echo_server()
    local pair = assert(raw.pair())
    local starter, relay = assert(pair[1]), assert(pair[2])
    local asked: mut {string} = {}
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), function(host: string, port: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
        local seen = host .. " " .. tostring(port)
        asked[#asked + 1] = seen
        assert(timeout_ns <= Clock.seconds(30), "the starter caps the wait")
        if host ~= "db.tail1234.ts.net" then
          return nil, Failure.new("not routed: " .. host .. ", of node box")
        end
        return connected(listener.address, timeout_ns)
      end)
    end)
    local socket, why = Route.ask(relay:fd(), "db.tail1234.ts.net", 5432, Clock.seconds(5))
    assert(socket ~= nil, why)
    local conn = Connection.new(socket, nil)
    assert(conn:write("ping"))
    assert(exactly(conn, 4) == "ping")
    assert(conn:write("pong"))
    assert(exactly(conn, 4) == "pong")
    local _, _ = conn:close()
    local none, refused = Route.ask(relay:fd(), "other.example", 22, Clock.seconds(5))
    assert(none == nil and refused == "the starter made no connection", refused)
    local spaced, spaced_why = Route.ask(relay:fd(), "a b", 1, Clock.seconds(5))
    assert(spaced == nil and spaced_why:find("no single word", 1, true) ~= nil, spaced_why)
    assert(table.concat(asked, ",") == "db.tail1234.ts.net 5432,other.example 22", table.concat(asked, ","))
    assert(relay:close())
    local joined, _ = serving:join()
    assert(joined, "the serving ends with the relay's end")
    assert(starter:close())
    server:cancel()
    assert(listener:close())
  end)
end

--- The errno `name` is on this system.
local function errno_of(name: string): integer
  for errno = 1, 200 do
    if sys.errno_name(errno) == name then return errno end
  end
  error("no errno is " .. name)
end

--- The relay is told which of a few ways a dial failed, never the
--- starter's own words, which may name its node and peers: the words
--- the relay answers the sandboxed program with.
local function test_a_failed_dial_is_told_in_fixed_words()
  local named <const> = "node box, peer db"
  local failures: {string: Failure} = {
    late = Failure.timeout(named),
    late_errno = Failure.system(errno_of("ETIMEDOUT"), nil, named),
    refused = Failure.system(errno_of("ECONNREFUSED"), nil, named),
    refused_by_node = Failure.new("connection refused"),
    unreachable = Failure.system(errno_of("ENETUNREACH"), nil, named),
    unreachable_name = Failure.new(named .. " has no db.unreachable"),
    other = Failure.system(errno_of("EACCES"), "/home/box", named),
  }
  local told: mut {string: string} = {
    late = "timed out", late_errno = "timed out", refused = "connection refused", refused_by_node = "connection refused",
    unreachable = "the target is unreachable", unreachable_name = "the starter made no connection", other = "the starter made no connection", raises = "route: the dial failed",
  }
  local kept: mut {string: string} = {}
  Poll.run(function()
    local pair = assert(raw.pair())
    local starter, relay = assert(pair[1]), assert(pair[2])
    -- A port nothing listens on, refused as cosmic.net says it.
    local shut = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local nowhere = shut.address
    assert(shut:close())
    told["refused_by_net"] = "connection refused"
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), function(host: string, _: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
        if host == "refused_by_net" then return connected(nowhere, timeout_ns) end
        local failure = failures[host]
        if failure == nil then error(named) end
        return nil, failure
      end, nil, function(host: string, port: integer, failure: Failure)
        kept[host .. ":" .. tostring(port)] = tostring(failure)
        error("what it raises is dropped")
      end)
    end)
    for host, wanted in pairs(told) do
      local none, why = Route.ask(relay:fd(), host, 1, Clock.seconds(5))
      assert(none == nil and why == wanted, host .. ": " .. why)
      -- The starter alone has the failure's own words.
      local own = kept[host .. ":1"] or ""
      assert(own:find(if host == "refused_by_net" or host == "refused_by_node" then "refused" else named end, 1, true) ~= nil,
        host .. ": " .. own)
    end
    assert(relay:close())
    assert(serving:join(Clock.seconds(30)))
    assert(starter:close())
  end)
end

--- Calls that wait to be told of failures hold no request back, and what
--- waits of them is bounded.
local function test_a_failure_being_told_holds_no_request()
  Poll.run(function()
    local pair = assert(raw.pair())
    local starter, relay = assert(pair[1]), assert(pair[2])
    local calls = 0
    local free = Poll.notifier()
    local freed = false
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), function(_: string, _: integer, _: integer): (Stream.Duplex) | (nil, Failure)
        return nil, Failure.new("connection refused")
      end, nil, function(_: string, _: integer, _: Failure)
        calls = calls + 1
        while not freed do
          local _, _ = free:wait(Clock.seconds(30))
        end
      end)
    end)
    for i = 1, 70 do
      local none, why = Route.ask(relay:fd(), "db", 1, Clock.seconds(30))
      assert(none == nil and why == "connection refused", tostring(i) .. ": " .. why)
    end
    assert(calls == 64, tostring(calls))
    freed = true
    free:notify_all()
    assert(relay:close())
    assert(serving:join(Clock.seconds(30)))
    assert(starter:close())
  end)
end

--- A starter with as many requests in flight as it takes at once sees the
--- relay end though none of them is answered, and takes the next request
--- once one is.
local function test_a_starter_at_its_most_requests_sees_a_slot_and_the_end()
  local _time <close> = Testing.hold()
  Poll.run(function()
    local pair = assert(raw.pair())
    local starter, relay = assert(pair[1]), assert(pair[2])
    local dialling = 0
    local moved, release = Poll.notifier(), Poll.notifier()
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), function(_: string, _: integer, _: integer): (Stream.Duplex) | (nil, Failure)
        dialling = dialling + 1
        moved:notify_all()
        assert(release:wait())
        return nil, Failure.new("no")
      end)
    end)
    local asks: mut {Poll.Task} = {}
    local function ask(host: string)
      local task = Poll.spawn(function()
        local none, _ = Route.ask(relay:fd(), host, 1, Clock.seconds(20))
        assert(none == nil, "a dial that failed gave a connection")
      end)
      asks[#asks + 1] = task
    end
    local function until_dialling(count: integer)
      while dialling < count do assert(moved:wait(Clock.seconds(10))) end
    end
    for _ = 1, 64 do
      ask("held")
    end
    until_dialling(64)
    -- One past the most is not dialled until a slot is free.
    ask("next")
    assert(Clock.sleep(Clock.ms(50)))
    assert(dialling == 64, tostring(dialling))
    -- Told of the slot, the starter takes it at once, not at its next look
    -- for the end, a second apart: the quickest of a few turns says so.
    local quickest = Clock.seconds(10)
    for turn = 1, 5 do
      local freed_at = Clock.monotonic_ns()
      release:notify_one()
      until_dialling(64 + turn)
      quickest = math.min(quickest, Clock.monotonic_ns() - freed_at)
      ask("next")
      assert(Clock.sleep(Clock.ms(50)))
    end
    assert(quickest < Clock.ms(500), "a free slot was taken after " .. tostring(quickest // Clock.ms(1)) .. " ms")
    -- Every slot is taken, and one request waits on the channel unread:
    -- the serving goes on past a look, until the relay ends.
    assert(Clock.sleep(Clock.ms(1100)))
    assert(not serving:has_ended(), "the serving ended while its relay lives")
    assert(relay:close())
    assert(serving:join(Clock.seconds(2)))
    release:notify_all()
    -- An ask unanswered waits until its deadline: its relay would be gone.
    for _, task in ipairs(asks) do
      task:cancel()
    end
    assert(starter:close())
  end)
end

--- A malformed request is answered `no`, and the end closed; the starter
--- goes on serving.
local function test_a_malformed_request_is_refused()
  Poll.run(function()
    local channel = assert(raw.pair())
    local starter, relay = assert(channel[1]), assert(channel[2])
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), function(_: string, _: integer, _: integer): (Stream.Duplex) | (nil, Failure)
        error("a malformed request is not dialled")
      end)
    end)
    local ends = assert(raw.pair())
    local mine, theirs = assert(ends[1]), assert(ends[2])
    -- Held until answered, as Route.ask holds its own (macOS shuts a
    -- socket in flight that no process holds).
    assert(raw.sendfds(relay:fd(), { theirs:fd() }))
    local _, _ = require("cosmic.sys").write(mine:fd(), "db 99999 1\n")
    assert(Poll.readable(mine:fd(), Clock.seconds(5)))
    local answer = ""
    while not answer:find("\n", 1, true) do
      assert(Poll.readable(mine:fd(), Clock.seconds(5)))
      local data = require("cosmic.sys").read(mine:fd(), 100)
      if data == nil or data == "" then break end
      answer = answer .. data
    end
    assert(answer == "no route: the request is malformed\n", answer)
    assert(theirs:close())
    assert(mine:close())
    assert(relay:close())
    assert(serving:join(Clock.seconds(30)))
    assert(starter:close())
  end)
end

--- An end the relay left blocking, which sends nothing, holds no thread:
--- the starter waits on it as on any, and answers the next request; a
--- descriptor that is no Unix stream socket (a pipe's end) is closed
--- unanswered. Once the channel ends, every connection carried is
--- closed.
local function test_a_blocking_or_foreign_end_holds_nothing()
  Poll.run(function()
    local listener, server = echo_server()
    local channel = assert(raw.pair())
    local starter, relay = assert(channel[1]), assert(channel[2])
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), function(_: string, _: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
        return connected(listener.address, timeout_ns)
      end)
    end)
    local held = assert(raw.pair())
    local silent, blocking = assert(held[1]), assert(held[2])
    assert(sys.set_nonblocking(blocking:fd(), false))
    assert(raw.sendfds(relay:fd(), { blocking:fd() }))
    local pipe = assert(sys.pipe())
    assert(sys.set_nonblocking(pipe.reader, true))
    assert(raw.sendfds(relay:fd(), { pipe.writer }))
    local conn = Connection.new(assert(Route.ask(relay:fd(), "db", 5432, Clock.seconds(5))), nil)
    assert(conn:write("ping"))
    assert(exactly(conn, 4) == "ping")
    -- The starter took the blocking end before the request after it.
    assert(blocking:close())
    -- The pipe's end was closed: its reader sees the end.
    assert(sys.close(pipe.writer))
    assert(Poll.readable(pipe.reader, Clock.seconds(5)))
    assert(sys.read(pipe.reader, 1) == "")
    assert(sys.close(pipe.reader))
    -- The relay ends: the carried connection is closed with the serving.
    assert(relay:close())
    assert(serving:join(Clock.seconds(30)))
    conn:set_timeout(Clock.seconds(5))
    assert(conn:read(1) == false, "the starter closed what it carried")
    local _, _ = conn:close()
    assert(silent:close())
    assert(starter:close())
    server:cancel()
    assert(listener:close())
  end)
end

--- A routed connection outlives the dial's timeout: the time a dial was
--- given holds the connecting alone, not each later read.
local function test_a_routed_connection_idles_past_the_dial_timeout()
  local _time <close> = Testing.hold()
  Poll.run(function()
    local listener, server = echo_server()
    local channel = assert(raw.pair())
    local starter, relay = assert(channel[1]), assert(channel[2])
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), function(_: string, _: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
        return connected(listener.address, timeout_ns)
      end)
    end)
    local conn = Connection.new(assert(Route.ask(relay:fd(), "db.tail1234.ts.net", 5432, Clock.ms(200))), nil)
    assert(Clock.sleep(Clock.ms(600)))
    assert(conn:write("late"))
    assert(exactly(conn, 4) == "late")
    local _, _ = conn:close()
    assert(relay:close())
    assert(serving:join(Clock.seconds(2)))
    assert(starter:close())
    server:cancel()
    assert(listener:close())
  end)
end

--- An end in flight outlives the kernel's sweep of descriptors in
--- flight: the relay holds it until the starter answers. macOS shuts a
--- socket that a message carries and no process holds, once any closed
--- unix socket starts that sweep; here the starter takes the end only
--- after many sockets were closed. Only macOS has such a sweep, run
--- when it will, so there the old fault showed often, not every time.
local function test_an_end_in_flight_outlives_a_sweep()
  Poll.run(function()
    local listener, server = echo_server()
    local channel = assert(raw.pair())
    local starter, relay = assert(channel[1]), assert(channel[2])
    local asked: raw.Socket? = nil
    local asked_why = ""
    local asking = Poll.spawn(function()
      asked, asked_why = Route.ask(relay:fd(), "db", 5432, Clock.seconds(5))
    end)
    -- The request is sent before the starter serves: churn closes.
    assert(Clock.sleep(Clock.ms(20)))
    for _ = 1, 32 do
      local churn = assert(raw.pair())
      assert(assert(churn[1]):close())
      assert(assert(churn[2]):close())
    end
    assert(Clock.sleep(Clock.ms(100)))
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), function(_: string, _: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
        return connected(listener.address, timeout_ns)
      end)
    end)
    assert(asking:join())
    assert(asked ~= nil, asked_why)
    local conn = Connection.new(asked!, nil)
    assert(conn:write("swept"))
    assert(exactly(conn, 5) == "swept")
    local _, _ = conn:close()
    assert(relay:close())
    assert(serving:join(Clock.seconds(30)))
    assert(starter:close())
    server:cancel()
    assert(listener:close())
  end)
end

--- Traffic one way keeps both: a download longer than the idle time, whose
--- client sends nothing, is not half-closed; a connection with none either
--- way is closed.
local function test_a_one_way_transfer_outlives_the_idle_time()
  local _time <close> = Testing.hold()
  Poll.run(function()
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local ended_after = -1
    local sent = 0
    local server = Poll.spawn(function()
      local conn = assert(listener:accept())
      local reading = Poll.spawn(function()
        local _, _ = conn:read()
        ended_after = sent
      end)
      for _ = 1, 40 do
        assert(Clock.sleep(Clock.ms(50)))
        assert(conn:write("."))
        sent = sent + 1
      end
      assert(reading:join())
      local _, _ = conn:close()
    end)
    local channel = assert(raw.pair())
    local starter, relay = assert(channel[1]), assert(channel[2])
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), function(_: string, _: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
        return connected(listener.address, timeout_ns)
      end, Clock.ms(1500))
    end)
    local conn = Connection.new(assert(Route.ask(relay:fd(), "db", 5432, Clock.seconds(5))), Clock.seconds(20))
    assert(exactly(conn, 40) == ("."):rep(40))
    local idle_since = Clock.monotonic_ns()
    local last = conn:read()
    assert(last == false, "an idle connection is closed")
    local idle = Clock.monotonic_ns() - idle_since
    assert(idle >= Clock.ms(1400) and idle < Clock.seconds(4), "closed after " .. tostring(idle // Clock.ms(1)) .. " ms")
    assert(server:join())
    assert(ended_after == 40, "the client's side was ended after " .. tostring(ended_after) .. " of 40")
    local _, _ = conn:close()
    assert(relay:close())
    assert(serving:join(Clock.seconds(2)))
    assert(starter:close())
    assert(listener:close())
  end)
end

--- A question reaches the starter as one exact host and port, and its
--- answer the relay; what raises, what is no host and port, and a starter
--- that answers none are a no.
local function test_a_question_is_answered_by_the_starter()
  Poll.run(function()
    local pair = assert(raw.pair())
    local starter, relay = assert(pair[1]), assert(pair[2])
    local asked: mut {string} = {}
    local function no_dial(_: string, _: integer, _: integer): (Stream.Duplex) | (nil, Failure)
      return nil, Failure.new("dialled")
    end
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), no_dial, nil, nil, function(host: string, port: integer): Route.Approval?
        local seen = host .. " " .. tostring(port)
        asked[#asked + 1] = seen
        if host == "raises.test" then error("a word of the starter's") end
        return if host == "run.test" then "run" elseif host == "no.test" then nil else "once" end
      end)
    end)
    local function says(host: string, port: integer): string
      local approval, why = Route.approval(relay:fd(), host, port, Clock.seconds(5))
      return (approval or "no") .. " " .. why
    end
    assert(says("once.test", 443) == "once " and says("run.test", 443) == "run " and says("::1", 80) == "once ")
    assert(says("no.test", 443) == "no refused", says("no.test", 443))
    assert(says("raises.test", 443) == "no the question failed", says("raises.test", 443))
    local before = #asked
    for _, host in ipairs({ "*", "a\27[2J.test", "UPPER.test", "[::1]", "a:b" }) do
      assert(says(host, 443):find("^no "), host)
    end
    assert(says("a.test", 0):find("^no "))
    assert(#asked == before, table.concat(asked, ","))
    -- A dial is still a dial, of a host named as the question's first word too.
    local none, why = Route.ask(relay:fd(), "ask", 80, Clock.seconds(5))
    assert(none == nil and why == "the starter made no connection", why)
    assert(relay:close())
    assert(serving:join(Clock.seconds(30)))
    assert(starter:close())
    local other = assert(raw.pair())
    local silent, asks = assert(other[1]), assert(other[2])
    local mute = Poll.spawn(function() Route.serve(silent:fd(), no_dial) end)
    local approval, refused = Route.approval(asks:fd(), "a.test", 443, Clock.seconds(5))
    assert(approval == nil and refused == "route: nothing is asked here", refused)
    assert(asks:close())
    assert(mute:join(Clock.seconds(30)))
    assert(silent:close())
  end)
end

--- A question nobody answers is cancelled when its time is over and when
--- the relay takes it back, with the channel still open.
local function test_a_question_is_cancelled()
  local _time <close> = Testing.hold()
  Poll.run(function()
    local pair = assert(raw.pair())
    local starter, relay = assert(pair[1]), assert(pair[2])
    local began, cancelled = 0, 0
    local serving = Poll.spawn(function()
      Route.serve(starter:fd(), function(_: string, _: integer, _: integer): (Stream.Duplex) | (nil, Failure)
        return nil, Failure.new("dialled")
      end, nil, nil, function(_: string, _: integer): Route.Approval?
        began = began + 1
        local _, why = Poll.notifier():wait()
        if why ~= nil and why.kind == "cancelled" then cancelled = cancelled + 1 end
        return "run"
      end)
    end)
    local approval, why = Route.approval(relay:fd(), "a.test", 443, Clock.seconds(5))
    assert(approval == nil and why == Poll.TIMEOUT, why)
    assert(began == 1)
    local left = Poll.spawn(function()
      local _, _ = Route.approval(relay:fd(), "a.test", 443)
    end)
    while began < 2 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    left:cancel()
    assert(left:join())
    while cancelled < 2 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    -- And when the relay ends with one open, which holds the run no longer.
    local last = Poll.spawn(function()
      local _, _ = Route.approval(relay:fd(), "a.test", 443)
    end)
    while began < 3 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(raw.shutdown(relay:fd(), "both"))
    assert(serving:join())
    while cancelled < 3 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(last:join())
    assert(relay:close())
    assert(starter:close())
  end)
end

--- A serving cancelled at any turn of a question ends without a raise that
--- would end the starter's run.
local function test_a_serving_that_ends_as_a_question_begins_raises_nothing()
  for turns = 0, 12 do
    Poll.run(function()
      local pair = assert(raw.pair())
      local starter, relay = assert(pair[1]), assert(pair[2])
      local serving = Poll.spawn(function()
        Route.serve(starter:fd(), function(_: string, _: integer, _: integer): (Stream.Duplex) | (nil, Failure)
          return nil, Failure.new("dialled")
        end, nil, nil, function(_: string, _: integer): Route.Approval?
          local _, _ = Poll.notifier():wait()
          return nil
        end)
      end)
      local asking = Poll.spawn(function()
        local _, _ = Route.approval(relay:fd(), "a.test", 443, Clock.seconds(5))
      end)
      for _ = 1, turns do
        assert(Clock.sleep(0))
      end
      serving:cancel()
      assert(serving:join())
      asking:cancel()
      assert(asking:join())
      assert(starter:close())
      assert(relay:close())
    end)
  end
end
