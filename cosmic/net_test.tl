local type Failure = require("cosmic.failure")
local unix_socket = require("internal.build.unix_socket")
local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local DeepPathFixture = require("internal.build.deep_path_fixture")

--- The tests on TCP listen on the worker's own loopback; those of a unix
--- socket make their own file.
Test.policy{ loopback = { "127.0.0.1" } }

--- A listener on the loopback at a port the kernel chose, and a connection to
--- it from each end, all closed with it. The tests of a unix socket make
--- their own.
local class Pair
  server: Net.Listener
  client: Net.Conn
  accepted: Net.Conn

  function __close(self)
    local _, _ = self.accepted:close()
    local _, _ = self.client:close()
    local _, _ = self.server:close()
  end
end

local function pair(): Pair
  local server = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local client = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  local accepted = assert(server:accept())
  local made: Pair = { server = server, client = client, accepted = accepted }
  return made
end

local function test_a_connection_carries_bytes_both_ways_to_the_end()
  local p <close> = pair()
  local server, client, accepted = p.server, p.client, p.accepted
  assert(client:write("hello\nworld\n"))
  assert(client:shutdown("write"))
  local lines = Stream.lines(accepted)
  assert(Test.line(lines) == "hello")
  assert(Test.line(lines) == "world")
  local last, why = lines:next()
  assert(last == false, why)
  assert(accepted:write("answered"))
  assert(accepted:close())
  assert(assert(Stream.read_all(client)) == "answered")
  assert(server.address.kind == "tcp" and assert(server.address.port) > 0)
end

--- A connection a `<close>` local holds is closed where the local goes out of scope: its own
--- reads say so, and its peer reads the end.
local function test_a_connection_held_by_a_close_local_is_closed_with_its_scope()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  local kept = assert(server:accept())
  do
    local held <close> = kept
    assert(held:write("sent"))
  end
  local chunk, why = kept:read()
  assert(chunk == nil and tostring(why) == "net: the connection is closed", why)
  assert(assert(Stream.read_all(client)) == "sent")
  do
    local again, again_why = kept:close()
    assert(again, "a second close is as safe as the first: " .. tostring(again_why))
  end
end

--- A write larger than the socket holds goes out whole, waiting as the
--- peer takes it; one the peer never takes waits out its time.
local function test_a_write_waits_while_the_peer_does_not_read()
  local p <close> = pair()
  local client, accepted = p.client, p.accepted
  client:set_timeout(Clock.ms(50))
  local ok, why = client:write(string.rep("x", 16 * 1024 * 1024))
  assert(not ok and tostring(why) == Poll.TIMEOUT, why)
  local again, sticky = client:write("more")
  assert(not again and tostring(sticky) == Poll.TIMEOUT, sticky)
  local got = Test.chunk(accepted, 10)
  assert(got == string.rep("x", #got) and #got <= 10)
end

--- In a run, a write that must wait for room is woken by it on a connection that last waited to read: each wait asks
--- for its own events.
local function test_a_write_waits_for_room_after_a_read_that_waited()
  local p <close> = pair()
  local size = 16 * 1024 * 1024
  local got = 0
  Poll.run(function()
    p.client:set_timeout(Clock.ms(5))
    local data, why = p.client:read()
    assert(data == nil and why.kind == "timeout", why)
    p.client:set_timeout(Clock.seconds(10))
    local reader = Poll.spawn(function()
      -- After the writer has filled the socket and waits.
      assert(Clock.sleep(Clock.ms(20)))
      while got < size do
        got = got + #Test.chunk(p.accepted)
      end
    end)
    assert(p.client:write(string.rep("x", size)))
    assert(reader:join())
  end)
  assert(got == size, tostring(got))
end

--- A read that times out takes nothing, so a later one still reads,
--- and writing is left be. The accepted connection has its listener's
--- timeout.
local function test_a_read_that_times_out_leaves_the_connection_usable()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.ms(20) }))
  local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  local accepted <close> = assert(server:accept())
  local data, why = accepted:read()
  assert(data == nil and why.kind == "timeout", why)
  assert(accepted:write("still here"))
  assert(Test.chunk(client) == "still here")
  assert(client:write("late"))
  assert(Test.chunk(accepted) == "late")
end

--- A timeout no wait can last is refused where it is set, naming the
--- field and the caller's line, for a connection and for a listener;
--- the timeout it had stays.
local function test_a_timeout_out_of_range_is_refused()
  local p <close> = pair()
  for _, bad in ipairs({ -5, Poll.MOST_NS + 1 }) do
    local ok, why: boolean, any = pcall(function() p.client:set_timeout(bad) end)
    assert(not ok and tostring(why):find("^cosmic%.net_test:%d+: net: timeout_ns must be nil or an integer from 0 to",
      1) ~= nil, tostring(why))
    local listener_ok, listener_why: boolean, any = pcall(function()
      p.server:set_timeout(bad)
    end)
    assert(not listener_ok and tostring(listener_why):find("^cosmic%.net_test:%d+: net: timeout_ns must be", 1) ~= nil,
      tostring(listener_why))
  end
  local accepting, accept_why: boolean, any = pcall(function() local _, _ = p.server:accept(-1) end)
  assert(not accepting and tostring(accept_why):find("^cosmic%.net_test:%d+: net: timeout_ns must be", 1) ~= nil,
    tostring(accept_why))
  p.client:set_timeout(Clock.ms(10))
  Test.raises(function() p.client:set_timeout(-1) end)
  local data, read_why = p.client:read()
  assert(data == nil and read_why.kind == "timeout", read_why)
  Test.raises(function() local _, _ = Net.connect(p.server.address, { timeout_ns = -1 }) end)
  Test.raises(function()
    local _, _ = Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Poll.MOST_NS + 1 })
  end)
  Test.raises(function()
    local _, _ = Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = 1 << 62 })
  end)
