--- [`Net.dial`]: a host name looked up and its addresses raced, as
--- RFC 8305's Happy Eyeballs does.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

--- Each listener here is on the worker's own loopback; ::1 fails at
--- once wherever nothing listens there (refused, or no IPv6 at all),
--- where 127.0.0.2 would go unanswered on macOS, which lacks it. 127.0.0.2 is a
--- second address of it, at the same port as one at 127.0.0.1.
Test.policy{ loopback = { "127.0.0.1", "127.0.0.2" } }

--- Closes what `held` holds.
local function close_all(held: {function()})
  for _, close in ipairs(held) do
    close()
  end
end

--- A listener at 127.0.0.1 whose backlog is full, no one accepting, so
--- that a connection to it gets no reply, as Linux leaves one; `held`
--- gets the closers of what it opened. Skips where the kernel resets
--- such a connection instead (macOS).
local function silent_or_skip(held: mut {function()}): Net.Address
  if assert(sys.uname()).sysname ~= "Linux" then
    Test.skip("only Linux leaves a connection past a full backlog unanswered")
  end
  local server = assert(Net.listen(Net.tcp("127.0.0.1", 0), { backlog = 1 }))
  held[#held + 1] = function() assert(server:close()) end
  for _ = 1, 16 do
    local conn, why = Net.connect(server.address, { timeout_ns = Clock.ms(50) })
    if conn == nil then
      if why.message:find(Poll.TIMEOUT, 1, true) ~= nil then return server.address end
      break
    end
    held[#held + 1] = function() local _, _ = conn:close() end
  end
  close_all(held)
  Test.skip("this kernel answers a connection past a full backlog (tcp_abort_on_overflow, say)")
  return server.address
end

--- An address that does not answer costs one attempt delay, not the
--- timeout: the next address is started beside it and wins.
local function test_an_address_that_does_not_answer_costs_one_attempt_delay()
  local held: mut {function()} = {}
  local silent = silent_or_skip(held)
  local port = assert(silent.port)
  local live <close> = assert(Net.listen(Net.tcp("127.0.0.2", port), { timeout_ns = Clock.seconds(5) }))
  local began = Clock.monotonic_ns()
  local conn <close> = assert(Net.dial("dial.example.test", port, {
    addresses = { "127.0.0.1", "127.0.0.2" }, attempt_delay_ns = Clock.ms(50), timeout_ns = Clock.seconds(20) }))
  local took = Clock.monotonic_ns() - began
  assert(took < Clock.seconds(5), "the dial waited " .. tostring(took // Clock.ms(1)) .. " ms")
  assert(took >= Clock.ms(50), "the second address was started before the attempt delay")
  local accepted <close> = assert(live:accept())
  assert(conn:write("ping"))
  assert(conn:shutdown("write"))
  assert(assert(Stream.read_all(accepted)) == "ping")
  close_all(held)
end

--- An address that refuses starts the next at once, without waiting
--- out the attempt delay. One dial of three may be late: macOS drops a
--- loopback packet now and then under load, and sends it again a second
--- later.
local function test_a_refused_address_starts_the_next_at_once()
  local live <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local port = assert(live.address.port)
  local late = 0
  for _ = 1, 3 do
    local began = Clock.monotonic_ns()
    local conn <close> = assert(Net.dial("dial.example.test", port, {
      addresses = { "::1", "127.0.0.1" }, attempt_delay_ns = Clock.seconds(2), timeout_ns = Clock.seconds(20) }))
    assert(conn:close())
    if Clock.monotonic_ns() - began >= Clock.seconds(1) then late = late + 1 end
    local accepted <close> = assert(live:accept())
    assert(accepted:close())
  end
  assert(late <= 1, tostring(late) .. " of 3 dials waited a second or more")
end

--- A name is looked up, here in a hosts file, and dialed.
local function test_a_name_is_looked_up_and_dialed(tmp: string)
  local hosts = tmp .. "/hosts"
  assert(Fs.write(hosts, "127.0.0.1 dial.example.test\n"))
  local live <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local port = assert(live.address.port)
  local conn <close> = assert(Net.dial("dial.example.test", port,
    { resolve = { hosts_file = hosts }, timeout_ns = Clock.seconds(20) }))
  local accepted <close> = assert(live:accept())
  assert(conn:write("hi"))
  assert(conn:shutdown("write"))
  assert(assert(Stream.read_all(accepted)) == "hi")
  -- A numeric host is its own address.
  local numeric <close> = assert(Net.dial("127.0.0.1", port, { timeout_ns = Clock.seconds(20) }))
  assert(numeric:close())
  local again <close> = assert(live:accept())
  assert(again:close())
end

--- Where every address fails, the failure names the host and port and
--- why each address failed, in the order they were tried: the families
--- in turn from the first address's.
local function test_every_address_failing_names_each_in_the_order_tried()
  local closed = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(closed.address.port)
  assert(closed:close())
  local conn, why = Net.dial("dial.example.test", port,
    { addresses = { "::1", "127.0.0.1" }, timeout_ns = Clock.seconds(20) })
  assert(conn == nil and why.kind == "other", tostring(why))
  local p = tostring(port)
  local prefix = "dial.example.test:" .. p .. ": ::1: "
  local suffix = "; 127.0.0.1: Connection refused"
  assert(why.message:sub(1, #prefix) == prefix and why.message:sub(-#suffix) == suffix, why.message)
end

--- A dial that runs out of time fails "timeout", and outside a task one
--- ends once a guard catches a signal.
local function test_a_dial_times_out_or_is_interrupted()
  local held: mut {function()} = {}
  local silent = silent_or_skip(held)
  local port = assert(silent.port)
  local began = Clock.monotonic_ns()
  local conn, why = Net.dial("127.0.0.1", port, { timeout_ns = Clock.ms(100) })
  assert(conn == nil and why.kind == "timeout", tostring(why))
  assert(why.message == "127.0.0.1:" .. tostring(port) .. ": " .. Poll.TIMEOUT, why.message)
  assert(Clock.monotonic_ns() - began >= Clock.ms(100), "it failed before its time ran out")
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  local late, interrupted = Net.dial("127.0.0.1", port)
  assert(assert(guard:release()) == sys.SIGINT)
  assert(late == nil and interrupted.kind == "cancelled" and
      interrupted.message == "127.0.0.1:" .. tostring(port) .. ": interrupted", tostring(interrupted))
  close_all(held)
end

--- In a task, a dial waits through the run: another task goes on while
--- the first address goes unanswered.
local function test_in_a_run_a_dial_waits_through_the_run()
  local held: mut {function()} = {}
  local silent = silent_or_skip(held)
  local port = assert(silent.port)
  local live <close> = assert(Net.listen(Net.tcp("127.0.0.2", port), { timeout_ns = Clock.seconds(5) }))
  local order: mut {string} = {}
  Poll.run(function()
    local dialer = Poll.spawn(function()
      local conn <close> = assert(Net.dial("dial.example.test", port, {
        addresses = { "127.0.0.1", "127.0.0.2" }, attempt_delay_ns = Clock.ms(100), timeout_ns = Clock.seconds(20) }))
      assert(conn:close())
      order[#order + 1] = "dialed"
    end)
    local other = Poll.spawn(function()
      order[#order + 1] = "other"
    end)
    assert(other:join())
    assert(dialer:join())
  end)
  assert(table.concat(order, ",") == "other,dialed", table.concat(order, ","))
  local accepted <close> = assert(live:accept())
  assert(accepted:close())
  close_all(held)
end

--- One call [`Net.dial`] cannot take, and the words it raises with.
local record Refused
  port: integer
  words: string
  delay?: integer
  addresses?: {string}
end

--- What [`Net.dial`] cannot take raises, naming it.
local function test_a_bad_port_delay_or_address_raises()
  local none: {string} = {}
  local cases: {Refused} = {
    { port = 0, words = "net: port must be an integer from 1 to 65535" },
    { port = 80, delay = Clock.ms(1), words = "opts.attempt_delay_ns must be nil or an integer" },
    { port = 80, addresses = none, words = "opts.addresses must be nil or a list of one address or more" },
    { port = 80, addresses = { "example.com" }, words = "opts.addresses[1] must be a numeric IPv4 or IPv6 address" },
  }
  for _, case in ipairs(cases) do
    local ok, err = pcall(function()
      local _, _ = Net.dial("example.com", case.port, { attempt_delay_ns = case.delay, addresses = case.addresses })
    end)
    assert(not ok and tostring(err):find(case.words, 1, true) ~= nil, tostring(err))
  end
end

--- The families are taken in turn from the first address's, each in
--- the order given, as RFC 8305 orders them: the failure lists them as
--- they were tried. IPv6 is unreachable or refuses here, either of
--- which fails its attempt.
local function test_the_families_are_tried_in_turn()
  local closed = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(closed.address.port)
  assert(closed:close())
  local conn, why = Net.dial("dial.example.test", port,
    { addresses = { "127.0.0.1", "127.0.0.1", "::1" }, timeout_ns = Clock.seconds(20) })
  assert(conn == nil, "a connection was made")
  local p = tostring(port)
  local first, second, third = why.message:match("^dial%.example%.test:" .. p .. ": ([^:]+): [^;]+; (::1): [^;]+; ([^:]+): ")
  assert(first == "127.0.0.1" and second == "::1" and third == "127.0.0.1", why.message)
end

--- With no timeout, the attempt delay running out is no failure: the
--- next address is started and wins.
local function test_with_no_timeout_the_next_address_still_wins()
  local held: mut {function()} = {}
  local silent = silent_or_skip(held)
  local port = assert(silent.port)
  local live <close> = assert(Net.listen(Net.tcp("127.0.0.2", port), { timeout_ns = Clock.seconds(5) }))
  local conn, why = Net.dial("dial.example.test", port,
    { addresses = { "127.0.0.1", "127.0.0.2" }, attempt_delay_ns = Clock.ms(20) })
  assert(conn ~= nil, tostring(why))
  assert(conn:close())
  local accepted <close> = assert(live:accept())
  assert(accepted:close())
  close_all(held)
end

--- `connect_ns` bounds the lookup and the race in place of `timeout_ns`.
local function test_connect_ns_bounds_the_race()
  local held: mut {function()} = {}
  local silent = silent_or_skip(held)
  local port = assert(silent.port)
  local began = Clock.monotonic_ns()
  local conn, why = Net.dial("127.0.0.1", port, { timeout_ns = Clock.seconds(30), connect_ns = Clock.ms(100) })
  assert(conn == nil and why.kind == "timeout", tostring(why))
  assert(Clock.monotonic_ns() - began < Clock.seconds(10), "connect_ns did not bound the race")
  close_all(held)
end

--- How many descriptors this process holds.
local function descriptors(): integer
  return #assert(Fs.list("/proc/self/fd"))
end

--- A host of many silent addresses holds a bounded number of sockets,
--- one that answers after them all is still reached, and none gives its
--- place up before it has had 2 seconds.
local function test_silent_addresses_hold_a_bounded_number_of_sockets()
  local held: mut {function()} = {}
  local silent = silent_or_skip(held)
  local port = assert(silent.port)
  local addresses: mut {string} = {}
  for _ = 1, 12 do
    addresses[#addresses + 1] = "127.0.0.1"
  end
  addresses[#addresses + 1] = "127.0.0.2"
  local _server <close> = assert(Net.listen(Net.tcp("127.0.0.2", port)))
  local most, took = 0, 0
  Poll.run(function()
    local before = descriptors()
    local finished = false
    local dialing = Poll.spawn(function()
      local began = Clock.monotonic_ns()
      local conn <close> = assert(Net.dial("silent.test", port,
        { addresses = addresses, attempt_delay_ns = Clock.ms(10), timeout_ns = Clock.seconds(30) }))
      took = Clock.monotonic_ns() - began
      finished = true
      assert(assert(conn:peer()).host == "127.0.0.2")
    end)
    local began = Clock.monotonic_ns()
    while not finished and Clock.monotonic_ns() - began < Clock.seconds(30) do
      most = math.max(most, descriptors() - before)
      assert(Clock.sleep(Clock.ms(5)))
    end
    assert(dialing:join())
  end)
  close_all(held)
  assert(most >= 8 and most <= 10, tostring(most) .. " descriptors held by one dial")
  assert(took >= Clock.seconds(2), "an attempt was given up before its time")
end
