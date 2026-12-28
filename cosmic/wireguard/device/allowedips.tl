--- WireGuard's AllowedIPs table maps IP prefixes to peers ([`internal.cosmic.prefix_table`]). Each prefix is held by
--- one peer, and a destination routes to the peer with the longest matching prefix. A peer is named by a string (its
--- public key). Prefixes are the bytes of an address and a length, which cosmic.net.ip reads from text.

local type Ip = require("cosmic.net.ip")
local PrefixTable = require("internal.cosmic.prefix_table")

local type Prefix = Ip.Prefix

--- What a closed prefix has in place of a peer: no peer's key is empty.
local CLOSED <const> = ""

--- A table of prefixes and their peers, from [`AllowedIps.new`].
local class Table
  --- Internal: the peer of each prefix.
  peers: PrefixTable.Table<string>
  --- Internal: each peer's prefixes as it set them.
  owned: mut {string: {Prefix}}

  --- Gives `peer` exactly `prefixes`, taking back the ones it held
  --- before. A prefix another peer held passes to `peer`: the last to
  --- set one holds it, as in wireguard-go.
  function set(self, peer: string, prefixes: {Prefix})
    self:remove(peer)
    for _, prefix in ipairs(prefixes) do
      PrefixTable.put(self.peers, prefix, peer)
    end
    self.owned[peer] = prefixes
  end

  --- Takes back every prefix `peer` holds.
  function remove(self, peer: string)
    local old = self.owned[peer]
    if old == nil then return end
    self.owned[peer] = nil
    for _, prefix in ipairs(old) do
      if PrefixTable.get(self.peers, prefix) == peer then PrefixTable.take(self.peers, prefix) end
    end
  end

  --- Returns the peer with the longest prefix that holds `address` (4 or 16 bytes). Returns nil if no prefix holds
  --- `address`, or if a longer prefix is closed.
  function lookup(self, address: string): string?
    local peer = PrefixTable.lookup(self.peers, address)
    return if peer == CLOSED then nil else peer end
  end
end

local record AllowedIps
  type Prefix = Prefix
  type Table = Table
end

--- Returns a table with no peers. An address whose longest matching prefix is in `closed` matches no peer, even if a
--- peer holds a shorter prefix.
function AllowedIps.new(closed?: {Prefix}): Table
  local peers: PrefixTable.Table<string> = PrefixTable.new()
  for _, prefix in ipairs(closed or {}) do
    PrefixTable.put(peers, prefix, CLOSED)
  end
  return { peers = peers, owned = {} }
end

return AllowedIps
