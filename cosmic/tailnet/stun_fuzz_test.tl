--- Fuzz properties for [`cosmic.tailnet.stun`], which reads what anyone
--- sends to a node's UDP socket: a response is read back whatever other
--- attributes stand beside its address, a request is taken only as it was
--- written, and no bytes raise.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Stun = require("cosmic.tailnet.stun")
local Test = require("cosmic.test")
local fuzz_fixture = require("internal.build.fuzz_fixture")
local Ip = require("internal.cosmic.ip")

Test.policy{}

local HEADER_BYTES <const> = 20
local MAPPED <const> = 0x0001
--- Attributes a response may hold that say nothing of its address:
--- ERROR-CODE, SOFTWARE, FINGERPRINT, OTHER-ADDRESS and one not assigned.
local OTHER <const> = { 0x0009, 0x8022, 0x8028, 0x802c, 0x7fff }

local function gen_address(src: Fuzz.Source): string
  return fuzz_fixture.exactly(src, if src:int(0, 1) == 0 then 4 else 16 end)
end

--- One attribute, its value padded to four bytes as RFC 5389 has it.
local function attribute(kind: integer, value: string): string
  return string.pack(">I2I2", kind, #value) .. value .. string.rep("\0", -#value % 4)
end

--- The bytes of `text`, one to an element.
local function bytes_of(text: string): {integer}
  return { text:byte(1, -1) }
end

--- `count` attributes of [`OTHER`] or fewer, back to back.
local function gen_others(src: Fuzz.Source): string
  local out: mut {string} = {}
  while Fuzz.more(src, #out, 3) do
    out[#out + 1] = attribute(Fuzz.pick(src, OTHER), Fuzz.bytes(src, 9))
  end
  return table.concat(out)
end

-- The fields: the transaction id, the address and the port of the answer;
-- the attributes before and after it; which of the two addresses the
-- response holds; the address of its MAPPED-ADDRESS.
local function gen_response(src: Fuzz.Source): string
  return Fuzz.pack({
    fuzz_fixture.exactly(src, Stun.TX_ID_BYTES), gen_address(src), tostring(src:int(0, 65535)), gen_others(src),
    gen_others(src), Fuzz.pick(src, { "xored", "mapped", "xored, mapped", "mapped, xored" }), gen_address(src),
  })
end

-- A response's address is read whatever stands around it: from
-- XOR-MAPPED-ADDRESS, on either side of a MAPPED-ADDRESS that says
-- something else, and from MAPPED-ADDRESS where it is alone.
local function fuzz_a_response_is_read_back(): Fuzz.Target
  return Fuzz.target({
    name = "stun response round trip",
    gen = gen_response,
    requires = { "xored", "mapped", "xored, mapped", "mapped, xored" },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local tx_id, address, port = fields[1]!, fields[2]!, math.tointeger(tonumber(fields[3]))!
      local shape, other = fields[6]!, fields[7]!
      local host = Ip.text(bytes_of(address))
      local written = Stun.response(tx_id, host, port)
      local xored = written:sub(HEADER_BYTES + 1)
      local function mapped(at: string): string
        return attribute(MAPPED, string.pack(">BBI2", 0, if #at == 4 then 1 else 2 end, port) .. at)
      end
      local held = if shape == "xored" then xored
        elseif shape == "mapped" then mapped(address)
        elseif shape == "xored, mapped" then xored .. mapped(other)
        else mapped(other) .. xored end
      local attributes = fields[4]! .. held .. fields[5]!
      local packet = "\1\1" .. string.pack(">I2", #attributes) .. written:sub(5, HEADER_BYTES) .. attributes
      Fuzz.label(shape)
      local got, why = Stun.parse_response(packet)
      if got == nil then return false, "not read: " .. tostring(why) end
      if got.tx_id ~= tx_id then return false, "another transaction id" end
      if got.host ~= host or got.port ~= port then
        return false, ("%s port %d for %s port %d"):format(got.host, got.port, host, port)
      end
      return Stun.is_binding(packet), "not told as a binding message"
    end,
  })
end

local function gen_request(src: Fuzz.Source): string
  return Fuzz.mutate(src, Stun.request(fuzz_fixture.exactly(src, Stun.TX_ID_BYTES)), 4)
end

-- A changed request is refused: its fingerprint covers every byte.
local function fuzz_a_request_is_taken_only_as_written(): Fuzz.Target
  return Fuzz.target({
    name = "stun request changed",
    gen = gen_request,
    requires = { "taken", "refused" },
    check = function(input: string): boolean, string
      local as_written = #input >= HEADER_BYTES and input == Stun.request(input:sub(9, HEADER_BYTES))
      local tx_id, why = Stun.parse_request(input)
      Fuzz.label(if tx_id ~= nil then "taken" else "refused" end)
      if as_written then
        return tx_id == input:sub(9, HEADER_BYTES), "refused: " .. tostring(why)
      end
      return tx_id == nil, "a changed request was taken"
    end,
  })
end

local function gen_packet(src: Fuzz.Source): string
  local tx_id = fuzz_fixture.exactly(src, Stun.TX_ID_BYTES)
  local host = Ip.text(bytes_of(gen_address(src)))
  return Fuzz.mutate(src, Stun.response(tx_id, host, src:int(0, 65535)), 6)
end

-- No packet raises, and a response read names a numeric address and a
-- port of 16 bits.
local function fuzz_any_packet_reads_without_raising(): Fuzz.Target
  return Fuzz.target({
    name = "stun parse total",
    gen = gen_packet,
    requires = { "read", "refused", "not STUN" },
    check = function(input: string): boolean, string
      local _, _ = Stun.parse_request(input)
      local got, why = Stun.parse_response(input)
      if got == nil then
        Fuzz.label(if Stun.is(input) then "refused" else "not STUN" end)
        return tostring(why) ~= "", "a refusal with no reason"
      end
      Fuzz.label("read")
      if not Stun.is_binding(input) then return false, "read, but not told as a binding message" end
      if Ip.address(got.host) == nil then return false, "no numeric address: " .. got.host end
      return got.port >= 0 and got.port <= 65535 and #got.tx_id == Stun.TX_ID_BYTES, "a port or id out of range"
    end,
  })
end
