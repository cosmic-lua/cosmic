--- The raw `lookup` and its `Lookup` (core/socket.h): stepped by hand,
--- the way internal/cosmic/relay_resolv.tl runs one, against a hosts file
--- and a name server that never responds.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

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
