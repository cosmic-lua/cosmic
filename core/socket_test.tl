--- The raw socket table's `Socket`: it owns its descriptor, and a unix
--- listener's socket file, from the moment the call makes them, so one
--- dropped before [`cosmic.net`] has wrapped it leaks neither.

local AllocationFixture = require("internal.build.allocation_fixture")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")
local sys = require("cosmic.sys")
local type _net = require("cosmic.net")
local type raw_socket = require("internal.cosmic.socket")

local raw = require("internal.cosmic.socket")
local socket_fixture = require("internal.build.socket_fixture")

--- A TCP socket refused on the worker's own loopback.
Test.policy{ loopback = { "127.0.0.1" } }

--- Each sample includes the same temporary directory descriptor used
--- to list it. Compare counts in this worker, never a host-wide baseline.
local function descriptor_count(): integer
  local path = if assert(sys.uname()).sysname == "Darwin" then "/dev/fd" else "/proc/self/fd" end
  local count = 0
  for name in pairs((assert(sys.readdir(path)))) do
    if name:match("^%d+$") ~= nil then count = count + 1 end
  end
  return count
end

local function unix(path: string): raw_socket.Address
  return { kind = "unix", path = path }
end

--- A listener on the loopback at a port the kernel chose, for a case that
--- is about the socket and not the socket file.
local function tcp_listener(): raw_socket.Socket
  return (assert(raw.listen({ kind = "tcp", host = "127.0.0.1", port = 0 }, 1)))
end

--- A listener, a connection to it and the one it accepted over the loopback,
--- dropped unclosed, are closed by the collector.
local function test_a_tcp_socket_dropped_unclosed_is_closed_by_the_collector(tmp: string)
  local before = AllocationFixture.next_descriptor(tmp)
  do
    local listener = tcp_listener()
    local bound = assert(raw.bound(listener:fd()))
    local client = assert(socket_fixture.connect({ kind = "tcp", host = "127.0.0.1", port = bound.port }, 5000))
    assert(socket_fixture.wait(listener:fd(), false, 5000))
    local accepted = assert(raw.accept(listener:fd()))
    assert(accepted:fd() ~= client:fd() and client:fd() ~= listener:fd())
  end
  collectgarbage("collect")
  collectgarbage("collect")
  assert(AllocationFixture.next_descriptor(tmp) == before, "a dropped socket left descriptor " .. tostring(before) .. " open")
end

