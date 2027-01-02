local Signal = require("cosmic.signal")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")
local sys = require("cosmic.sys")
local raw = require("internal.cosmic.socket")
local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")

--- Each listener here is on the worker's own loopback, and 127.0.0.2 is
--- where [`unanswered_or_skip`] looks for an address nothing responds at.
Test.policy{ loopback = { "127.0.0.1", "127.0.0.2" } }

local function test_a_tcp_listener_at_port_zero_names_the_port_it_has()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local address = server.address
  assert(address.kind == "tcp" and address.host == "127.0.0.1", address.host)
  local listening = assert(address.port)
  assert(listening > 0 and listening <= 65535, tostring(listening))
  local client <close> = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
  local accepted <close> = assert(server:accept())
  assert(client:write("ping"))
  assert(client:shutdown("write"))
  assert(assert(Stream.read_all(accepted)) == "ping")
  assert(accepted:write("pong"))
  assert(accepted:close())
  assert(assert(Stream.read_all(client)) == "pong")
end

--- A TCP listener's `address` is built again by [`Net.tcp`]: the host as
--- given and the port the kernel chose, with no field of a unix one.
local function test_a_tcp_listeners_address_is_built_again_from_its_host_and_port()
  local given = { kind = "tcp", host = "127.0.0.1", port = 0, path = "unused" }
  local server <close> = assert(Net.listen(given))
  local address = server.address
  assert(address.kind == "tcp" and address.host == "127.0.0.1" and assert(address.port) > 0)
  assert(address.path == nil, "a field past the kind's own was kept")
  assert(address ~= given, "the listener holds the caller's table")
end

--- A port one listener holds is not another's; once it closes, nothing
--- listens there, and connecting is refused.
local function test_a_port_held_is_refused_and_one_closed_refuses()
  local server = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(server.address.port)
  local again, taken = Net.listen(Net.tcp("127.0.0.1", port))
  assert(again == nil and tostring(taken) == "127.0.0.1:" .. tostring(port) .. ": Address in use", taken)
  assert(server:close())
  local conn, why = Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(5) })
  assert(conn == nil and tostring(why) == "127.0.0.1:" .. tostring(port) .. ": Connection refused", why)
  assert(why.errno == sys.ECONNREFUSED, why)
end

--- Connections of a listener that closed hold its port no longer than another listener wants it, but one that listens
--- on every address holds each.
local function test_a_port_that_only_connections_hold_is_taken_again()
  local first = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local address = first.address
  local client <close> = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
  local accepted = assert(first:accept())
  local open <close> = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
  local _held <close> = assert(first:accept())
  assert(accepted:close())
  assert(first:close())
  local second <close> = assert(Net.listen(address, { timeout_ns = Clock.seconds(5) }))
  local again <close> = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
  local taken <close> = assert(second:accept())
  assert(taken:write("two"))
  assert(taken:shutdown("write"))
  assert(assert(Stream.read_all(again)) == "two")
  assert(client:read() == false)
  assert(open:close())
end

local function test_a_port_held_on_every_address_is_refused_on_one()
  local every <close> = assert(Net.listen(Net.tcp("0.0.0.0", 0)))
  local port = assert(every.address.port)
  local one, why = Net.listen(Net.tcp("127.0.0.1", port))
  assert(one == nil and sys.errno_name(why.errno) == "EADDRINUSE", tostring(why))
end

--- A host is a numeric address: a name is refused, saying so, and a
--- port out of range is no address at all.
local function test_a_host_that_is_no_address_is_refused()
  local conn, why = Net.connect(Net.tcp("localhost", 80))
  assert(conn == nil and tostring(why):find("localhost:80: Invalid argument (not a numeric", 1,
    true) == 1, why)
  local server, listen_why = Net.listen(Net.tcp("::zz", 0))
  assert(server == nil and tostring(listen_why):find("[::zz]:0: Invalid argument", 1, true) == 1,
    listen_why)
  local nul, nul_why = Net.connect(Net.tcp("127.0.0.1\0junk", 1))
  assert(nul == nil and tostring(nul_why):find("Invalid argument", 1, true) ~= nil, nul_why)
  Test.raises(function() local _, _ = Net.connect(Net.tcp("127.0.0.1", 65536)) end)
  Test.raises(function() local _, _ = Net.connect(Net.tcp("127.0.0.1", -1)) end)
  local no_host: Net.Address = { kind = "tcp", port = 1 }
  Test.raises(function() local _, _ = Net.connect(no_host) end)
end

--- The words of a failure `why` at `address`.
local function at(address: Net.Address, why: string): string
  return assert(address.host) .. ":" .. tostring(assert(address.port)) .. ": " .. why
end

--- How many connections [`full_backlog`] asks of a listener that queues
--- one.
local ASKED <const> = 16

--- What a connection the kernel reset says.
local RESET <const> = "Connection reset by peer"

