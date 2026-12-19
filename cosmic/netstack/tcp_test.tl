--- Two stacks wired back to back through a [`Wire`] that carries their
--- packets one at a time, loses, repeats and reorders them as a seeded
--- source says, and moves a clock of its own only when nothing is in
--- flight: TCP's handshake, transfer, closes, resets, recovery from loss
--- and from a shut window, all on a clock the test controls.

local Bench = require("cosmic.bench")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local Rand = require("cosmic.rand")
local tcp = require("cosmic.netstack.tcp")

local A4 <const> = "100.64.0.1"
local B4 <const> = "100.64.0.2"
local A6 <const> = "fd7a:115c:a1e0::1"
local B6 <const> = "fd7a:115c:a1e0::2"

--- A packet in flight, and the stack it goes to.
local record Flight
  to: Netstack.Stack
  bytes: string
end

--- What a wire does to the packets it carries, each a chance from 0 to 1.
local record Faults
  loss?: number
  duplicate?: number
  reorder?: number
  --- Drops a packet where it returns true, before any chance.
  mut drop?: function(from_a: boolean, bytes: string): boolean
end

--- The buffers of the stacks a wire joins, nil for the default.
local record Sizes
  receive_bytes?: integer
  send_bytes?: integer
end

local record Wire
  a: Netstack.Stack
  b: Netstack.Stack
  --- The time both stacks read, in its one element.
  clock: mut {integer}
  flight: mut {Flight}
  draw: Rand.Source
  mut faults: Faults
  mut delivered: integer
end

--- Two stacks, A and B, on a wire with `faults`.
local function wire(faults?: Faults, opts?: Sizes): Wire
  local clock: mut {integer} = { 1000000000 }
  local o = opts or {}
  local function made(v4: string, v6: string, seed: integer): Netstack.Stack
    return assert(Netstack.new({
      addresses = { v4, v6 }, seed = seed, clock = function(): integer return clock[1]! end,
      receive_bytes = o.receive_bytes, send_bytes = o.send_bytes,
    }))
  end
  local w: Wire = {
    a = made(A4, A6, 1), b = made(B4, B6, 2), clock = clock, flight = {}, draw = Rand.new(7),
    faults = faults or {}, delivered = 0,
  }
  return w
end

--- Moves the wire's clock to `at`.
local function advance(w: Wire, at: integer)
  if at > w.clock[1]! then w.clock[1] = at end
end

