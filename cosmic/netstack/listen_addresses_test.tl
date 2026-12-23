--- A stack's listener at addresses past the stack's own
--- ([`Netstack.ListenOptions.addresses`]), as a Tailscale Service's
--- addresses are held: two stacks joined back to back, each packet one
--- hands out given straight to the other's `input`.

local Clock = require("cosmic.clock")
local Testing = require("cosmic.clock.testing")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local await = require("internal.build.await_fixture").await

local A4 <const> = "100.64.0.1"
local B4 <const> = "100.64.0.2"
local VIP4 <const> = "100.100.0.5"
local VIP6 <const> = "fd7a:115c:a1e0::5"
local WAIT <const> = Clock.seconds(10)

--- Two stacks, each sending to the other.
local function pair(): Netstack.Stack, Netstack.Stack
  local a, b: Netstack.Stack?, Netstack.Stack? = nil, nil
  local made_a = assert(Netstack.new({
    addresses = { A4, "fd7a:115c:a1e0::1" },
    output = function(packet: string) assert(b):input(packet) end,
  }))
  local made_b = assert(Netstack.new({
    addresses = { B4, "fd7a:115c:a1e0::2" },
    output = function(packet: string) assert(a):input(packet) end,
  }))
  a, b = made_a, made_b
  return made_a, made_b
end

--- Accepts one connection on `listener` and writes `word` to it.
local function answer(listener: Netstack.Listener, word: string)
  local conn <close> = assert(listener:accept(WAIT))
  assert(conn:write(word))
end

--- What `stack` reads from a connection to `host` at `port`.
local function read_from(stack: Netstack.Stack, host: string, port: integer): string
  local conn <close> = assert(stack:dial(host, port, { timeout_ns = WAIT }))
  local local_address = assert(conn:address())
  assert(local_address.host == A4 or local_address.host == "fd7a:115c:a1e0::1", local_address.host)
  local got, why = conn:read()
  if got == nil or got == false then error("no reply: " .. tostring(why)) end
  return got
end

local function test_a_listener_takes_connections_at_its_own_addresses_alone()
  local _time <close> = Testing.hold()
  local a, b = pair()
  Poll.run(function()
    Poll.spawn(function() a:run() end)
    Poll.spawn(function() b:run() end)
    local own = assert(b:listen(80))
    local service = assert(b:listen(80, { addresses = { VIP4, VIP6 } }))
    assert(service.address.host == VIP4 and service.address.port == 80, service.address.host)
    Poll.spawn(function() answer(service, "service") end)
    assert(read_from(a, VIP4, 80) == "service")
    Poll.spawn(function() answer(service, "service six") end)
    assert(read_from(a, VIP6, 80) == "service six")
    Poll.spawn(function() answer(own, "own") end)
    assert(read_from(a, B4, 80) == "own")
    -- The accepted side names the service's address as its own, and sends from it.
    Poll.spawn(function()
      local conn <close> = assert(service:accept(WAIT))
      local here = assert(conn:address())
      assert(here.host == VIP4 and here.port == 80, here.host)
      assert(conn:write("here"))
    end)
    assert(read_from(a, VIP4, 80) == "here")
    -- No listener there: the port is refused at the service's address.
    local refused, why = a:dial(VIP4, 81, { timeout_ns = WAIT })
    assert(refused == nil and why.message:find("refused", 1, true) ~= nil, why and why.message)
    -- The own listener closing leaves the service's alone.
    assert(own:close())
    Poll.spawn(function() answer(service, "still") end)
    assert(read_from(a, VIP4, 80) == "still")
    -- Once closed, and its connections over (TIME-WAIT included), the
    -- stack takes nothing at the service's address.
    assert(service:close())
    local address = assert(Packet.address(VIP4))
    await("the service's address to be let go", function(): boolean
      return b.held[address] == nil
    end)
    local before = b.counts.dropped
    local gone, why2 = a:dial(VIP4, 80, { timeout_ns = Clock.ms(300) })
    assert(gone == nil and why2.kind == "timeout", why2 and why2.message)
    assert(b.counts.dropped > before and b.counts.why == "not to this stack", b.counts.why)
    a:close()
    b:close()
  end)
