--- [`cosmic.net.passage`] in one process: the child's side listens on a
--- copy of the passage's child end, as a child handed it would.
--- cosmic/child_relay_test.tl passes a connection to a sandboxed child.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Passage = require("cosmic.net.passage")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local raw = require("internal.cosmic.socket")
local sys = require("cosmic.sys")

Test.policy{ loopback = { "127.0.0.1" } }

--- Exactly `count` bytes of `conn`, fewer where it ends first.
local function exactly(conn: Net.Conn, count: integer): string
  local got = ""
  while #got < count do
    local data, _ = conn:read(count - #got)
    if not data is string then break end
    got = got .. data
  end
  return got
end

--- The child's side of `gate`, on a copy of its child end, as a child
--- handed the descriptor holds it: the listener takes the copy over.
local function child_side(gate: Passage.Gate): Passage.Listener
  local copy = assert(sys.dup(gate.child_fd))
  return assert(Passage.listen(copy, { timeout_ns = Clock.seconds(5) }))
end

--- A connection the starter dials reaches the listener with the peer it
--- names, and carries bytes both ways; one naming no peer has none.
local function test_a_dialled_connection_names_its_peer()
  Poll.run(function()
    local gate <close> = assert(Passage.open())
    local listener <close> = child_side(gate)
    gate:started()
    local near = assert(gate:dial(Net.tcp("100.64.0.2", 50123)))
    local far = assert(listener:accept())
    local peer = assert(far:peer())
    assert(peer.host == "100.64.0.2" and peer.port == 50123, tostring(peer.host))
    assert(near:write("ping"))
    assert(exactly(far, 4) == "ping")
    assert(far:write("pong"))
    assert(exactly(near, 4) == "pong")
    assert(near:close() and far:close())
    local bare = assert(gate:dial())
    local unnamed = assert(listener:accept())
    assert(unnamed:peer() ~= nil, "no named peer falls back to the socket's own")
    assert(bare:close() and unnamed:close())
  end)
end

--- The starter holds each end it sent until the child says it took it
--- (macOS shuts a socket in flight that no process holds), and lets go
--- then; a child that writes anything but that word is gone.
local function test_a_sent_end_is_held_until_the_child_takes_it()
  Poll.run(function()
    local gate <close> = assert(Passage.open())
    local listener <close> = child_side(gate)
    gate:started()
    local near = assert(gate:dial())
    assert(#gate.held == 1, "the sent end is held")
    local far = assert(listener:accept())
    while #gate.held > 0 do assert(Clock.sleep(Clock.ms(5))) end
    assert(near:write("ok"))
    assert(exactly(far, 2) == "ok")
    assert(near:close() and far:close())
    -- A word for an end never sent is a broken protocol too.
    assert(raw.send(listener.socket:fd(), "+") == 1)
    local third = assert(gate:dial())
    assert(raw.send(listener.socket:fd(), "+") == 1)
    while not gate.gone do assert(Clock.sleep(Clock.ms(5))) end
    assert(third:close())
  end)
  Poll.run(function()
    local gate <close> = assert(Passage.open())
    local listener <close> = child_side(gate)
    gate:started()
    -- Heard while an end is held: the next, which the child leaves.
    local second = assert(gate:dial())
    assert(raw.send(listener.socket:fd(), "?") == 1)
    while not gate.gone do assert(Clock.sleep(Clock.ms(5))) end
    assert(#gate.held == 0, "a gone child's ends are let go")
    assert(second:close())
    local none, why = gate:dial()
    assert(none == nil and tostring(why):find("gone", 1, true) ~= nil, tostring(why))
  end)
end

--- A run ends once its serving does, though the gate stays open past it:
--- nothing hears the child then.
local function test_a_run_ends_with_its_serving()
  local gate <close> = assert(Passage.open())
  local _listener <close> = child_side(gate)
  gate:started()
  Poll.run(function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local serving = Poll.spawn(function() gate:serve(server) end)
    assert(Clock.sleep(Clock.ms(20)))
    serving:cancel()
    assert(serving:join(Clock.seconds(5)))
  end)
  assert(gate.hearing == nil, "nothing hears past the run")
end

--- Serving passes what `accept` admits; one it refuses, or raises for,
--- ends with no byte; once the child's end closes, serving ends and closes
--- what it carried.
local function test_serving_admits_refuses_and_ends_with_the_child()
  Poll.run(function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local gate <close> = assert(Passage.open())
    local listener = child_side(gate)
    gate:started()
    local asked = 0
    local serving = Poll.spawn(function()
      gate:serve(server, { accept = function(_: Net.Conn): boolean
        asked = asked + 1
        if asked == 2 then error("the predicate failed") end
        return asked > 2
      end })
    end)
    for _ = 1, 2 do
      local refused = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
      local got, _ = refused:read(1)
      assert(got == false or got == nil, "a refused connection is closed: " .. tostring(got))
      assert(refused:close())
    end
    local admitted = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    local inside = assert(listener:accept())
    local mine = assert(admitted:address())
    local named = assert(inside:peer())
    assert(named.host == mine.host and named.port == mine.port, "the child is told the peer")
    local at = assert(inside:address())
    assert(at.port == server.address.port, "the child is told where it came in")
    assert(admitted:write("hi"))
    assert(exactly(inside, 2) == "hi")
    -- The child closes its listener, and only that (its connection
    -- stays open): its end of the passage closes, and the carried
    -- connection is closed with the serving.
    assert(listener:close())
    assert(serving:join(Clock.seconds(5)))
    admitted:set_timeout(Clock.seconds(5))
    assert(admitted:read(1) == false, "the carried connection was closed")
    assert(admitted:close())
    assert(inside:close())
  end)
end

--- A child that stops reading still answers: what the client goes on
--- sending ends that way alone. A client that breaks its connection frees
--- its slot while the child holds its own end and says nothing.
local function test_a_side_that_stops_reading_answers_and_a_broken_one_ends()
  Poll.run(function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local gate <close> = assert(Passage.open())
    local listener = child_side(gate)
    gate:started()
    local serving = Poll.spawn(function() gate:serve(server) end)
    local client: Net.Conn = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    local inside: Net.Conn = assert(listener:accept())
    assert(inside:shutdown("read"))
    assert(client:write("more"))
    assert(Clock.sleep(Clock.ms(100)))
    assert(inside:write("answer"))
    assert(exactly(client, 6) == "answer")
    assert(inside:close())
    assert(client:close())
    -- Closed with a byte unread, a TCP connection is reset.
    client = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    inside = assert(listener:accept())
    assert(inside:write("unread"))
    assert(Poll.readable(client.fd, Clock.seconds(5)))
    assert(client:close())
    local held = next(gate.serving)!
    local deadline = Clock.monotonic_ns() + Clock.seconds(5)
    while held.busy > 0 and Clock.monotonic_ns() < deadline do
      assert(Clock.sleep(Clock.ms(10)))
    end
    assert(held.busy == 0, "a broken connection still holds its slot")
    assert(inside:close())
    assert(listener:close())
    assert(serving:join(Clock.seconds(5)))
  end)
end

--- A connection the listener's predicate is still judging when serving is
--- cancelled never reaches the child.
local function test_a_cancelled_serving_passes_nothing_more()
  Poll.run(function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local gate <close> = assert(Passage.open())
    local listener <close> = child_side(gate)
    gate:started()
    local judging, released = false, false
    local serving = Poll.spawn(function()
      gate:serve(server, { accept = function(_: Net.Conn): boolean
        judging = true
        while not released do assert(Clock.sleep(Clock.ms(5))) end
        return true
      end })
    end)
    local conn = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    while not judging do assert(Clock.sleep(Clock.ms(5))) end
    serving:cancel()
    local _, _ = serving:join(Clock.seconds(5))
    released = true
    local got, failure = listener:accept(Clock.ms(300))
    assert(got == nil and failure.kind == "timeout", "a connection reached the child after serving ended: " .. tostring(failure))
    conn:set_timeout(Clock.seconds(5))
    local data, _ = conn:read(1)
    assert(data == false or data == nil, "the connection was closed")
    assert(conn:close())
  end)
end

--- Only a unix stream socket is a passage: a pipe's end is refused.
local function test_a_pipe_is_no_passage()
  local pipe = assert(sys.pipe())
  local listener, why = Passage.listen(pipe.reader)
  assert(listener == nil and tostring(why):find("no unix stream socket", 1, true) ~= nil, tostring(why))
  local closed_reader, _ = sys.close(pipe.reader)
  local closed_writer, _ = sys.close(pipe.writer)
  assert(closed_reader and closed_writer)
end
