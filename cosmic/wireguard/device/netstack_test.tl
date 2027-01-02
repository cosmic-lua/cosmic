--- Two userspace TCP/IP stacks ([`cosmic.netstack`]) joined by two
--- WireGuard devices, back to back: a TCP connection opens and carries
--- data through the tunnel, and a stack that speaks from an address its
--- peer does not allow it reaches nothing. A bench times bulk data
--- through the tunnel.

local Bench = require("cosmic.bench")
local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Key = require("cosmic.key")
local Netstack = require("cosmic.netstack")
local NetstackFixture = require("internal.build.netstack_fixture")
local Poll = require("cosmic.poll")
local Wireguard = require("cosmic.wireguard.device")

local record Pair
  a: Netstack.Stack
  b: Netstack.Stack
  wa: Wireguard.Device
  wb: Wireguard.Device
end

--- Stacks at `a_address` and 100.64.0.2, B allowing A only 100.64.0.1.
local function pair(a_address: string): Pair
  local a_key, b_key = Key.generate("x25519"), Key.generate("x25519")
  local held: mut {string: Wireguard.Device} = {}
  local stacks: mut {string: Netstack.Stack} = {}
  local wa = Wireguard.new({
    secret = a_key, send = function(d: string) held["b"]!:receive(d, "a") end,
    deliver = function(p: string) stacks["a"]!:input(p) end,
  })
  local wb = Wireguard.new({
    secret = b_key, send = function(d: string) held["a"]!:receive(d, "b") end,
    deliver = function(p: string) stacks["b"]!:input(p) end,
  })
  held["a"], held["b"] = wa, wb
  assert(wa:set_peer(b_key.public.bytes, { allowed_ips = { "100.64.0.2/32" } }))
  assert(wb:set_peer(a_key.public.bytes, { allowed_ips = { "100.64.0.1/32" } }))
  local a = assert(Netstack.new({ addresses = { a_address }, output = NetstackFixture.whole(function(p: string)
    wa:send(p)
  end) }))
  local b = assert(Netstack.new({ addresses = { "100.64.0.2" }, output = NetstackFixture.whole(function(p: string)
    wb:send(p)
  end) }))
  stacks["a"], stacks["b"] = a, b
  return { a = a, b = b, wa = wa, wb = wb }
end

local function test_a_tcp_connection_runs_through_the_tunnel()
  local p = pair("100.64.0.1")
  local heard: string? = nil
  local answer: string? = nil
  Poll.run(function()
    local timers = Poll.spawn(function() p.a:run() end)
    local timers_b = Poll.spawn(function() p.b:run() end)
    local listener = assert(p.b:listen(80))
    local server = Poll.spawn(function()
      local conn = listener:accept()!
      local got = conn:read()!
      if got is string then heard = got end
      conn:write("pong")!
      conn:close()!
    end)
    local conn = p.a:dial("100.64.0.2", 80, { timeout_ns = 5000000000 })!
    conn:write("ping")!
    local got = conn:read()!
    if got is string then answer = got end
    conn:close()!
    server:join()!
    timers:cancel()
    timers_b:cancel()
  end)
  assert(heard == "ping" and answer == "pong")
  assert(p.wb:peer(p.wa.public)!.established)
end

local function test_a_stack_speaking_from_an_address_not_allowed_reaches_nothing()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local p = pair("100.64.0.9")
  local failed: string? = nil
  Poll.run(function()
    local timers = Poll.spawn(function() p.a:run() end)
    local _ = assert(p.b:listen(80))
    local conn, why = p.a:dial("100.64.0.2", 80, { timeout_ns = 300000000 })
    if conn == nil then failed = why.kind end
    timers:cancel()
  end)
  assert(failed ~= nil)
  assert(p.wb.counts.why == "a packet from outside its peer's AllowedIPs, or malformed")
end

--- 1 MiB from A to B through the tunnel on an open connection, done
--- when B has read it all and said so: each packet sealed, sent and
--- opened.
local function bench_bulk_1_mib_through_the_tunnel(b: Bench.B)
  local size = 1024 * 1024
  local block = string.rep("x", 64 * 1024)
  b.bytes = size
  local p = pair("100.64.0.1")
  Poll.run(function()
    local runs = { Poll.spawn(function() p.a:run() end), Poll.spawn(function() p.b:run() end) }
    local listener = assert(p.b:listen(80))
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
    local conn = p.a:dial("100.64.0.2", 80, { timeout_ns = Clock.seconds(30) })!
    b.reset()
    for _ = 1, b.n do
      for _ = 1, size // #block do
        conn:write(block)!
      end
      assert(conn:read()! == "k", "the reader acknowledged each send")
    end
    conn:close()!
    server:join()!
    p.a:close()
    p.b:close()
    for _, run in ipairs(runs) do
      run:cancel()
    end
  end)
end
