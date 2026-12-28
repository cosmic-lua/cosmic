--- Two stacks wired back to back through a [`Wire`] that carries their
--- packets one at a time, delays, loses, repeats and reorders them as a
--- seeded source says, and moves a clock of its own only when nothing
--- is due: TCP's handshake, transfer, closes, resets, recovery from loss
--- and from a shut window, all on a clock the test controls.

local Bench = require("cosmic.bench")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local NetstackFixture = require("internal.build.netstack_fixture")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local sys = require("cosmic.sys")
local tcp = require("cosmic.netstack.tcp")
local Test = require("cosmic.test")
local text = require("internal.cosmic.text")

local A4 <const> = "100.64.0.1"
local B4 <const> = "100.64.0.2"
local A6 <const> = "fd7a:115c:a1e0::1"
local B6 <const> = "fd7a:115c:a1e0::2"
--- How many seeds the test of closes in any order runs.
local SOAKS <const> = 60

--- A packet in flight, and the stack it goes to.
local record Flight
  to: Netstack.Stack
  bytes: string
  --- When it arrives.
  at: integer
end

--- What a wire does to the packets it carries, each a chance from 0 to 1.
local record Faults
  loss?: number
  duplicate?: number
  reorder?: number
  --- How long each packet takes, one way; none by default.
  delay_ns?: integer
  --- Drops a packet where it returns true, before any chance.
  mut drop?: function(from_a: boolean, bytes: string): boolean
  --- How much longer than `delay_ns` a packet takes.
  mut late?: function(from_a: boolean, bytes: string): integer
end

--- The buffers and TIME-WAIT limit of the stacks a wire joins, nil
--- for the default.
local record Sizes
  receive_bytes?: integer
  send_bytes?: integer
  time_wait_limit?: integer
  keepalive_ns?: integer
  --- Whether A offers SACK, and B where `sack_b` is not nil.
  sack?: boolean
  sack_b?: boolean
  --- A's way out takes this many more packets, where given.
  room?: function(destination: string): integer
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
  --- Connections looked at, and their stacks, to look at once closed too.
  seen: mut {tcp.Tcb: Netstack.Stack}
end

