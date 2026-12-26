--- Fuzz properties for [`cosmic.netstack`]: a stack takes whatever bytes
--- come in as a packet without raising, whether they are noise, a real
--- packet edited, or one edited with its checksums made right again so
--- that the edit reaches the transport; and every packet it sends in
--- answer reads back with its checksums right.

local Fuzz = require("cosmic.fuzz")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local NetstackFixture = require("internal.build.netstack_fixture")
local Packet = require("cosmic.netstack.packet")

local A <const> = "100.64.0.1"
local B <const> = "100.64.0.2"
local A6 <const> = "fd7a:115c:a1e0::1"
local B6 <const> = "fd7a:115c:a1e0::2"

--- Packets one stack sent another: a handshake, data both ways, a
--- datagram, a close, over both families; the samples edits start from.
local function samples(): {string}
  local all: mut {string} = {}
  local a, b: Netstack.Stack?, Netstack.Stack? = nil, nil
  local made_a = assert(Netstack.new({ addresses = { A, A6 }, seed = 1, output = NetstackFixture.whole(function(packet: string)
    all[#all + 1] = packet
    assert(b):input(packet)
  end) }))
  local made_b = assert(Netstack.new({ addresses = { B, B6 }, seed = 2, output = NetstackFixture.whole(function(packet: string)
    all[#all + 1] = packet
    assert(a):input(packet)
  end) }))
  a, b = made_a, made_b
  for _, host in ipairs({ B, B6 }) do
    local listener = assert(made_b:listen(80))
    local client = assert(made_a:open(host, 80))
    local server = assert(listener:accept(0))
    assert(client:write("GET / HTTP/1.1\r\n\r\n"))
    assert(server:write("HTTP/1.1 200 OK\r\n\r\n"))
    assert(client:close())
    assert(server:close())
    assert(listener:close())
    local socket = assert(made_a:datagram(53))
    assert(socket:send("question", Net.udp(host, 53)))
    socket:close()
  end
  return all
end

--- Where a transport's checksum sits in its header, by protocol.
local CHECKSUM_AT: {integer: integer} = { [Packet.TCP] = 17, [Packet.UDP] = 7, [Packet.ICMP] = 3, [Packet.ICMPV6] = 3 }

--- `packet` with its IP header written again and its transport's
--- checksum made right, where it parses; else as it is.
local function mended(packet: string): string
  local header = Packet.parse(packet)
  if header == nil then return packet end
  local at = CHECKSUM_AT[header.protocol]
  local payload = Packet.payload(header)
  if at == nil or #payload < at + 1 then
    return Packet.ip(header.source, header.destination, header.protocol, payload)
  end
  payload = payload:sub(1, at - 1) .. "\0\0" .. payload:sub(at + 2)
  local pseudo = 0
  if header.protocol ~= Packet.ICMP then
    pseudo = Packet.pseudo(header.source, header.destination, header.protocol, #payload)
  end
  local sum = Packet.checksum(payload, pseudo)
  payload = payload:sub(1, at - 1) .. string.pack(">I2", sum) .. payload:sub(at + 2)
  return Packet.ip(header.source, header.destination, header.protocol, payload)
end

local function fuzz_a_stack_takes_any_packet(): Fuzz.Target
  local base = samples()
  return Fuzz.target({
    name = "a stack takes any packet",
    gen = function(src: Fuzz.Source): string
      local kind = src:int(0, 3)
      if kind == 0 then return Fuzz.bytes(src, 200) end
      local sample = Fuzz.pick(src, base)
      local edited = Fuzz.mutate(src, sample, 4)
      if kind >= 2 then return mended(edited) end
      return edited
    end,
    check = function(input: string): boolean, string
      local stack = NetstackFixture.held({ addresses = { B, B6 }, seed = 3 })
      local _ = assert(stack:listen(80))
      local _ = assert(stack:datagram(53))
      local before = stack.counts.dropped
      stack:input(input)
      stack:tick()
      if stack.counts.dropped > before then
        Fuzz.label("dropped")
      else
        Fuzz.label("taken")
      end
      for _, out in ipairs(NetstackFixture.sent(stack)) do
        local header, why = Packet.parse(out)
        if header == nil then
          return false, "the stack sent a packet that does not parse: " .. tostring(why)
        end
        local at = CHECKSUM_AT[header.protocol]
        if at == nil then return false, "the stack sent protocol " .. tostring(header.protocol) end
        local pseudo = 0
        if header.protocol ~= Packet.ICMP then
          pseudo = Packet.pseudo(header.source, header.destination, header.protocol, #Packet.payload(header))
        end
        if Packet.checksum(Packet.payload(header), pseudo) ~= 0 then
          return false, "the stack sent a bad checksum"
        end
        Fuzz.label("answered")
      end
      return true, ""
    end,
    requires = { "dropped", "taken", "answered" },
    shares = { dropped = 0.2, taken = 0.05 },
  })
end

local function fuzz_parse_never_reads_past_the_packet(): Fuzz.Target
  local base = samples()
  return Fuzz.target({
    name = "parse never reads past the packet",
    gen = function(src: Fuzz.Source): string
      return Fuzz.mutate(src, Fuzz.pick(src, base), 6)
    end,
    check = function(input: string): boolean, string
      local header, _ = Packet.parse(input)
      if header == nil then
        Fuzz.label("refused")
        return true, ""
      end
      Fuzz.label("read")
      if #Packet.payload(header) > #input then return false, "a payload longer than the packet" end
      if #header.source ~= #header.destination then return false, "addresses of two lengths" end
      return true, ""
    end,
    requires = { "refused", "read" },
  })
end
