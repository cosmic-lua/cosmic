--- [`cosmic.net.passage`] in one process: the child's side listens on a
--- copy of the passage's child end, as a child handed it would.
--- cosmic/child_relay_test.tl passes a connection to a sandboxed child.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local Passage = require("cosmic.net.passage")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local type Stream = require("cosmic.stream")
local Tailscale = require("cosmic.tailscale")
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

--- A loop that always has a connection to take can be cancelled, and
--- loses none of those it has not taken.
local function test_a_busy_accept_loop_can_be_cancelled()
  Poll.run(function()
    local gate <close> = assert(Passage.open())
    local listener <close> = child_side(gate)
    gate:started()
    local near: mut {Net.Conn} = {}
    for _ = 1, 10 do
      local conn = assert(gate:dial())
      near[#near + 1] = conn
    end
    local kind, taken = "", 0
    local task = Poll.spawn(function()
      while taken < #near do
        local conn, why = listener:accept()
        if conn == nil then
          kind = why.kind
          return
        end
        taken = taken + 1
        assert(conn:close())
        -- Work that waits for nothing, longer in all than a task may hold the run.
        local began = Clock.monotonic_ns()
        while Clock.monotonic_ns() - began < Clock.ms(10) do end
      end
    end)
    while taken == 0 do
      assert(Clock.sleep(0))
    end
    task:cancel()
    assert(task:join())
    assert(kind == "cancelled", kind)
    for _ = taken + 1, #near do
      assert(assert(listener:accept(0)):close())
    end
    for _, conn in ipairs(near) do
      assert(conn:close())
    end
  end)
end

--- An accept whose wait has ended, but that is cancelled before it goes on, leaves what came.
local function test_an_accept_cancelled_as_one_comes_leaves_it()
  Poll.run(function()
    local gate <close> = assert(Passage.open())
    local listener <close> = child_side(gate)
    gate:started()
    local tasks: mut {Poll.Task} = {}
    -- Waits first on what accept waits on, so it goes on first.
    local canceller = Poll.spawn(function()
      assert(Poll.readable(listener.socket:fd()))
      tasks[1]!:cancel()
    end)
    local kind = "took one"
    local task = Poll.spawn(function()
      local conn, why = listener:accept()
      if conn == nil then kind = why.kind end
    end)
    tasks[#tasks + 1] = task
    assert(Clock.sleep(Clock.ms(1)))
    local near = assert(gate:dial())
    assert(canceller:join() and task:join())
    assert(kind == "cancelled", kind)
    assert(assert(listener:accept(0)):close() and near:close())
  end)
end

--- An accept cancelled while it reads an opening line says so.
local function test_an_accept_cancelled_in_an_opening_line_fails_cancelled()
  Poll.run(function()
    local gate <close> = assert(Passage.open())
    local listener <close> = child_side(gate)
    gate:started()
    local pair = assert(raw.pair())
    local near, far = pair[1]!, pair[2]!
    assert(raw.sendfds(gate.mine:fd(), { far:fd() }))
    local kind = "took one"
    local task = Poll.spawn(function()
      local conn, why = listener:accept()
      if conn == nil then kind = why.kind end
    end)
    -- The listener's word that it took the end: it waits for the line now.
    assert(Poll.readable(gate.mine:fd()))
    task:cancel()
    assert(task:join())
    assert(kind == "cancelled", kind)
    assert(far:close())
    assert(raw.recv(near:fd(), 1) == "", "the connection taken was left open")
    assert(near:close())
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
    -- A word for an end never sent is a broken protocol too. Both words
    -- go at once: the first lets go of the only end, and a dial that gave
    -- way meanwhile would leave no one to hear a second.
    assert(raw.send(listener.socket:fd(), "++") == 2)
    local third = assert(gate:dial())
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

--- An end the child took is told of at the next `accept` where the
--- channel is full, and this one waits for nothing: the connection comes
--- at once.
local function test_an_untold_end_is_told_of_later()
  local gate <close> = assert(Passage.open())
  local listener <close> = child_side(gate)
  gate:started()
  local pair = assert(raw.pair())
  local near, far = pair[1]!, pair[2]!
  assert(raw.sendfds(gate.mine:fd(), { far:fd() }))
  assert(raw.send(near:fd(), "00007- 0 - 0rest") == 16)
  local filled = 0
  while true do
    local sent = raw.send(listener.socket:fd(), string.rep("+", 4096))
    if sent == nil then break end
    filled = filled + sent
  end
  local began = Clock.monotonic_ns()
  local conn = assert(listener:accept(Clock.ms(50)))
  assert(Clock.monotonic_ns() - began < Clock.seconds(5), "the accept waited for the channel")
  assert(exactly(conn, 4) == "rest", "no byte past the line was taken")
  assert(listener.owed == 1)
  local function drained(): integer
    local count = 0
    while true do
      local data = raw.recv(gate.mine:fd(), 4096)
      if data == nil or data == "" then return count end
      count = count + #data
    end
  end
  assert(drained() == filled)
  local none, why = listener:accept(0)
  assert(none == nil and why.kind == "timeout", tostring(why))
  assert(listener.owed == 0 and drained() == 1, "the next accept told of the end")
  assert(conn:close())
  assert(near:close())
  assert(far:close())
end

--- A frame whose end the child cannot take (here two at once, cut short
--- as one is where no descriptor is free) frees its place, and the passage
--- goes on.
local function test_an_end_the_child_cannot_take_frees_its_place()
  Poll.run(function()
    local gate <close> = assert(Passage.open())
    local listener <close> = child_side(gate)
    gate:started()
    local before = assert(gate:dial())
    local held = gate.held[1]!
    local first = assert(listener:accept())
    while #gate.held > 0 do assert(Clock.sleep(Clock.ms(5))) end
    -- The frame's place is filled by an end already let go, which closes
    -- again as nothing.
    assert(raw.sendfds(gate.mine:fd(), { gate.mine:fd(), gate.mine:fd() }))
    gate.held[1] = held
    local none, why = listener:accept()
    assert(none == nil and why.kind ~= "closed", tostring(why))
    local after = assert(gate:dial())
    local taken = assert(listener:accept())
    while #gate.held > 0 do assert(Clock.sleep(Clock.ms(5))) end
    assert(not gate.gone)
    assert(before:close() and first:close() and after:close() and taken:close())
  end)
end

--- A Reader over a text, which counts its reads.
local class Counted is Stream.Reader
  mut rest: string
  mut reads: integer
  skip?: function(Counted, n: integer): (true) | (nil, Failure)

  function close(self): (true) | (nil, Failure)
    self.rest = ""
    return true
  end

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    self.reads = self.reads + 1
    if self.rest == "" then return false end
    local most = max_bytes or #self.rest
    local data = self.rest:sub(1, most)
    self.rest = self.rest:sub(most + 1)
    return data
  end
end

--- The longest line is read in two reads, and no byte past it.
local function test_an_opening_line_is_read_whole()
  local line = "- 0 - 0 " .. string.rep("w", 16376)
  local from: Counted = { rest = "16384" .. line .. "rest", reads = 0, skip = nil }
  assert(Passage.opening(from) == line)
  assert(from.reads == 2 and from.rest == "rest", tostring(from.reads))
end

--- A listener whose accept fails with each of `failures` in turn, then is
--- closed for good.
local class Failing is Net.Acceptor
  address: Net.Address
  mut failures: mut {string}

  function accept(self, _wait_ns?: integer): (Net.Conn) | (nil, Failure)
    local message = table.remove(self.failures, 1)
    if message == nil then return nil, Failure.closed("done") end
    return nil, Failure.new(message)
  end

  function close(self): (true) | (nil, Failure)
    self.failures = {}
    return true
  end
end

--- A listener that fails to accept is reported once for failures in a row.
local function test_a_listener_that_fails_is_reported_once()
  Poll.run(function()
    local gate <close> = assert(Passage.open())
    local _listener <close> = child_side(gate)
    gate:started()
    local troubles: mut {string} = {}
    local failing: Failing = { address = Net.tcp("127.0.0.1", 0), failures = { "no descriptor", "still none" } }
    gate:serve(failing, { on_error = function(trouble: string) troubles[#troubles + 1] = trouble end })
    assert(table.concat(troubles, "|") == "accepting: no descriptor", table.concat(troubles, "|"))
  end)
end

--- A line's length that is no number, or past the most, is refused.
local function test_a_line_of_no_length_is_refused()
  local gate <close> = assert(Passage.open())
  local listener <close> = child_side(gate)
  gate:started()
  for _, opening in ipairs({ "- 0 - 0\n", "00000", "99999", "+0007- 0 - 0" }) do
    local pair = assert(raw.pair())
    local near, far = pair[1]!, pair[2]!
    assert(raw.sendfds(gate.mine:fd(), { far:fd() }))
    assert(raw.send(near:fd(), opening) == #opening)
    local none, why = listener:accept()
    assert(none == nil and tostring(why):find("no length of its line", 1, true) ~= nil, opening .. ": " .. tostring(why))
    assert(near:close())
    assert(far:close())
  end
end

--- A run a task's raise ended leaves the gate as a finished one does: in
--- the next run the child is heard, and its end ends the serving.
local function test_a_gate_serves_again_after_a_run_that_raised()
  local gate <close> = assert(Passage.open())
  local listener = child_side(gate)
  gate:started()
  local raised, why = pcall(Poll.run, function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local _ = Poll.spawn(function() gate:serve(server) end)
    local _ = assert(gate:dial())
    assert(Clock.sleep(Clock.ms(20)))
    error("a task failed")
  end)
  assert(not raised and tostring(why):find("a task failed", 1, true) ~= nil, tostring(why))
  assert(next(gate.serving) == nil, "the raising run's serving is over")
  Poll.run(function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local serving = Poll.spawn(function() gate:serve(server) end)
    assert(Clock.sleep(Clock.ms(20)))
    assert(listener:close())
    assert(serving:join(Clock.seconds(5)), "the child's end ended nothing: it was not heard")
  end)
end

--- A gate with every place full when its run raised hears, in the next,
--- the child that has taken them since, and passes on.
local function test_a_full_gate_passes_on_after_a_run_that_raised()
  local gate <close> = assert(Passage.open())
  local listener <close> = child_side(gate)
  gate:started()
  local raised, _ = pcall(Poll.run, function()
    for _ = 1, 64 do
      local _ = assert(gate:dial())
    end
    error("a task failed")
  end)
  assert(not raised and #gate.held == 64)
  for _ = 1, 64 do
    assert(assert(listener:accept()):close())
  end
  Poll.run(function()
    local near = assert(gate:dial())
    local far = assert(listener:accept())
    while #gate.held > 0 do assert(Clock.sleep(Clock.ms(5))) end
    assert(near:close() and far:close())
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
    local troubles: mut {string} = {}
    local serving = Poll.spawn(function()
      gate:serve(server, { accept = function(_: Net.Conn): boolean
        asked = asked + 1
        if asked == 2 then error("the predicate failed") end
        return asked > 2
      end, on_error = function(trouble: string) troubles[#troubles + 1] = trouble end })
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
    -- One refused is no trouble; one the predicate raised for is.
    assert(#troubles == 1 and troubles[1]!:find("the predicate failed", 1, true) ~= nil, table.concat(troubles, "\n"))
  end)
end

--- With `whois`, the child is told who each connection comes from on its
--- opening line: a peer as its whois, false or this node itself as
--- `null`; one whose whois fails, raises, or is too long to tell never
--- reaches the child. Without it, nothing is told.
local function test_serving_tells_the_child_who_the_peer_is()
  local who: Tailscale.WhoIs = {
    node = { id = 7, stable_id = "nA", name = "laptop.tail1234.ts.net", host_name = "laptop", os = "macOS",
      user_id = 42, addresses = { "100.64.0.2" }, tags = {} },
    user = { id = 42, login_name = "will@example.com", display_name = "Will Me" },
    tagged = false, caps = { ["example.com/cap/admin"] = { { level = "all" } } }, own = false,
  }
  local huge: Tailscale.WhoIs = { ...who, user = { ...who.user, display_name = string.rep("x", 20000) } }
  Poll.run(function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local gate <close> = assert(Passage.open())
    local listener <close> = child_side(gate)
    gate:started()
    local asked = 0
    local troubles: mut {string} = {}
    local serving = Poll.spawn(function()
      gate:serve(server, { whois = function(_: Net.Conn): (Tailscale.WhoIs | false) | (nil, Failure)
        asked = asked + 1
        if asked == 1 then return who end
        if asked == 2 then return false end
        if asked == 3 then return { ...who, own = true } end
        if asked == 4 then return nil, Failure.new("tailscale: connect: refused") end
        if asked == 5 then error("the whois failed") end
        if asked == 6 then return huge end
        return who
      end, on_error = function(trouble: string) troubles[#troubles + 1] = trouble end })
    end)
    local function told(): string?
      local outside = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
      local inside = assert(listener:accept())
      local whois = inside.whois
      assert(outside:close() and inside:close())
      return whois
    end
    local first = assert(told())
    local back = assert(Tailscale.whois_decode(first))
    assert(back.user.display_name == "Will Me" and back.caps["example.com/cap/admin"] ~= nil, first)
    assert(told() == "null" and told() == "null")
    for _ = 4, 6 do
      local refused = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
      local got, _ = refused:read(1)
      assert(got == false or got == nil, "an untold connection is closed: " .. tostring(got))
      assert(refused:close())
    end
    -- The next one the child takes is the seventh: none of 4 to 6 reached it.
    assert(told() == first)
    assert(#troubles == 3, table.concat(troubles, "\n"))
    for i, said in ipairs({ "whois: tailscale: connect: refused", "the whois failed", "would be longer than" }) do
      local trouble = assert(troubles[i])
      assert(trouble:find("a connection from 127.0.0.1:", 1, true) == 1 and trouble:find(said, 1, true) ~= nil, trouble)
    end
    serving:cancel()
    assert(serving:join(Clock.seconds(5)))
    local near = assert(gate:dial(Net.tcp("100.64.0.2", 1)))
    local far = assert(listener:accept())
    assert(far.whois == nil, "a dial tells nothing of who")
    assert(near:close() and far:close())
  end)
end

--- From end to end: an HTTP server in the child, over the passage, gets
--- the whois the starter told on each request; once the child closes the
--- passage, the server ends.
local function test_a_request_over_the_passage_carries_the_whois()
  local who: Tailscale.WhoIs = {
    node = { id = 7, stable_id = "nA", name = "laptop.tail1234.ts.net", host_name = "laptop", os = "macOS",
      user_id = 42, addresses = { "100.64.0.2" }, tags = {} },
    user = { id = 42, login_name = "will@example.com", display_name = "Will" }, tagged = false, caps = {},
    own = false,
  }
  local gate <close> = assert(Passage.open())
  local listener = child_side(gate)
  gate:started()
  local body = ""
  local served, why = Server.serve{
    listening = { listener },
    handle = function(req: Server.Request): Server.Reply
      return { status = 200, body = req.whois or "none" }
    end,
    on_start = function(): (true) | (nil, Failure)
      local tcp = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
      local _ = Poll.spawn(function()
        gate:serve(tcp, { whois = function(_: Net.Conn): (Tailscale.WhoIs | false) | (nil, Failure)
          return who
        end })
      end)
      local _ = Poll.spawn(function()
        local conn = assert(Net.connect(tcp.address, { timeout_ns = Clock.seconds(5) }))
        assert(conn:write("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"))
        while true do
          local data, _ = conn:read(4096)
          if not data is string then break end
          body = body .. data
        end
        assert(conn:close() and listener:close() and tcp:close())
      end)
      return true
    end,
  }
  assert(served == nil and why.kind == "closed", tostring(why))
  local told = Tailscale.whois_encode(who)
  assert(body:sub(-#told) == told, body)
end

--- A child that stops reading still answers: what the client goes on
--- sending ends that way alone. A client that breaks its connection frees
--- its slot while the child holds its own end and says nothing.
local function test_a_side_that_stops_reading_answers_and_a_broken_one_ends()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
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
    -- A splice reads the child for five seconds more, as its comment says.
    local deadline = Clock.monotonic_ns() + Clock.seconds(15)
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
--- cancelled never reaches the child, even where the predicate waits past
--- the cancel of its task and then admits it.
local function test_a_cancelled_serving_passes_nothing_more()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  Poll.run(function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local gate <close> = assert(Passage.open())
    local listener <close> = child_side(gate)
    gate:started()
    local judging, released = false, false
    local serving = Poll.spawn(function()
      gate:serve(server, { accept = function(_: Net.Conn): boolean
        judging = true
        -- A cancel ends one sleep: the next ones sleep again.
        while not released do local _, _ = Clock.sleep(Clock.ms(5)) end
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

--- Once the starter closes the passage, its listener's accept fails as
--- closed for good, and Net.serve over it alone reports that once and
--- returns, rather than accept again for ever.
local function test_net_serve_over_a_closed_passage_returns()
  local gate = assert(Passage.open())
  local copy = assert(sys.dup(gate.child_fd))
  local listener = assert(Passage.listen(copy))
  gate:close()
  local reported: mut {string} = {}
  local served, why = Net.serve({ listeners = {}, listening = { listener }, serve = function(conn: Net.Conn)
    local _, _ = conn:close()
  end, on_error = function(trouble: string) reported[#reported + 1] = trouble end })
  assert(served == nil and why.kind == "closed" and why.message:find("closed permanently", 1, true) ~= nil, tostring(why))
  assert(#reported == 1 and reported[1]:find("the starter closed the passage", 1, true) ~= nil, table.concat(reported, "\n"))
end

--- Only a unix stream socket is a passage: a pipe's end is refused.
local function test_a_pipe_is_no_passage()
  local pipe = assert(sys.pipe())
  local listener, why = Passage.listen(pipe.reader)
  assert(listener == nil and tostring(why):find("not a unix stream socket", 1, true) ~= nil, tostring(why))
  local closed_reader, _ = sys.close(pipe.reader)
  local closed_writer, _ = sys.close(pipe.writer)
  assert(closed_reader and closed_writer)
end
