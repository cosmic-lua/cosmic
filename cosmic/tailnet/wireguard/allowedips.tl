--- WireGuard's AllowedIPs: IP prefixes, each held by one peer, which the
--- longest prefix that holds a destination routes it by. A peer is named
--- by a string (its public key). Prefixes are the bytes of an address
--- and a length, which internal.cosmic.ip reads from text.
---
--- A lookup tries each prefix length in use, longest first, as one table
--- lookup each, so it costs the number of distinct lengths, not of
--- prefixes.

local Ip = require("internal.cosmic.ip")

local type Prefix = Ip.Prefix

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
      local peer = family.by_bits[bits]![Ip.mask(address, bits)]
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

return AllowedIps