end

local function test_a_service_address_takes_tcp_alone()
  local a, b = pair()
  Poll.run(function()
    local _service <close> = assert(b:listen(53, { addresses = { VIP4 } }))
    local _socket <close> = assert(b:datagram(53))
    local sender <close> = assert(a:datagram(0))
    assert(sender:send("hi", Net.udp(VIP4, 53)))
    assert(b.counts.why == "not to this stack", b.counts.why)
    -- A packet from the service's address is no peer's.
    local spoofed = Packet.ip(assert(Packet.address(VIP4)), assert(Packet.address(B4)), Packet.UDP,
      string.pack(">I2I2I2I2", 1, 53, 10, 0) .. "hi")
    b:input(spoofed)
    assert(b.counts.why == "from no peer's address", b.counts.why)
    a:close()
    b:close()
  end)
end

local function test_listen_refuses_bad_addresses()
  local _, b = pair()
  local function refusal(addresses: {string}): string
    local listener, why = b:listen(80, { addresses = addresses })
    assert(listener == nil)
    return why.message
  end
  assert(refusal({}):find("none", 1, true) ~= nil)
  assert(refusal({ "nowhere" }):find("no numeric address", 1, true) ~= nil)
  assert(refusal({ B4 }):find("own address", 1, true) ~= nil)
  assert(refusal({ VIP4, VIP4 }):find("twice", 1, true) ~= nil)
  for _, martian in ipairs({ "0.0.0.0", "127.0.0.1", "224.0.0.1", "255.255.255.255", "::", "::1", "::ffff:1.2.3.4" }) do
    assert(refusal({ martian }):find("no address a peer could reach", 1, true) ~= nil, martian)
  end
  local _first <close> = assert(b:listen(80, { addresses = { VIP4 } }))
  assert(refusal({ VIP6, VIP4 }):find("taken", 1, true) ~= nil)
  -- Another port, or another address, is free; port 0 chooses one.
  local _other <close> = assert(b:listen(81, { addresses = { VIP4 } }))
  local chosen <close> = assert(b:listen(0, { addresses = { VIP4 } }))
  assert(chosen.port >= 49152 and chosen.address.host == VIP4)
  b:close()
end

--- Closing one listener leaves the other's connections at the same
--- port, queued or accepted, alone; and a connection taken at a service
--- address lasts past its listener, to the peer's FIN.
local function test_closing_a_listener_leaves_the_others_connections()
  local a, b = pair()
  Poll.run(function()
    Poll.spawn(function() a:run() end)
    Poll.spawn(function() b:run() end)
    local own = assert(b:listen(80))
    local service = assert(b:listen(80, { addresses = { VIP4, VIP6 } }))
    -- Both connections are established and queued, neither accepted.
    local to_service <close> = assert(a:dial(VIP6, 80, { timeout_ns = WAIT }))
    local to_own <close> = assert(a:dial(B4, 80, { timeout_ns = WAIT }))
    assert(own:close())
    local taken <close> = assert(service:accept(WAIT))
    -- It names the address it came to, of the listener's.
    local named = assert(taken.listener)
    assert(named.host == VIP6 and named == service.all[2], named.host)
    local _, why = to_own:read()
    assert(why ~= nil and why.message:find("reset", 1, true) ~= nil, why and why.message)
    -- The service's listener closes; its accepted connection goes on.
    assert(service:close())
    assert(to_service:write("after"))
    assert(to_service:shutdown("write"))
    local got, why2 = taken:read()
    assert(got == "after", tostring(got) .. " " .. tostring(why2))
    local ended = taken:read()
    assert(ended == false)
    assert(taken:write("bye"))
    assert(taken:close())
    assert(to_service:read() == "bye")
    a:close()
    b:close()
  end)
end
