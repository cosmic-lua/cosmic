--- [`Netstack.Options.output_parts`]: a stack hands out each packet as
--- its head and the rest, which joined are the packet `output` would
--- have had.

local Clock = require("cosmic.clock")
local Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

local WAIT <const> = Clock.seconds(10)

local function test_a_stream_sent_in_parts_arrives_exact()
  local a, b: Netstack.Stack?, Netstack.Stack? = nil, nil
  local split, whole, inside = 0, 0, 0
  a = assert(Netstack.new({
    addresses = { "100.64.0.1" },
    output_parts = function(head: string, rest: string, first: integer, last: integer)
      if last < first then whole = whole + 1 else split = split + 1 end
      -- Data past a write's first segment is a range of the write.
      if first > 1 and #rest > 2 * (last - first + 1) then inside = inside + 1 end
      local packet = head .. rest:sub(first, last)
      assert(Packet.parse(packet) ~= nil, "the parts join to a packet")
      assert(b):input(packet)
    end,
  }))
  b = assert(Netstack.new({
    addresses = { "100.64.0.2" },
    output = function(packet: string) assert(a):input(packet) end,
  }))
  local data = string.rep("0123456789abcdef", 16 * 1024)
  local got: mut {string} = {}
  Poll.run(function()
    Poll.spawn(function() assert(a):run() end)
    Poll.spawn(function() assert(b):run() end)
    local listener = assert(assert(b):listen(80))
    Poll.spawn(function()
      local conn <close> = assert(assert(a):dial("100.64.0.2", 80, { timeout_ns = WAIT }))
      assert(conn:write(data))
    end)
    local conn <close> = assert(listener:accept(WAIT))
    while true do
      local chunk, why = conn:read()
      assert(chunk ~= nil, tostring(why))
      if chunk == false then break end
      got[#got + 1] = chunk
    end
    assert(a):close()
    assert(b):close()
  end)
  assert(table.concat(got) == data, "the stream arrives exact")
  assert(split > 0 and whole > 0, "data segments come apart, the handshake whole")
  assert(inside > split // 2, "most segments are ranges of a write, not cut from it: " .. tostring(inside) .. " of " .. tostring(split))
end

local function test_a_stack_takes_output_or_output_parts_not_both()
  Test.raises(function()
    local _, _ = Netstack.new({
      addresses = { "100.64.0.1" }, output = function(_: string) end,
      output_parts = function(_: string, _: string, _: integer, _: integer) end,
    })
  end, "not both")
end
