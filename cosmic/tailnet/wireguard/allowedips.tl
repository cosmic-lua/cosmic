--- WireGuard's AllowedIPs: IP prefixes, each held by one peer, which the
--- longest prefix that holds a destination routes it by. A peer is named
--- by a string (its public key). Prefixes are the bytes of an address
--- and a length; [`AllowedIps.prefix`] reads them from text.
---
--- A lookup tries each prefix length in use, longest first, as one table
--- lookup each, so it costs the number of distinct lengths, not of
--- prefixes.

local Ip = require("internal.cosmic.ip")

--- A prefix: an address's bytes (4 or 16), host bits zeroed, and its
--- length in bits.
local record Prefix
  bytes: string
  bits: integer
end

--- The address `bytes` cut to its first `bits` bits, the rest zero.
local function mask(bytes: string, bits: integer): string
  local whole = bits // 8
  local rest = bits % 8
  local out = bytes:sub(1, whole)
  if rest > 0 then
    local byte = string.byte(bytes, whole + 1)!
    out = out .. string.char(byte & (0xff << (8 - rest)) & 0xff)
    whole = whole + 1
  end
  return out .. string.rep("\0", #bytes - whole)
end

--- One family's prefixes.
local record Family
  --- The peer of each prefix, by length and then masked bytes.
  by_bits: mut {integer: mut {string: string}}
  --- The lengths in use, longest first.
  lengths: mut {integer}
end

--- A table of prefixes and their peers, from [`AllowedIps.new`].
local class Table
  --- Internal: the IPv4 and IPv6 prefixes, by address length.
  families: mut {integer: Family}
  --- Internal: each peer's prefixes as it set them.
  owned: mut {string: {Prefix}}

  --- Internal: gives `prefix` to `peer`.
  function put(self, prefix: Prefix, peer: string)
    local family = self.families[#prefix.bytes]!
    local map = family.by_bits[prefix.bits]
    if map ~= nil then
      map[prefix.bytes] = peer
      return
    end
    family.by_bits[prefix.bits] = { [prefix.bytes] = peer }
    local lengths = family.lengths
    lengths[#lengths + 1] = prefix.bits
    table.sort(lengths, function(a: integer, b: integer): boolean return a > b end)
  end

  --- Internal: takes `prefix` back from whoever holds it.
  function take(self, prefix: Prefix)
    local family = self.families[#prefix.bytes]!
    local map = family.by_bits[prefix.bits]
    if map == nil then return end
    map[prefix.bytes] = nil
    if next(map) ~= nil then return end
    family.by_bits[prefix.bits] = nil
    for i, bits in ipairs(family.lengths) do
      if bits == prefix.bits then
        table.remove(family.lengths, i)
        break
      end
    end
  end

  --- Gives `peer` exactly `prefixes`, taking back the ones it held
  --- before. A prefix another peer held passes to `peer`: the last to
  --- set one holds it, as in wireguard-go.
  function set(self, peer: string, prefixes: {Prefix})
    self:remove(peer)
    for _, prefix in ipairs(prefixes) do
      self:put(prefix, peer)
    end
    self.owned[peer] = prefixes
  end

  --- Takes back every prefix `peer` holds.
  function remove(self, peer: string)
    local old = self.owned[peer]
    if old == nil then return end
    self.owned[peer] = nil
    for _, prefix in ipairs(old) do
      local map = self.families[#prefix.bytes]!.by_bits[prefix.bits]
      if map ~= nil and map[prefix.bytes] == peer then self:take(prefix) end
    end
  end

  --- The peer whose longest prefix holds `address` (4 or 16 bytes); nil
  --- where none does.
  function lookup(self, address: string): string?
    local family = self.families[#address]
    if family == nil then return nil end
    for _, bits in ipairs(family.lengths) do
      local peer = family.by_bits[bits]![mask(address, bits)]
      if peer ~= nil then return peer end
    end
    return nil
  end
end

local record AllowedIps
  type Prefix = Prefix
  type Table = Table
  --- One family's prefixes: internal.
  type Family = Family
end

--- An empty table.
function AllowedIps.new(): Table
  return {
    families = { [4] = { by_bits = {}, lengths = {} }, [16] = { by_bits = {}, lengths = {} } },
    owned = {},
  }
end

--- The prefix `text` names: a numeric address and a length
--- (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`), or an address alone for
--- the whole of it. Host bits past the length are zeroed. Nil where it
--- is none.
function AllowedIps.prefix(text: string): Prefix?
  local host, length = text:match("^([^/]+)/(%d+)$")
  if host == nil then host = text end
  local parsed = Ip.address(host)
  if parsed == nil then return nil end
  local bytes = string.char(table.unpack(parsed))
  local bits = #bytes * 8
  if length ~= nil then
    if #length > 3 then return nil end
    bits = math.tointeger(tonumber(length))!
    if bits > #bytes * 8 then return nil end
  end
  return { bytes = mask(bytes, bits), bits = bits }
end

--- Whether `prefix` holds the address `address` (4 or 16 bytes).
function AllowedIps.contains(prefix: Prefix, address: string): boolean
  return #address == #prefix.bytes and mask(address, prefix.bits) == prefix.bytes
end

return AllowedIps
