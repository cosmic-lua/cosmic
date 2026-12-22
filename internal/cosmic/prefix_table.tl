--- A table of IP prefixes, each with a value, that finds the longest one
--- holding an address: what WireGuard's AllowedIPs route by, and a
--- tailnet node's packet filter tests addresses against. A prefix is
--- [`internal.cosmic.ip`]'s.
---
--- A lookup tries each prefix length in use, longest first, as one table
--- lookup each, so it costs the number of distinct lengths, not of
--- prefixes: control expands a group into its nodes' addresses, so a
--- rule may name thousands.
---
---     local table: PrefixTable.Table<string> = PrefixTable.new()
---     PrefixTable.put(table, assert(Ip.prefix("10.0.0.0/8")), "a")
---     assert(PrefixTable.lookup(table, "\10\1\2\3") == "a")

local Ip = require("internal.cosmic.ip")

local record PrefixTable
  --- One family's prefixes.
  record Family<T>
    --- The value of each prefix, by length and then masked bytes.
    by_bits: mut {integer: mut {string: T}}
    --- The lengths in use, longest first.
    lengths: mut {integer}
  end

  --- The IPv4 and IPv6 prefixes, by an address's length in bytes.
  type Table<T> = {integer: Family<T>}
end

--- An empty table.
function PrefixTable.new<T>(): PrefixTable.Table<T>
  return { [4] = { by_bits = {}, lengths = {} }, [16] = { by_bits = {}, lengths = {} } }
end

--- Gives `prefix` the value `value`, in place of any it had.
function PrefixTable.put<T>(families: PrefixTable.Table<T>, prefix: Ip.Prefix, value: T)
  local family = families[#prefix.bytes]!
  local map = family.by_bits[prefix.bits]
  if map ~= nil then
    map[prefix.bytes] = value
    return
  end
  family.by_bits[prefix.bits] = { [prefix.bytes] = value }
  local lengths = family.lengths
  lengths[#lengths + 1] = prefix.bits
  table.sort(lengths, function(a: integer, b: integer): boolean return a > b end)
end

--- The value of `prefix` itself, whatever longer or shorter ones hold;
--- nil where it has none.
function PrefixTable.get<T>(families: PrefixTable.Table<T>, prefix: Ip.Prefix): T?
  local map = families[#prefix.bytes]!.by_bits[prefix.bits]
  return if map ~= nil then map[prefix.bytes] else nil end
end

--- Takes `prefix` out.
function PrefixTable.take<T>(families: PrefixTable.Table<T>, prefix: Ip.Prefix)
  local family = families[#prefix.bytes]!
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

--- The value of the longest prefix that holds `address`, its bytes; nil
--- where none does, or where it is not 4 or 16 bytes.
function PrefixTable.lookup<T>(families: PrefixTable.Table<T>, address: string): T?
  local family = families[#address]
  if family == nil then return nil end
  for _, bits in ipairs(family.lengths) do
    local value = family.by_bits[bits]![Ip.mask(address, bits)]
    if value ~= nil then return value end
  end
  return nil
end

return PrefixTable
