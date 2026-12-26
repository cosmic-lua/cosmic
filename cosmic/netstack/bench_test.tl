--- Benches of two stacks back to back, over a link that hands each packet
--- straight over or one that drops some or holds each a while: bulk
--- data, a small round trip and a connection's open and close. A plain
--- `cosmic test` runs each once; `cosmic test --bench cosmic/netstack`
--- times them ([`cosmic.bench`]).

local Bench = require("cosmic.bench")
local Clock = require("cosmic.clock")
local Netstack = require("cosmic.netstack")
local NetstackFixture = require("internal.build.netstack_fixture")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")

local KIB <const> = 1024
local MIB <const> = 1024 * KIB
local BLOCK <const> = string.rep("x", 64 * KIB)
local WAIT <const> = Clock.seconds(30)

--- What a link does to each packet: drops a share `loss` of them, drawn
--- from a seeded source, and holds each it keeps `delay_ns`.
local record Link
  loss: number
  delay_ns: integer
end

local DIRECT <const>: Link = { loss = 0, delay_ns = 0 }

--- Runs `body` with two stacks, 100.64.0.1 and 100.64.0.2, joined by
--- `link` both ways, in a run of [`Poll.run`]; closes them after.
local function over(link: Link, body: function(a: Netstack.Stack, b: Netstack.Stack))
  Poll.run(function()
    local stacks: mut {string: Netstack.Stack} = {}
    local draw = Rand.new(2026)
    local function to(name: string): function(string)
      return function(packet: string)
        if link.loss > 0 and draw:float() < link.loss then return end
        if link.delay_ns == 0 then
          stacks[name]!:input(packet)
          return
        end
        local _ = Poll.spawn(function()
          local _, _ = Clock.sleep(link.delay_ns)
          stacks[name]!:input(packet)
        end)
      end
    end
    local a = assert(Netstack.new({ addresses = { "100.64.0.1" }, output = NetstackFixture.whole(to("b")) }))
    local b = assert(Netstack.new({ addresses = { "100.64.0.2" }, output = NetstackFixture.whole(to("a")) }))
    stacks["a"], stacks["b"] = a, b
    local runs = { Poll.spawn(function() a:run() end), Poll.spawn(function() b:run() end) }
    body(a, b)
    a:close()
    b:close()
    for _, run in ipairs(runs) do
      run:cancel()
    end
  end)
end

--- Times `b.n` sends of `size` bytes from a to b over `link`, each done
--- when b has read it all and said so. The connection opens before the
--- clock starts.
local function bulk(b: Bench.B, link: Link, size: integer)
  b.bytes = size
  over(link, function(a: Netstack.Stack, stack_b: Netstack.Stack)
    local listener = assert(stack_b:listen(80))
    local server = Poll.spawn(function()
      local conn = listener:accept()!
      local got = 0
      while true do
        local chunk = conn:read()!
        if chunk == false then break end
        if chunk is string then got = got + #chunk end
        while got >= size do
          got = got - size
          conn:write("k")!
        end
      end
      conn:close()!
    end)
    local conn = a:dial("100.64.0.2", 80, { timeout_ns = WAIT })!
    b.reset()
    for _ = 1, b.n do
      local sent = 0
      while sent < size do
        local piece = if size - sent >= #BLOCK then BLOCK else BLOCK:sub(1, size - sent) end
        conn:write(piece)!
        sent = sent + #piece
      end
      local ack = conn:read()!
      assert(ack == "k", "the reader acknowledged each send")
    end
    conn:close()!
    server:join()!
  end)
end

local function bench_bulk_1_mib(b: Bench.B)
  bulk(b, DIRECT, MIB)
end

--- Each way holds a packet 10 ms: a 20 ms round trip. Each batch opens a
--- new connection, so slow start from the initial window counts.
local function bench_bulk_1_mib_with_20_ms_round_trip(b: Bench.B)
  bulk(b, { loss = 0, delay_ns = Clock.ms(10) }, MIB)
end

--- 1% of packets dropped each way at a 10 ms round trip: how much of its
--- window a loss that no full link caused takes.
local function bench_bulk_1_mib_with_1_percent_loss_and_10_ms_round_trip(b: Bench.B)
  bulk(b, { loss = 0.01, delay_ns = Clock.ms(5) }, MIB)
end

--- 2% of packets dropped each way, the same drops in every batch (the
--- link's source is seeded): how fast the stack recovers from them.
local function bench_bulk_256_kib_over_2_percent_loss(b: Bench.B)
  bulk(b, { loss = 0.02, delay_ns = 0 }, 256 * KIB)
end

--- One 64-byte message out and its echo back, on an open connection.
local function bench_round_trip_64_bytes(b: Bench.B)
  over(DIRECT, function(a: Netstack.Stack, stack_b: Netstack.Stack)
    local listener = assert(stack_b:listen(7))
    local server = Poll.spawn(function()
      local conn = listener:accept()!
      while true do
        local chunk = conn:read()!
        if chunk == false then break end
        if chunk is string then conn:write(chunk)! end
      end
      conn:close()!
    end)
    local conn = a:dial("100.64.0.2", 7, { timeout_ns = WAIT })!
    local message = string.rep("m", 64)
    b.reset()
    for _ = 1, b.n do
      conn:write(message)!
      local got = 0
      while got < #message do
        local chunk = conn:read()!
        assert(chunk is string, "the echo came back before the close")
        got = got + #chunk
      end
    end
    conn:close()!
    server:join()!
  end)
end

--- A connection dialed and accepted; the server closes first, and the
--- client reads to that close and closes too.
local function bench_connect_and_close(b: Bench.B)
  over(DIRECT, function(a: Netstack.Stack, stack_b: Netstack.Stack)
    local listener = assert(stack_b:listen(80))
    local server = Poll.spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then break end
        conn:close()!
      end
    end)
    b.reset()
    for _ = 1, b.n do
      local conn = a:dial("100.64.0.2", 80, { timeout_ns = WAIT })!
      assert(conn:read()! == false, "the server closed without a word")
      conn:close()!
    end
    listener:close()!
    server:join()!
  end)
end