--- The TCP segments among `packets`.
local function segments(packets: {string}): {tcp.Segment}
  local all: mut {tcp.Segment} = {}
  for _, bytes in ipairs(packets) do
    all[#all + 1] = assert(tcp.parse(Packet.payload(assert(Packet.parse(bytes)))))
  end
  return all
end

--- What `conn` has to read now, all of it.
local function drained(conn: Net.Conn): string
  local got: mut {string} = {}
  while true do
    local chunk, _ = conn:read()
    if not chunk is string then break end
    got[#got + 1] = chunk
  end
  return table.concat(got)
end

--- Two stacks, A and B, on a wire with `faults`.
local function wire(faults?: Faults, opts?: Sizes): Wire
  local clock: mut {integer} = { 1000000000 }
  local o = opts or {}
  local function made(v4: string, v6: string, seed: integer, sack?: boolean): Netstack.Stack
    return NetstackFixture.held({
      addresses = { v4, v6 }, seed = seed, clock = function(): integer return clock[1]! end,
      receive_bytes = o.receive_bytes, send_bytes = o.send_bytes, time_wait_limit = o.time_wait_limit,
      keepalive_ns = o.keepalive_ns, sack = sack, room = if seed == 1 then o.room else nil end,
    })
  end
  local w: Wire = {
    a = made(A4, A6, 1, o.sack), b = made(B4, B6, 2, if o.sack_b ~= nil then o.sack_b else o.sack end), clock = clock, flight = {}, draw = Rand.new(7),
    faults = faults or {}, delivered = 0, seen = {},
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
    for _, bytes in ipairs(NetstackFixture.sent(from)) do
      local f = w.faults
      local drop = f.drop
      if drop ~= nil and drop(from_a, bytes) then
        -- dropped by the test
      elseif f.loss ~= nil and w.draw:float() < f.loss then
        -- lost
      else
        local late = f.late
        local at = w.clock[1]! + (f.delay_ns or 0) + (if late ~= nil then late(from_a, bytes) else 0 end)
        -- The first is due first.
        local i = #w.flight
        while i > 0 and w.flight[i]!.at > at do i = i - 1 end
        table.insert(w.flight, i + 1, { to = to, bytes = bytes, at = at })
        if f.duplicate ~= nil and w.draw:float() < f.duplicate then
          w.flight[#w.flight + 1] = { to = to, bytes = bytes, at = at }
        end
      end
    end
  end
end

--- What holds of `tcb` between any two calls, whatever came: each timer it
--- needs runs, and none runs that it does not; what it owes is sent.
local function sound(stack: Netstack.Stack, tcb: tcp.Tcb, now: integer)
  local function rule(holds: boolean, what: string)
    if not holds then error(("%s: %s"):format(tcb.state, what), 0) end
  end
  local state = tcb.state
  if state == "CLOSED" then
    rule(tcb:deadline() == nil, "a timer of a closed connection runs")
    return
  end
  local first, own = stack:deadline(), tcb:deadline()
  rule(own == nil or (first ~= nil and first <= own), "the stack does not know of a timer")
  local waits = state == "TIME-WAIT" or (state == "FIN-WAIT-2" and tcb.released)
  rule((tcb.wait_at ~= nil) == waits, "the wait after a close runs just where one is due")
  local wait_at = tcb.wait_at
  rule(wait_at == nil or wait_at <= now + Clock.seconds(1), "the wait after a close ends in time")
  if state == "TIME-WAIT" then
    rule(tcb.rto_at == nil and tcb.persist_at == nil and tcb.reo_at == nil and tcb.tlp_at == nil, "it sends again")
    return
  end
  rule(not tcb.ack_now, "an ACK is owed")
  rule(tcb.unacked < 2 and (tcb.unacked == 0 or tcb.delack_at ~= nil), "data has no ACK to come")
  rule(tcb.snd_una == tcb.snd_max or tcb.rto_at ~= nil or tcb.persist_at ~= nil, "nothing sends again what is in flight")
  if tcb.una_at < 0 then return end
  local shut = tcb.snd_wnd == 0 and tcb.snd_nxt == tcb.snd_una and tcb:unsent()
  rule(not shut or tcb.persist_at ~= nil or tcb.stalled_at ~= nil, "nothing probes the shut window")
  rule(tcb.cwnd >= tcb.snd_mss, "the congestion window holds no segment")
  local idle = tcb.snd_una == tcb.snd_max and tcb.snd_wnd >= tcb.max_snd_wnd // 2 and tcb.snd_wnd > 0
  rule(not idle or not tcb:unsent() or tcb.stalled_at ~= nil, "it holds what it may send")
  rule(tcb.recv_len <= tcb.receive_bytes, "it holds more than its window")
  rule(tcb.read_shut == false or tcb.recv_len == 0, "it holds what nobody reads")
  local held, past = 0, tcb.una_at
  for i, at in ipairs(tcb.sacked_at) do
    rule(at > past, "what the peer holds is in order, and past what is acked")
    past = tcb.sacked_end[i]!
    held = held + past - at
  end
  rule(past <= tcb:max_at() and held == tcb.sacked_bytes, "the count of what the peer holds")
  rule(tcb.send_first > tcb.send_last or tcb.send_at[tcb.send_first]! <= tcb.una_at, "it dropped what is not acked")
end

--- [`sound`] of what each stack holds, a few connections of many, and of
--- those looked at before that are closed since.
local function all_sound(w: Wire)
  for _, stack in ipairs({ w.a, w.b }) do
    local seen = 0
    for _, tcb in pairs(stack.tcbs) do
      w.seen[tcb] = stack
      seen = seen + 1
      if seen == 4 then break end
    end
  end
  for tcb, stack in pairs(w.seen) do
    sound(stack, tcb, w.clock[1]!)
    if tcb.state == "CLOSED" then w.seen[tcb] = nil end
  end
end

--- Carries packets, and moves the clock to the next arrival or timer
--- when none is due, until `done` holds or `steps` run out: whether it held.
local function pump(w: Wire, done: function(): boolean, steps?: integer): boolean
  for _ = 1, steps or 2000000 do
    if done() then return true end
    all_sound(w)
    collect(w)
    if #w.flight > 0 and w.flight[1]!.at <= w.clock[1]! then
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
      local first = w.flight[1]
      if first ~= nil and (next_at == nil or first.at < next_at) then next_at = first.at end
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

--- A wire that loses nothing carries each byte once, no segment smaller
--- than it could be, and an ACK for two segments at most.
local function test_a_clean_wire_carries_each_byte_once()
  for _, sack in ipairs({ true, false }) do
    for _, delay_ns in ipairs({ 0, Clock.ms(20) }) do
      local bytes, sent, acks, ends = 0, 0, 0, 0
      local w = wire({ delay_ns = delay_ns, drop = function(from_a: boolean, packet: string): boolean
        local s = segments({ packet })[1]!
        local n = s.last - s.first + 1
        if from_a and n > 0 then
          bytes, sent = bytes + n, sent + 1
        elseif not from_a and s.flags == tcp.ACK then
          acks = acks + 1
        end
        if from_a and (s.flags & tcp.FIN) ~= 0 then ends = ends + 1 end
        return false
      end }, { sack = sack })
      local client, server = connected(w, B4, 80)
      local mss = only_tcb(w.a).snd_mss
      local data = payload(mss * 700, 14)
      assert(transfer(w, client, w.a, server, data) == data)
      local what = ("SACK %s, %d ns"):format(tostring(sack), delay_ns)
      assert(bytes == #data, ("%s: %d bytes sent for %d"):format(what, bytes, #data))
      assert(sent <= 740, ("%s: %d segments for 700"):format(what, sent))
      assert(ends == 1, what .. ": one FIN")
      assert(acks <= sent + 5 and acks >= sent // 4, ("%s: %d ACKs of %d segments"):format(what, acks, sent))
    end
  end
end

--- With SACK, over a wire that loses data and no ACK, both ways at once:
--- no segment is past the MTU, though it reports what is held too, and
--- hardly a byte goes again once its sender was told that it came.
local function test_loss_sends_again_only_what_is_missing()
  for seed = 1, 6 do
    local delay_ns = Clock.ms(10)
    local draw = Rand.new(seed)
    -- For each way, when each segment's first byte came, by its number.
    local from_client: mut {integer: integer} = {}
    local from_server: mut {integer: integer} = {}
    local again, sent = 0, 0
    local w = wire({ delay_ns = delay_ns }, { sack = true })
    local client, server = connected(w, B4, 80)
    w.faults.drop = function(from_a: boolean, packet: string): boolean
      assert(#packet <= 1280, "a packet of " .. tostring(#packet))
      local s = segments({ packet })[1]!
      if s.last < s.first then return false end
      sent = sent + 1
      local held: mut {integer: integer} = if from_a then from_client else from_server end
      local now = w.clock[1]!
      local before = held[s.seq]
      if before ~= nil and now - before > delay_ns + Clock.ms(41) then again = again + 1 end
      if draw:float() < 0.05 then return true end
      if before == nil then held[s.seq] = now + delay_ns end
      return false
    end
    local data = { payload(400000, 15), payload(400000, 16) }
    local conns = { client, server }
    local tcbs = { only_tcb(w.a), only_tcb(w.b) }
    local at, got: mut {integer}, mut {integer} = { 0, 0 }, { 0, 0 }
    assert(pump(w, function(): boolean
      for i = 1, 2 do
        local room = tcbs[i]!:room()
        if room > 0 and at[i]! < #data[i]! then
          assert(conns[i]!:write(data[i]!:sub(at[i]! + 1, at[i]! + room)))
          at[i] = math.min(at[i]! + room, #data[i]!)
        end
        local piece = drained(conns[i]!)
        local from = got[i]!
        assert(piece == data[3 - i]!:sub(from + 1, from + #piece), "the bytes are right")
        got[i] = from + #piece
      end
      return got[1] == #data[2]! and got[2] == #data[1]!
    end, 100000), "both ways end")
    assert(again <= sent // 50, ("seed %d: %d of %d sent again though it came"):format(seed, again, sent))
  end
end

--- A reader that takes a little at a time, its window full, draws no
--- flood of small segments (the silly window).
local function test_a_reader_of_small_pieces_draws_no_small_segments()
  local sent = 0
  local w = wire({ delay_ns = Clock.ms(1), drop = function(from_a: boolean, packet: string): boolean
    local s = segments({ packet })[1]!
    if from_a and s.last >= s.first then sent = sent + 1 end
    return false
  end }, { receive_bytes = 16384 })
  local client, server = connected(w, B4, 80)
  local a = only_tcb(w.a)
  local b = only_tcb(w.b)
  local data = payload(200000, 17)
  local at, got = 0, 0
  local parts: mut {string} = {}
  assert(pump(w, function(): boolean
    local room = a:room()
    if room > 0 and at < #data then
      assert(client:write(data:sub(at + 1, at + room)))
      at = math.min(at + room, #data)
    end
    if b.recv_len > 12000 or at == #data then
      local piece = b:take(100, w.clock[1]!)
      if piece ~= nil then
        parts[#parts + 1] = piece
        got = got + #piece
      end
    end
    return got == #data
  end, 100000), tostring(got))
  local _ = server
  assert(table.concat(parts) == data)
  local least = #data // a.snd_mss
  assert(sent <= 2 * least, ("%d segments, %d at the least"):format(sent, least))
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

--- A wrong host, port or timeout is an error of the caller's
--- line, from `open` and `dial` alike.
local function test_a_wrong_host_or_port_is_blamed_on_the_caller()
  local stack = NetstackFixture.held({ addresses = { A4 } })
  local calls: {function()} = {
    function() local _, _ = stack:open("nowhere", 80) end,
    function() local _, _ = stack:dial("nowhere", 80) end,
    function() local _, _ = stack:open(B4, 0) end,
    function() local _, _ = stack:dial(B4, 65536) end,
    function() local _, _ = stack:open(B4, 80, { timeout_ns = -1 }) end,
    function() local _, _ = stack:dial(B4, 80, { timeout_ns = -1 }) end,
  }
  for i, call in ipairs(calls) do
    local ok, err = pcall(call)
    assert(not ok and tostring(err):find("tcp_test", 1, true) ~= nil, tostring(i) .. ": " .. tostring(err))
  end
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
  assert(assert(why).message == "connection refused" and why!.errno == sys.ECONNREFUSED, tostring(why))
  assert(count(w.a) == 0)
end

--- A TCP segment from B to A over IPv4.
local function segment_to_a(source_port: integer, port: integer, seq: integer, ack: integer, flags: integer,
                            data: string): string
  local source, destination = Packet.address(B4)!, Packet.address(A4)!
  local head = string.pack(">I2I2I4I4BBI2I2I2", source_port, port, seq, ack, 5 << 4, flags, 65535, 0, 0) .. data
  local sum = Packet.checksum(head, Packet.pseudo(source, destination, Packet.TCP, #head))
  return Packet.ip(source, destination, Packet.TCP, head:sub(1, 16) .. string.pack(">I2", sum) .. head:sub(19))
end

--- The TCP segments among the packets `stack` sent.
local function sent_by(stack: Netstack.Stack): {tcp.Segment}
  local out: mut {tcp.Segment} = {}
  for _, bytes in ipairs(NetstackFixture.sent(stack)) do
    local header = assert(Packet.parse(bytes))
    out[#out + 1] = assert(tcp.parse(bytes, header.first, header.last))
  end
  return out
end

--- A simultaneous open: the peer answers the SYN of a dial with a bare
--- SYN of its own, then an ACK. The waiting dial returns, and the
--- connection carries data both ways.
local function test_a_dial_that_crosses_the_peers_syn_connects()
  local w = wire()
  Poll.run(function()
    local dialed: Net.Conn? = nil
    local dial = Poll.spawn(function()
      dialed = assert(w.a:dial(B4, 80, { timeout_ns = Clock.seconds(10) }))
    end)
    -- The dial sends its SYN, and waits.
    assert(Clock.sleep(0))
    local syn = sent_by(w.a)[1]!
    assert(syn.flags == tcp.SYN)
    w.a:input(segment_to_a(80, syn.source_port, 1000, 0, tcp.SYN, ""))
    local answer = sent_by(w.a)[1]!
    assert(answer.flags == (tcp.SYN | tcp.ACK) and answer.seq == syn.seq and answer.ack == 1001)
    local next_seq = (syn.seq + 1) & 0xffffffff
    w.a:input(segment_to_a(80, syn.source_port, 1001, next_seq, tcp.ACK, ""))
    assert(only_tcb(w.a).state == "ESTABLISHED")
    assert(dial:join(Clock.seconds(5)))
    local conn = assert(dialed)
    assert(conn:write("ping"))
    local ping = sent_by(w.a)[1]!
    assert(tcp.data(ping) == "ping" and ping.seq == next_seq, tcp.data(ping))
    w.a:input(segment_to_a(80, syn.source_port, 1001, (next_seq + 4) & 0xffffffff, tcp.ACK, "pong"))
    assert(conn:read() == "pong")
    -- A reset ends it: no listener is looked for at its end either.
    w.a:input(segment_to_a(80, syn.source_port, 1005, (next_seq + 4) & 0xffffffff, tcp.RST | tcp.ACK, ""))
    assert(count(w.a) == 0)
  end)
end

--- A connection closed while its open crosses the peer's SYN ends
--- whatever the peer then does: it sends its FIN once the handshake
--- ends, and gives up where the peer never ends it.
local function test_a_crossed_syn_then_close_ends()
  for _, by in ipairs({ "handshake", "stale ack", "silence" }) do
    local w = wire()
    local conn = assert(w.a:open(B4, 80))
    local syn = sent_by(w.a)[1]!
    w.a:input(segment_to_a(80, syn.source_port, 1000, 0, tcp.SYN, ""))
    local _ = sent_by(w.a)
    assert(conn:close())
    assert(#sent_by(w.a) == 0, "the FIN waits for the handshake")
    local next_seq = (syn.seq + 1) & 0xffffffff
    if by == "handshake" then
      w.a:input(segment_to_a(80, syn.source_port, 1001, next_seq, tcp.ACK, ""))
      local fin = sent_by(w.a)[1]!
      assert(fin.flags == (tcp.FIN | tcp.ACK) and fin.seq == next_seq)
      w.a:input(segment_to_a(80, syn.source_port, 1001, (next_seq + 1) & 0xffffffff, tcp.FIN | tcp.ACK, ""))
    elseif by == "stale ack" then
      w.a:input(segment_to_a(80, syn.source_port, 1001, syn.seq, tcp.ACK, ""))
    end
    for _ = 1, 100 do
      local at = w.a:deadline()
      if at == nil then break end
      advance(w, at)
      w.a:tick()
    end
    assert(count(w.a) == 0, by)
  end
end

--- A stack with a connection to B's port 80, whose way out has no room
--- and which holds data unsent. Asked for room again, it raises: a
--- stand-in for a defect in the stack's work on the connection.
local record Held
  stack: Netstack.Stack
  conn: Net.Conn
  tcb: tcp.Tcb
  clock: mut {integer}
  --- An ACK from B that has the stack try to send again.
  ack: string
end

local function held_data(on_error?: function(message: string)): Held
  local clock: mut {integer} = { 1000000000 }
  local raising = false
  local stack = NetstackFixture.held({
    addresses = { A4 }, seed = 1, clock = function(): integer return clock[1]! end, on_error = on_error,
    room = function(_destination: string): integer
      if raising then error("boom") end
      return 0
    end,
  })
  local conn = assert(stack:open(B4, 80))
  conn:set_timeout(0)
  local syn = sent_by(stack)[1]!
  local next_seq = (syn.seq + 1) & 0xffffffff
  stack:input(segment_to_a(80, syn.source_port, 1000, next_seq, tcp.SYN | tcp.ACK, ""))
  assert(conn:write("held"))
  local _ = sent_by(stack)
  local made: Held = {
    stack = stack, conn = conn, tcb = only_tcb(stack), clock = clock,
    ack = segment_to_a(80, syn.source_port, 1001, next_seq, tcp.ACK, "x"),
  }
  raising = true
  return made
end

--- An error in the stack's own work on a packet, a timer or room on the
--- way out ends the connection it was on alone: the call returns,
--- `on_error` hears of it, and the stack goes on.
local function test_an_error_in_the_stack_ends_one_connection()
  for _, by in ipairs({ "input", "tick", "writable", "write" }) do
    local errors: mut {string} = {}
    local held = held_data(function(message: string) errors[#errors + 1] = message end)
    local stack = held.stack
    if by == "input" then
      stack:input(held.ack)
      assert(stack.counts.dropped == 1 and stack.counts.why == "an error in the stack", stack.counts.why)
    elseif by == "tick" then
      held.clock[1] = assert(stack:deadline())
      stack:tick()
    elseif by == "write" then
      local ok, why = held.conn:write("more")
      assert(ok == nil and why.message == "netstack: an error in the stack", tostring(why))
    else
      stack:writable()
    end
    assert(#errors == 1 and errors[1]!:find("boom", 1, true) ~= nil, by .. ": " .. tostring(#errors) .. " errors")
    assert(held.tcb.state == "CLOSED" and count(stack) == 0 and stack.depth == 0, by)
    local why = held.tcb.failure
    assert(why == "netstack: an error in the stack", why)
    local _other = assert(stack:open(B4, 81))
    assert(#sent_by(stack) == 1, "the stack still sends")
  end
end

--- A connection an error ends gives no read after it, though data had
--- come: what was unread may miss a part.
local function test_an_error_in_the_stack_drops_what_was_unread()
  local held = held_data(function(_message: string) end)
  held.tcb:accept_in_order("unread", 1, 6)
  held.stack:writable()
  local got, why = held.conn:read()
  assert(got == nil and why.message == "netstack: an error in the stack", tostring(why))
end

--- With no `on_error`, the call raises, and the stack still takes the next.
local function test_an_error_in_the_stack_raises_with_no_handler()
  local held = held_data()
  local stack = held.stack
  local ok, err = pcall(stack.input, stack, held.ack)
  assert(not ok and tostring(err):find("boom", 1, true) ~= nil, tostring(err))
  assert(stack.depth == 0 and count(stack) == 0)
  local _other = assert(stack:open(B4, 81))
  assert(#sent_by(stack) == 1, "the stack still sends")
end

--- A peer that offers a tiny MSS and reports many scattered ranges has
--- 128 of them kept, which each ACK walks; one that joins a kept range
--- is still taken.
local function test_the_ranges_a_peer_reports_are_capped()
  local w = wire()
  local _client, _server = connected(w, B4, 80)
  local tcb = only_tcb(w.a)
  tcb.snd_mss = 64
  for i = 1, 1000 do
    tcb:mark_sacked(i * 200, i * 200 + 64)
  end
  assert(#tcb.sacked_at == 128 and tcb.sacked_bytes == 128 * 64, tostring(#tcb.sacked_at))
  tcb:mark_sacked(264, 300)
  assert(#tcb.sacked_at == 128 and tcb.sacked_bytes == 128 * 64 + 36, tostring(tcb.sacked_bytes))
end

--- A range of a packet that is most of it is kept as that, a small one
--- copied out, and reads of any size across them give the stream back.
local function test_ranges_of_packets_read_as_the_stream()
  local w = wire()
  local _client, server = connected(w, B4, 80)
  local tcb = only_tcb(w.b)
  local data = payload(12000, 9)
  local at = 1
  for i, size in ipairs({ 1200, 300, 5, 1200, 700, 1, 2, 1200, 1200 }) do
    local before, after = i * 7, if i % 2 == 0 then 0 else 2 * size end
    local packet = string.rep("h", before) .. data:sub(at, at + size - 1) .. string.rep("t", after)
    tcb:accept_in_order(packet, before + 1, before + size)
    if i == 4 then
      local last = tcb.recv_last
      assert(tcb.recv[last] == packet and tcb.recv_from[last] == before + 1, "most of its packet is kept in place")
    end
    at = at + size
  end
  for i = tcb.recv_first, tcb.recv_last do
    local kept, held = #tcb.recv[i]!, tcb.recv_to[i]! - tcb.recv_from[i]! + 1
    assert(held >= kept // 2, "a chunk pins " .. tostring(kept) .. " bytes for " .. tostring(held))
  end
  local parts: mut {string} = {}
  for _, n in ipairs({ 1, 1198, 2, 400, 1800, 3, 9000 }) do
    local got = server:read(n)
    assert(got is string and #got <= n, tostring(got))
    parts[#parts + 1] = got
  end
  assert(table.concat(parts) == data:sub(1, at - 1), "the stream arrives exact")
  assert(tcb.recv_len == 0 and tcb.recv_first > tcb.recv_last)
end

--- Data that comes a byte at a time is held in few chunks, and reads
--- as it came, a read in its midst included.
local function test_small_segments_join()
  local w = wire()
  local _client, server = connected(w, B4, 80)
  local tcb = only_tcb(w.b)
  local data = payload(10000, 5)
  for i = 1, 5000 do
    tcb:accept_in_order(data, i, i)
  end
  assert(tcb.recv_last - tcb.recv_first + 1 == 2, tostring(tcb.recv_last - tcb.recv_first + 1))
  local first = server:read(4500)
  for i = 5001, 10000 do
    tcb:accept_in_order(data, i, i)
  end
  assert(tcb.recv_last - tcb.recv_first + 1 == 2, tostring(tcb.recv_last - tcb.recv_first + 1))
  local rest = server:read()
  assert(first is string and rest is string and #first == 4500 and first .. rest == data)
end

--- A connection reset before it is accepted leaves the queue, so that
--- the one that takes its pair of ports next is accepted once.
local function test_a_reused_pair_of_ports_is_accepted_once()
  local w = wire()
  local listener <close> = assert(w.a:listen(80))
  local function opened_at(seq: integer)
    w.a:input(segment_to_a(5555, 80, seq, 0, tcp.SYN, ""))
    local answer = sent_by(w.a)[1]!
    w.a:input(segment_to_a(5555, 80, seq + 1, (answer.seq + 1) & 0xffffffff, tcp.ACK, ""))
  end
  opened_at(1000)
  assert(listener.pending == 1)
  w.a:input(segment_to_a(5555, 80, 1001, 0, tcp.RST, ""))
  assert(listener.pending == 0 and #listener.queue == 0)
  opened_at(900000)
  local _conn = assert(listener:accept(0))
  local again, why = listener:accept(0)
  assert(again == nil and why.kind == "timeout", tostring(why))
  assert(listener.pending == 0)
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
  assert(assert(why).message == "connection reset by peer" and why!.errno == sys.ECONNRESET, tostring(why))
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
  assert(assert(why).message == "connection reset by peer" and why!.errno == sys.ECONNRESET, tostring(why))
end

local function test_a_lost_syn_is_sent_again()
  local dropped = 0
  local w = wire({ drop = function(from_a: boolean, bytes: string): boolean
    -- The first two SYNs from A: MSS, window scale and SACK-permitted.
    if from_a and dropped < 2 and #bytes == 20 + 20 + 12 then
      dropped = dropped + 1
      return true
    end
    return false
  end })
  local client, server = connected(w, B4, 80)
  assert(dropped == 2)
  -- The round trip is not timed from the SYN that was lost.
  assert(only_tcb(w.a).srtt < Clock.ms(100), tostring(only_tcb(w.a).srtt))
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
      if seq == ((tcb.iss + 1 + 4 * tcb.snd_mss) & 0xffffffff) then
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

--- Faults that drop nothing but note each data segment A sends: how
--- many, and whether any went twice.
local record Seen
  mut data: integer
  mut twice: boolean
  seqs: mut {integer: boolean}
end

local function watching(): (Faults, Seen)
  local seen: Seen = { data = 0, twice = false, seqs = {} }
  local faults: Faults = { drop = function(from_a: boolean, bytes: string): boolean
    if from_a and #bytes > 40 + 20 then
      local seq: integer = string.unpack(">I4", bytes, 25)
      if seen.seqs[seq] ~= nil then seen.twice = true end
      seen.seqs[seq] = true
      seen.data = seen.data + 1
    end
    return false
  end }
  return faults, seen
end

--- Reads `server` until A's FIN: what came.
local function read_to_fin(w: Wire, server: Net.Conn): string
  local got: mut {string} = {}
  assert(pump(w, function(): boolean
    while true do
      local chunk = server:read()
      if chunk == nil or chunk == false then return chunk == false end
      got[#got + 1] = chunk
    end
  end), "the transfer ends")
  return table.concat(got)
end

--- A way out with no room holds a connection's data unsent, not lost:
--- the segments go once the stack is told there is room, and none is
--- sent twice.
local function test_a_full_way_out_holds_data_until_writable()
  local room: mut {integer} = { math.maxinteger }
  local asked: mut {string} = {}
  local faults, seen = watching()
  local w = wire(faults, { room = function(destination: string): integer
    asked[#asked + 1] = destination
    return room[1]!
  end })
  local client, server = connected(w, B4, 80)
  room[1] = 3
  local data = payload(64 * 1024, 11)
  assert(client:write(data))
  local tcb = only_tcb(w.a)
  collect(w)
  -- Three of the ten segments the window allows, then nothing.
  assert(seen.data == 3, tostring(seen.data))
  assert(asked[#asked] == Packet.address(B4), "it asks for the peer's address")
  assert(tcb.stalled_at ~= nil, "a timer looks again")
  room[1] = 0
  w.a:writable()
  collect(w)
  assert(seen.data == 3, "still no room")
  room[1] = math.maxinteger
  w.a:writable()
  collect(w)
  assert(seen.data == 10, "the rest of the window: " .. tostring(seen.data))
  assert(client:shutdown("write"))
  assert(read_to_fin(w, server) == data)
  assert(not seen.twice, "no segment went twice")
end

--- Where the stack is never told there is room again, the connection
--- looks again on its own timer.
local function test_a_held_connection_looks_again_on_its_timer()
  local room: mut {integer} = { math.maxinteger }
  local faults, seen = watching()
  local w = wire(faults, { room = function(_destination: string): integer return room[1]! end })
  local client, server = connected(w, B4, 80)
  room[1] = 0
  local data = payload(100000, 12)
  local began = w.clock[1]!
  assert(client:write(data))
  assert(client:shutdown("write"))
  collect(w)
  assert(seen.data == 0)
  local stalled_at = assert(only_tcb(w.a).stalled_at)
  assert(stalled_at - began == 100000000, tostring(stalled_at - began))
  room[1] = math.maxinteger
  assert(read_to_fin(w, server) == data)
  assert(not seen.twice, "no segment went twice")
end

local function test_a_shut_window_opens_again()
  -- No keepalive: B sends nothing at all for a while below, which would
  -- end the connection as a silent peer's once its probes went
  -- unanswered.
  local w = wire(nil, { receive_bytes = 64 * 1024, send_bytes = 256 * 1024, keepalive_ns = 0 })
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
  -- Fewer than the unanswered probes that would end the connection.
  pump(w, function(): boolean return false end, 10)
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

--- A TCP segment from `from` to `to` (text) in an IP packet, its
--- checksum filled in: what a hand-made peer sends.
local function raw(from: string, to: string, source_port: integer, destination_port: integer, seq: integer,
                   ack: integer, flags: integer, window: integer, data: string, options?: string): string
  local source, destination = assert(Packet.address(from)), assert(Packet.address(to))
  local opts = options or ""
  local head = string.pack(">I2I2I4I4BBI2I2I2", source_port, destination_port, seq & 0xffffffff, ack & 0xffffffff,
    ((20 + #opts) // 4) << 4, flags, window, 0, 0) .. opts
  local sum = Packet.checksum(head .. data, Packet.pseudo(source, destination, Packet.TCP, #head + #data))
  head = head:sub(1, 16) .. string.pack(">I2", sum) .. head:sub(19)
  return Packet.ip(source, destination, Packet.TCP, head .. data)
end

--- A hand-made peer's connection from A, port 5000, to stack B's
--- listener at 80, window scaling on: B, the Net.Conn B accepted, and
--- the sequence number at the start of the peer's data.
local function handshaken(receive_bytes?: integer, clock?: function(): integer): Netstack.Stack, Net.Conn, integer
  local b = NetstackFixture.held({ addresses = { B4, B6 }, seed = 2, receive_bytes = receive_bytes, clock = clock })
  local listener = assert(b:listen(80))
  local options = string.pack(">BBI2BBBB", 2, 4, 1460, 1, 3, 3, 7)
  b:input(raw(A4, B4, 5000, 80, 1000, 0, tcp.SYN, 65535, "", options))
  local synack = segments(NetstackFixture.sent(b))[1]!
  assert(synack.flags == (tcp.SYN | tcp.ACK))
  b:input(raw(A4, B4, 5000, 80, 1001, synack.seq + 1, tcp.ACK, 65535, ""))
  local conn = assert(listener:accept(0))
  conn:set_timeout(0)
  local _ = NetstackFixture.sent(b)
  return b, conn, 1001
end

--- That the runs `tcb` keeps are those its held segments make.
local function assert_runs(tcb: tcp.Tcb)
  local at: mut {integer} = {}
  local ends: mut {integer} = {}
  for i, start in ipairs(tcb.ooo_at) do
    if ends[#ends] == start then table.remove(ends) else at[#at + 1] = start end
    ends[#ends + 1] = start + #tcb.ooo_data[i]!
  end
  local want = table.concat(at, " ") .. " to " .. table.concat(ends, " ")
  local got = table.concat(tcb.runs_at, " ") .. " to " .. table.concat(tcb.runs_end, " ")
  assert(got == want, got .. ", not " .. want)
end

local function test_overlapping_out_of_order_segments_hold_no_more_than_the_window()
  local b, conn, seq = handshaken()
  local tcb = only_tcb(b)
  local data = payload(8000 + 1200, 10)
  -- A segment of 1200 bytes at each offset from 1 on, past a gap of
  -- one byte: each overlaps the last but by one byte.
  local started = Clock.monotonic_ns()
  for at = 1, 8000 do
    b:input(raw(A4, B4, 5000, 80, seq + at, tcb.snd_nxt, tcp.ACK, 65535, data:sub(at + 1, at + 1200)))
  end
  local _ = NetstackFixture.sent(b)
  local held = 0
  for i, piece in ipairs(tcb.ooo_data) do
    held = held + #piece
    if i > 1 then
      assert(tcb.ooo_at[i - 1]! + #tcb.ooo_data[i - 1]! <= tcb.ooo_at[i]!, "held segments never overlap")
    end
  end
  assert(held == tcb.ooo_bytes and held == #data - 1, "held: " .. tostring(held))
  -- The gap fills: every byte comes out in order, at once.
  b:input(raw(A4, B4, 5000, 80, seq, tcb.snd_nxt, tcp.ACK, 65535, data:sub(1, 1)))
  assert(Clock.monotonic_ns() - started < Clock.seconds(10), "taking them is not quadratic")
  assert(#tcb.ooo_at == 0 and tcb.ooo_bytes == 0)
  assert(drained(conn) == data)
end

local function test_out_of_order_segments_in_any_order_arrive_whole()
  local b, conn, seq = handshaken()
  local tcb = only_tcb(b)
  local draw = Rand.new(11)
  local data = payload(60000, 12)
  -- Pieces of every length, overlapping at random, shuffled, the first
  -- byte held back to the end.
  local pieces: mut {{integer}} = {}
  local at = 2
  while at <= #data do
    local n = draw:int(1, 3000)
    pieces[#pieces + 1] = { at, math.min(at + n - 1, #data) }
    at = at + draw:int(1, n)
  end
  -- Shuffled: each drawn from those left.
  local order: mut {{integer}} = {}
  while #pieces > 0 do
    order[#order + 1] = table.remove(pieces, draw:int(1, #pieces))!
  end
  for _, piece in ipairs(order) do
    local from, to = piece[1]!, piece[2]!
    b:input(raw(A4, B4, 5000, 80, seq + from - 1, tcb.snd_nxt, tcp.ACK, 65535, data:sub(from, to)))
    assert(tcb.ooo_bytes <= #data)
    assert_runs(tcb)
  end
  b:input(raw(A4, B4, 5000, 80, seq, tcb.snd_nxt, tcp.ACK, 65535, data:sub(1, 1)))
  assert(drained(conn) == data)
end

local function test_tiny_out_of_order_segments_are_held_only_so_many()
  local b, _, seq = handshaken()
  local tcb = only_tcb(b)
  -- A byte at every other offset: a hole before each.
  for at = 1, 3000 do
    b:input(raw(A4, B4, 5000, 80, seq + 2 * at, tcb.snd_nxt, tcp.ACK, 65535, "x"))
  end
  assert(#tcb.ooo_at == 1024, tostring(#tcb.ooo_at))
  assert_runs(tcb)
  -- The first two holes fill, each by a segment that ends in a run or
  -- where one starts; then one segment covers many.
  b:input(raw(A4, B4, 5000, 80, seq, tcb.snd_nxt, tcp.ACK, 65535, "xx"))
  assert(#tcb.ooo_at == 1023, tostring(#tcb.ooo_at))
  assert_runs(tcb)
  b:input(raw(A4, B4, 5000, 80, seq + 3, tcb.snd_nxt, tcp.ACK, 65535, "xx"))
  assert(#tcb.ooo_at == 1022, tostring(#tcb.ooo_at))
  assert_runs(tcb)
  b:input(raw(A4, B4, 5000, 80, seq + 101, tcb.snd_nxt, tcp.ACK, 65535, ("x"):rep(1000)))
  assert(#tcb.ooo_at == 523 and #tcb.runs_at == 522, tostring(#tcb.ooo_at))
  assert_runs(tcb)
  -- What fills the way to it takes the run whole.
  b:input(raw(A4, B4, 5000, 80, seq + 5, tcb.snd_nxt, tcp.ACK, 65535, ("x"):rep(96)))
  assert(#tcb.ooo_at == 474, tostring(#tcb.ooo_at))
  assert_runs(tcb)
end

--- A segment whose two halves are held already takes no place.
local function test_a_segment_held_in_two_parts_is_not_held_again()
  local b, _, seq = handshaken()
  local tcb = only_tcb(b)
  for _, at in ipairs({ 10, 20, 15 }) do
    b:input(raw(A4, B4, 5000, 80, seq + at, tcb.snd_nxt, tcp.ACK, 65535, ("x"):rep(10)))
  end
  assert(tcb.ooo_last - tcb.rcv_at == 15, "it is still the one that came last")
  assert(#tcb.ooo_at == 2 and tcb.ooo_bytes == 20, tostring(#tcb.ooo_at))
  assert_runs(tcb)
end

--- What the ACK of a segment already held costs does not grow with how
--- many are held: a peer could else fill the thread with a few.
local function test_an_ack_does_not_walk_every_held_segment()
  local function least(holes: integer): integer
    local b, _, seq = handshaken()
    local tcb = only_tcb(b)
    tcb.sack_ok = true
    for at = 1, holes do
      b:input(raw(A4, B4, 5000, 80, seq + 2 * at, tcb.snd_nxt, tcp.ACK, 65535, "x"))
    end
    local again = raw(A4, B4, 5000, 80, seq + 2, tcb.snd_nxt, tcp.ACK, 65535, "x")
    local best = math.maxinteger
    for _ = 1, 10 do
      local _ = NetstackFixture.sent(b)
      local started = Clock.monotonic_ns()
      for _ = 1, 50 do
        b:input(again)
      end
      best = math.min(best, Clock.monotonic_ns() - started)
    end
    assert(#NetstackFixture.sent(b) == 50, "each is answered")
    return best
  end
  local few, many = least(8), least(1024)
  assert(many < 4 * few, tostring(many) .. " ns against " .. tostring(few))
end

local function test_a_closed_connection_stops_probing_a_window_held_shut()
  local w = wire(nil, { receive_bytes = 4096 })
  local client, server = connected(w, B4, 80)
  local _ = server
  local data = payload(100000, 13)
  local at = 1
  -- B reads nothing, and its window stays shut: A's close cannot end.
  pump(w, function(): boolean
    local room = only_tcb(w.a):room()
    if room > 0 and at <= #data then
      local piece = data:sub(at, at + room - 1)
      local _, _ = client:write(piece)
      at = at + #piece
    end
    return only_tcb(w.a).snd_wnd == 0 and only_tcb(w.a).persist_at ~= nil
  end, 20000)
  local a_tcb = only_tcb(w.a)
  assert(a_tcb.snd_wnd == 0)
  local began = w.clock[1]!
  assert(client:close())
  assert(a_tcb.state == "FIN-WAIT-1")
  assert(pump(w, function(): boolean return count(w.a) == 0 end, 20000), "the probes give up")
  assert(a_tcb.failure == "connection timed out", a_tcb.failure)
  -- No "timeout", which a caller reads again after.
  local lost = a_tcb:failed()
  assert(lost.kind == "system" and lost.errno == sys.ETIMEDOUT, lost.kind)
  assert(w.clock[1]! - began < 3600 * 1000000000, "within the hour")
end

local function test_a_packet_from_no_peers_address_is_dropped()
  for _, from in ipairs({ "127.0.0.1", "0.0.0.0", "224.0.0.1", "255.255.255.255", B4 }) do
    local b = NetstackFixture.held({ addresses = { B4, B6 }, seed = 2 })
    assert(b:listen(80))
    b:input(raw(from, B4, 5000, 80, 1000, 0, tcp.SYN, 65535, ""))
    assert(#NetstackFixture.sent(b) == 0 and b.counts.why == "not from a peer address", from .. ": " .. b.counts.why)
  end
  for _, from in ipairs({ "::1", "::", "::ffff:127.0.0.1", "ff02::1", B6 }) do
    local b = NetstackFixture.held({ addresses = { B4, B6 }, seed = 2 })
    assert(b:listen(80))
    b:input(raw(from, B6, 5000, 80, 1000, 0, tcp.SYN, 65535, ""))
    assert(#NetstackFixture.sent(b) == 0 and b.counts.why == "not from a peer address", from .. ": " .. b.counts.why)
  end
  -- A peer's address is taken.
  local b = NetstackFixture.held({ addresses = { B4, B6 }, seed = 2 })
  assert(b:listen(80))
  b:input(raw(A4, B4, 5000, 80, 1000, 0, tcp.SYN, 65535, ""))
  assert(segments(NetstackFixture.sent(b))[1]!.flags == (tcp.SYN | tcp.ACK))
end

local function test_an_ack_older_than_the_window_moves_nothing()
  local b, conn, seq = handshaken()
  local tcb = only_tcb(b)
  assert(conn:write(payload(3000, 14)))
  local una, wnd = tcb.snd_una, tcb.snd_wnd
  local _ = NetstackFixture.sent(b)
  -- An ACK behind SND.UNA by more than any window the peer gave (8 MiB
  -- at its scale), shutting the window: it is answered
  -- with an ACK and moves no window.
  b:input(raw(A4, B4, 5000, 80, seq + 1, una - 0x10000000, tcp.ACK, 0, ""))
  assert(tcb.snd_wnd == wnd and tcb.snd_una == una, tostring(tcb.snd_wnd))
  local answer = segments(NetstackFixture.sent(b))
  assert(#answer == 1 and answer[1]!.flags == tcp.ACK and answer[1]!.ack == seq,
    tostring(#answer) .. " " .. tostring(answer[1] and answer[1]!.flags) .. " " .. tostring(answer[1] and answer[1]!.ack))
  -- One a little behind is a duplicate: it moves no window either.
  b:input(raw(A4, B4, 5000, 80, seq + 1, una - 10, tcp.ACK, 0, ""))
  assert(tcb.snd_wnd == wnd, tostring(tcb.snd_wnd))
end

--- Window updates (RFC 5681 2: an ACK whose window moved is none) are
--- no duplicate ACKs: three ACKs that each move the window while
--- data is in flight draw no fast retransmit and leave cwnd whole.
local function test_window_updates_are_no_duplicate_acks()
  local b, conn, seq = handshaken()
  local tcb = only_tcb(b)
  assert(conn:write(payload(6000, 15)))
  local sent = segments(NetstackFixture.sent(b))
  assert(#sent >= 4, tostring(#sent))
  local una, cwnd = tcb.snd_una, tcb.cwnd
  for i = 1, 3 do
    b:input(raw(A4, B4, 5000, 80, seq, una, tcp.ACK, 400 + i, ""))
  end
  assert(not tcb.recovering and tcb.dupacks == 0 and tcb.cwnd == cwnd, tostring(tcb.dupacks))
  assert(#segments(NetstackFixture.sent(b)) == 0, "a window update drew a retransmission")
  -- Three with the window unchanged are duplicates, and send again
  -- what SND.UNA starts.
  for _ = 1, 3 do
    b:input(raw(A4, B4, 5000, 80, seq, una, tcp.ACK, 403, ""))
  end
  local again = segments(NetstackFixture.sent(b))
  assert(tcb.recovering and #again >= 1 and again[1]!.seq == una, tostring(#again))
end

--- In congestion avoidance cwnd grows a segment for each window acked,
--- whether one ACK says it for all of a window or eight do.
local function test_congestion_avoidance_counts_bytes_not_acks()
  for _, per_window in ipairs({ 1, 2, 8 }) do
    local b, conn, seq = handshaken()
    local tcb = only_tcb(b)
    tcb.ssthresh = tcb.cwnd
    assert(conn:write(payload(200000, 16)))
    local mss, began = tcb.snd_mss, tcb.cwnd
    for _ = 1, 10 do
      local una, cwnd = tcb.snd_una, tcb.cwnd
      local flight = (tcb.snd_max - una) & 0xffffffff
      assert(flight > cwnd - mss, "the window is full")
      for i = 1, per_window do
        b:input(raw(A4, B4, 5000, 80, seq, una + (flight * i) // per_window, tcp.ACK, 65535, ""))
      end
      local _ = NetstackFixture.sent(b)
    end
    local grew = (tcb.cwnd - began) // mss
    assert(grew >= 9 and grew <= 10, ("%d ACKs a window: %d segments in 10 windows"):format(per_window, grew))
  end
end

--- An ACK of a sender that had no more to send, or was held by the
--- peer's window, leaves cwnd as it is, in slow start too.
local function test_cwnd_grows_only_where_it_is_the_limit()
  local b, conn, seq = handshaken()
  local tcb = only_tcb(b)
  local began = tcb.cwnd
  for _ = 1, 50 do
    assert(conn:write(payload(1000, 17)))
    b:input(raw(A4, B4, 5000, 80, seq, tcb.snd_max, tcp.ACK, 65535, ""))
    local _ = NetstackFixture.sent(b)
  end
  assert(tcb.snd_una == tcb.snd_max and tcb.cwnd == began, tostring(tcb.cwnd) .. " of " .. tostring(began))
  -- More to send than cwnd, in slow start: it grows.
  assert(conn:write(payload(100000, 18)))
  b:input(raw(A4, B4, 5000, 80, seq, tcb.snd_max, tcp.ACK, 65535, ""))
  assert(tcb.cwnd > began, tostring(tcb.cwnd))

  -- The peer's window, 40 << 7 bytes, holds it well short of cwnd.
  local held, held_conn, held_seq = handshaken()
  tcb = only_tcb(held)
  began = tcb.cwnd
  held:input(raw(A4, B4, 5000, 80, held_seq, tcb.snd_max, tcp.ACK, 40, ""))
  assert(held_conn:write(payload(100000, 19)))
  for _ = 1, 10 do
    assert(tcb.snd_una ~= tcb.snd_max)
    held:input(raw(A4, B4, 5000, 80, held_seq, tcb.snd_max, tcp.ACK, 40, ""))
    local _ = NetstackFixture.sent(held)
  end
  assert(tcb.cwnd == began, tostring(tcb.cwnd) .. " of " .. tostring(began))
end

--- The ACKs of a window sent up to cwnd all count, though the first of
--- them let the last of what was written go.
local function test_a_window_sent_up_to_cwnd_counts_to_its_end()
  local b, conn, seq = handshaken()
  local tcb = only_tcb(b)
  tcb.ssthresh = tcb.cwnd
  local mss, began, una = tcb.snd_mss, tcb.cwnd, tcb.snd_una
  assert(conn:write(payload(began + mss, 20)))
  assert(tcb.snd_max == ((una + began) & 0xffffffff), "a window is sent")
  for i = 1, began // mss do
    b:input(raw(A4, B4, 5000, 80, seq, una + i * mss, tcp.ACK, 65535, ""))
  end
  assert(tcb.cwnd == began + mss, tostring(tcb.cwnd) .. " after " .. tostring(began))
  -- The last segment was sent with no more behind it.
  tcb.avoided = tcb.cwnd - 1
  b:input(raw(A4, B4, 5000, 80, seq, tcb.snd_max, tcp.ACK, 65535, ""))
  assert(tcb.snd_una == tcb.snd_max and tcb.cwnd == began + mss, tostring(tcb.cwnd))
end

--- What was acked toward the next segment of growth before a loss is
--- not spent after it.
local function test_a_loss_forgets_what_congestion_avoidance_counted()
  local b, conn, seq = handshaken()
  local tcb = only_tcb(b)
  assert(conn:write(payload(100000, 21)))
  tcb.avoided = tcb.cwnd - 1
  for _ = 1, 3 do
    b:input(raw(A4, B4, 5000, 80, seq, tcb.snd_una, tcp.ACK, 65535, ""))
  end
  assert(tcb.recovering and tcb.avoided == 0, tostring(tcb.avoided))

  -- The same where the timer finds the loss.
  local w = wire()
  local client, _ = connected(w, B4, 80)
  tcb = only_tcb(w.a)
  assert(client:write(payload(100000, 22)))
  local _ = NetstackFixture.sent(w.a)
  tcb.avoided = tcb.cwnd - 1
  while tcb.retries == 0 do
    advance(w, assert(w.a:deadline()))
    w.a:tick()
  end
  assert(tcb.cwnd == tcb.snd_mss and tcb.avoided == 0, tostring(tcb.avoided))
end

local function test_time_wait_takes_only_a_later_syn_and_no_reset()
  local w = wire()
  local client, server = connected(w, B4, 80)
  -- B closes first, so B holds TIME-WAIT.
  assert(server:close())
  assert(pump(w, function(): boolean return only_tcb(w.a).fin_received end))
  assert(client:read() == false)
  assert(client:close())
  assert(pump(w, function(): boolean return only_tcb(w.b).state == "TIME-WAIT" end))
  local waiting = only_tcb(w.b)
  local a_port = waiting.destination_port
  -- A reset does not end it (RFC 1337).
  w.b:input(raw(A4, B4, a_port, 80, waiting.rcv_nxt, 0, tcp.RST, 0, ""))
  assert(waiting.state == "TIME-WAIT" and waiting.failure == "", waiting.failure)
  -- A SYN behind the old connection's sequence numbers is answered by
  -- TIME-WAIT; one past them opens a new connection.
  local _ = NetstackFixture.sent(w.b)
  w.b:input(raw(A4, B4, a_port, 80, waiting.rcv_nxt - 5000, 0, tcp.SYN, 65535, ""))
  assert(only_tcb(w.b) == waiting)
  local answer = segments(NetstackFixture.sent(w.b))
  assert(#answer == 1 and answer[1]!.flags == tcp.ACK, tostring(answer[1] and answer[1]!.flags))
  w.b:input(raw(A4, B4, a_port, 80, waiting.rcv_nxt + 5000, 0, tcp.SYN, 65535, ""))
  local fresh = only_tcb(w.b)
  assert(fresh ~= waiting and fresh.state == "SYN-RECEIVED")
  assert(w.b.time_waiting == 0, tostring(w.b.time_waiting))
end

--- A new connection on the port pair a peer still holds in TIME-WAIT
--- is taken at once: its initial sequence number comes from a clock and
--- the port pair (RFC 6528), so it is past the old connection's, which
--- sent little. A second stack with A's seed draws A's port and key again.
local function test_a_reconnect_on_a_port_pair_in_time_wait_is_taken()
  local w = wire()
  local client, server = connected(w, B4, 80)
  assert(server:close())
  assert(pump(w, function(): boolean return only_tcb(w.a).fin_received end))
  assert(client:read() == false)
  assert(client:close())
  assert(pump(w, function(): boolean return only_tcb(w.b).state == "TIME-WAIT" end))
  local waiting = only_tcb(w.b)
  advance(w, w.clock[1]! + 1000000)
  local again = NetstackFixture.held({
    addresses = { A4, A6 }, seed = 1, clock = function(): integer return w.clock[1]! end,
  })
  local _ = assert(again:open(B4, 80))
  local syn = NetstackFixture.sent(again)
  assert(#syn == 1 and segments(syn)[1]!.source_port == waiting.destination_port)
  w.b:input(syn[1]!)
  local fresh = only_tcb(w.b)
  assert(fresh ~= waiting and fresh.state == "SYN-RECEIVED", fresh.state)
end

local function test_a_syn_sent_again_does_not_hold_a_half_open_connection()
  local clock: mut {integer} = { 1000000000 }
  local b = NetstackFixture.held({ addresses = { B4 }, seed = 2, clock = function(): integer
    return clock[1]!
  end })
  local listener = assert(b:listen(80, { backlog = 1 }))
  b:input(raw(A4, B4, 5000, 80, 1000, 0, tcp.SYN, 65535, ""))
  assert(segments(NetstackFixture.sent(b))[1]!.flags == (tcp.SYN | tcp.ACK))
  -- The peer sends its SYN again: the SYN-ACK goes again too.
  b:input(raw(A4, B4, 5000, 80, 1000, 0, tcp.SYN, 65535, ""))
  assert(segments(NetstackFixture.sent(b))[1]!.flags == (tcp.SYN | tcp.ACK))
  -- Re-sent every 0.9 s, faster than the timer: the timer still counts,
  -- so the half-open connection ends after MAX_SYNS, as with no re-sends.
  for _ = 1, 100 do
    clock[1] = clock[1]! + 900 * 1000000
    b:tick()
    if count(b) == 0 then break end
    b:input(raw(A4, B4, 5000, 80, 1000, 0, tcp.SYN, 65535, ""))
    local _ = NetstackFixture.sent(b)
  end
  assert(count(b) == 0, "the half-open connection ended")
  local _, _ = listener:close()
end

--- A wire whose B holds a connection from A in TIME-WAIT, B having
--- closed first: the wire, and B's connection.
local function time_waiting(): (Wire, tcp.Tcb)
  local w = wire()
  local client, server = connected(w, B4, 80)
  assert(server:close())
  assert(pump(w, function(): boolean return only_tcb(w.a).fin_received end))
  assert(client:read() == false)
  assert(client:close())
  assert(pump(w, function(): boolean
    return only_tcb(w.b).state == "TIME-WAIT" and #w.flight == 0
  end))
  local _ = NetstackFixture.sent(w.a)
  local _ = NetstackFixture.sent(w.b)
  return w, only_tcb(w.b)
end

local function test_an_out_of_window_fin_does_not_extend_time_wait()
  local w, waiting = time_waiting()
  local a_port = waiting.destination_port
  -- A FIN at a sequence number the peer's FIN was not at, every 0.9 s
  -- for 10 s: TIME-WAIT (1 s) still ends on its first timer.
  for i = 1, 11 do
    advance(w, w.clock[1]! + 900 * 1000000)
    w.b:tick()
    if count(w.b) == 0 then break end
    w.b:input(raw(A4, B4, a_port, 80, waiting.rcv_nxt - 1000 * i, waiting.snd_nxt, tcp.FIN | tcp.ACK, 65535, ""))
    local _ = NetstackFixture.sent(w.b)
  end
  assert(count(w.b) == 0, "TIME-WAIT ended")
  assert(w.b.time_waiting == 0, tostring(w.b.time_waiting))
end

local function test_a_fin_sent_again_restarts_time_wait()
  local w, waiting = time_waiting()
  local a_port = waiting.destination_port
  local started = w.clock[1]!
  advance(w, started + 900 * 1000000)
  w.b:tick()
  -- The peer's FIN again, at rcv_nxt - 1: our ACK of it was lost.
  w.b:input(raw(A4, B4, a_port, 80, waiting.rcv_nxt - 1, waiting.snd_nxt, tcp.FIN | tcp.ACK, 65535, ""))
  local answer = segments(NetstackFixture.sent(w.b))
  assert(#answer == 1 and answer[1]!.flags == tcp.ACK and answer[1]!.ack == waiting.rcv_nxt)
  advance(w, started + 1500 * 1000000)
  w.b:tick()
  assert(only_tcb(w.b) == waiting and waiting.state == "TIME-WAIT", "restarted at 0.9 s, it lasts past 1 s")
  -- A FIN in the window is no retransmission: ACKed, no restart.
  w.b:input(raw(A4, B4, a_port, 80, waiting.rcv_nxt, waiting.snd_nxt, tcp.FIN | tcp.ACK, 65535, ""))
  assert(#segments(NetstackFixture.sent(w.b)) == 1)
  advance(w, started + 1900 * 1000000)
  w.b:tick()
  assert(count(w.b) == 0, "TIME-WAIT ended 1 s after the FIN sent again")
end

local function test_a_fin_sent_again_and_again_holds_time_wait_only_so_long()
  local w, waiting = time_waiting()
  local a_port = waiting.destination_port
  local started = w.clock[1]!
  for _ = 1, 20 do
    advance(w, w.clock[1]! + 900 * 1000000)
    w.b:tick()
    if count(w.b) == 0 then break end
    w.b:input(raw(A4, B4, a_port, 80, waiting.rcv_nxt - 1, waiting.snd_nxt, tcp.FIN | tcp.ACK, 65535, ""))
    local _ = NetstackFixture.sent(w.b)
  end
  assert(count(w.b) == 0, "TIME-WAIT ended")
  assert(w.clock[1]! - started <= 4 * 1000000000 + 900 * 1000000, tostring(w.clock[1]! - started))
  assert(w.b.time_waiting == 0, tostring(w.b.time_waiting))
end

local function test_a_fin_at_the_peers_but_with_another_ack_does_not_restart_time_wait()
  local w, waiting = time_waiting()
  local a_port = waiting.destination_port
  local started = w.clock[1]!
  advance(w, started + 900 * 1000000)
  w.b:tick()
  w.b:input(raw(A4, B4, a_port, 80, waiting.rcv_nxt - 1, waiting.snd_nxt + 1000, tcp.FIN | tcp.ACK, 65535, ""))
  w.b:input(raw(A4, B4, a_port, 80, waiting.rcv_nxt - 1, 0, tcp.FIN, 65535, ""))
  advance(w, started + 1000 * 1000000)
  w.b:tick()
  assert(count(w.b) == 0, "TIME-WAIT ended on its first timer")
  assert(w.b.time_waiting == 0, tostring(w.b.time_waiting))
end

local function test_closing_the_stack_ends_its_time_waits()
  local w, _ = time_waiting()
  assert(w.b.time_waiting == 1, tostring(w.b.time_waiting))
  w.b:close()
  assert(count(w.b) == 0 and w.b.time_waiting == 0, tostring(w.b.time_waiting))
end

local function test_a_time_wait_limit_of_zero_holds_none()
  local w = wire(nil, { time_wait_limit = 0 })
  local client, server = connected(w, B4, 80)
  assert(server:close())
  assert(pump(w, function(): boolean return only_tcb(w.a).fin_received end))
  assert(client:read() == false)
  assert(client:close())
  assert(pump(w, function(): boolean return count(w.a) == 0 end), "B ACKed A's FIN")
  assert(count(w.b) == 0 and w.b.time_waiting == 0)
end

local function test_time_wait_holds_no_more_connections_than_its_limit()
  local w = wire(nil, { time_wait_limit = 2 })
  local listener = assert(w.b:listen(80))
  local clients: mut {Net.Conn} = {}
  local servers: mut {Net.Conn} = {}
  for i = 1, 3 do
    clients[i] = assert(w.a:open(B4, 80))
  end
  assert(pump(w, function(): boolean
    local got, _ = listener:accept(0)
    if got ~= nil then servers[#servers + 1] = got end
    return #servers == 3
  end), "three connections")
  -- B closes each first, so each would wait in TIME-WAIT at B.
  for i = 1, 3 do
    assert(servers[i]!:close())
  end
  assert(pump(w, function(): boolean
    for _, t in pairs(w.a.tcbs) do
      if not t.fin_received then return false end
    end
    return true
  end))
  for i = 1, 3 do
    assert(clients[i]!:close())
  end
  assert(pump(w, function(): boolean return count(w.a) == 0 end), "A's connections end: B ACKed each FIN")
  assert(count(w.b) == 2 and w.b.time_waiting == 2, tostring(count(w.b)))
  for _, t in pairs(w.b.tcbs) do
    assert(t.state == "TIME-WAIT")
  end
  assert(pump(w, function(): boolean return count(w.b) == 0 end))
  assert(w.b.time_waiting == 0, tostring(w.b.time_waiting))
  local _, _ = listener:close()
end

local function test_a_reset_inside_the_window_in_syn_received_draws_an_ack()
  local b = NetstackFixture.held({ addresses = { B4 }, seed = 2 })
  local listener = assert(b:listen(80))
  b:input(raw(A4, B4, 5000, 80, 1000, 0, tcp.SYN, 65535, ""))
  local synack = segments(NetstackFixture.sent(b))[1]!
  assert(synack.flags == (tcp.SYN | tcp.ACK))
  -- RFC 5961 3.2: a reset in the window but not at its edge is answered
  -- with an ACK; the half-open connection stays.
  b:input(raw(A4, B4, 5000, 80, 1011, 0, tcp.RST, 0, ""))
  local tcb = only_tcb(b)
  assert(tcb.state == "SYN-RECEIVED", tcb.state)
  local answer = segments(NetstackFixture.sent(b))
  assert(#answer == 1 and answer[1]!.flags == tcp.ACK and answer[1]!.ack == 1001)
  -- One at the edge ends it.
  b:input(raw(A4, B4, 5000, 80, 1001, 0, tcp.RST, 0, ""))
  assert(count(b) == 0 and listener.pending == 0)
  local _, _ = listener:close()
end

--- RFC 5961 7: resets flooded inside the window draw one challenge
--- ACK each half second, not one each.
local function test_challenge_acks_are_rate_limited()
  local now: mut {integer} = { 1000000000 }
  local b = NetstackFixture.held({
    addresses = { B4 }, seed = 2, clock = function(): integer return now[1]! end,
  })
  local listener = assert(b:listen(80))
  b:input(raw(A4, B4, 5000, 80, 1000, 0, tcp.SYN, 65535, ""))
  assert(#segments(NetstackFixture.sent(b)) == 1)
  -- The peer's SYN sent again draws its SYN-ACK once a half second.
  now[1] = now[1]! + 500000000
  for _ = 1, 1000 do
    b:input(raw(A4, B4, 5000, 80, 1000, 0, tcp.SYN, 65535, ""))
  end
  local synacks = segments(NetstackFixture.sent(b))
  assert(#synacks == 1 and synacks[1]!.flags == (tcp.SYN | tcp.ACK), tostring(#synacks))
  now[1] = now[1]! + 500000000
  for _ = 1, 1000 do
    b:input(raw(A4, B4, 5000, 80, 1011, 0, tcp.RST, 0, ""))
  end
  local answers = segments(NetstackFixture.sent(b))
  assert(#answers == 1 and answers[1]!.flags == tcp.ACK, tostring(#answers))
  now[1] = now[1]! + 500000000
  b:input(raw(A4, B4, 5000, 80, 1011, 0, tcp.RST, 0, ""))
  b:input(raw(A4, B4, 5000, 80, 1011, 0, tcp.RST, 0, ""))
  assert(#segments(NetstackFixture.sent(b)) == 1)
  assert(only_tcb(b).state == "SYN-RECEIVED")
  local _, _ = listener:close()
end

--- Floods of SYNs in and outside the window, ACKs too old, ACKs of what
--- was never sent and bare ACKs outside the window each draw one ACK a
--- half second from a connection; data or a FIN sent again draws one
--- each time.
local function test_acks_no_data_drew_are_rate_limited()
  local now: mut {integer} = { 1000000000 }
  local b, _conn, first = handshaken(nil, function(): integer return now[1]! end)
  local tcb = only_tcb(b)
  local una = tcb.snd_una
  local floods: {string: function(i: integer): string} = {
    syn = function(i: integer): string
      return raw(A4, B4, 5000, 80, 900000 + i, 0, tcp.SYN, 65535, "")
    end,
    syn_in = function(i: integer): string
      return raw(A4, B4, 5000, 80, first + i, 0, tcp.SYN, 65535, "")
    end,
    old_ack = function(_i: integer): string
      return raw(A4, B4, 5000, 80, first, una - tcb.max_snd_wnd - 10, tcp.ACK, 65535, "x")
    end,
    unsent_ack = function(_i: integer): string
      return raw(A4, B4, 5000, 80, first, una + 100000, tcp.ACK, 65535, "x")
    end,
    stale_ack = function(_i: integer): string
      return raw(A4, B4, 5000, 80, first - 5000, una, tcp.ACK, 65535, "")
    end,
  }
  for _, name in ipairs({ "syn", "syn_in", "old_ack", "unsent_ack", "stale_ack" }) do
    now[1] = now[1]! + 500000000
    for i = 1, 1000 do
      b:input(floods[name]!(i))
    end
    local answers = segments(NetstackFixture.sent(b))
    assert(#answers == 1 and answers[1]!.flags == tcp.ACK, name .. ": " .. tostring(#answers))
  end
  assert(only_tcb(b).state == "ESTABLISHED")
  -- Data before the window, its ACK lost, is answered every time.
  b:input(raw(A4, B4, 5000, 80, first, una, tcp.ACK, 65535, "data"))
  local _ = NetstackFixture.sent(b)
  for _ = 1, 3 do
    b:input(raw(A4, B4, 5000, 80, first, una, tcp.ACK, 65535, "data"))
  end
  assert(#segments(NetstackFixture.sent(b)) == 3)
  for _ = 1, 3 do
    b:input(raw(A4, B4, 5000, 80, first, una, tcp.ACK | tcp.FIN, 65535, ""))
  end
  assert(#segments(NetstackFixture.sent(b)) == 3)
end

--- A keepalive or zero-window probe, one before the window, is answered
--- each time, in the half second after a challenge ACK too; one whose
--- ACK is not of what is in flight is limited as any stale ACK.
local function test_probes_are_answered_each_time()
  local now: mut {integer} = { 1000000000 }
  local b, conn, first = handshaken(4096, function(): integer return now[1]! end)
  local tcb = only_tcb(b)
  local function answers(seq: integer, ack: integer): integer
    local n = 0
    for _ = 1, 5 do
      now[1] = now[1]! + 100000000
      b:input(raw(A4, B4, 5000, 80, 900000, 0, tcp.SYN, 65535, ""))
      local _ = NetstackFixture.sent(b)
      b:input(raw(A4, B4, 5000, 80, seq, ack, tcp.ACK, 65535, ""))
      for _, s in ipairs(segments(NetstackFixture.sent(b))) do
        assert(s.flags == tcp.ACK and s.seq == tcb.snd_nxt and s.ack == tcb.rcv_nxt)
        n = n + 1
      end
    end
    return n
  end
  assert(answers(first - 1, tcb.snd_una) == 5, "keepalive probes")
  b:input(raw(A4, B4, 5000, 80, first, tcb.snd_una, tcp.ACK, 65535, payload(4096, 3)))
  local _ = NetstackFixture.sent(b)
  assert(tcb.rcv_adv == tcb.rcv_nxt, "the window is shut")
  assert(answers(tcb.rcv_nxt - 1, tcb.snd_una) == 5, "zero-window probes")
  for _ = 1, 3 do
    b:input(raw(A4, B4, 5000, 80, tcb.rcv_nxt, tcb.snd_una, tcp.ACK, 65535, "x"))
    local got = segments(NetstackFixture.sent(b))
    assert(#got == 1 and got[1]!.ack == tcb.rcv_nxt and got[1]!.window == 0, "a zero-window probe of one byte")
  end
  for _ = 1, 3 do
    b:input(raw(A4, B4, 5000, 80, tcb.rcv_nxt, tcb.snd_max + 1, tcp.ACK, 65535, "x"))
  end
  assert(#segments(NetstackFixture.sent(b)) <= 1, "one whose ACK is refused is limited")
  assert(answers(tcb.rcv_nxt - 1, tcb.snd_max + 1) == 0, "an ACK of what was never sent")
  assert(answers(tcb.rcv_nxt - 1, tcb.snd_una - 1) == 0, "an ACK from before what is in flight")
  assert(answers(tcb.rcv_nxt - 2, tcb.snd_una) == 0, "two before the window")
  local _, _ = conn:close()
end

--- Two ends that each took all the other sent, and heard nothing from
--- then on till both timed out and went back to send again.
local function both_gone_back(): (Wire, tcp.Tcb, tcp.Tcb)
  local w = wire({ delay_ns = Clock.ms(10) })
  local client, server = connected(w, B4, 80)
  pump(w, function(): boolean return #w.flight == 0 end)
  local a, b = only_tcb(w.a), only_tcb(w.b)
  assert(client:write(payload(a.snd_mss + 1, 1)))
  assert(server:write(payload(b.snd_mss + 1, 2)))
  collect(w)
  w.faults.drop = function(_from_a: boolean, _bytes: string): boolean return true end
  assert(pump(w, function(): boolean return a.snd_nxt ~= a.snd_max and b.snd_nxt ~= b.snd_max end, 2000))
  assert(a.rcv_nxt == b.snd_max and b.rcv_nxt == a.snd_max, "each took all")
  collect(w)
  w.faults.drop = nil
  return w, a, b
end

--- Two ends gone back by a timeout do not answer each other's ACKs for
--- good.
local function test_two_ends_gone_back_by_a_timeout_do_not_flood()
  local w, _, _ = both_gone_back()
  local start, before = w.clock[1]!, w.delivered
  -- Past what is acked, only keepalive probes go, two a minute.
  assert(pump(w, function(): boolean return w.clock[1]! - start > Clock.seconds(600) end, 2000))
  assert(w.delivered - before < 100, tostring(w.delivered - before))
end

--- An ACK that carries nothing, from an end gone back by a timeout, tells
--- the other that all it sent arrived; so does data sent again, from
--- before the other's window.
local function test_ends_gone_back_by_a_timeout_learn_all_arrived()
  for _, by in ipairs({ "ack", "data" }) do
    local w, a, b = both_gone_back()
    if by == "ack" then a:emit_ack() end
    w.faults.drop = function(from_a: boolean, bytes: string): boolean
      local size = #tcp.data(assert(tcp.parse(Packet.payload(assert(Packet.parse(bytes))))))
      return not from_a or (size > 0) ~= (by == "data")
    end
    collect(w)
    pump(w, function(): boolean return b.snd_una == b.snd_max end, 200)
    assert(b.snd_una == b.snd_max and a.snd_una ~= a.snd_max, by)
  end
end

--- What of the window `to` advertised `from` has not used.
local function window_left(from: tcp.Tcb, to: tcp.Tcb): integer
  return (to.rcv_adv - from.snd_max) & 0xffffffff
end

--- Fills the window of `conn`'s peer, `to`, to 1000 bytes of its edge.
local function fill(w: Wire, conn: Net.Conn, from: tcp.Tcb, to: tcp.Tcb)
  local function quiet(): boolean return #w.flight == 0 and from.snd_una == from.snd_max end
  assert(pump(w, quiet, 3000))
  while window_left(from, to) > 1000 do
    assert(conn:write(payload(math.min(window_left(from, to) - 1000, 1000), 1)))
    assert(pump(w, quiet, 3000))
  end
end

--- Sends up to the edge of the window of `conn`'s peer, `to`, whose last
--- 3 bytes are lost: a scaled field, rounded down, then leaves them past
--- the edge it says.
local function lose_the_tail(w: Wire, conn: Net.Conn, from: tcp.Tcb, to: tcp.Tcb)
  assert(conn:write(payload(window_left(from, to) - 3, 5)))
  collect(w)
  assert(conn:write("xyz"))
  w.faults.drop = function(_from_a: boolean, _bytes: string): boolean return true end
  collect(w)
  w.faults.drop = nil
  assert(window_left(from, to) == 0)
end

--- Reads all that `conn` holds.
local function read_all(conn: Net.Conn): integer
  local got = 0
  while true do
    local chunk = conn:read()
    if not (chunk is string) then return got end
    got = got + #chunk
  end
end

--- Where the last bytes sent to a window now shut are lost, the end
--- whose window it is still sends the other way, and an idle connection
--- so left lives on.
local function test_a_tail_lost_at_a_rounded_window_leaves_the_connection_live()
  for _, keepalive_ns in ipairs({ 0, Clock.seconds(30) }) do
    local w = wire({ delay_ns = Clock.ms(10) }, { keepalive_ns = keepalive_ns })
    local client, server = connected(w, B4, 80)
    local a, b = only_tcb(w.a), only_tcb(w.b)
    fill(w, client, a, b)
    lose_the_tail(w, client, a, b)
    local start = w.clock[1]!
    pump(w, function(): boolean
      return a.state == "CLOSED" or b.state == "CLOSED" or w.clock[1]! - start > Clock.seconds(3600)
    end, 20000)
    assert(a.state == "ESTABLISHED" and b.state == "ESTABLISHED", a.state .. " " .. b.state)
    assert(server:write(payload(30000, 2)))
    local got = 0
    assert(pump(w, function(): boolean
      got = got + read_all(client)
      return got == 30000 and b.snd_una == b.snd_max
    end, 5000), "the other way still carries: " .. tostring(got))
  end
end

--- Both windows shut, each end's last bytes lost: neither gives up, and
--- once both read, all arrives.
local function test_two_shut_windows_with_lost_tails_open_again()
  for _, delay_ms in ipairs({ 10, 300 }) do
    local w = wire({ delay_ns = Clock.ms(delay_ms) }, { keepalive_ns = 0 })
    local client, server = connected(w, B4, 80)
    local a, b = only_tcb(w.a), only_tcb(w.b)
    fill(w, client, a, b)
    fill(w, server, b, a)
    lose_the_tail(w, client, a, b)
    lose_the_tail(w, server, b, a)
    local start = w.clock[1]!
    pump(w, function(): boolean
      return a.state == "CLOSED" or b.state == "CLOSED" or w.clock[1]! - start > Clock.seconds(1200)
    end, 20000)
    assert(a.state == "ESTABLISHED" and b.state == "ESTABLISHED", a.state .. " " .. b.state)
    local at_a, at_b = 0, 0
    assert(pump(w, function(): boolean
      at_a, at_b = at_a + read_all(client), at_b + read_all(server)
      return at_a == b.written and at_b == a.written
    end, 5000), "all arrives: " .. tostring(at_a) .. " and " .. tostring(at_b))
  end
end

--- Each end fills the other's window to its edge and ends there, the
--- last ACKs lost until each holds all of the other's data: the FINs
--- cross with both windows shut, and both ends close clean though neither
--- reads until later.
local function test_two_ends_that_fill_the_window_and_end_there_close()
  for _, receive_bytes in ipairs({ 16384, 262144 }) do
    local w = wire({ delay_ns = Clock.ms(10) }, { receive_bytes = receive_bytes })
    local client, server = connected(w, B4, 80)
    assert(pump(w, function(): boolean return #w.flight == 0 end))
    local a, b = only_tcb(w.a), only_tcb(w.b)
    local size_a, size_b = window_left(a, b), window_left(b, a)
    assert(client:write(payload(size_a, 1)))
    assert(server:write(payload(size_b, 2)))
    assert(client:shutdown("write"))
    assert(server:shutdown("write"))
    w.faults.drop = function(_from_a: boolean, bytes: string): boolean
      local near = a.written - a:max_at() < 3000 or b.written - b:max_at() < 3000
      return near and #tcp.data(assert(tcp.parse(Packet.payload(assert(Packet.parse(bytes)))))) == 0
    end
    assert(pump(w, function(): boolean return a.rcv_at == size_b and b.rcv_at == size_a end, 5000), "each has the other's data")
    w.faults.drop = nil
    -- Neither reads for a while: the FINs cross as zero-window probes.
    local start = w.clock[1]!
    assert(pump(w, function(): boolean
      if w.clock[1]! - start < Clock.seconds(20) then
        return a.state == "CLOSED" and b.state == "CLOSED"
      end
      return true
    end, 5000))
    local got_a, got_b = read_all(client), read_all(server)
    assert(pump(w, function(): boolean
      got_a, got_b = got_a + read_all(client), got_b + read_all(server)
      return a.state == "CLOSED" and b.state == "CLOSED"
    end, 5000))
    assert(got_a == size_b and got_b == size_a, tostring(got_a) .. " and " .. tostring(got_b))
    assert(a.failure == "" and b.failure == "", tostring(receive_bytes) .. ": " .. a.failure .. " " .. b.failure)
  end
end

--- An end that fills the other's window, then half-closes, still acks
--- what the other sends, and its FIN goes though the other never reads;
--- a peer's bare FIN is taken at a shut window.
local function test_a_half_close_at_a_shut_window_still_acks()
  for _, receive_bytes in ipairs({ 16384, 262144 }) do
    local w = wire({ delay_ns = Clock.ms(10) }, { receive_bytes = receive_bytes })
    local client, server = connected(w, B4, 80)
    local a, b = only_tcb(w.a), only_tcb(w.b)
    fill(w, client, a, b)
    assert(client:write(payload(window_left(a, b), 3)))
    assert(pump(w, function(): boolean return a.snd_una == a.snd_max end, 3000))
    assert(client:shutdown("write"))
    local data = payload(200000, 4)
    local got, sent = 0, 0
    assert(pump(w, function(): boolean
      local room = b:room()
      if sent < #data and room > 0 then
        assert(server:write(data:sub(sent + 1, sent + room)))
        sent = math.min(sent + room, #data)
      end
      got = got + read_all(client)
      return got == #data and b.snd_una == b.snd_max
    end, 20000), "the other way carries all: " .. tostring(got))
    assert(pump(w, function(): boolean return b.fin_received and a.state == "FIN-WAIT-2" end, 3000), a.state)
  end
  local b, conn, first = handshaken(4096)
  local tcb = only_tcb(b)
  b:input(raw(A4, B4, 5000, 80, first, tcb.snd_una, tcp.ACK, 65535, payload(4096, 3)))
  b:input(raw(A4, B4, 5000, 80, tcb.rcv_nxt, tcb.snd_una, tcp.ACK | tcp.FIN, 65535, ""))
  assert(tcb.fin_received and tcb.state == "CLOSE-WAIT", tcb.state)
  local _, _ = conn:close()
end

--- An end that writes just what the other's window holds and closes ends
--- clean, however long the other waits to read; where the other is gone,
--- it fails, though only shut for writing.
local function test_a_close_at_a_full_window_waits_for_a_slow_reader()
  for _, how in ipairs({ "close", "gone" }) do
    local w = wire({ delay_ns = Clock.ms(10) }, { receive_bytes = 16384, keepalive_ns = 0 })
    local client, server = connected(w, B4, 80)
    assert(pump(w, function(): boolean return #w.flight == 0 end))
    local a, b = only_tcb(w.a), only_tcb(w.b)
    assert(client:shutdown("write"))
    assert(pump(w, function(): boolean return b.fin_received end, 3000))
    local size = window_left(b, a)
    assert(server:write(payload(size, 1)))
    assert(pump(w, function(): boolean return a.rcv_at == size and #w.flight == 0 end, 3000))
    if how == "close" then
      assert(server:close())
    else
      assert(server:shutdown("write"))
      w.faults.drop = function(_from_a: boolean, _bytes: string): boolean return true end
    end
    local start = w.clock[1]!
    pump(w, function(): boolean
      return b.state == "CLOSED" or w.clock[1]! - start > Clock.seconds(1500)
    end, 3000)
    if how == "gone" then
      assert(b.state == "CLOSED" and b.failure == "connection timed out", b.state .. b.failure)
    else
      assert(b.failure == "", b.failure)
      assert(read_all(client) == size and client:read() == false, "all, then the end")
    end
  end
end

--- A connection its owner closed is let go one TIME-WAIT after its FIN is
--- acked, though the peer never ends its own side; one only shut for
--- writing is kept for the reply.
local function test_a_closed_connection_whose_peer_never_ends_is_let_go()
  for _, how in ipairs({ "closed before the ACK", "closed after it", "shut" }) do
    local w = wire({ delay_ns = Clock.ms(10) }, { keepalive_ns = 0 })
    local client, _server = connected(w, B4, 80)
    local a = only_tcb(w.a)
    if how == "closed before the ACK" then
      assert(client:close())
    else
      assert(client:shutdown("write"))
    end
    assert(pump(w, function(): boolean return a.state == "FIN-WAIT-2" end, 100), how)
    if how == "closed after it" then assert(client:close()) end
    local start = w.clock[1]!
    pump(w, function(): boolean return a.state == "CLOSED" end, 100)
    assert((a.state == "CLOSED") == (how ~= "shut"), how .. ": " .. a.state)
    assert(count(w.a) == (if how == "shut" then 1 else 0 end), how)
    assert(w.clock[1]! - start <= Clock.seconds(1), how)
  end
end

--- Data and a FIN that run past the window: what fits is taken, and the
--- reader hears of no end until the rest has come too.
local function test_a_fin_past_the_window_ends_nothing_early()
  local b, conn, first = handshaken(4096)
  local tcb = only_tcb(b)
  local data = payload(4500, 6)
  local ends = tcp.ACK | tcp.FIN
  b:input(raw(A4, B4, 5000, 80, first, tcb.snd_una, tcp.ACK, 65535, data:sub(1, 3496)))
  b:input(raw(A4, B4, 5000, 80, first + 3496, tcb.snd_una, ends, 65535, data:sub(3497)))
  assert(not tcb.fin_received, "the FIN is dropped with the data before it")
  local got = drained(conn)
  assert(got == data:sub(1, #got) and #got == 4096, tostring(#got))
  b:input(raw(A4, B4, 5000, 80, first + 4096, tcb.snd_una, ends, 65535, data:sub(4097)))
  assert(drained(conn) == data:sub(4097) and conn:read() == false)
end

--- Reading a full window empty tells the peer at once, in every state
--- that data still comes in.
local function test_reading_tells_the_peer_of_room_in_every_state()
  for _, state in ipairs({ "ESTABLISHED", "FIN-WAIT-1", "FIN-WAIT-2" }) do
    local b, conn, first = handshaken(4096)
    local tcb = only_tcb(b)
    if state ~= "ESTABLISHED" then assert(conn:shutdown("write")) end
    local ack = if state == "FIN-WAIT-2" then tcb.snd_max else tcb.snd_una end
    for at = 0, 2048, 2048 do
      b:input(raw(A4, B4, 5000, 80, first + at, ack, tcp.ACK, 65535, payload(2048, 8)))
    end
    assert(tcb.state == state, tcb.state)
    local before = segments(NetstackFixture.sent(b))
    assert(before[#before]!.window == 0, state)
    assert(#drained(conn) == 4096)
    local after = segments(NetstackFixture.sent(b))
    assert(#after == 1 and (after[1]!.window << tcb.rcv_scale) == 4096, state .. ": " .. tostring(#after))
  end
end

--- Both ends close at once, and the first ACK of each FIN is lost: a FIN
--- sent again is acked though its ACK of this end's ends CLOSING, so
--- neither end is reset.
local function test_crossed_closes_whose_acks_are_lost_end_clean()
  local w = wire({ delay_ns = Clock.ms(300) })
  local client, server = connected(w, B4, 80)
  assert(pump(w, function(): boolean return #w.flight == 0 end))
  local a, b = only_tcb(w.a), only_tcb(w.b)
  local lost_a, lost_b = false, false
  w.faults.drop = function(from_a: boolean, bytes: string): boolean
    local s = assert(tcp.parse(Packet.payload(assert(Packet.parse(bytes)))))
    if (s.flags & tcp.FIN) ~= 0 or (if from_a then lost_a else lost_b end) then return false end
    if from_a then lost_a = true else lost_b = true end
    return true
  end
  assert(client:shutdown("write"))
  assert(server:shutdown("write"))
  assert(pump(w, function(): boolean return a.state == "CLOSED" and b.state == "CLOSED" end, 3000))
  assert(lost_a and lost_b and a.failure == "" and b.failure == "", a.failure .. " " .. b.failure)
end

--- A probe that acks more than any segment before it is answered as well
--- as taken for its ACK.
local function test_a_probe_that_acks_more_is_answered()
  local b, conn, first = handshaken()
  local tcb = only_tcb(b)
  assert(conn:write("hello"))
  local _ = NetstackFixture.sent(b)
  b:input(raw(A4, B4, 5000, 80, first - 1, tcb.snd_max, tcp.ACK, 65535, ""))
  assert(tcb.snd_una == tcb.snd_max)
  local got = segments(NetstackFixture.sent(b))
  assert(#got == 1 and got[1]!.flags == tcp.ACK, tostring(#got))
end

--- One end of a connection of the soak below.
local record Side
  conn: Net.Conn
  tcb: tcp.Tcb
  --- What it writes in all, when it ends that, and when it first reads.
  size: integer
  end_at: integer
  read_at: integer
  mut written: integer
  mut over: boolean
  mut got: integer
end

--- Moves `side` on: writes what there is room for, ends, reads.
local function step(side: Side, now: integer)
  local n = math.min(side.size - side.written, side.tcb:room())
  if n > 0 and side.tcb.failure == "" then
    assert(side.conn:write(payload(n, 1)))
    side.written = side.written + n
  end
  if side.written == side.size and not side.over and now >= side.end_at then
    side.over = true
    assert(side.conn:shutdown("write"))
  end
  if now >= side.read_at then side.got = side.got + read_all(side.conn) end
end

--- Two ends that write and close as a seeded source says, over a wire
--- that loses, repeats and reorders for a while, windows filled to their
--- edge or a byte off it, readers slow: each reads all the other wrote,
--- and neither gives the other up.
local function test_ends_that_fill_windows_and_close_in_any_order_end()
  for seed = 1, SOAKS do
    local r = Rand.new(seed)
    local function one_of(list: {integer}): integer return list[r:int(1, #list)]! end
    local delay_ns = Clock.ms(one_of({ 0, 10, 60, 300 }))
    local w = wire({ delay_ns = delay_ns }, {
      receive_bytes = one_of({ 1024, 4096, 16384, 70000, 262144 }), keepalive_ns = one_of({ 0, Clock.seconds(30) }),
      sack = r:int(1, 2) == 1,
    })
    local client, server = connected(w, B4, 80)
    assert(pump(w, function(): boolean return #w.flight == 0 end))
    local start = w.clock[1]!
    local function side(conn: Net.Conn, tcb: tcp.Tcb, peer: tcp.Tcb): Side
      return {
        conn = conn, tcb = tcb,
        size = math.max(math.min(window_left(tcb, peer), tcb:room()) + one_of({ -900, -1, 0, 0, 1 }), 0),
        end_at = start + Clock.ms(one_of({ 0, 500, 5000 })), read_at = start + Clock.seconds(one_of({ 0, 1, 20, 90 })),
        written = 0, over = false, got = 0,
      }
    end
    local a, b = side(client, only_tcb(w.a), only_tcb(w.b)), side(server, only_tcb(w.b), only_tcb(w.a))
    local loss = one_of({ 0, 0, 5, 20, 40 }) / 100
    w.faults = { delay_ns = delay_ns, loss = loss, duplicate = loss / 4, reorder = loss / 4 }
    local calm = start + Clock.seconds(one_of({ 1, 10, 60 }))
    local function ended(): boolean
      local now = w.clock[1]!
      if now >= calm then w.faults = { delay_ns = delay_ns } end
      step(a, now)
      step(b, now)
      return a.tcb.state == "CLOSED" and b.tcb.state == "CLOSED" and a.got == b.size and b.got == a.size
    end
    -- To each time a side acts at, though no timer or packet is due by it.
    local times = { a.end_at, b.end_at, a.read_at, b.read_at }
    table.sort(times)
    for _, at in ipairs(times) do
      pump(w, function(): boolean return ended() or w.clock[1]! >= at end, 60000)
      advance(w, at)
    end
    local all = pump(w, ended, 60000)
    local said = ("seed %d: %s %s, %s %s, read %d of %d and %d of %d"):format(seed, a.tcb.state, a.tcb.failure,
      b.tcb.state, b.tcb.failure, a.got, b.size, b.got, a.size)
    -- A TIME-WAIT of a second may end before the peer's FIN comes again,
    -- and so reset it; all has been read by then.
    assert(all and a.tcb.failure ~= "connection timed out" and b.tcb.failure ~= "connection timed out", said)
  end
end

--- A dial's first window is the SYN-ACK's as it stands: a SYN's is never
--- scaled.
local function test_a_syn_acks_window_is_not_scaled()
  local w = wire()
  local _conn = assert(w.a:open(B4, 80))
  local syn = sent_by(w.a)[1]!
  w.a:input(raw(B4, A4, 80, syn.source_port, 1000, (syn.seq + 1) & 0xffffffff, tcp.SYN | tcp.ACK, 5000, "",
    "\2\4\4\176\3\3\7\0"))
  local tcb = only_tcb(w.a)
  assert(tcb.snd_scale == 7 and tcb.snd_wnd == 5000, tostring(tcb.snd_wnd))
end

--- Where the peer moves its window's edge back before what was sent, an
--- ACK and a reset go from that edge; where an ACK of more says a window, it holds whatever the segment's sequence number.
local function test_a_segment_with_no_data_goes_no_further_than_the_window()
  for _, how in ipairs({ "ack", "reset" }) do
    local now: mut {integer} = { 1000000000 }
    local b, conn, first = handshaken(nil, function(): integer return now[1]! end)
    local tcb = only_tcb(b)
    local una = tcb.snd_una
    assert(conn:write(payload(5000, 4)))
    local _ = NetstackFixture.sent(b)
    local function bare(): tcp.Segment
      now[1] = now[1]! + Clock.seconds(1)
      if how == "reset" then
        assert(conn:abort())
      else
        b:input(raw(A4, B4, 5000, 80, first, 0, tcp.SYN, 65535, ""))
      end
      local got = segments(NetstackFixture.sent(b))
      return got[#got]!
    end
    b:input(raw(A4, B4, 5000, 80, first + 100, una, tcp.ACK, 2048 >> tcb.snd_scale, ""))
    -- An ACK of 1000 more, at an earlier sequence number than the last.
    b:input(raw(A4, B4, 5000, 80, first, (una + 1000) & 0xffffffff, tcp.ACK, 1536 >> tcb.snd_scale, ""))
    assert(tcb.snd_wnd == 1536, tostring(tcb.snd_wnd))
    local s = bare()
    assert(s.seq == ((una + 2536) & 0xffffffff), how .. ": " .. tostring(s.seq - una))
    if how == "ack" then
      -- A FIN queued now waits for the window too.
      assert(conn:shutdown("write"))
      assert(#segments(NetstackFixture.sent(b)) == 0)
    end
  end
end

--- TIME-WAITs entered 10 ms apart each end one TIME-WAIT after it began,
--- the earliest first. A bulk transfer then restarts a retransmission
--- timer on every ACK: a heap that kept the stale entries this leaves
--- would grow with the transfer.
local function test_timers_end_in_order_and_stale_ones_are_dropped()
  local w = wire()
  local listener = assert(w.b:listen(80))
  local entered: mut {tcp.Tcb: integer} = {}
  local order: mut {tcp.Tcb} = {}
  for _ = 1, 20 do
    local client = assert(w.a:open(B4, 80))
    local server: Net.Conn? = nil
    assert(pump(w, function(): boolean
      if server == nil then
        local got, _ = listener:accept(0)
        server = got
      end
      return server ~= nil
    end), "the handshake completes")
    local tcb: tcp.Tcb? = nil
    for _, t in pairs(w.a.tcbs) do
      if t.state ~= "TIME-WAIT" then tcb = t end
    end
    local client_tcb = assert(tcb)
    assert(client:close())
    assert(server!:close())
    assert(pump(w, function(): boolean return client_tcb.state == "TIME-WAIT" end), "the client waits")
    entered[client_tcb] = w.clock[1]!
    order[#order + 1] = client_tcb
    advance(w, w.clock[1]! + Clock.ms(10))
  end
  local ended: mut {tcp.Tcb: integer} = {}
  assert(pump(w, function(): boolean
    for _, t in ipairs(order) do
      if t.state == "CLOSED" and ended[t] == nil then ended[t] = w.clock[1]! end
    end
    return count(w.a) == 0
  end), "every TIME-WAIT ends")
  for i, t in ipairs(order) do
    local waited = ended[t]! - entered[t]!
    assert(waited >= Clock.seconds(1) and waited <= Clock.seconds(1) + Clock.ms(10), tostring(waited))
    if i > 1 then assert(ended[t]! >= ended[order[i - 1]!]!, "the earliest ends first") end
  end
  local client, server = connected(w, B4, 81)
  local data = payload(2 * 1024 * 1024, 3)
  assert(transfer(w, client, w.a, server, data) == data)
  for _, stack in ipairs({ w.a, w.b }) do
    assert(stack.timers_size < 100, tostring(stack.timers_size))
  end
end

--- A connection with a delayed ACK due before its retransmission: the
--- ACK's timer fires, and the retransmission's still runs and fires.
local function test_a_timer_fired_leaves_a_later_one_running()
  local w = wire()
  local client, server = connected(w, B4, 80)
  local lost = true
  w.faults.drop = function(from_a: boolean, _: string): boolean return from_a and lost end
  assert(client:write("x"))
  collect(w)
  assert(server:write("y"))
  collect(w)
  local tcb = only_tcb(w.a)
  assert(pump(w, function(): boolean return tcb.recv_len == 1 end), "A reads y")
  local rto_at = assert(tcb.rto_at)
  local delack_at = assert(tcb.delack_at)
  assert(delack_at < rto_at)
  -- Pushes that make the heap rebuild, which keeps the later timer's
  -- entry too.
  for n = 1, 200 do
    w.a:due("none", n)
  end
  advance(w, delack_at)
  w.a:tick()
  assert(w.a:deadline() == rto_at, "the retransmission's timer still runs")
  lost = false
  assert(pump(w, function(): boolean return only_tcb(w.b).recv_len == 1 end), "x is sent again")
end

--- Finding the next timer looks at no idle connection: a scan of 2000
--- of them makes a table for each on every call.
local function test_the_next_timer_is_found_without_a_scan()
  -- No keepalive, so that the connections go quiet with no timer.
  local w = wire(nil, { keepalive_ns = 0 })
  local listener = assert(w.b:listen(80))
  local conns: mut {Net.Conn} = {}
  local accepted: mut {Net.Conn} = {}
  for _ = 1, 20 do
    for _ = 1, 100 do
      table.insert(conns, assert(w.a:open(B4, 80)))
    end
    assert(pump(w, function(): boolean
      while true do
        local got, _ = listener:accept(0)
        if got == nil then break end
        accepted[#accepted + 1] = got
      end
      return #accepted == #conns
    end), "each is accepted")
  end
  assert(pump(w, function(): boolean return w.a:deadline() == nil end), "the last ACKs are sent")
  conns[1]!:write("x")!
  collectgarbage("collect")
  collectgarbage("stop")
  local before = collectgarbage("count")
  for _ = 1, 100 do
    assert(w.a:deadline() ~= nil)
  end
  local grown = collectgarbage("count") - before
  collectgarbage("restart")
  assert(grown < 64, tostring(grown) .. " KiB")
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

--- Counts the bare ACKs A sends from now, and drops all B sends.
local function silence_b(w: Wire): {integer}
  local probes: mut {integer} = { 0 }
  w.faults.drop = function(from_a: boolean, bytes: string): boolean
    if from_a then
      local s = assert(tcp.parse(bytes:sub(21)))
      if #tcp.data(s) == 0 and (s.flags & 0x07) == 0 then probes[1] = probes[1]! + 1 end
    end
    return not from_a
  end
  return probes
end

--- A quiet connection whose peer vanished, sending nothing more, is
--- probed every 60 s after 60 s quiet, and fails "timed out" after 9
--- probes unanswered.
local function test_a_quiet_connection_whose_peer_vanished_times_out()
  local w = wire()
  local client, _ = connected(w, B4, 80)
  local tcb = only_tcb(w.a)
  local started = w.clock[1]!
  local probes = silence_b(w)
  assert(pump(w, function(): boolean return tcb.state == "CLOSED" end), "the connection ends")
  local took = w.clock[1]! - started
  assert(took >= Clock.seconds(600) and took <= Clock.seconds(601), tostring(took))
  assert(probes[1] == 9, tostring(probes[1]))
  local got, why = client:read()
  assert(got == nil and assert(why).message:find("timed out", 1, true) ~= nil, tostring(why))
end

--- A half-closed connection (FIN-WAIT-2) whose peer vanished ends too.
local function test_a_half_closed_connection_whose_peer_vanished_times_out()
  local w = wire()
  local client, _ = connected(w, B4, 80)
  local tcb = only_tcb(w.a)
  assert(client:shutdown("write"))
  assert(pump(w, function(): boolean return tcb.state == "FIN-WAIT-2" end), "the FIN is acked")
  local started = w.clock[1]!
  local _ = silence_b(w)
  assert(pump(w, function(): boolean return tcb.state == "CLOSED" end), "the connection ends")
  assert(w.clock[1]! - started <= Clock.seconds(601), tostring(w.clock[1]! - started))
end

--- A spoofed segment in the window with an ACK the connection refuses
--- does not keep a vanished peer's connection alive.
local function test_a_spoofed_ack_does_not_keep_a_dead_connection()
  local w = wire()
  local _, _ = connected(w, B4, 80)
  local tcb = only_tcb(w.a)
  local _ = silence_b(w)
  local next_spoof = w.clock[1]!
  assert(pump(w, function(): boolean
    if w.clock[1]! >= next_spoof and tcb.state ~= "CLOSED" then
      next_spoof = w.clock[1]! + Clock.seconds(10)
      w.a:input(raw(B4, A4, tcb.destination_port, tcb.source_port, tcb.rcv_nxt, tcb.snd_max + 100000, 0x10, 1000, ""))
    end
    return tcb.state == "CLOSED"
  end), "the connection ends")
end

--- A quiet connection whose peer answers the probes lives on, and an
--- idle one keeps no more than its keepalive timer.
local function test_a_quiet_connection_whose_peer_answers_lives_on()
  local w = wire()
  local client, server = connected(w, B4, 80)
  local started = w.clock[1]!
  assert(pump(w, function(): boolean return w.clock[1]! > started + Clock.seconds(1800) end, 5000))
  assert(only_tcb(w.a).state == "ESTABLISHED" and only_tcb(w.b).state == "ESTABLISHED")
  assert(w.delivered > 20, "probes and their ACKs went both ways: " .. tostring(w.delivered))
  assert(client:write("still here"))
  local got = ""
  assert(pump(w, function(): boolean
    got = got .. drained(server)
    return got == "still here"
  end))
end

--- With keepalive_ns 0 a quiet connection runs no timer.
local function test_no_keepalive_leaves_a_quiet_connection_without_timers()
  local w = wire(nil, { keepalive_ns = 0 })
  local _, _ = connected(w, B4, 80)
  assert(pump(w, function(): boolean return false end, 100) == false)
  assert(w.a:deadline() == nil and w.b:deadline() == nil)
  assert(only_tcb(w.a).state == "ESTABLISHED")
end

--- The SACK option's blocks of segment `s`, as pairs of offsets from
--- `base`.
local function blocks(s: tcp.Segment, base: integer): {{integer}}
  local all: mut {{integer}} = {}
  local edges = s.sacks or {}
  for i = 1, #edges - 1, 2 do
    all[#all + 1] = { (edges[i]! - base) & 0xffffffff, (edges[i + 1]! - base) & 0xffffffff }
  end
  return all
end

local function test_a_receiver_reports_what_it_holds_past_a_gap()
  local b = NetstackFixture.held({ addresses = { B4 }, seed = 2 })
  local listener = assert(b:listen(80))
  b:input(raw(A4, B4, 5000, 80, 1000, 0, tcp.SYN, 65535, "", string.pack(">BBI2BBBB", 2, 4, 1460, 1, 1, 4, 2)))
  local synack = segments(NetstackFixture.sent(b))[1]!
  assert(synack.sack_permitted == true, "a SYN-ACK answers SACK-permitted with its own")
  b:input(raw(A4, B4, 5000, 80, 1001, synack.seq + 1, tcp.ACK, 65535, ""))
  local _ = assert(listener:accept(0))
  local ack = synack.seq + 1
  local data = payload(6000, 20)
  -- Three pieces past gaps, the middle one last.
  for _, from in ipairs({ 1000, 5000, 3000 }) do
    b:input(raw(A4, B4, 5000, 80, 1001 + from, ack, tcp.ACK, 65535, data:sub(from + 1, from + 1000)))
  end
  local acks = segments(NetstackFixture.sent(b))
  local last = acks[#acks]!
  assert(last.ack == 1001, "the gap holds the cumulative ACK")
  local got = blocks(last, 1001)
  assert(#got == 3, tostring(#got))
  -- The block of the segment that came last first, then the highest.
  assert(got[1]![1] == 3000 and got[1]![2] == 4000)
  assert(got[2]![1] == 5000 and got[2]![2] == 6000)
  assert(got[3]![1] == 1000 and got[3]![2] == 2000)
  -- A piece that joins two ranges makes them one block.
  b:input(raw(A4, B4, 5000, 80, 1001 + 2000, ack, tcp.ACK, 65535, data:sub(2001, 3000)))
  local joined = blocks(segments(NetstackFixture.sent(b))[1]!, 1001)
  assert(#joined == 2 and joined[1]![1] == 1000 and joined[1]![2] == 4000, "the run the piece joined comes first")
  -- The first gap fills: the range past the second is left.
  b:input(raw(A4, B4, 5000, 80, 1001, ack, tcp.ACK, 65535, data:sub(1, 1000)))
  local filled = segments(NetstackFixture.sent(b))
  local left = blocks(filled[#filled]!, 1001)
  assert(filled[#filled]!.ack == 1001 + 4000 and #left == 1 and left[1]![1] == 5000 and left[1]![2] == 6000)
  -- The second fills: no block is left to report.
  b:input(raw(A4, B4, 5000, 80, 1001 + 4000, ack, tcp.ACK, 65535, data:sub(4001, 5000)))
  local whole = segments(NetstackFixture.sent(b))
  assert(whole[#whole]!.ack == 1001 + 6000 and whole[#whole]!.sacks == nil)
end

local function test_no_sack_is_sent_to_a_peer_that_did_not_offer_it()
  local b, _, seq = handshaken()
  local tcb = only_tcb(b)
  assert(not tcb.sack_ok)
  b:input(raw(A4, B4, 5000, 80, seq + 2000, tcb.snd_nxt, tcp.ACK, 65535, payload(1000, 21)))
  local acks = segments(NetstackFixture.sent(b))
  assert(#acks == 1 and acks[1]!.sacks == nil)
end

local function test_sack_is_off_where_either_end_turns_it_off()
  for _, sides in ipairs({ { true, true }, { false, true }, { true, false } }) do
    local a_offers, b_offers = sides[1] == true, sides[2] == true
    local w = wire(nil, { sack = a_offers, sack_b = b_offers })
    local _, _ = connected(w, B4, 80)
    local both = a_offers and b_offers
    assert(only_tcb(w.a).sack_ok == both and only_tcb(w.b).sack_ok == both)
  end
end

local function test_a_sender_takes_only_blocks_inside_what_it_sent()
  local b, conn, _ = handshaken()
  local tcb = only_tcb(b)
  -- As though the peer had offered SACK.
  tcb.sack_ok = true
  assert(conn:write(payload(5000, 22)))
  local sent = segments(NetstackFixture.sent(b))
  assert(#sent >= 4)
  local una = tcb.snd_una
  local function ack_with(edges: {integer})
    local opt = string.pack(">BBBB", 1, 1, 5, 2 + 4 * #edges)
    for _, e in ipairs(edges) do
      opt = opt .. string.pack(">I4", e & 0xffffffff)
    end
    b:input(raw(A4, B4, 5000, 80, 1001, una, tcp.ACK, 65535, "", opt))
  end
  -- Past what was sent, before what is acked, and backwards: none taken.
  ack_with({ una + 9000, una + 10000, una - 500, una, una + 3000, una + 2000 })
  assert(tcb.sacked_bytes == 0 and #tcb.sacked_at == 0)
  -- Ranges that touch merge, and one that reaches past the top is cut.
  ack_with({ una + 1000, una + 2000, una + 2000, una + 2500, una + 4000, una + 7000 })
  assert(#tcb.sacked_at == 2 and tcb.sacked_at[1] == 1000 and tcb.sacked_end[1] == 2500)
  assert(tcb.sacked_at[2] == 4000 and tcb.sacked_end[2] == 5000)
  assert(tcb.sacked_bytes == 2500)
  -- A cumulative ACK drops what it covers.
  b:input(raw(A4, B4, 5000, 80, 1001, una + 1500, tcp.ACK, 65535, ""))
  assert(#tcb.sacked_at == 2 and tcb.sacked_at[1] == 1500 and tcb.sacked_bytes == 2000)
end

--- When A, sending 300 KB to B over a wire of `delay_ns` each way, sent
--- again each of the segments dropped once: the first's time, the
--- last's, and how many were sent again in all.
local function resends(sack: boolean, delay_ns: integer, lost: {integer}, twice?: {integer}): (integer, integer, integer)
  local w = wire({ delay_ns = delay_ns }, { sack = sack })
  local seen: mut {integer: integer} = {}
  local first, last, again = 0, 0, 0
  w.faults.drop = function(from_a: boolean, bytes: string): boolean
    if not from_a or #bytes < 1000 then return false end
    local tcb = only_tcb(w.a)
    local index = ((string.unpack(">I4", bytes, 25) - tcb.iss - 1) & 0xffffffff) // tcb.snd_mss
    local times = seen[index] or 0
    seen[index] = times + 1
    if times > 0 then
      again = again + 1
      if first == 0 then first = w.clock[1]! end
      last = w.clock[1]!
    end
    for _, i in ipairs(lost) do
      if i == index and times == 0 then return true end
    end
    for _, i in ipairs(twice or {}) do
      if i == index and times <= 1 then return true end
    end
    return false
  end
  local client, server = connected(w, B4, 80)
  local data = payload(300000, 23)
  assert(transfer(w, client, w.a, server, data) == data)
  return first, last, again
end

local function test_sack_sends_several_holes_of_a_window_again_in_one_round_trip()
  local rtt = Clock.ms(40)
  local lost = { 40, 44, 48, 52, 56 }
  local first, last, again = resends(true, rtt // 2, lost)
  assert(again == #lost, "each lost segment is sent again once: " .. tostring(again))
  assert(last - first <= rtt, "within a round trip: " .. tostring(last - first))
  -- Without SACK, NewReno sends one again a round trip.
  first, last, again = resends(false, rtt // 2, lost)
  assert(again == #lost and last - first >= 4 * rtt, tostring(last - first))
end

--- The stream offset of the data segment `bytes`, IPv4, of the
--- connection `tcb` sends on; -1 for one with no data.
local function offset_of(tcb: tcp.Tcb, bytes: string): integer
  if #bytes <= 20 + (string.byte(bytes, 33)! >> 4) * 4 then return -1 end
  return (string.unpack(">I4", bytes, 25) - tcb.iss - 1) & 0xffffffff
end

--- What A sends in vain, as it sends `data` to B over a wire of
--- `faults`: how many segments whose bytes had gone before and were not
--- lost. And how long it took, and A's connection as it ended.
local function in_vain(data: string, faults: Faults, opts?: Sizes): (integer, integer, tcp.Tcb)
  local w = wire(faults, opts)
  local held: mut {integer: boolean} = {}
  local again = 0
  local lose = faults.drop
  faults.drop = function(from_a: boolean, bytes: string): boolean
    local lost = lose ~= nil and lose(from_a, bytes)
    if not from_a then return lost end
    local at = offset_of(only_tcb(w.a), bytes)
    if at >= 0 then
      if held[at] == true then again = again + 1 end
      if not lost then held[at] = true end
    end
    return lost
  end
  local client, server = connected(w, B4, 80)
  local tcb = only_tcb(w.a)
  local start = w.clock[1]!
  assert(transfer(w, client, w.a, server, data) == data)
  return again, w.clock[1]! - start, tcb
end

local function test_a_segment_lost_twice_is_sent_again_with_no_timeout()
  -- What went after the second time comes, and says it is lost.
  local first, last, again = resends(true, Clock.ms(20), { 80 }, { 40, 60 })
  -- 40 and 60 three times, 80 twice, and nothing else.
  assert(again == 2 + 2 + 1, tostring(again))
  assert(last - first < Clock.ms(200), tostring(last - first))
end

local function test_after_a_timeout_what_the_peer_holds_is_not_sent_again()
  -- Two holes, then a wire that carries nothing for longer than the
  -- timer: what the peer holds between the holes is skipped.
  local seen: mut {integer: boolean} = {}
  local dark = 0
  local now = 0
  local faults: Faults = { delay_ns = Clock.ms(20) }
  faults.late = function(_from_a: boolean, _bytes: string): integer return 0 end
  local w = wire(faults)
  local held: mut {integer: boolean} = {}
  local vain, timeouts = 0, 0
  faults.drop = function(from_a: boolean, bytes: string): boolean
    now = w.clock[1]!
    if not from_a then return now < dark end
    local tcb = only_tcb(w.a)
    local at = offset_of(tcb, bytes)
    if at < 0 then return now < dark end
    local index = at // tcb.snd_mss
    local again = seen[index] == true
    seen[index] = true
    if again and dark == 0 then dark = now + Clock.ms(300) end
    timeouts = math.max(timeouts, tcb.retries)
    if now < dark or (not again and (index == 40 or index == 60)) then return true end
    if held[index] == true then vain = vain + 1 end
    held[index] = true
    return false
  end
  local client, server = connected(w, B4, 80)
  local data = payload(300000, 23)
  assert(transfer(w, client, w.a, server, data) == data)
  assert(timeouts >= 1, "the timer fired")
  assert(vain <= 1, "sent again, though the peer held it: " .. tostring(vain))
end

--- The last segments of a write, the FIN with them, lost: nothing past
--- them says so, and a probe asks before the timer (200 ms at least).
--- One alone waits for the timer: the peer may be holding its ACK.
local function test_a_lost_tail_is_sent_again_before_the_timer()
  for lose = 2, 5 do
    local data = payload(20 * 1240, 31)
    local lost: mut {integer: boolean} = {}
    local w_tcb: tcp.Tcb? = nil
    local w = wire({ delay_ns = Clock.ms(10) })
    w.faults.drop = function(from_a: boolean, bytes: string): boolean
      if not from_a then return false end
      local tcb = w_tcb or only_tcb(w.a)
      w_tcb = tcb
      local index = offset_of(tcb, bytes) // tcb.snd_mss
      if index < #data // tcb.snd_mss - lose or lost[index] == true then return false end
      lost[index] = true
      return true
    end
    local client, server = connected(w, B4, 80)
    local start = w.clock[1]!
    assert(transfer(w, client, w.a, server, data) == data)
    local took = w.clock[1]! - start
    assert(took < Clock.ms(200), ("%d lost: %d ms"):format(lose, took // Clock.ms(1)))
  end
end

--- A whole write lost, and its probe too: what comes next says so, and
--- all of it goes again at once, not a segment a probe.
local function test_a_lost_probe_hides_no_loss_before_it()
  local w = wire({ delay_ns = Clock.ms(25) })
  local client, server = connected(w, B4, 80)
  local tcb = only_tcb(w.a)
  local function acked(): boolean
    local _, _ = server:read()
    return tcb.snd_una == tcb.snd_max
  end
  local mss = tcb.snd_mss
  for _ = 1, 5 do
    assert(client:write(payload(4 * mss, 37)))
    assert(pump(w, acked))
  end
  local lost = 0
  w.faults.drop = function(from_a: boolean, bytes: string): boolean
    local gone = from_a and offset_of(tcb, bytes) >= 0 and lost < 5
    if gone then lost = lost + 1 end
    return gone
  end
  assert(client:write(payload(4 * mss, 38)))
  assert(pump(w, function(): boolean return lost == 5 end))
  local start = w.clock[1]!
  assert(client:write(payload(3 * mss, 39)))
  assert(pump(w, acked))
  local took = w.clock[1]! - start
  assert(tcb.retries == 0 and took <= Clock.ms(250), ("%d ms"):format(took // Clock.ms(1)))
end

--- A probe that fills the loss hides it: the window is halved all the
--- same (RFC 8985 7.4), and is not where the peer held what was probed.
local function test_a_loss_a_probe_fills_halves_the_window()
  for _, lost in ipairs({ true, false }) do
    local w = wire({ delay_ns = Clock.ms(5) })
    local client, server = connected(w, B4, 80)
    local tcb = only_tcb(w.a)
    local function send(n: integer)
      assert(client:write(payload(n, 32)))
      local want = only_tcb(w.b).rcv_at + n
      assert(pump(w, function(): boolean
        local _, _ = server:read()
        return only_tcb(w.b).rcv_at == want and tcb.snd_una == tcb.snd_max
      end))
    end
    send(4 * 1240)
    local before = tcb.cwnd
    -- Until the probe goes every ACK is lost, and the last segment
    -- with them; or the ACKs are late, and nothing is lost.
    local probed = false
    local last = tcb.una_at + 3 * tcb.snd_mss
    w.faults.drop = function(from_a: boolean, bytes: string): boolean
      probed = probed or tcb.tlp_end > tcb.una_at
      return lost and not probed and (not from_a or offset_of(tcb, bytes) == last)
    end
    w.faults.late = function(from_a: boolean, _bytes: string): integer
      return if lost or from_a then 0 else Clock.ms(30) end
    end
    send(4 * tcb.snd_mss)
    assert(probed and tcb.retries == 0, "a probe went, before the timer")
    send(2 * tcb.snd_mss)
    assert((tcb.cwnd < before) == lost, ("%d of %d"):format(tcb.cwnd, before))
  end
end

--- A segment lost takes little of the window, and one whose resend is
--- lost too takes half (RFC 5681 4.3).
local function test_a_lost_resend_halves_the_window()
  local w = wire({ delay_ns = Clock.ms(5) })
  local client, server = connected(w, B4, 80)
  local tcb = only_tcb(w.a)
  local block = payload(16 * 1024, 81)
  -- Sends for `ms`, the next segment of data lost `times` times: `cwnd`
  -- before it and once recovered.
  local function lose(times: integer, ms: integer): integer, integer
    local at: integer? = nil
    local before = tcb.cwnd
    w.faults.drop = function(from_a: boolean, bytes: string): boolean
      if not from_a or times == 0 then return false end
      local offset = offset_of(tcb, bytes)
      if at == nil then at = offset end
      if offset ~= at then return false end
      times = times - 1
      return true
    end
    local stop = w.clock[1]! + Clock.ms(ms)
    local after = 0
    assert(pump(w, function(): boolean
      while tcb:room() >= #block do client:write(block)! end
      while server:read() is string do end
      if tcb.recovering then after = tcb.cwnd end
      return w.clock[1]! >= stop
    end))
    assert(times == 0 and tcb.retries == 0, "the losses came, and no timeout")
    return before, after
  end
  local _, _ = lose(0, 100)
  local _, _ = lose(1, 200)
  local before, after = lose(1, 200)
  assert(after > (before * 7) // 8, ("%d of %d"):format(after, before))
  before, after = lose(2, 200)
  assert(after < (before * 5) // 8, ("%d of %d"):format(after, before))
end

--- A path that delivers some segments late is not taken for one that
--- loses them, once it has been seen to.
local function test_segments_that_come_late_are_not_taken_for_lost()
  local n = 0
  local again, _, tcb = in_vain(payload(2000000, 33), {
    delay_ns = Clock.ms(20),
    late = function(from_a: boolean, bytes: string): integer
      if not from_a or #bytes < 1000 then return 0 end
      n = n + 1
      return if n % 20 == 0 then Clock.ms(5) else 0 end
    end,
  })
  assert(tcb.rack.reordered, "the path was seen to reorder")
  assert(again <= 5, "sent again in vain: " .. tostring(again))
end

--- A path that grows slower than the timer in one step: its new round
--- trip is learnt, and nothing more is sent in vain, whatever is
--- written at a time (`sizes`, in segments) and whichever direction
--- grew slow.
local function learns_a_slow_path(sizes: {integer}, before: integer, after: integer)
  local written = payload(150 * 1240, 34)
  for _, segs in ipairs(sizes) do
    for _, slow in ipairs({ 180, 320, 900 }) do
      for ways = 1, 2 do
        local extra = 0
        local w = wire({ delay_ns = Clock.ms(10) })
        w.faults.late = function(from_a: boolean, _bytes: string): integer
          return if ways == 2 or from_a then extra else 0 end
        end
        local client, server = connected(w, B4, 80)
        local tcb = only_tcb(w.a)
        local data = written:sub(1, segs * tcb.snd_mss)
        local again, top = 0, -1
        w.faults.drop = function(from_a: boolean, bytes: string): boolean
          local at = if from_a then offset_of(tcb, bytes) else -1 end
          if at >= 0 and at <= top then again = again + 1 end
          top = math.max(top, at)
          return false
        end
        local function send(times: integer)
          for _ = 1, times do
            local at = 1
            assert(pump(w, function(): boolean
              local _, _ = server:read()
              local room = tcb:room()
              if at <= #data and room > 0 then
                local piece = data:sub(at, at + room - 1)
                assert(client:write(piece))
                at = at + #piece
              end
              return at > #data and tcb.snd_una == tcb.snd_max
            end))
          end
        end
        send(before)
        extra = Clock.ms(slow)
        send(after)
        again = 0
        send(before)
        assert(again == 0, ("%d segments, %d ms, %d ways: %d sent again, the round trip %d ms"):format(segs, slow, ways, again,
          tcb.srtt // Clock.ms(1)))
      end
    end
  end
end

local function test_small_writes_on_a_path_that_grows_slow_teach_the_timer()
  learns_a_slow_path({ 1, 3, 10 }, 10, 40)
end

local function test_a_bulk_transfer_on_a_path_that_grows_slow_teaches_the_timer()
  learns_a_slow_path({ 150 }, 2, 6)
end

--- A path that carries nothing for 3 s backs the timer off to seconds;
--- the first ACK once it carries again brings the timer back, without
--- the wait for new data to be timed.
local function test_an_ack_after_an_outage_ends_the_backoff()
  local dark = 0
  local w = wire({ delay_ns = Clock.ms(10) })
  w.faults.drop = function(_from_a: boolean, _bytes: string): boolean return w.clock[1]! < dark end
  local client, server = connected(w, B4, 80)
  local tcb = only_tcb(w.a)
  assert(client:write(payload(200000, 36)))
  assert(pump(w, function(): boolean return tcb.una_at > 50000 end))
  dark = w.clock[1]! + Clock.seconds(3)
  local una = 0
  assert(pump(w, function(): boolean
    if w.clock[1]! < dark then
      -- What was on its way still comes.
      una = tcb.una_at
      return false
    end
    return tcb.una_at > una
  end))
  assert(tcb.retries == 0 and tcb.snd_una ~= tcb.snd_max)
  assert(tcb.rto <= Clock.ms(300), ("the timer is %d ms"):format(tcb.rto // Clock.ms(1)))
  local _, _ = server:read()
end

--- Bursts of loss, 30% for 60 ms of each 400 ms, on a path of a 50 ms
--- round trip: the timer does not stay backed off after them, and a
--- transfer goes as fast as one halving a burst allows, some 200 KB/s.
local function test_bursts_of_loss_do_not_stall_a_transfer()
  local data = payload(4000000, 35)
  for seed = 1, 6 do
    local draw = Rand.new(seed)
    local w = wire({ delay_ns = Clock.ms(25) }, { receive_bytes = 2 << 20, send_bytes = 2 << 20 })
    w.faults.drop = function(_from_a: boolean, _bytes: string): boolean
      return (w.clock[1]! // Clock.ms(1)) % 400 < 60 and draw:float() < 0.3
    end
    local client, server = connected(w, B4, 80)
    local start = w.clock[1]!
    assert(transfer(w, client, w.a, server, data) == data)
    local took = w.clock[1]! - start
    assert(took < Clock.seconds(30), ("seed %d took %d ms"):format(seed, took // Clock.ms(1)))
  end
end

--- 1% of packets lost by chance, no link full, does not hold a transfer
--- to NewReno's 1.5 MiB/s at a 10 ms round trip.
local function test_chance_losses_leave_the_window_open()
  local w = wire({ delay_ns = Clock.ms(5), loss = 0.01 })
  local client, server = connected(w, B4, 80)
  local data = payload(4 * 1024 * 1024, 79)
  local start = w.clock[1]!
  assert(transfer(w, client, w.a, server, data) == data)
  local took = w.clock[1]! - start
  assert(took < Clock.ms(1200), ("%d ms"):format(took // Clock.ms(1)))
end

--- A link that drops from 4 MiB/s to 0.2, its queue 20 packets long, is
--- not flooded: the window falls to what it carries.
local function test_a_link_that_grows_slow_is_not_flooded()
  local w = wire({}, { receive_bytes = 1024 * 1024, send_bytes = 1024 * 1024 })
  local client, server = connected(w, B4, 80)
  local tcb = only_tcb(w.a)
  local slow_at = w.clock[1]! + Clock.seconds(4)
  local free_at, sent, dropped = 0, 0, 0
  local waits = 0
  -- The link takes one packet at a time, and drops those past its queue.
  w.faults.drop = function(from_a: boolean, bytes: string): boolean
    if not from_a then return false end
    local now = w.clock[1]!
    local takes = (#bytes * Clock.seconds(1)) // (if now < slow_at then 4 * 1024 * 1024 else 200 * 1024 end)
    sent = sent + 1
    if free_at - now > 20 * takes then
      dropped = dropped + 1
      return true
    end
    free_at = math.max(free_at, now) + takes
    waits = free_at - now
    return false
  end
  w.faults.late = function(from_a: boolean, _bytes: string): integer
    return Clock.ms(10) + (if from_a then waits else 0 end)
  end
  local block = payload(16 * 1024, 80)
  local stop = slow_at + Clock.seconds(10)
  assert(pump(w, function(): boolean
    while tcb:room() >= #block do client:write(block)! end
    while server:read() is string do end
    return w.clock[1]! >= stop
  end))
  assert(dropped * 20 < sent, ("%d of %d dropped"):format(dropped, sent))
end

local function test_a_partial_ack_in_sack_recovery_sends_the_next_hole_before_the_timer()
  -- A hole, three segments the peer holds, then a tail of holes past
  -- which nothing draws SACKs: the partial ACK of the first hole sent
  -- again says the tail is lost too, and it goes at once, not after
  -- the timer (200 ms at least).
  local segs = 300000 // 1240
  local lost: mut {integer} = { segs - 12 }
  for i = segs - 8, segs do
    lost[#lost + 1] = i
  end
  local first, last, again = resends(true, Clock.ms(5), lost)
  assert(again == #lost, tostring(again))
  assert(last - first < Clock.ms(200), tostring(last - first))
end

local function test_an_ack_that_reports_nothing_new_starts_no_sack_recovery()
  local b, conn, _ = handshaken()
  local tcb = only_tcb(b)
  -- As though the peer had offered SACK.
  tcb.sack_ok = true
  assert(conn:write(payload(8000, 24)))
  local _ = NetstackFixture.sent(b)
  local una = tcb.snd_una
  local function ack_with(ack: integer, left: integer, right: integer)
    b:input(raw(A4, B4, 5000, 80, 1001, ack, tcp.ACK, 65535, "",
      string.pack(">BBBBI4I4", 1, 1, 5, 10, left & 0xffffffff, right & 0xffffffff)))
  end
  ack_with(una + 1000, una, una + 500)
  -- Answers to segments the peer already held (RFC 2883's D-SACK).
  for _ = 1, 5 do
    ack_with(una + 1000, una, una + 500)
  end
  assert(not tcb.recovering and tcb.dupacks == 0, "no loss was reported")
  -- The same range reported over and over counts once.
  for _ = 1, 5 do
    ack_with(una + 1000, una + 2000, una + 2100)
  end
  assert(not tcb.recovering and tcb.dupacks == 1, tostring(tcb.dupacks))
  -- Three reports of new data do start it.
  ack_with(una + 1000, una + 2000, una + 2200)
  ack_with(una + 1000, una + 2000, una + 2300)
  assert(tcb.recovering, "three duplicate ACKs start recovery")
end

--- A short hole goes again with what the peer holds past it, but never
--- with what was not sent: its ACK would be refused, for good.
local function test_a_short_hole_is_sent_again_no_further_than_what_was_sent()
  local b, conn, first = handshaken()
  local tcb = only_tcb(b)
  -- As though the peer had offered SACK.
  tcb.sack_ok = true
  local una = tcb.snd_una
  b:input(raw(A4, B4, 5000, 80, first, una, tcp.ACK, 384 >> tcb.snd_scale, ""))
  for i = 1, 3 do
    assert(conn:write(payload(128, i)))
  end
  assert(conn:write(payload(5000, 4)))
  assert(tcb.snd_max == ((una + 384) & 0xffffffff), "the window holds the rest")
  local _ = NetstackFixture.sent(b)
  for i = 1, 3 do
    b:input(raw(A4, B4, 5000, 80, first, una, tcp.ACK, 384 >> tcb.snd_scale, "",
      string.pack(">BBBBI4I4", 1, 1, 5, 10, (una + 128) & 0xffffffff, (una + 128 + 64 * i + 64) & 0xffffffff)))
  end
  assert(tcb.recovering)
  for _, s in ipairs(segments(NetstackFixture.sent(b))) do
    assert(s.last - s.first + 1 <= 384, tostring(s.last - s.first + 1))
  end
end

local function test_a_sack_of_the_fin_past_a_hole_counts_as_new()
  local b, conn, _ = handshaken()
  local tcb = only_tcb(b)
  -- As though the peer had offered SACK.
  tcb.sack_ok = true
  local mss = tcb.snd_mss
  assert(conn:write(payload(3 * mss, 25)))
  assert(conn:shutdown("write"))
  local _ = NetstackFixture.sent(b)
  local una = tcb.snd_una
  local function ack_with(right: integer)
    b:input(raw(A4, B4, 5000, 80, 1001, una, tcp.ACK, 65535, "",
      string.pack(">BBBBI4I4", 1, 1, 5, 10, (una + mss) & 0xffffffff, right & 0xffffffff)))
  end
  -- The first segment lost; the second, the third, then the FIN held.
  ack_with(una + 2 * mss)
  ack_with(una + 3 * mss)
  ack_with(una + 3 * mss + 1)
  assert(tcb.recovering, "the third report, of the FIN, starts recovery")
end

--- `list` as the map by index the core's `slices` reads.
local function by_index<T>(list: {T}): {integer: T}
  local map: mut {integer: T} = {}
  for i, v in ipairs(list) do
    map[i] = v
  end
  return map
end

--- The core's `slices` joins ranges as cut and concatenated, and refuses
--- one its string does not hold.
local function test_slices_join_ranges()
  local function slices(strings: {string}, firsts: {integer}, lasts: {integer}, from: integer, to: integer): string
    return text.slices(by_index(strings), by_index(firsts), by_index(lasts), from, to)
  end
  local strings: {string} = { "abcdef", "", "xyz", "12345" }
  assert(slices(strings, { 1, 1, 2, 5 }, { 6, 0, 2, 5 }, 1, 4) == "abcdefy5")
  assert(slices(strings, { 1, 1, 4, 5 }, { 6, 0, 3, 5 }, 3, 4) == "5", "an empty range, from the third")
  assert(slices(strings, {}, {}, 1, 0) == "")
  local long = string.rep("0123456789", 5000)
  assert(slices({ long, long }, { 11, 1 }, { #long, #long - 1 }, 1, 2) == long:sub(11) .. long:sub(1, -2))
  for _, bad in ipairs({ { 0, 3 }, { 1, 7 }, { 1, -1 }, { 5, 3 }, { 8, 7 }, { math.maxinteger, 6 } }) do
    Test.raises(function() local _ = slices(strings, { bad[1]! }, { bad[2]! }, 1, 1) end, "outside its string")
  end
  Test.raises(function() local _ = slices(strings, { 1 }, { 1 }, 1, 2) end, "no integer at index 2")
  Test.raises(function() local _ = slices({}, { 1 }, { 1 }, 1, 1) end, "no string at index 1")
end
