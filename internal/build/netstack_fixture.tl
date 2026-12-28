--- Netstack stacks for tests.

local Netstack = require("cosmic.netstack")

local record NetstackFixture
  --- Two stacks, each sending to the other.
  record Pair
    --- At 100.64.0.1 and fd7a:115c:a1e0::1.
    a: Netstack.Stack
    --- At 100.64.0.2 and fd7a:115c:a1e0::2.
    b: Netstack.Stack
  end

  --- Options for [`held`]: all fields of [`Netstack.Options`] except `output`.
  record HeldOptions
    addresses: {string}
    seed?: integer
    clock?: function(): integer
    receive_bytes?: integer
    send_bytes?: integer
    time_wait_limit?: integer
    keepalive_ns?: integer
    sack?: boolean
    room?: function(destination: string): integer
    on_error?: function(message: string)
  end
end

--- Packets sent by a stack that have not been taken yet.
local record Queue
  mut packets: mut {string}
end

--- The queue of each stack that [`held`] made.
local queues: mut {Netstack.Stack: Queue} = setmetatable({}, { __mode = "k" })

--- Returns a [`Netstack.Options.output`] callback that passes each complete packet to `take`.
function NetstackFixture.whole(take: function(packet: string)): function(string, string, integer, integer)
  return function(head: string, rest: string, first: integer, last: integer)
    take(head .. rest:sub(first, last))
  end
end

--- Returns a new stack whose outgoing packets are queued for [`sent`].
function NetstackFixture.held(o: NetstackFixture.HeldOptions): Netstack.Stack
  local queue: Queue = { packets = {} }
  local stack = assert(Netstack.new({
    addresses = o.addresses, seed = o.seed, clock = o.clock, receive_bytes = o.receive_bytes, send_bytes = o.send_bytes,
    time_wait_limit = o.time_wait_limit, keepalive_ns = o.keepalive_ns, sack = o.sack, room = o.room,
    on_error = o.on_error, output = NetstackFixture.whole(function(packet: string)
      queue.packets[#queue.packets + 1] = packet
    end),
  }))
  queues[stack] = queue
  return stack
end

--- Returns the packets sent by `stack` (created by [`held`]) since the last call, oldest first.
function NetstackFixture.sent(stack: Netstack.Stack): {string}
  local queue = queues[stack]!
  local packets = queue.packets
  queue.packets = {}
  return packets
end

--- Returns two new stacks connected back to back.
function NetstackFixture.pair(): NetstackFixture.Pair
  local a, b: Netstack.Stack?, Netstack.Stack? = nil, nil
  local made_a = assert(Netstack.new({
    addresses = { "100.64.0.1", "fd7a:115c:a1e0::1" },
    output = NetstackFixture.whole(function(packet: string) assert(b):input(packet) end),
  }))
  local made_b = assert(Netstack.new({
    addresses = { "100.64.0.2", "fd7a:115c:a1e0::2" },
    output = NetstackFixture.whole(function(packet: string) assert(a):input(packet) end),
  }))
  a, b = made_a, made_b
  return { a = made_a, b = made_b }
end

return NetstackFixture
