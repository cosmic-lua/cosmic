--- WireGuard's AllowedIPs: IP prefixes, each held by one peer, which the
--- longest prefix that holds a destination routes it by
--- ([`internal.cosmic.prefix_table`]). A peer is named by a string (its
--- public key). Prefixes are the bytes of an address and a length, which
--- internal.cosmic.ip reads from text.

local type Ip = require("internal.cosmic.ip")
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

  --- The peer whose longest prefix holds `address` (4 or 16 bytes); nil
  --- where none does, or a longer one is closed.
  function lookup(self, address: string): string?
    local peer = PrefixTable.lookup(self.peers, address)
    return if peer == CLOSED then nil else peer end
  end
end

local record AllowedIps
  type Prefix = Prefix
  type Table = Table
end

--- A table with no peers. An address whose longest prefix is one of
--- `closed` has none, whatever shorter prefix a peer holds.
function AllowedIps.new(closed?: {Prefix}): Table
  local peers: PrefixTable.Table<string> = PrefixTable.new()
  for _, prefix in ipairs(closed or {}) do
    PrefixTable.put(peers, prefix, CLOSED)
  end
  return { peers = peers, owned = {} }
end

return AllowedIps