--- A TCP listener whose backlog is full, no one accepting, and what a
--- connection past it met: [`Poll.TIMEOUT`] where it was left waiting,
--- which Linux must, or `RESET`, whether it failed so or was made and
--- then read so. `held` gets a closer for the listener and for each
--- connection made.
local function full_backlog(held: mut {function()}): Net.Address, string
  local server = assert(Net.listen(Net.tcp("127.0.0.1", 0), { backlog = 1 }))
  held[#held + 1] = function() assert(server:close()) end
  local why = ""
  local last: Net.Conn? = nil
  for _ = 1, ASKED do
    local conn, trouble = Net.connect(server.address, { timeout_ns = Clock.ms(50) })
    if conn == nil then
      why = tostring(trouble)
      break
    end
    -- A connection the kernel reset may say so again as it closes.
    held[#held + 1] = function() local _, _ = conn:close() end
    last = conn
  end
  if why == "" then
    -- Every one was made: a kernel that replies past the backlog made
    -- the last and reset it, which reading it tells from one queued.
    local made = assert(last)
    made:set_timeout(Clock.seconds(5))
    local data, trouble = made:read()
    assert(data == nil and tostring(trouble) == RESET,
      "a backlog of 1 took " .. tostring(ASKED) .. " connections: reading the last, " .. tostring(data) .. " " .. tostring(trouble))
    why = at(server.address, RESET)
  end
  assert(why == at(server.address, Poll.TIMEOUT) or why == at(server.address, RESET), why)
  if assert(sys.uname()).sysname == "Linux" then
    assert(why == at(server.address, Poll.TIMEOUT), why)
  end
  return server.address, why
end

--- A TCP address where a connection gets no reply, so that
--- connecting waits: a listener whose backlog is full where the kernel
--- drops what comes past it (Linux, macOS 15.8), and 127.0.0.2 where
--- the kernel resets that instead (macOS 27.2) and drops what is sent
--- to a loopback address the host does not have. `held` gets the
--- closers of what [`full_backlog`] opened. Skips where neither leaves a
--- connection waiting.
local function unanswered_or_skip(held: mut {function()}): Net.Address
  local full, why = full_backlog(held)
  if why == at(full, Poll.TIMEOUT) then return full end
  local absent = Net.tcp("127.0.0.2", assert(full.port))
  local conn, trouble = Net.connect(absent, { timeout_ns = Clock.ms(50) })
  if tostring(trouble) == at(absent, Poll.TIMEOUT) then return absent end
  if conn ~= nil then assert(conn:close()) end
  for _, close in ipairs(held) do
    close()
  end
  Test.skip("no connection is left waiting here: a full backlog resets one, and 127.0.0.2 answers " ..
      (if conn ~= nil then "by taking it" else tostring(trouble) end))
  return absent
end

--- A connection past a TCP listener's full backlog is not taken: it
--- waits as long as its timeout, as Linux has it, or, where the kernel
--- replies to it (macOS 27.2), is reset: it fails so, or is made and
--- its first read fails so.
local function test_a_connection_to_a_full_backlog_waits_or_is_reset()
  local held: mut {function()} = {}
  local full, why = full_backlog(held)
  if why == at(full, RESET) then
    for _ = 1, 32 do
      local conn, trouble = Net.connect(full, { timeout_ns = Clock.seconds(5) })
      if conn == nil then
        assert(tostring(trouble) == at(full, RESET), trouble)
      else
        local data, read_why = conn:read()
        local _, _ = conn:close()
        assert(data == nil and tostring(read_why) == RESET, tostring(data) .. " " .. tostring(read_why))
      end
    end
  end
  for _, close in ipairs(held) do
    close()
  end
end

--- A connection nothing replies to waits as long as its timeout, or
--- until a guard catches a signal.
local function test_an_unanswered_connection_times_out_or_is_interrupted()
  local held: mut {function()} = {}
  local silent = unanswered_or_skip(held)
  local began = Clock.monotonic_ns()
  local late, why = Net.connect(silent, { timeout_ns = Clock.ms(50) })
  assert(late == nil and tostring(why) == at(silent, Poll.TIMEOUT), why)
  assert(Clock.monotonic_ns() - began >= Clock.ms(50), "it failed before its time ran out")
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  local conn, interrupted = Net.connect(silent)
  assert(assert(guard:release()) == sys.SIGINT)
  assert(conn == nil and tostring(interrupted) == at(silent, "interrupted"), interrupted)
  for _, close in ipairs(held) do
    close()
  end
end

--- In a task, a TCP connection waits to be made through the run: the
--- other tasks go on while one waits on a connection nothing replies
--- to, until its time runs out. One that is refused says so.
local function test_in_a_run_a_tcp_connect_waits_through_the_run()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local held: mut {function()} = {}
  local silent = unanswered_or_skip(held)
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local ticks: integer = 0
  local ticks_at_end: integer = -1
  local why: string = ""
  Poll.run(function()
    local first = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    held[#held + 1] = function() assert(first:close()) end
    local accepted = assert(server:accept())
    held[#held + 1] = function() assert(accepted:close()) end
    local waiting = Poll.spawn(function()
      local conn, trouble = Net.connect(silent, { timeout_ns = Clock.ms(200) })
      if conn ~= nil then assert(conn:close()) end
      why = tostring(trouble)
      ticks_at_end = ticks
    end)
    while ticks_at_end < 0 do
      assert(Clock.sleep(Clock.ms(5)))
      ticks = ticks + 1
    end
    assert(waiting:join())
  end)
  for _, close in ipairs(held) do
    close()
  end
  assert(why == at(silent, Poll.TIMEOUT), why)
  assert(ticks_at_end > 0, "no other task ran while a connection waited")
  local port = assert(server.address.port)
  assert(server:close())
  local refused: Net.Conn? = nil
  Poll.run(function()
    local refused_got, why_failure = Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(5) })
    refused, why = refused_got, if refused_got == nil then tostring(why_failure) else "" end
  end)
  assert(refused == nil and why == "127.0.0.1:" .. tostring(port) .. ": Connection refused", why)
end

--- One protocol serves every listener, a TCP one and a unix one alike,
--- and on_ready is told the port the kernel chose for one at port 0.
local function test_a_server_names_what_it_bound_and_serves_every_listener(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local bound = {} as {Net.Address} -- checked: cast_refused, literal_needs_type
  local answers: mut {string} = {}
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0), Net.unix(tmp .. "/s.sock") },
    serve = function(conn: Net.Conn)
      local line = Test.line(Stream.lines(conn))
      assert(conn:write(line:upper() .. "\n"))
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      bound = addresses
      assert(server.addresses == addresses)
      for _, address in ipairs(addresses) do
        local conn <close> = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
        assert(conn:write(address.kind .. "\n"))
        local appended = Test.line(Stream.lines(conn))
        answers[#answers + 1] = appended
      end
      server:stop()
    end,
  })
  assert(bound[1]!.kind == "tcp" and bound[1]!.host == "127.0.0.1", bound[1]!.host)
  local first_port = assert(bound[1]!.port)
  assert(first_port > 0 and first_port <= 65535, tostring(first_port))
  assert(bound[2]!.kind == "unix" and bound[2]!.path == tmp .. "/s.sock", bound[2]!.path)
  assert(table.concat(answers, ",") == "TCP,UNIX", table.concat(answers, ","))