--- Puts what each stack sent in flight, as the faults say.
local function collect(w: Wire)
  for side = 1, 2 do
    local from_a = side == 1
    local from = if from_a then w.a else w.b end
    local to = if from_a then w.b else w.a end
    for _, bytes in ipairs(from:packets()) do
      local f = w.faults
      local drop = f.drop
      if drop ~= nil and drop(from_a, bytes) then
        -- dropped by the test
      elseif f.loss ~= nil and w.draw:float() < f.loss then
        -- lost
      else
        w.flight[#w.flight + 1] = { to = to, bytes = bytes }
        if f.duplicate ~= nil and w.draw:float() < f.duplicate then
          w.flight[#w.flight + 1] = { to = to, bytes = bytes }
        end
      end
    end
  end
end

--- Carries packets, and moves the clock to the next timer when none is
--- in flight, until `done` holds or `steps` run out: whether it held.
local function pump(w: Wire, done: function(): boolean, steps?: integer): boolean
  for _ = 1, steps or 2000000 do
    if done() then return true end
    collect(w)
    if #w.flight > 0 then
      local at = 1
      local reorder = w.faults.reorder
      if reorder ~= nil and #w.flight > 1 and w.draw:float() < reorder then
        at = w.draw:int(2, #w.flight)
      end
      local f = table.remove(w.flight, at)!
      w.delivered = w.delivered + 1
      f.to:input(f.bytes)
    else
      local da, db = w.a:deadline(), w.b:deadline()
      local next_at: integer? = da
      if db ~= nil and (next_at == nil or db < next_at) then next_at = db end
      if next_at == nil then return done() end
      advance(w, next_at)
      w.a:tick()
      w.b:tick()
    end
  end
  return done()
end

--- The only connection `stack` holds.
local function only_tcb(stack: Netstack.Stack): tcp.Tcb
  local found: tcp.Tcb? = nil
  for _, t in pairs(stack.tcbs) do
    assert(found == nil, "more than one connection")
    found = t
  end
  if found == nil then error("no connection") end
  return found
end

--- How many connections `stack` holds.
local function count(stack: Netstack.Stack): integer
  local n = 0
  for _ in pairs(stack.tcbs) do
    n = n + 1
  end
  return n
end

--- A connection from A to B's listener at `port`, both ends established.
local function connected(w: Wire, host: string, port: integer): Net.Conn, Net.Conn
  local listener = assert(w.b:listen(port))
  local client = assert(w.a:open(host, port))
  local server: Net.Conn? = nil
  assert(pump(w, function(): boolean
    if server == nil then
      local got, _ = listener:accept(0)
      server = got
    end
    return server ~= nil and only_tcb(w.a).state == "ESTABLISHED"
  end), "the handshake completes")
  client:set_timeout(0)
  local s = assert(server)
  s:set_timeout(0)
  return client, s
end

--- `n` bytes drawn from `seed`.
local function payload(n: integer, seed: integer): string
  return Rand.new(seed):bytes(n)
end

--- Sends `data` from `from` to `to` through the wire, reading as it
--- comes; what `to` read, once `from` has written it all and closed,
--- and `to` read to its end.
local function transfer(w: Wire, from: Net.Conn, from_stack: Netstack.Stack, to: Net.Conn, data: string,
                        steps?: integer): string
  local got: mut {string} = {}
  local at = 1
  local ended = false
  local ok = pump(w, function(): boolean
    if at <= #data then
      local tcb: tcp.Tcb? = nil
      for _, t in pairs(from_stack.tcbs) do
        local mine = assert(from:address())
        if t.source_port == mine.port then tcb = t end
      end
      local room = assert(tcb):room()
      if room > 0 then
        local piece = data:sub(at, at + room - 1)
        local _, _ = from:write(piece)
        at = at + #piece
        if at > #data then assert(from:shutdown("write")) end
      end
    end
    while true do
      local chunk, why = to:read()
      if chunk == nil then
        assert(why.kind == "timeout", tostring(why))
        break
      end
      if chunk == false then
        ended = true
        break
      end
      got[#got + 1] = chunk
    end
    return ended
  end, steps)
  assert(ok, "the transfer ends: read " .. tostring(#table.concat(got)) .. " of " .. tostring(#data))
  return table.concat(got)
end

local function test_a_handshake_connects_over_ipv4_and_ipv6()
  for _, hosts in ipairs({ { B4, A4 }, { B6, A6 } }) do
    local w = wire()
    local client, server = connected(w, hosts[1]!, 80)
    local peer = assert(server:peer())
    local client_address = assert(client:address())
    assert(peer.host == hosts[2] and peer.port == client_address.port, peer.host)
    local client_peer = assert(client:peer())
    assert(client_peer.port == 80)
    assert(client:write("ping"))
    assert(pump(w, function(): boolean return only_tcb(w.b).recv_len == 4 end))
    assert(server:read() == "ping")
  end
end

local function test_bulk_transfer_is_exact_both_ways()
  local w = wire()
  local client, server = connected(w, B4, 80)
  local data = payload(3 * 1024 * 1024 + 17, 1)
  local got = transfer(w, client, w.a, server, data)
  assert(#got == #data and Hash.hex_sha256(got) == Hash.hex_sha256(data), "the bytes arrive whole")
  local back = payload(500000, 2)
  local returned = transfer(w, server, w.b, client, back)
  assert(returned == back)
end

local function test_bulk_transfer_over_ipv6()
  local w = wire()
  local client, server = connected(w, B6, 443)
  local data = payload(1024 * 1024, 3)
  assert(transfer(w, client, w.a, server, data) == data)
end

--- Both ends closed, as `first` and then `second` close, and the wire
--- run until both stacks hold nothing: TIME-WAIT ends on its timer.
local function closes(order: string)
  local w = wire()
  local client, server = connected(w, B4, 80)
  assert(client:write("hello"))
  assert(pump(w, function(): boolean return only_tcb(w.b).recv_len == 5 end))
  assert(server:read() == "hello")
  local client_tcb, server_tcb = only_tcb(w.a), only_tcb(w.b)
  if order == "client" then
    assert(client:close())
    assert(pump(w, function(): boolean return server_tcb.fin_received end))
    assert(server:read() == false)
    assert(server:close())
  elseif order == "server" then
    assert(server:close())
    assert(pump(w, function(): boolean return client_tcb.fin_received end))
    assert(client:read() == false)
    assert(client:close())
  else
    -- Each FIN leaves before the other arrives: both pass CLOSING.
    assert(client:close())
    assert(server:close())
  end
  local passed_closing = false
  assert(pump(w, function(): boolean
    if client_tcb.state == "CLOSING" or server_tcb.state == "CLOSING" then passed_closing = true end
    return count(w.a) == 0 and count(w.b) == 0
  end), "both ends are released")
  assert(client_tcb.failure == "" and server_tcb.failure == "", client_tcb.failure .. server_tcb.failure)
  if order == "simultaneous" then
    assert(passed_closing, "a simultaneous close passes CLOSING")
    assert(client_tcb.state == "CLOSED" and server_tcb.state == "CLOSED")
  else
    -- The end that closed first waited in TIME-WAIT; the other did not.
    local first = if order == "client" then client_tcb else server_tcb end
    assert(first.state == "CLOSED")
  end
end

local function test_the_client_closes_first()
  closes("client")
end

local function test_the_server_closes_first()
  closes("server")
end

local function test_both_close_at_once()
  closes("simultaneous")
end

local function test_a_half_closed_connection_still_carries_the_reply()
  local w = wire()
  local client, server = connected(w, B4, 80)
  assert(client:write("question"))
  assert(client:shutdown("write"))
  local request: mut {string} = {}
  assert(pump(w, function(): boolean
    local chunk, _ = server:read()
    if chunk is string then request[#request + 1] = chunk end
    return chunk == false
  end))
  assert(table.concat(request) == "question")
  assert(server:write("answer"))
  assert(server:close())
  local reply: mut {string} = {}
  assert(pump(w, function(): boolean
    local chunk, _ = client:read()
    if chunk is string then reply[#reply + 1] = chunk end
    return chunk == false
  end))
  assert(table.concat(reply) == "answer")
end

local function test_a_dial_to_a_closed_port_is_refused()
  local w = wire()
  local client = assert(w.a:open(B4, 81))
  client:set_timeout(0)
  local why: Failure? = nil
  assert(pump(w, function(): boolean
    local chunk, failure = client:read()
    assert(chunk == nil)
    if failure.kind ~= "timeout" then why = failure end
    return why ~= nil
  end))
  assert(assert(why).message == "connection refused", tostring(why))
  assert(count(w.a) == 0)
end

local function test_an_abort_resets_the_peer()
  local w = wire()
  local client, server = connected(w, B4, 80)
  assert(client:abort())
  local why: Failure? = nil
  assert(pump(w, function(): boolean
    local _, failure = server:read()
    if failure ~= nil and failure.kind ~= "timeout" then why = failure end
    return why ~= nil
  end))
  assert(assert(why).message == "connection reset by peer", tostring(why))
  local _, failed = server:write("more")
  assert(failed ~= nil and failed.message == "connection reset by peer")
  assert(count(w.a) == 0 and count(w.b) == 0)
end

local function test_closing_with_unread_data_resets()
  local w = wire()
  local client, server = connected(w, B4, 80)
  assert(client:write("unread"))
  assert(pump(w, function(): boolean return only_tcb(w.b).recv_len == 6 end))
  assert(server:close())
  local why: Failure? = nil
  assert(pump(w, function(): boolean
    local _, failure = client:read()
    if failure ~= nil and failure.kind ~= "timeout" then why = failure end
    return why ~= nil
  end))
  assert(assert(why).message == "connection reset by peer", tostring(why))
end

local function test_a_lost_syn_is_sent_again()
  local dropped = 0
  local w = wire({ drop = function(from_a: boolean, bytes: string): boolean
    -- The first two SYNs from A.
    if from_a and dropped < 2 and #bytes == 20 + 20 + 8 then
      dropped = dropped + 1
      return true
    end
    return false
  end })
  local client, server = connected(w, B4, 80)
  assert(dropped == 2)
  assert(client:write("late"))
  assert(pump(w, function(): boolean return only_tcb(w.b).recv_len == 4 end))
  assert(server:read() == "late")
end

local function test_loss_duplication_and_reordering_leave_the_bytes_exact()
  local w = wire({ loss = 0.05, duplicate = 0.03, reorder = 0.1 })
  local client, server = connected(w, B4, 80)
  local data = payload(1024 * 1024, 4)
  local got = transfer(w, client, w.a, server, data)
  assert(#got == #data and got == data, "the bytes arrive whole")
  local back = payload(200000, 5)
  assert(transfer(w, server, w.b, client, back) == back)
end

local function test_heavy_loss_still_completes()
  local w = wire({ loss = 0.25, reorder = 0.2, duplicate = 0.1 })
  local client, server = connected(w, B6, 80)
  local data = payload(200000, 6)
  assert(transfer(w, client, w.a, server, data) == data)
end

local function test_three_duplicate_acks_retransmit_before_the_timer()
  local lost = false
  local w = wire()
  w.faults = { drop = function(from_a: boolean, bytes: string): boolean
    -- The fifth data segment A sends, once.
    if from_a and not lost and #bytes > 1000 then
      local seq = string.unpack(">I4", bytes, 25)
      local tcb = only_tcb(w.a)
      if seq == (tcb.iss + 1 + 4 * tcb.snd_mss) & 0xffffffff then
        lost = true
        return true
      end
    end
    return false
  end }
  local client, server = connected(w, B4, 80)
  local start = w.clock
  local began = start[1]!
  local data = payload(100000, 7)
  assert(transfer(w, client, w.a, server, data) == data)
  assert(lost, "a segment was dropped")
  -- Recovered by three duplicate ACKs, not the RTO (200 ms at least):
  -- only delayed ACKs move the clock.
  assert(start[1]! - began < 200000000, tostring(start[1]! - began))
end

local function test_a_shut_window_opens_again()
  local w = wire(nil, { receive_bytes = 64 * 1024 })
  local client, server = connected(w, B4, 80)
  local data = payload(400000, 8)
  local at = 1
  -- B reads nothing: A fills B's window, and then stops.
  pump(w, function(): boolean
    local room = only_tcb(w.a):room()
    if room > 0 and at <= #data then
      local piece = data:sub(at, at + room - 1)
      local _, _ = client:write(piece)
      at = at + #piece
    end
    return false
  end, 20000)
  local a_tcb, b_tcb = only_tcb(w.a), only_tcb(w.b)
  assert(a_tcb.snd_wnd == 0, "the window is shut: " .. tostring(a_tcb.snd_wnd))
  assert(b_tcb.recv_len == 64 * 1024, tostring(b_tcb.recv_len))
  -- Zero-window probes kept going meanwhile, on the persist timer.
  assert(a_tcb.persist_backoff > 0, "the window was probed")
  -- The window update that reading sends is lost: a probe finds the
  -- window open all the same.
  local lose_updates = true
  w.faults.drop = function(from_a: boolean, _bytes: string): boolean
    return not from_a and lose_updates
  end
  local got: mut {string} = {}
  local chunk, _ = server:read(1000000)
  assert(chunk is string)
  got[#got + 1] = chunk
  pump(w, function(): boolean return false end, 50)
  lose_updates = false
  local rest = transfer(w, client, w.a, server, data:sub(at))
  local all = table.concat(got) .. rest
  assert(all == data, "the bytes arrive whole: " .. tostring(#all))
end

local function test_a_listener_backlog_drops_what_it_cannot_hold()
  local w = wire()
  local listener = assert(w.b:listen(80, { backlog = 1 }))
  local first = assert(w.a:open(B4, 80))
  local second = assert(w.a:open(B4, 80))
  first:set_timeout(0)
  second:set_timeout(0)
  pump(w, function(): boolean return false end, 200)
  assert(count(w.b) == 1, "one connection waits; the other's SYN was dropped")
  assert(listener:accept(0))
  local _, _ = listener:close()
end

local function bench_bulk_transfer(b: Bench.B)
  local data = payload(1024 * 1024, 9)
  b.bytes = #data
  b.reset()
  for _ = 1, b.n do
    local w = wire()
    local client, server = connected(w, B4, 80)
    assert(transfer(w, client, w.a, server, data) == data)
  end
end