--- A listener, a connection to it and the one it accepted, dropped
--- unclosed, are closed by the collector, and the listener's socket
--- file removed.
local function test_a_socket_dropped_unclosed_is_closed_by_the_collector(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  local before = AllocationFixture.next_descriptor(tmp)
  do
    local listener = assert(raw.listen(unix(path), 1))
    local client = assert(socket_fixture.connect(unix(path), 5000))
    assert(socket_fixture.wait(listener:fd(), false, 5000))
    local accepted = assert(raw.accept(listener:fd()))
    assert(accepted:fd() ~= client:fd() and client:fd() ~= listener:fd())
  end
  assert(assert(Fs.status(path)).exists, "no socket file")
  collectgarbage("collect")
  collectgarbage("collect")
  assert(AllocationFixture.next_descriptor(tmp) == before, "a dropped socket left descriptor " .. tostring(before) .. " open")
  assert(not assert(Fs.status(path)).exists, "a dropped listener left its socket file")
end

--- A name another file has taken since the listener made its own is
--- not the listener's to remove, whether it is closed or collected.
local function test_a_file_that_took_the_name_is_left_alone(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  for _, collected in ipairs({ false, true }) do
    local moved = tmp .. "/moved-" .. tostring(collected) .. ".sock"
    do
      local listener = assert(raw.listen(unix(path), 1))
      assert(sys.rename(path, moved))
      assert(Fs.write(path, "someone else's"))
      if not collected then assert(listener:close()) end
    end
    collectgarbage("collect")
    collectgarbage("collect")
    assert(assert(Fs.read(path)) == "someone else's", "the file that took the name was removed")
    assert(assert(Fs.status(moved)).exists, "the moved socket file was removed")
    assert(sys.unlink(path))
  end
end

--- A relative path's socket file is removed from where it was made,
--- wherever the process has moved to since.
local function test_a_relative_socket_file_is_removed_after_a_chdir(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local was = assert(sys.getcwd())
  assert(sys.chdir(tmp))
  local listener, trouble = raw.listen(unix("rel.sock"), 1)
  assert(sys.chdir(was))
  assert(listener ~= nil, trouble)
  assert(assert(Fs.status(tmp .. "/rel.sock")).exists, "no socket file")
  assert(listener:close())
  assert(not assert(Fs.status(tmp .. "/rel.sock")).exists, "the socket file was left")
end

--- A closed socket closes again, and has no descriptor to give; one
--- held `<close>` is closed as its block ends.
local function test_a_closed_socket_closes_again_and_has_no_descriptor(tmp: string)
  local before = AllocationFixture.next_descriptor(tmp)
  do
    local _held <close> = tcp_listener()
  end
  assert(AllocationFixture.next_descriptor(tmp) == before, "a socket held <close> was left open")
  local listener = tcp_listener()
  assert(listener:close())
  assert(listener:close())
  Test.raises(function() listener:fd() end, "the socket is closed")
end

--- A unix listener held `<close>` leaves no socket file as its block ends.
local function test_a_unix_socket_held_close_leaves_no_socket_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  do
    local _held <close> = assert(raw.listen(unix(path), 1))
    assert(assert(Fs.status(path)).exists, "no socket file")
  end
  assert(not assert(Fs.status(path)).exists, "a socket held <close> left its socket file")
  local again = assert(raw.listen(unix(path), 1))
  assert(again:close())
  assert(not assert(Fs.status(path)).exists, "a closed listener left its socket file")
end

--- An address whose `path` reads as a name once and then as nil -- read twice,
--- a second read would find none -- is read once: the listener binds
--- and removes the file of that one read.
local function test_an_address_is_read_once(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  local reads = 0
  local fickle: metatable<raw_socket.Address> = { -- checked: literal_missing
    __index = function(_: raw_socket.Address, key: string): any
      if key == "kind" then return "unix" end -- checked: any_use
      if key ~= "path" then return nil end -- checked: any_use
      reads = reads + 1
      return reads == 1 and path or nil -- checked: and_ternary
    end,
  }
  local listener = assert(raw.listen(setmetatable({} as raw_socket.Address, fickle), 1)) -- checked: cast_refused, setmetatable_call
  assert(reads == 1, "the path was read " .. tostring(reads) .. " times")
  assert(assert(Fs.status(path)).exists, "no socket file")
  assert(listener:close())
  assert(not assert(Fs.status(path)).exists, "the socket file was left")
end

local DEEP_PART <const> = string.rep("d", 200)
local DEEP_LEVELS <const> = 24

--- A directory under `tmp` whose whole path is past any platform's
--- PATH_MAX, made and entered one component at a time, since no call
--- can name it whole.
local function enter_deep(tmp: string)
  assert(sys.chdir(tmp))
  for _ = 1, DEEP_LEVELS do
    local made, why, errno = sys.mkdir(DEEP_PART)
    assert(made or errno == sys.EEXIST, why)
    assert(sys.chdir(DEEP_PART))
  end
end

--- Removes what [`enter_deep`] made, deepest first, which the harness
--- could not: its own removal names each path whole.
local function remove_deep(tmp: string)
  enter_deep(tmp)
  local _, _ = sys.unlink("s.sock")
  for _ = 1, DEEP_LEVELS do
    assert(sys.chdir(".."))
    assert(sys.rmdir(DEEP_PART))
  end
end

--- A listener at a path past PATH_MAX -- a name bound from a working
--- directory that deep -- removes its socket file when closed and when
--- collected, wherever the process has moved to since.
local function test_a_socket_file_past_path_max_is_removed(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local was = assert(sys.getcwd())
  local ok, failure: boolean, any = pcall(function()
    for _, collected in ipairs({ false, true }) do
      enter_deep(tmp)
      local listener, trouble = raw.listen(unix("s.sock"), 1)
      assert(sys.chdir(was))
      assert(listener ~= nil, trouble)
      if collected then
        listener = nil
        collectgarbage("collect")
        collectgarbage("collect")
      else
        assert(listener:close())
      end
      enter_deep(tmp)
      local left = sys.lstat("s.sock")
      assert(sys.chdir(was))
      assert(left == nil, "the socket file was left, collected: " .. tostring(collected))
    end
  end)
  local removed, trouble: boolean, any = pcall(remove_deep, tmp)
  assert(sys.chdir(was))
  assert(ok, tostring(failure))
  assert(removed, tostring(trouble))
end

--- A send starts at the first byte, or at the byte it is given: one
--- past the last sends nothing, and one outside the string raises.
local function test_a_send_from_a_byte_sends_the_rest()
  local listener <close> = tcp_listener()
  local bound = assert(raw.bound(listener:fd()))
  local client <close> = assert(socket_fixture.connect({ kind = "tcp", host = "127.0.0.1", port = bound.port }, 5000))
  assert(socket_fixture.wait(listener:fd(), false, 5000))
  local accepted <close> = assert(raw.accept(listener:fd()))
  assert(assert(raw.send(client:fd(), "ab")) == 2)
  assert(assert(raw.send(client:fd(), "abcdef", 4)) == 3)
  assert(assert(raw.send(client:fd(), "abcdef", 7)) == 0)
  local got = ""
  -- The sends may arrive as more than one segment, and the socket does not
  -- block: wait before each read, not just the first.
  while #got < 5 do
    assert(socket_fixture.wait(accepted:fd(), false, 5000))
    local chunk = assert(sys.read(accepted:fd(), 16))
    assert(#chunk > 0, "the connection ended early")
    got = got .. chunk
  end
  assert(got == "abdef", got)
  for _, from in ipairs({ 0, 8, math.mininteger, math.maxinteger }) do
    Test.raises(function() local _, _ = raw.send(client:fd(), "abcdef", from) end, "out of range")
  end
end

--- A unix listener whose backlog is full refuses a further connection
--- at once: EAGAIN on Linux, kept apart from ECONNREFUSED, the errno for
--- a listener gone; macOS cannot tell the two apart, and fails with
--- ECONNREFUSED.
local function test_a_full_unix_backlog_refuses_a_connection_at_once(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  local _listener <close> = assert(raw.listen(unix(path), 1))
  local held: mut {raw_socket.Socket} = {}
  for _ = 1, 16 do
    local client = raw.start(unix(path))
    if client == nil then break end
    held[#held + 1] = client
  end
  local want = assert(sys.uname()).sysname == "Darwin" and raw.ECONNREFUSED or raw.EAGAIN -- checked: and_ternary
  local started, start_why, start_errno = raw.start(unix(path))
  assert(started == nil and start_errno == want, start_why)
  for _, conn in ipairs(held) do assert(conn:close()) end
end

--- Rights travel over a channel reserved for batches, independent of the
--- listening socket the relay receives.
local function rights_pair(path: string): raw_socket.Socket, raw_socket.Socket
  local listener <close> = assert(raw.listen(unix(path), 1))
  local sender = assert(socket_fixture.connect(unix(path), 5000))
  assert(socket_fixture.wait(listener:fd(), false, 5000))
  return sender, (assert(raw.accept(listener:fd())))
end

local function test_descriptor_passing_preserves_files_and_listener_ownership(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local raw_sender, raw_receiver = rights_pair(tmp .. "/rights.sock")
  local sender <close> = raw_sender
  local receiver <close> = raw_receiver
  local original <close> = tcp_listener()
  assert(Fs.write(tmp .. "/passed", "passed file"))
  local file = assert(sys.open(tmp .. "/passed", sys.O_RDONLY))
  assert(raw.sendfds(sender:fd(), { original:fd(), file }))
  assert(socket_fixture.wait(receiver:fd(), false, 5000))
  local passed = assert(raw.recvfds(receiver:fd(), 2))
  local listening <close> = assert(passed[1], "two descriptors passed")
  local reading <close> = assert(passed[2], "two descriptors passed")
  assert(listening:fd() ~= original:fd() and reading:fd() ~= file)
  assert(assert(sys.fd_flags(reading:fd())) & sys.FD_CLOEXEC ~= 0)
  assert(assert(sys.fd_flags(listening:fd())) & sys.FD_CLOEXEC ~= 0)
  assert(sys.close(file))
  assert(original:close())
  assert(sys.read(reading:fd(), 32) == "passed file")
  local bound = assert(raw.bound(listening:fd()))
  local client <close> = assert(socket_fixture.connect(bound, 5000))
  assert(socket_fixture.wait(listening:fd(), false, 5000))
  local accepted <close> = assert(raw.accept(listening:fd()))
  assert(raw.send(client:fd(), "listener") == 8)
  assert(socket_fixture.wait(accepted:fd(), false, 5000))
  assert(sys.read(accepted:fd(), 16) == "listener")
end

local function test_descriptor_passing_closes_extras_truncation_and_bad_frames(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local original <close> = tcp_listener()
  local raw_sender, raw_receiver = rights_pair(tmp .. "/rights.sock")
  local sender <close> = raw_sender
  local receiver <close> = raw_receiver
  collectgarbage("collect")
  local before = descriptor_count()
  for _, count in ipairs({ 2, 16 }) do
    local descriptors: mut {integer} = {}
    for _ = 1, count do descriptors[#descriptors + 1] = original:fd() end
    assert(raw.sendfds(sender:fd(), descriptors))
    assert(socket_fixture.wait(receiver:fd(), false, 5000))
    local got, why, errno = raw.recvfds(receiver:fd(), 1)
    assert(got == nil and why ~= "" and errno == raw.EPROTO)
    assert(descriptor_count() == before, "a refused batch leaked a descriptor")
  end
  for _, bad in ipairs({ "x", "\0" }) do
    assert(raw.send(sender:fd(), bad) == 1)
    assert(socket_fixture.wait(receiver:fd(), false, 5000))
    local got, _, errno = raw.recvfds(receiver:fd(), 1)
    assert(got == nil and errno == raw.EPROTO)
    assert(descriptor_count() == before, "a bad frame leaked a descriptor")
  end
  assert(raw.sendfds(sender:fd(), { original:fd() }))
  assert(socket_fixture.wait(receiver:fd(), false, 5000))
  local passed = assert(raw.recvfds(receiver:fd(), 1))
  assert(assert(passed[1], "one descriptor passed"):close())
  assert(descriptor_count() == before)
end

local function test_descriptor_passing_runtime_failures_and_argument_checks(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local raw_sender, raw_receiver = rights_pair(tmp .. "/rights.sock")
  local sender <close> = raw_sender
  local receiver <close> = raw_receiver
  local original <close> = tcp_listener()
  local got, _, errno = raw.recvfds(receiver:fd(), 1)
  assert(got == nil and errno == raw.EAGAIN)
  local sent, _, send_errno = raw.sendfds(sender:fd(), { -1 })
  assert(sent == false and send_errno == sys.EBADF)
  local file = assert(sys.open(tmp .. "/closed", sys.O_CREAT | sys.O_RDWR, 420))
  assert(sys.close(file))
  local closed, _, closed_errno = raw.sendfds(sender:fd(), { file })
  assert(closed == false and closed_errno == sys.EBADF)
  local wrong, _, wrong_errno = raw.sendfds(original:fd(), { sender:fd() })
  assert(wrong == false and wrong_errno == sys.EAFNOSUPPORT)
  local wrong_read, _, wrong_read_errno = raw.recvfds(original:fd(), 1)
  assert(wrong_read == nil and wrong_read_errno == sys.EAFNOSUPPORT)
  for _, count in ipairs({ 0, 17, math.maxinteger }) do
    local ok, why = pcall(function()
      local _, _ = raw.recvfds(receiver:fd(), count)
    end)
    assert(not ok and tostring(why) ~= "")
  end
  local no_descriptors: {integer} = {}
  Test.raises(function() local _, _ = raw.sendfds(sender:fd(), no_descriptors) end)
  Test.raises(function() local _, _ = raw.sendfds(sender:fd(), { math.maxinteger }) end)
  assert(receiver:close())
  local ended, _, ended_errno = raw.sendfds(sender:fd(), { original:fd() })
  assert(ended == false and ended_errno == sys.EPIPE)
end

local function test_received_descriptor_is_closed_by_collection(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local raw_sender, raw_receiver = rights_pair(tmp .. "/rights.sock")
  local sender <close> = raw_sender
  local receiver <close> = raw_receiver
  local original <close> = tcp_listener()
  local before = AllocationFixture.next_descriptor(tmp)
  assert(raw.sendfds(sender:fd(), { original:fd() }))
  do
    local passed = assert(raw.recvfds(receiver:fd(), 1))
    local received = assert(passed[1], "one descriptor passed")
    assert(received:fd() ~= original:fd())
  end
  collectgarbage("collect")
  collectgarbage("collect")
  assert(AllocationFixture.next_descriptor(tmp) == before, "a collected receiver leaked a descriptor")
  assert(raw.bound(original:fd()) ~= nil, "collection closed the sender's original")
end

local function test_udp_raw_calls_keep_packet_boundaries_and_refuse_stream_descriptors()
  local sender <close> = assert(raw.datagram({ kind = "udp", host = "127.0.0.1", port = 0 }))
  local receiver <close> = assert(raw.datagram({ kind = "udp", host = "127.0.0.1", port = 0 }))
  local destination = assert(raw.bound(receiver:fd()))
  local empty, _, nothing = raw.recvfrom(receiver:fd(), 16)
  assert(empty == nil and nothing == raw.EAGAIN)
  assert(raw.sendto(sender:fd(), "raw", destination))
  assert(socket_fixture.wait(receiver:fd(), false, 5000))
  local packet = assert(raw.recvfrom(receiver:fd(), 16))
  assert(packet.data == "raw" and packet.address.port == assert(raw.bound(sender:fd())).port)
  local listener <close> = tcp_listener()
  local sent, send_why = raw.sendto(listener:fd(), "x", destination)
  assert(not sent and send_why == "Protocol wrong type for socket", send_why)
  local received, receive_why = raw.recvfrom(listener:fd(), 16)
  assert(received == nil and receive_why == "Protocol wrong type for socket", receive_why)
end

--- recvfrom fills a table it is given in place of a new one: the packet,
--- its address table and their fields are reused, and hops left from an
--- earlier packet are written over with what a new table would hold.
local function test_udp_raw_recvfrom_fills_the_packet_it_is_given()
  local sender <close> = assert(raw.datagram({ kind = "udp", host = "127.0.0.1", port = 0 }))
  local receiver <close> = assert(raw.datagram({ kind = "udp", host = "127.0.0.1", port = 0 }))
  local destination = assert(raw.bound(receiver:fd()))
  assert(raw.sendto(sender:fd(), "first", destination))
  assert(socket_fixture.wait(receiver:fd(), false, 5000))
  local fresh = assert(raw.recvfrom(receiver:fd(), 16))
  local into: raw.Packet = { data = "old", hops = 300, address = { kind = "udp", host = "::1", port = 1 } }
  local address = into.address
  assert(raw.sendto(sender:fd(), "two", destination))
  assert(socket_fixture.wait(receiver:fd(), false, 5000))
  local packet = assert(raw.recvfrom(receiver:fd(), 16, into))
  assert(rawequal(packet, into) and rawequal(packet.address, address))
  assert(packet.data == "two" and packet.hops == fresh.hops)
  assert(address.host == "127.0.0.1" and address.port == fresh.address.port)
  local empty, _, nothing = raw.recvfrom(receiver:fd(), 16, into)
  assert(empty == nil and nothing == raw.EAGAIN and into.data == "two")
end

--- The multicast calls are a datagram socket's: a stream descriptor is
--- refused before any option is set, and an interface named in the form
--- of the other family is an argument no correct caller passes.
local function test_multicast_raw_calls_refuse_a_stream_descriptor_and_a_misnamed_interface()
  local listener <close> = tcp_listener()
  local stream = listener:fd()
  local wrong <const> = "Protocol wrong type for socket"
  local joined, join_why = raw.membership(stream, "239.255.77.20", "127.0.0.1", true)
  assert(not joined and join_why == wrong, join_why)
  local via, via_why = raw.multicast_interface(stream, "127.0.0.1")
  assert(not via and via_why == wrong, via_why)
  local hops, hops_why = raw.multicast_hops(stream, 1)
  assert(not hops and hops_why == wrong, hops_why)
  local loop, loop_why = raw.multicast_loop(stream, true)
  assert(not loop and loop_why == wrong, loop_why)
  local bound <close> = assert(raw.datagram({ kind = "udp", host = "127.0.0.1", port = 0 }))
  local fd = bound:fd()
  Test.raises(function() local _, _ = raw.membership(fd, "239.255.77.20", 1, true) end, "numeric addresses")
  Test.raises(function() local _, _ = raw.membership(fd, "ff15::7720", "127.0.0.1", true) end, "by its index")
  Test.raises(function() local _, _ = raw.membership(fd, "ff15::7720", -1, true) end, "an interface index is from 0")
  Test.raises(function() local _, _ = raw.multicast_interface(fd, 1) end, "numeric addresses")
  Test.raises(function() local _, _ = raw.multicast_hops(fd, 256) end, "hops must be from 0 to 255")
  -- Nil is the interface the system chooses, in either family's form.
  assert(raw.multicast_interface(fd))
  local unjoined, unjoined_why = raw.membership(fd, "239.255.77.20", nil, false)
  assert(not unjoined and unjoined_why ~= "", "a group never joined was left")
end

--- Each multicast setter sets its own option and no other: what one set
--- reads back, and the other two stand as they were.
local function test_multicast_raw_settings_read_back_what_each_call_set()
  local bound <close> = assert(raw.datagram({ kind = "udp", host = "127.0.0.1", port = 0 }))
  local fd = bound:fd()
  local first = assert(raw.multicast_settings(fd))
  assert(first.interface == "0.0.0.0" and first.hops == 1 and first.loop == true, tostring(first.hops))
  assert(raw.multicast_hops(fd, 7))
  local hopped = assert(raw.multicast_settings(fd))
  assert(hopped.interface == "0.0.0.0" and hopped.hops == 7 and hopped.loop == true, tostring(hopped.hops))
  assert(raw.multicast_loop(fd, false))
  local quiet = assert(raw.multicast_settings(fd))
  assert(quiet.interface == "0.0.0.0" and quiet.hops == 7 and quiet.loop == false, tostring(quiet.hops))
  assert(raw.multicast_interface(fd, "127.0.0.1"))
  local routed = assert(raw.multicast_settings(fd))
  assert(routed.interface == "127.0.0.1" and routed.hops == 7 and routed.loop == false, tostring(routed.interface))
  assert(raw.multicast_hops(fd, 0))
  assert(raw.multicast_hops(fd, 255))
  assert(raw.multicast_loop(fd, true))
  local last = assert(raw.multicast_settings(fd))
  assert(last.interface == "127.0.0.1" and last.hops == 255 and last.loop == true, tostring(last.hops))
  assert(raw.multicast_interface(fd))
  assert(assert(raw.multicast_settings(fd)).interface == "0.0.0.0")
  local listener <close> = tcp_listener()
  local none, why = raw.multicast_settings(listener:fd())
  assert(none == nil and why == "Protocol wrong type for socket", why)
end

--- `interfaces` returns an entry for each address `getifaddrs` lists: in
--- a sandboxed worker those of its own loopback, which Linux reads over a
--- netlink socket the worker's filter allows beside its inet sockets.
local function test_interfaces_lists_named_entries_with_the_loopbacks_address()
  local entries = assert(raw.interfaces())
  local loopback = false
  for _, entry in ipairs(entries) do
    assert(#entry.name > 0 and entry.index >= 0, entry.name)
    assert((entry.family == nil) == (entry.address == nil), entry.name)
    if entry.address == "127.0.0.1" then
      assert(entry.loopback and entry.up and entry.family == "ipv4" and entry.index >= 1, entry.name)
      loopback = true
    end
  end
  assert(loopback, "127.0.0.1 is listed")
end

local function test_udp_dropped_unclosed_is_closed_by_the_collector(tmp: string)
  local before = AllocationFixture.next_descriptor(tmp)
  do
    local bound = assert(raw.datagram({ kind = "udp", host = "127.0.0.1", port = 0 }))
    assert(bound:fd() >= before)
  end
  collectgarbage("collect")
  collectgarbage("collect")
  assert(AllocationFixture.next_descriptor(tmp) == before, "a dropped UDP socket left a descriptor open")
end

--- A connection reset before it is taken does not fail the listener's
--- accept: macOS passes over it for the next one waiting (ECONNABORTED,
--- or EINVAL from the option every accepted socket is given),
--- and Linux hands it over, its first read failing ECONNRESET, which shows
--- the close was a reset and no plain end. Either way the connection
--- behind it is taken, and reads what it sent.
local function test_a_connection_reset_before_it_is_taken_is_passed_over()
  local listener <close> = assert(raw.listen({ kind = "tcp", host = "127.0.0.1", port = 0 }, 4))
  local bound = assert(raw.bound(listener:fd()))
  local reset = assert(socket_fixture.connect({ kind = "tcp", host = "127.0.0.1", port = bound.port }, 5000))
  assert(raw.reset_on_close(reset:fd()))
  assert(reset:close())
  local kept <close> = assert(socket_fixture.connect({ kind = "tcp", host = "127.0.0.1", port = bound.port }, 5000))
  assert(assert(raw.send(kept:fd(), "kept")) == 4)
  local taken = 0
  local said: string? = nil
  while said == nil and taken < 2 do
    assert(socket_fixture.wait(listener:fd(), false, 5000))
    local taking, why = raw.accept(listener:fd())
    assert(taking ~= nil, "accept failed: " .. tostring(why))
    local accepted <close> = taking
    taken = taken + 1
    assert(socket_fixture.wait(accepted:fd(), false, 5000))
    local chunk, _, number = sys.read(accepted:fd(), 16)
    if chunk ~= nil and chunk ~= "" then
      said = chunk
    else
      local reset_name = if number ~= nil then sys.errno_name(number) else nil end
      assert(chunk == nil and reset_name == "ECONNRESET", "the closed connection ended with " ..
        tostring(reset_name or "no reset"))
    end
  end
  assert(said == "kept", "the connection behind the reset one was not taken: " .. tostring(said))
  if assert(sys.uname()).sysname == "Linux" then
    assert(taken == 2, "Linux handed over no reset connection")
  end
end
