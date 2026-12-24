--- The raw `lookup` and its `Lookup` (core/socket.h): stepped by hand,
--- the way internal/cosmic/relay_resolv.tl runs one, against a hosts file
--- and a name server that never responds.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy{ loopback = { "127.0.0.1" } }

local socket = require("internal.cosmic.socket")

local function test_a_hosts_entry_and_a_numeric_address_answer_without_a_socket(tmp: string)
  local hosts = tmp .. "/hosts"
  assert(Fs.write(hosts, "192.0.2.1 a.example.test\n"))
  local lookup <close> = assert(socket.lookup("a.example.test", 1000, nil, hosts))
  local done, fds, events, timer = lookup:step(nil, nil)
  assert(done and #fds == 0 and #events == 0 and timer == -1)
  local found = assert(lookup:result())
  local entry = found[1]
  assert(#found == 1 and entry ~= nil and entry.address == "192.0.2.1" and entry.family == "ipv4")
  local literal <close> = assert(socket.lookup("2001:db8::1", 1000, nil, nil))
  assert(literal:step(nil, nil))
  local literal_entry = assert(assert(literal:result())[1], "a numeric address answers")
  assert(literal_entry.address == "2001:db8::1")
end

local function test_a_lookup_not_done_has_no_answer_and_a_closed_one_raises(tmp: string)
  local hosts = tmp .. "/hosts"
  assert(Fs.write(hosts, ""))
  -- A socket nothing reads: the query is sent and never gets a response.
  local silent <close> = assert(socket.datagram({ kind = "udp", host = "127.0.0.1", port = 0 }))
  local port = assert(assert(socket.bound(silent:fd())).port)
  local lookup = assert(socket.lookup("pending.example.test", 1000, "127.0.0.1:" .. tostring(port), hosts))
  local done, fds, events = lookup:step(nil, nil)
  assert(not done and #fds == #events)
  local none, _, errno = lookup:result()
  assert(none == nil and errno == socket.ETIMEDOUT)
  assert(not pcall(lookup.step, lookup, {}, nil)) -- checked: overload_none
  assert(not pcall(lookup.step, lookup, {}, { 1 })) -- checked: overload_none
  assert(lookup:wait(50))
  lookup:close()
  lookup:close()
  assert(not pcall(lookup.step, lookup, nil, nil)) -- checked: overload_none
end

--- A lookup of records pending against a server that never answers: no
--- answer yet, the wrong kind's call raises, and closing it while its
--- query is pending ends it once.
local function test_a_lookup_of_records_answers_only_once_done()
  local silent <close> = assert(socket.datagram({ kind = "udp", host = "127.0.0.1", port = 0 }))
  local port = assert(assert(socket.bound(silent:fd())).port)
  local lookup = assert(socket.lookup("pending.example.test", 1000, "127.0.0.1:" .. tostring(port), nil, nil, 16))
  local done = lookup:step(nil, nil)
  assert(not done)
  local none, _, errno = lookup:answer()
  assert(none == nil and errno == socket.ETIMEDOUT)
  Test.raises(function() local _, _, _ = lookup:result() end, "not addresses")
  local addresses <close> = assert(socket.lookup("localhost", 1000, nil, nil))
  Test.raises(function() local _, _, _ = addresses:answer() end, "not an answer")
  lookup:close()
  lookup:close()
  Test.raises(function() local _, _, _ = lookup:answer() end, "closed")
  Test.raises(function() local _, _, _ = socket.lookup("a.test", 1000, nil, nil, nil, 0) end, "1 to 65535")
  Test.raises(function() local _, _, _ = socket.lookup("a.test", 1000, nil, nil, nil, 65536) end, "1 to 65535")
end

--- One step takes in a bounded part of what is sent from the name server's address, and the next
--- step goes on from there. A step that read until nothing was left would run for as long as the
--- sender is the faster of the two, past the lookup's time and every other task's turn.
local function test_a_step_reads_a_bounded_part_of_a_flood()
  local server <close> = assert(socket.datagram({ kind = "udp", host = "127.0.0.1", port = 0 }))
  local port = assert(assert(socket.bound(server:fd())).port)
  local lookup <close> = assert(socket.lookup("flooded.example.test", 5000, "127.0.0.1:" .. tostring(port), nil, nil, 16))
  local done, fds = lookup:step(nil, nil)
  assert(not done and #fds == 1)
  local asked: socket.Packet? = nil
  while asked == nil do
    asked = socket.recvfrom(server:fd(), 512)
  end
  local query = asked.data
  local id = string.unpack(">I2", query)
  local response = "\x85\x83" .. query:sub(5)
  -- Each has the id of another query, and the most bytes that every system sends in a datagram:
  -- more in all than one step takes. The response comes last.
  for _ = 1, 9 do
    assert(socket.sendto(server:fd(), string.pack(">I2", id ~ 1) .. response .. ("\0"):rep(9000 - #query), asked.address))
  end
  assert(socket.sendto(server:fd(), string.pack(">I2", id) .. response, asked.address))
  done = lookup:step(fds, { 1 })
  assert(not done, "one step read the whole flood")
  local steps = 1
  while not done do
    assert(lookup:wait(1000))
    steps = steps + 1
    assert(steps < 20, "the response was never read")
    done = lookup:step(fds, { 1 })
  end
end

--- A lookup apart asks the families in two queries only where the name is
--- asked as written first, and says when search domains are left unasked.
local function test_a_lookup_apart_says_whether_domains_are_left(tmp: string)
  local hosts = tmp .. "/hosts"
  assert(Fs.write(hosts, "192.0.2.1 a.example.test\n"))
  assert(sys.setenv("LOCALDOMAIN", "corp.example.test"))
  assert(sys.setenv("RES_OPTIONS", "ndots:1"))
  for name, searches in pairs({ ["b.example.test"] = true, ["b.example.test."] = false, ["box"] = false,
      ["a.example.test"] = false }) do
    local lookup <close> = assert(socket.lookup(name, 1000, nil, hosts, false, nil, true))
    assert(lookup:searches() == searches, name)
  end
  local found <close> = assert(socket.lookup("a.example.test", 1000, nil, hosts, false, nil, true))
  local addresses, four, six = found:partial()
  assert(#addresses == 1 and four and six)
  local literal <close> = assert(socket.lookup("::1", 1000, nil, hosts, false, nil, true))
  addresses, four, six = literal:partial()
  assert(#addresses == 1 and four and six)
end