end

--- A timeout is nanoseconds: a read, an accept and a connection's wait
--- end after about the time given, in a run and out of one.
local function test_a_timeout_waits_the_nanoseconds_it_is_given()
  local p <close> = pair()
  p.accepted:set_timeout(Clock.ms(100))
  local function bounded(took: integer, what: string)
    assert(took >= Clock.ms(90) and took < Clock.seconds(10),
      what .. " waited " .. tostring(took // Clock.ms(1)) .. " ms, not about 100")
  end
  local began = Clock.monotonic_ns()
  local data, why = p.accepted:read()
  assert(data == nil and why.kind == "timeout", why)
  bounded(Clock.monotonic_ns() - began, "a read")
  began = Clock.monotonic_ns()
  local conn, accept_why = p.server:accept(Clock.ms(100))
  assert(conn == nil and accept_why.kind == "timeout", accept_why)
  bounded(Clock.monotonic_ns() - began, "an accept")
  Poll.run(function()
    local at = Clock.monotonic_ns()
    local got, got_why = p.accepted:read()
    assert(got == nil and got_why.kind == "timeout", got_why)
    bounded(Clock.monotonic_ns() - at, "a read in a run")
    at = Clock.monotonic_ns()
    local taken, taken_why = p.server:accept(Clock.ms(100))
    assert(taken == nil and taken_why.kind == "timeout", taken_why)
    bounded(Clock.monotonic_ns() - at, "an accept in a run")
  end)
  -- A nanosecond rounds up to a wait of a millisecond, which ends.
  p.accepted:set_timeout(1)
  local brief, brief_why = p.accepted:read()
  assert(brief == nil and brief_why.kind == "timeout", brief_why)
end

--- A unix listener whose backlog is full, no one accepting.
local class Full
  server: Net.Listener
  held: {Net.Conn}

  function __close(self)
    for _, conn in ipairs(self.held) do
      local _, _ = conn:close()
    end
    local _, _ = self.server:close()
  end
end

local function full(path: string): Full
  local server = assert(Net.listen(Net.unix(path), { backlog = 1 }))
  local held: mut {Net.Conn} = {}
  for _ = 1, 16 do
    local conn, _ = Net.connect(server.address, { timeout_ns = 0 })
    if conn == nil then break end
    held[#held + 1] = conn
  end
  local made: Full = { server = server, held = held }
  return made
end

--- What connecting to a full listener at `path` fails with: on Linux,
--- saying the listener is busy, told from "Connection refused", the
--- failure for a listener gone; macOS cannot tell the two apart.
local function busy(path: string): string
  if assert(sys.uname()).sysname == "Darwin" then return path .. ": Connection refused" end
  return path .. ": Resource temporarily unavailable (the listener is busy: its backlog is full)"
end

--- A connection to a unix listener whose backlog is full fails at once,
--- however long it may wait, rather than waiting for room.
local function test_connecting_to_a_full_backlog_fails_at_once(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  local _full <close> = full(path)
  local began = Clock.monotonic_ns()
  local conn, why = Net.connect(Net.unix(path), { timeout_ns = Clock.seconds(20) })
  assert(Clock.monotonic_ns() - began < Clock.seconds(10), "the connection waited for room")
  assert(conn == nil and tostring(why) == busy(path), why)
end

local function test_accept_with_no_one_connecting_times_out()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(60) }))
  local conn, why = server:accept(Clock.ms(20))
  assert(conn == nil and why.kind == "timeout", why)
  server:set_timeout(0)
  conn, why = server:accept()
  assert(conn == nil and why.kind == "timeout", why)
end

--- A signal a guard catches ends a wait at once, as it ends
--- [`cosmic.http`]'s.
local function test_a_caught_signal_ends_a_wait()
  local p <close> = pair()
  local server, client, accepted = p.server, p.client, p.accepted
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  local conn, why = server:accept()
  local data, read_why = accepted:read()
  local caught = assert(guard:release())
  assert(caught == sys.SIGINT, tostring(caught))
  assert(conn == nil and why.kind == "cancelled" and why.message == "interrupted", why)
  assert(data == nil and tostring(read_why) == "interrupted", read_why)
  assert(client:close())
end

--- A write to a peer that has gone fails, and keeps failing. That it
--- does so rather than ending the process with SIGPIPE is
--- cosmic/net_tool_test.tl's, in a process that starts with SIGPIPE at
--- its default, where this worker's may be ignored.
local function test_a_write_to_a_closed_peer_fails()
  local p <close> = pair()
  local client, accepted = p.client, p.accepted
  assert(accepted:close())
  local ok, why = client:write(string.rep("x", 1024 * 1024))
  assert(not ok and tostring(why) ~= "", why)
  local again, sticky = client:write("x")
  assert(not again and tostring(sticky) == tostring(why), sticky)
end

local function test_a_closed_connection_says_so_and_closes_again()
  local p <close> = pair()
  local client, accepted = p.client, p.accepted
  assert(accepted:shutdown("read"))
  assert(client:shutdown("both"))
  assert(client:abort())
  assert(client:close())
  local data, why = client:read()
  assert(data == nil and tostring(why) == "net: the connection is closed", why)
  local ok, trouble = client:write("x")
  assert(not ok and tostring(trouble) == "net: the connection is closed", trouble)
  local shut, shut_trouble = client:shutdown("write")
  assert(not shut and tostring(shut_trouble) == "net: the connection is closed", shut_trouble)
end

--- A peer that only sends is there, and stays so while what it sent
--- is unread; one that ends what it sends, or closes, is gone, the
--- bytes it sent before still there to read; and a connection closed
--- here is gone.
local function test_a_peer_is_gone_once_it_ends_and_not_while_it_sends()
  local p <close> = pair()
  local client, accepted = p.client, p.accepted
  assert(not accepted:gone())
  assert(client:write("pipelined"))
  assert(not accepted:gone(), "bytes with no end after them")
  assert(not accepted:gone(), "asking took nothing")
  assert(client:shutdown("write"))
  local until_ns = Clock.monotonic_ns() + Clock.seconds(5)
  while not accepted:gone() and Clock.monotonic_ns() < until_ns do end
  assert(accepted:gone(), "the peer ended what it sends")
  assert(assert(Stream.read_all(accepted)) == "pipelined")
  assert(not client:gone(), "the accepted end still reads")
  assert(accepted:close())
  until_ns = Clock.monotonic_ns() + Clock.seconds(5)
  while not client:gone() and Clock.monotonic_ns() < until_ns do end
  assert(client:gone(), "the peer closed")
  assert(client:close())
  assert(client:gone(), "closed here")
end

--- A wait for the peer to go lasts its time while the peer only
--- sends, takes none of those bytes, and ends at once when the peer
--- ends what it sends; outside a task it holds the thread for its time.
local function test_a_wait_for_the_peer_to_go_ends_at_its_end_and_not_at_its_bytes()
  local p <close> = pair()
  local client, accepted = p.client, p.accepted
  local ok, why = accepted:wait_gone(Clock.ms(20))
  assert(not ok and why.kind == "timeout", why)
  Poll.run(function()
    local answered: boolean? = nil
    local ended_ns = 0
    local waiter = Poll.spawn(function()
      local gone, _ = accepted:wait_gone(Clock.seconds(10))
      answered, ended_ns = gone, Clock.monotonic_ns()
    end)
    assert(client:write("pipelined"))
    -- Loopback bytes are in the peer's buffer once written: a few turns of the run, each a poll of the waiter's
    -- descriptor on Linux, would have ended the wait on them. (macOS asks once at once, then each 250 ms.)
    for _ = 1, 3 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(answered == nil, "the peer's bytes ended the wait")
    local shut_ns = Clock.monotonic_ns()
    assert(client:shutdown("write"))
    assert(waiter:join(Clock.seconds(5)))
    assert(answered == true, "the wait never saw the peer end")
    -- At once on Linux; macOS asks each 250 ms.
    assert(ended_ns - shut_ns < Clock.ms(500), tostring(ended_ns - shut_ns))
  end)
  assert(assert(Stream.read_all(accepted)) == "pipelined")
end

--- A wait for the peer to go fails once the connection is closed here,
--- by another task, rather than waiting on a descriptor that is gone.
local function test_a_wait_for_the_peer_to_go_fails_once_closed_here()
  local p <close> = pair()
  local accepted = p.accepted
  Poll.run(function()
    local failure = ""
    local waiter = Poll.spawn(function()
      local gone, why = accepted:wait_gone()
      if not gone then failure = why.message end
    end)
    -- The waiter runs to its wait.
    assert(Clock.sleep(0))
    assert(accepted:close())
    assert(waiter:join(Clock.seconds(5)))
    assert(failure == "net: the connection is closed", failure)
  end)
end

--- Each end of a TCP connection names the other: the accepted end the
--- client's address, whose port is the one the client was given and
--- which differs from the listener's, and the client the listener's.
local function test_a_tcp_connection_names_its_peer()
  local p <close> = pair()
  local client_sees = assert(p.client:peer())
  assert(client_sees.kind == "tcp" and client_sees.host == "127.0.0.1")
  assert(client_sees.port == p.server.address.port)
  local server_sees = assert(p.accepted:peer())
  assert(server_sees.kind == "tcp" and server_sees.host == "127.0.0.1")
  assert(assert(server_sees.port) > 0 and server_sees.port ~= p.server.address.port)
  local again = assert(p.accepted:peer())
  assert(again.port == server_sees.port)
end

--- Each end of a connection on this host names the user that owns the
--- other: here this process's own, over TCP and over a unix socket.
local function test_each_end_names_the_user_that_owns_the_other(tmp: string)
  local p <close> = pair()
  local me = sys.geteuid()
  local client_sees, why = p.client:peer_user()
  assert(client_sees == me, tostring(why))
  local server_sees, server_why = p.accepted:peer_user()
  assert(server_sees == me, tostring(server_why))
  local no_process, unsaid = p.accepted:peer_process()
  assert(no_process == nil and tostring(unsaid):find("^net: peer_process") ~= nil, tostring(unsaid))
  -- Before the listener accepts, the far end is its owner's too.
  local early <close> = assert(Net.connect(p.server.address))
  local waiting, waiting_why = early:peer_user()
  assert(waiting == me, tostring(waiting_why))
  -- And so it is once this end has ended what it sends.
  assert(early:shutdown("write"))
  local ended, ended_why = early:peer_user()
  assert(ended == me, tostring(ended_why))
  assert(p.client:shutdown("write"))
  local half, half_why = p.accepted:peer_user()
  assert(half == me, "a peer that only ended what it sends: " .. tostring(half_why))
  assert(p.client:close())
  local gone, gone_why = p.client:peer_user()
  assert(gone == nil and tostring(gone_why) == "net: the connection is closed", tostring(gone_why))
  unix_socket.skip_if_refused(tmp)
  local server <close> = assert(Net.listen(Net.unix(tmp .. "/u.sock")))
  local client <close> = assert(Net.connect(server.address))
  local accepted <close> = assert(server:accept())
  assert(client:peer_user() == me and accepted:peer_user() == me)
  assert(client:peer_process() == sys.getpid() and accepted:peer_process() == sys.getpid())
end

--- A peer that has closed its end names no user: Linux may list
--- what is left of its socket as root's, which would let any user's client pass
--- for root by closing once it has sent its request. macOS keeps the
--- owner until the socket is gone, and may name it.
local function test_a_peer_that_has_closed_is_no_users()
  local p <close> = pair()
  local other <close> = pair()
  local function no_user(conn: Net.Conn)
    local uid, why = conn:peer_user()
    if uid ~= nil then
      assert(assert(sys.uname()).sysname == "Darwin" and uid == sys.geteuid(), "the peer reads as user " .. tostring(uid))
    else
      assert(why.errno == sys.ESRCH, tostring(why))
    end
  end
  assert(p.client:write("request"))
  assert(p.client:close())
  no_user(p.accepted)
  assert(p.accepted:read() == "request")
  no_user(p.accepted)
  -- Nor does the listener, still there, answer for an end it accepted.
  assert(other.accepted:close())
  no_user(other.client)
end

--- A closed connection has no peer to name, whichever end closed it.
local function test_a_closed_connection_has_no_peer()
  local p <close> = pair()
  assert(p.client:close())
  local address, why = p.client:peer()
  assert(address == nil and tostring(why) == "net: the connection is closed", why)
end

--- A unix connection's peer is a "unix" address: a client's is its
--- listener's socket file, and an accepted connection's is the client,
--- bound nowhere, with an empty path.
local function test_a_unix_connection_names_its_peer(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local server <close> = assert(Net.listen(Net.unix(tmp .. "/p.sock")))
  local client <close> = assert(Net.connect(server.address))
  local accepted <close> = assert(server:accept())
  local client_sees = assert(client:peer())
  local path = assert(client_sees.path)
  -- A long path is bound from its directory, so the kernel may name the
  -- file alone.
  assert(client_sees.kind == "unix" and path:sub(-#"p.sock") == "p.sock", path)
  local server_sees = assert(accepted:peer())
  assert(server_sees.kind == "unix" and server_sees.path == "", server_sees.path)
end

--- Each end of a TCP connection names its own address: a client the
--- port its peer sees it at, which is not the listener's, and an
--- accepted connection the listener's.
local function test_a_tcp_connection_names_its_own_address()
  local p <close> = pair()
  local client_is = assert(p.client:address())
  local server_sees = assert(p.accepted:peer())
  assert(client_is.kind == "tcp" and client_is.host == "127.0.0.1")
  assert(client_is.port == server_sees.port and client_is.port ~= p.server.address.port)
  local accepted_is = assert(p.accepted:address())
  assert(accepted_is.kind == "tcp" and accepted_is.host == "127.0.0.1")
  assert(accepted_is.port == p.server.address.port)
end

--- A closed connection has no address to name.
local function test_a_closed_connection_has_no_own_address()
  local p <close> = pair()
  assert(p.client:close())
  local address, why = p.client:address()
  assert(address == nil and tostring(why) == "net: the connection is closed", why)
end

--- Each end of a unix connection names its own "unix" address: an
--- accepted connection its listener's socket file, and a client, bound
--- nowhere, an empty path.
local function test_a_unix_connection_names_its_own_address(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local server <close> = assert(Net.listen(Net.unix(tmp .. "/b.sock")))
  local client <close> = assert(Net.connect(server.address))
  local accepted <close> = assert(server:accept())
  local client_is = assert(client:address())
  assert(client_is.kind == "unix" and client_is.path == "", client_is.path)
  local accepted_is = assert(accepted:address())
  local path = assert(accepted_is.path)
  assert(accepted_is.kind == "unix" and path:sub(-#"b.sock") == "b.sock", path)
end

--- A `max_bytes` below 1 and a `how` of none of the three raise, at the line
--- that called, in the module's own style.
local function test_a_degenerate_read_or_shutdown_raises_at_the_caller()
  local p <close> = pair()
  local accepted = p.accepted
  for _, max_bytes in ipairs({ 0, -1 }) do
    local ok, why: boolean, any = pcall(function() local _, _ = accepted:read(max_bytes) end)
    assert(not ok and tostring(why):find("^cosmic%.net_test:%d+: net: read's max_bytes must be positive$") ~= nil,
      tostring(why))
  end
  -- A wrong `how` does not compile (net_shutdown_test.tl); a caller the
  -- checker does not read, here a chunk loaded by hand, still gets this raise.
  local unchecked = assert(load("local conn = ...; local ok = conn:shutdown('sideways'); return ok", "=unchecked"))
  local shut, shut_why: boolean, any = pcall(function() local _ = unchecked(accepted) end)
  assert(not shut and tostring(shut_why) == 'unchecked:1: net: how must be "read", "write" or "both"',
    tostring(shut_why))
  assert(accepted:shutdown("read"), "a refused call must not end the direction")
end

--- A listener's `address` is the one given, built again by [`Net.unix`]:
--- a unix one keeps its path and nothing else.
local function test_a_unix_listeners_address_is_built_again_from_its_path(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local given = { kind = "unix", path = tmp .. "/s.sock", host = "unused", port = 9 }
  local server <close> = assert(Net.listen(given))
  local address = server.address
  assert(address.kind == "unix" and address.path == tmp .. "/s.sock", address.path)
  assert(address.host == nil and address.port == nil, "a field past the kind's own was kept")
  assert(address ~= given, "the listener holds the caller's table")
  local client <close> = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
  assert(client:close())
end

--- A listener at a relative path removes its own socket file at close
--- wherever the process has moved since.
local function test_close_removes_a_relative_socket_file_after_a_chdir(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local was = assert(sys.getcwd())
  assert(sys.chdir(tmp))
  local server, trouble = Net.listen(Net.unix("rel.sock"))
  assert(sys.chdir(was))
  assert(server ~= nil, trouble)
  assert(assert(Fs.status(tmp .. "/rel.sock")).exists, "no socket file")
  assert(server:close())
  assert(not assert(Fs.status(tmp .. "/rel.sock")).exists, "the socket file was left")
end

local function test_close_removes_the_socket_file_it_made(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  local server = assert(Net.listen(Net.unix(path)))
  assert(assert(Fs.status(path)).exists, "no socket file")
  assert(server:close())
  assert(not assert(Fs.status(path)).exists, "the socket file was left")
  assert(server:close())
  local conn, why = server:accept()
  assert(conn == nil and why.message == "net: the listener is closed", why)
end

--- A name another file took since the listener made its own is not the
--- listener's to remove. Its socket file, moved aside, is left behind
--- with nothing listening: connecting there is refused, and listening
--- there fails rather than take the name.
local function test_a_socket_file_left_behind_is_refused_and_kept(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  local moved = tmp .. "/moved.sock"
  do
    local _server <close> = assert(Net.listen(Net.unix(path)))
    assert(sys.rename(path, moved))
    assert(Fs.write(path, "someone else's"))
  end
  assert(assert(Fs.read(path)) == "someone else's")
  assert(assert(Fs.status(moved)).exists, "the moved socket file was removed")
  local conn, why = Net.connect(Net.unix(moved))
  assert(conn == nil and tostring(why) == moved .. ": Connection refused", why)
  local in_use = ": Address in use (a file is there: stale = \"replace\" replaces a socket file with no " ..
    "listening server)"
  local again, taken = Net.listen(Net.unix(moved))
  assert(again == nil and tostring(taken) == moved .. in_use, taken)
  local over, file = Net.listen(Net.unix(path))
  assert(over == nil and tostring(file) == path .. in_use, file)
  assert(assert(Fs.read(path)) == "someone else's")
end

local function test_connecting_where_there_is_no_socket_file_fails(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/none.sock"
  local conn, why = Net.connect(Net.unix(path))
  assert(conn == nil and tostring(why) == path .. ": No such file or directory", why)
end

--- A socket file's own name the platform cannot hold fails rather than
--- naming a shorter one, saying the bound; so does a path with a NUL in
--- it, and one that names a directory; an empty one is no address.
local function test_a_path_that_names_no_socket_file_is_refused(tmp: string)
  local too_long = ": Filename too long (a socket file's own name may be at most "
  for _, long in ipairs({ tmp .. "/" .. string.rep("x", 120), string.rep("y", 120) }) do
    local server, why = Net.listen(Net.unix(long))
    assert(server == nil and tostring(why):find(long .. too_long, 1, true) == 1, why)
    local conn, conn_why = Net.connect(Net.unix(long))
    assert(conn == nil and tostring(conn_why):find(long .. too_long, 1, true) == 1, conn_why)
  end
  local directory = tmp .. "/" .. string.rep("d", 120) .. "/"
  assert(Fs.mkdirs(directory))
  local ended, ended_why = Net.listen(Net.unix(directory))
  assert(ended == nil and tostring(ended_why) == directory .. ": Is a directory", ended_why)
  local nul = tmp .. "/a\0b"
  local held, held_why = Net.listen(Net.unix(nul))
  assert(held == nil and tostring(held_why) == nul .. ": Invalid argument", held_why)
  assert(not assert(Fs.status(tmp .. "/a")).exists, "a shorter name was bound")
  local pipe: Net.Address = { kind = "pipe" }
  for _, address in ipairs({ Net.unix(""), Net.tcp("127.0.0.1", 65536), pipe }) do
    local listen_ok, listen_why = pcall(function() local _, _ = Net.listen(address) end)
    assert(not listen_ok and tostring(listen_why):find("^cosmic%.net_test:%d+: net: address must be ") ~= nil,
      tostring(listen_why))
    local connect_ok, connect_why = pcall(function() local _, _ = Net.connect(address) end)
    assert(not connect_ok and tostring(connect_why):find("^cosmic%.net_test:%d+: net: address must be ") ~= nil,
      tostring(connect_why))
  end
  local listened, backlog_why = pcall(function()
    local _, _ = Net.listen(Net.unix(tmp .. "/b.sock"), { backlog = 0 })
  end)
  assert(not listened and tostring(backlog_why):find("net: backlog must be at least 1", 1, true) ~= nil,
    tostring(backlog_why))
end

--- A path past the platform's bound on a socket address is reached
--- from its directory, absolute or relative: only the file's own name
--- is bounded, and the working directory is where it was after.
local function test_a_long_path_is_reached_from_its_directory(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local deep = tmp .. "/" .. string.rep("d", 100) .. "/" .. string.rep("e", 100)
  assert(Fs.mkdirs(deep))
  local was = assert(sys.getcwd())
  local path = deep .. "/" .. string.rep("s", 100)
  do
    local server <close> = assert(Net.listen(Net.unix(path), { timeout_ns = Clock.seconds(5) }))
    assert(sys.getcwd() == was)
    local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    local accepted <close> = assert(server:accept())
    assert(client:write("far"))
    assert(Test.chunk(accepted) == "far")
    assert(sys.getcwd() == was)
  end
  assert(not assert(Fs.status(path)).exists, "the socket file was left")
  local missing = tmp .. "/" .. string.rep("m", 120) .. "/s.sock"
  local conn, why = Net.connect(Net.unix(missing))
  assert(conn == nil and tostring(why) == missing .. ": No such file or directory", why)
  assert(sys.chdir(tmp))
  local relative = string.rep("d", 100) .. "/" .. string.rep("e", 100) .. "/r.sock"
  local server, trouble = Net.listen(Net.unix(relative))
  assert(sys.chdir(was))
  assert(server ~= nil, trouble)
  assert(assert(Fs.status(deep .. "/r.sock")).exists, "no socket file")
  assert(server:close())
  assert(not assert(Fs.status(deep .. "/r.sock")).exists, "the socket file was left")
end

--- Even a host refusing a socket bind must return from the directory
--- used to reach a long path, without leaving a socket file behind.
local function test_a_long_socket_bind_restores_the_working_directory_on_refusal(tmp: string)
  local deep = tmp .. "/" .. string.rep("d", 100) .. "/" .. string.rep("e", 100)
  assert(Fs.mkdirs(deep))
  local was = assert(sys.getcwd())
  local path = deep .. "/s.sock"
  local server, why = Net.listen(Net.unix(path))
  assert(sys.getcwd() == was, "a socket bind changed the working directory")
  if server ~= nil then
    assert(server:close())
  end
  assert(not assert(Fs.status(path)).exists, "the socket file was left")
  if server == nil and tostring(why) ~= path .. ": " .. sys.errno_message(sys.EPERM) then
    local unsupported = false
    for _, errno in ipairs({ sys.EACCES, sys.EAFNOSUPPORT, sys.EPROTONOSUPPORT, sys.ENOSYS }) do
      if tostring(why) == path .. ": " .. sys.errno_message(errno) then unsupported = true end
    end
    assert(unsupported, why)
    Test.skip("the host refuses this Unix socket operation: " .. tostring(why))
  end
end

local enter_deep = DeepPathFixture.enter

local remove_deep = DeepPathFixture.remove

--- A relative name listened at from a working directory past PATH_MAX
--- needs no whole path: the listener serves there, and close removes
--- its file from wherever the process has moved to.
local function test_a_listener_past_path_max_serves_and_removes_its_file(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local was = assert(sys.getcwd())
  local ok, failure: boolean, any = pcall(function()
    enter_deep(tmp)
    local server, trouble = Net.listen(Net.unix("s.sock"), { timeout_ns = Clock.seconds(5) })
    local client, connect_trouble = Net.connect(Net.unix("s.sock"), { timeout_ns = Clock.seconds(5) })
    assert(sys.chdir(was))
    assert(server ~= nil, trouble)
    assert(client ~= nil, connect_trouble)
    local accepted = assert(server:accept())
    assert(client:write("deep"))
    assert(Test.chunk(accepted) == "deep")
    assert(accepted:close())
    assert(client:close())
    assert(server:close())
    enter_deep(tmp)
    local left = sys.lstat("s.sock")
    assert(sys.chdir(was))
    assert(left == nil, "the socket file was left")
  end)
  local removed, trouble: boolean, any = pcall(remove_deep, tmp)
  assert(sys.chdir(was))
  assert(ok, tostring(failure))
  assert(removed, tostring(trouble))
end

--- In a task of Poll.run, a server serves each connection in a task of
--- its own: three clients hold their connections open at once, and the
--- server replies to the last to connect first, which a server whose
--- reads held the thread could never do.
local function test_in_a_run_a_server_serves_connections_at_once()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local answered: mut {string} = {}
  Poll.run(function()
    Poll.spawn(function()
      for _ = 1, 3 do
        local conn = assert(server:accept())
        Poll.spawn(function()
          local line = Test.line(Stream.lines(conn))
          assert(conn:write("re " .. line .. "\n"))
          assert(conn:close())
        end)
      end
    end)
    local clients: mut {Net.Conn} = {}
    for i = 1, 3 do
      clients[i] = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    end
    for i = 3, 1, -1 do
      -- The loop above filled `clients` 1 to 3.
      local client = Array.at(clients, i)
      assert(client:write("c" .. tostring(i) .. "\n"))
      local appended = Test.line(Stream.lines(client))
      answered[#answered + 1] = appended
      assert(client:close())
    end
  end)
  assert(table.concat(answered, ",") == "re c3,re c2,re c1", table.concat(answered, ","))
end

--- In a run, a read that waits lets the other tasks run, and ends
--- "cancelled" once its task is cancelled; out of one, it waits alone.
local function test_in_a_run_a_waiting_read_ends_when_its_task_is_cancelled()
  local p <close> = pair()
  local answer: string = ""
  local others: integer = 0
  Poll.run(function()
    local reader = Poll.spawn(function()
      local data, why = p.accepted:read()
      assert(data == nil)
      answer = tostring(why)
    end)
    for _ = 1, 3 do
      assert(Clock.sleep(Clock.ms(1)))
      others = others + 1
    end
    reader:cancel()
    assert(reader:join())
  end)
  assert(others == 3 and answer == Poll.CANCELLED, answer)
  assert(p.client:write("after"))
  assert(Test.chunk(p.accepted) == "after", "the connection is usable after the run")
end

--- A read whose wait has ended, but that is cancelled before it goes on, leaves the bytes for the next.
local function test_a_read_cancelled_as_its_bytes_come_leaves_them()
  local p <close> = pair()
  local kind = ""
  Poll.run(function()
    -- Waits first, so the bytes wake it first, in the same turn.
    local reading: Poll.Task?
    local cancelling = Poll.spawn(function()
      assert(Poll.readable(p.accepted.fd, Clock.seconds(5)))
      assert(reading):cancel()
    end)
    assert(Clock.sleep(0))
    local waiting = Poll.spawn(function()
      local data, why = p.accepted:read()
      assert(data == nil, "a cancelled task took bytes")
      kind = why.kind
    end)
    reading = waiting
    assert(Clock.sleep(0))
    assert(p.client:write("left"))
    assert(cancelling:join())
    assert(waiting:join())
  end)
  assert(kind == "cancelled", kind)
  assert(Test.chunk(p.accepted) == "left")
end

--- A cancelled task's accept fails though a connection is queued, which it
--- leaves for the next call.
local function test_a_cancelled_tasks_accept_leaves_a_queued_connection()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local _client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  assert(Poll.readable(server.fd, Clock.seconds(5)))
  local kind = ""
  Poll.run(function()
    local task = Poll.spawn(function()
      local slept, _ = Clock.sleep(Clock.seconds(5))
      assert(not slept)
      local conn, why = server:accept()
      assert(conn == nil, "a cancelled task took a connection")
      kind = why.kind
    end)
    assert(Clock.sleep(0))
    task:cancel()
    assert(task:join())
  end)
  assert(kind == "cancelled", kind)
  local _conn <close> = assert(server:accept(0))
end

--- So does one whose wait has ended, but that is cancelled before it goes on.
local function test_an_accept_cancelled_as_its_connection_comes_leaves_it()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local kind = ""
  Poll.run(function()
    -- Waits first, so the connection wakes it first, in the same turn.
    local accepting: Poll.Task?
    local cancelling = Poll.spawn(function()
      assert(Poll.readable(server.fd, Clock.seconds(5)))
      assert(accepting):cancel()
    end)
    assert(Clock.sleep(0))
    local waiting = Poll.spawn(function()
      local conn, why = server:accept()
      assert(conn == nil, "a cancelled task took a connection")
      kind = why.kind
    end)
    accepting = waiting
    assert(Clock.sleep(0))
    local _client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    assert(cancelling:join())
    assert(waiting:join())
  end)
  assert(kind == "cancelled", kind)
  local _conn <close> = assert(server:accept(0))
end

--- A task that takes one queued connection after another gives the others
--- a turn, so one of them can cancel it.
local function test_an_accept_that_never_waits_can_be_cancelled()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local clients: mut {Net.Conn} = {}
  for _ = 1, 20 do
    local client = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    clients[#clients + 1] = client
  end
  local kind = ""
  Poll.run(function()
    local taking = Poll.spawn(function()
      for _ = 1, #clients do
        local conn, why = server:accept()
        if conn == nil then
          kind = why.kind
          return
        end
        assert(conn:close())
        -- Work that waits for nothing, far longer in all than a task may hold the run.
        local began = Clock.monotonic_ns()
        while Clock.monotonic_ns() - began < Clock.ms(5) do end
      end
    end)
    assert(Clock.sleep(Clock.ms(1)))
    taking:cancel()
    assert(taking:join())
  end)
  assert(kind == "cancelled", kind)
  for _, client in ipairs(clients) do
    local _, _ = client:close()
  end
end

--- A read waiting in a task whose connection another task closes ends
--- "net: the connection is closed", even where a new connection has taken the
--- same descriptor number with data waiting, which it leaves alone.
local function test_in_a_run_a_read_on_a_connection_closed_under_it_ends()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local _first_client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  local first = assert(server:accept())
  local answer: string = ""
  local later: string = ""
  Poll.run(function()
    local reader = Poll.spawn(function()
      local data, why = first:read()
      assert(data == nil, "the closed connection answered " .. tostring(data))
      answer = tostring(why)
    end)
    assert(Clock.sleep(0))
    assert(first:close())
    local second_client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    local second = assert(server:accept())
    assert(second_client:write("second's"))
    assert(reader:join(Clock.seconds(5)))
    later = Test.chunk(second)
    assert(second:close())
  end)
  assert(answer == "net: the connection is closed", answer)
  assert(later == "second's", later)
end

--- A write in a task that fills the peer's buffer waits for it to be
--- drained by another task, and every byte arrives.
local function test_in_a_run_a_write_waits_while_another_task_drains()
  local p <close> = pair()
  local size = 4 * 1024 * 1024
  local got: integer = 0
  Poll.run(function()
    Poll.spawn(function()
      assert(p.client:write(string.rep("x", size)))
      assert(p.client:shutdown("write"))
    end)
    Poll.spawn(function()
      while true do
        local data, why = p.accepted:read()
        assert(data ~= nil, tostring(why))
        if data == false then
          break
        end
        got = got + #data
      end
    end)
  end)
  assert(got == size, "got " .. tostring(got) .. " of " .. tostring(size) .. " bytes")
end

--- A write's timeout bounds the whole write, not each wait of it: a peer
--- that reads a little before each wait would end does not hold it.
local function test_a_write_to_a_slow_reader_times_out_in_all()
  local p <close> = pair()
  p.client:set_timeout(Clock.ms(300))
  local done = false
  local took: integer = 0
  local why: Failure? = nil
  Poll.run(function()
    Poll.spawn(function()
      local start = Clock.monotonic_ns()
      local ok: true?
      ok, why = p.client:write(string.rep("x", 64 * 1024 * 1024))
      took = Clock.monotonic_ns() - start
      done = true
      assert(not ok)
    end)
    Poll.spawn(function()
      while not done do
        local _, _ = p.accepted:read(64 * 1024)
        local _, _ = Clock.sleep(Clock.ms(5))
      end
    end)
  end)
  local failure = assert(why)
  assert(failure.kind == "timeout", tostring(failure))
  -- At 13 MB a second the 64 MiB would take 5 seconds.
  assert(took < Clock.seconds(2), ("the write took %d ms"):format(took // 1000000))
end

--- In a task, a wait past its timeout fails with Poll.TIMEOUT, as it does out
--- of one.
local function test_in_a_run_waits_time_out_as_they_do_out_of_one()
  local p <close> = pair()
  Poll.run(function()
    local conn, why = p.server:accept(Clock.ms(10))
    assert(conn == nil and why.kind == "timeout", why)
    p.accepted:set_timeout(Clock.ms(10))
    local data, read_why = p.accepted:read()
    assert(data == nil and read_why.kind == "timeout", read_why)
  end)
end

--- In a task, a connection to a unix listener whose backlog is full
--- fails at once, as one out of a run does.
local function test_in_a_run_a_connect_to_a_full_backlog_fails_at_once(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  local _full <close> = full(path)
  local conn: Net.Conn? = nil
  local why: string = ""
  local began = Clock.monotonic_ns()
  Poll.run(function()
    local conn_got, why_failure = Net.connect(Net.unix(path), { timeout_ns = Clock.seconds(20) })
    conn, why = conn_got, if conn_got == nil then tostring(why_failure) else "" end
  end)
  assert(Clock.monotonic_ns() - began < Clock.seconds(10), "the connection waited for room")
  assert(conn == nil and why == busy(path), why)
end

--- A listener is held in a `<close>` local, which closes it at the end of
--- its block.
local function test_a_close_local_holds_a_listener()
  local listener: Net.Listener? = nil
  do
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
    listener = server
    local client = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    assert(client:close())
  end
  local conn, why = assert(listener):accept()
  assert(conn == nil and why.message == "net: the listener is closed", why)
end

--- The loopback is a socket file, or a host of 127.0.0.0/8 or ::1, read
--- as a number, an IPv4 one also as an IPv6 listener names it.
local function test_loopback_reads_a_host_as_a_number()
  for _, host in ipairs({ "127.0.0.1", "127.1.2.3", "127.255.0.0", "::1", "::ffff:127.0.0.1", "::FFFF:127.0.0.9",
      "0:0:0:0:0:0:0:1", "::ffff:7f00:1" }) do
    assert(Net.loopback(host), host)
    assert(Net.loopback(Net.tcp(host, 80)), host)
  end
  for _, host in ipairs({ "", "localhost", "10.0.0.1", "::2", "127.0.0.1.example", "x127.0.0.1",
      "::ffff:10.0.0.1", "[::1]",
      "127.256.0.1", "127.0.0.01", "127.0.0.1000", "::ffff:127.999.1.1", "::ffff:127.0.0.01" }) do
    assert(not Net.loopback(host), host)
    assert(not Net.loopback(Net.udp(host, 80)), host)
  end
  assert(Net.loopback(Net.unix("/tmp/app.sock")))
end