end

--- The same for two TCP listeners, which need no socket file.
local function test_a_server_names_what_it_bound_and_serves_two_tcp_listeners()
  local bound = {} as {Net.Address} -- checked: cast_refused, literal_needs_type
  local answers: mut {string} = {}
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0), Net.tcp("127.0.0.1", 0) },
    serve = function(conn: Net.Conn)
      local line = Test.line(Stream.lines(conn))
      assert(conn:write(line:upper() .. "\n"))
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      bound = addresses
      assert(server.addresses == addresses)
      for _, address in ipairs(addresses) do
        local conn <close> = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
        assert(conn:write(address.kind .. "\n"))
        local appended = Test.line(Stream.lines(conn))
        answers[#answers + 1] = appended
      end
      server:stop()
    end,
  })
  for i = 1, 2 do
    assert(bound[i]!.kind == "tcp" and bound[i]!.host == "127.0.0.1", bound[i]!.host)
    local listening = assert(bound[i]!.port)
    assert(listening > 0 and listening <= 65535, tostring(listening))
  end
  assert(bound[1]!.port ~= bound[2]!.port)
  assert(table.concat(answers, ",") == "TCP,TCP", table.concat(answers, ","))
end

--- `write_span` sends bytes `from` through `to` of a string, the empty
--- span included, and raises at a span outside it.
local function test_write_span_sends_a_span_of_a_string()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  local accepted <close> = assert(server:accept())
  assert(client:write_span("abcdef", 2, 4))
  assert(client:write_span("abcdef", 4, 3))
  assert(client:write_span("abcdef", 6, 6))
  Test.raises(function() local _, _ = client:write_span("abcdef", 0, 2) end, "span")
  Test.raises(function() local _, _ = client:write_span("abcdef", 3, 7) end, "span")
  Test.raises(function() local _, _ = client:write_span("abcdef", 4, 2) end, "span")
  assert(client:shutdown("write"))
  local got = assert(Stream.read_all(accepted))
  assert(got == "bcdf", got)
end

--- A connection the peer reset fails its read with the errno, and every
--- later read with the same failure; a write then fails with its own.
local function test_a_reset_connection_keeps_the_errno()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  local accepted <close> = assert(server:accept())
  assert(raw.reset_on_close(accepted.fd))
  assert(accepted:close())
  local data, why = client:read()
  assert(data == nil and why.kind == "system" and sys.errno_name(why.errno) == "ECONNRESET", tostring(why))
  assert(tostring(why) == RESET, tostring(why))
  local again, again_why = client:read()
  assert(again == nil and again_why == why, tostring(again_why))
  local wrote, unsent = client:write("more")
  assert(not wrote and unsent.kind == "system" and sys.errno_name(unsent.errno) == "EPIPE", tostring(unsent))
end
