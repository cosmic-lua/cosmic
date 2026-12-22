--- The prefix table: the longest prefix holding an address gives its
--- value, and one taken out leaves the others, whatever shares its length.

local Ip = require("internal.cosmic.ip")
local PrefixTable = require("internal.cosmic.prefix_table")

local function prefix(text: string): Ip.Prefix
  return (assert(Ip.prefix(text), text))
end

local function test_the_longest_prefix_gives_its_value_until_it_is_taken()
  local names: PrefixTable.Table<string> = PrefixTable.new()
  PrefixTable.put(names, prefix("0.0.0.0/0"), "all")
  PrefixTable.put(names, prefix("10.0.0.0/8"), "ten")
  PrefixTable.put(names, prefix("10.1.0.0/16"), "one")
  PrefixTable.put(names, prefix("10.2.0.0/16"), "two")
  local at = "\10\1\2\3"
  assert(PrefixTable.lookup(names, at) == "one")
  assert(PrefixTable.lookup(names, "\11\0\0\0") == "all")
  assert(PrefixTable.lookup(names, prefix("::1").bytes) == nil, "no IPv6 prefix")
  assert(PrefixTable.lookup(names, "\10") == nil, "no address")
  PrefixTable.put(names, prefix("10.1.0.0/16"), "uno")
  assert(PrefixTable.get(names, prefix("10.1.0.0/16")) == "uno" and PrefixTable.get(names, prefix("10.1.0.0/24")) == nil)
  PrefixTable.take(names, prefix("10.1.0.0/16"))
  assert(PrefixTable.lookup(names, at) == "ten")
  assert(PrefixTable.lookup(names, "\10\2\0\1") == "two", "its length stays in use")
  PrefixTable.take(names, prefix("10.9.0.0/16"))
  PrefixTable.take(names, prefix("10.2.0.0/16"))
  assert(PrefixTable.lookup(names, "\10\2\0\1") == "ten")
end
