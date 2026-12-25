--- The sliding window that refuses a transport message's counter seen
--- before, or too far behind the newest, as wireguard-go's `replay`
--- package does it (RFC 6479): a ring of 128 blocks of 64 bits, a window
--- of 8128 counters.
---
--- Counters are unsigned 64-bit, held in Lua's signed integers and
--- compared as unsigned.

local Number = require("cosmic.number")

local BLOCK_BITS_LOG <const> = 6
local BLOCK_BITS <const> = 1 << BLOCK_BITS_LOG
local RING_BLOCKS <const> = 128
local WINDOW <const> = (RING_BLOCKS - 1) * BLOCK_BITS
local BLOCK_MASK <const> = RING_BLOCKS - 1
local BIT_MASK <const> = BLOCK_BITS - 1

--- One keypair's window, from [`Replay.new`].
local class Filter
  --- Internal: the newest counter taken.
  mut last: integer
  --- Internal: the ring of blocks, by index from 0.
  ring: mut {integer: integer}

  --- Whether to take `counter`, marking it taken: false for one at or
  --- past `limit` (unsigned), one taken before, and one more than the
  --- window behind the newest.
  function check(self, counter: integer, limit: integer): boolean
    if not math.ult(counter, limit) then return false end
    local block = counter >> BLOCK_BITS_LOG
    local ring = self.ring
    if math.ult(self.last, counter) then
      local current = self.last >> BLOCK_BITS_LOG
      local diff = block - current
      if math.ult(RING_BLOCKS, diff) then diff = RING_BLOCKS end
      for i = 1, diff do
        ring[(current + i) & BLOCK_MASK] = 0
      end
      self.last = counter
    elseif math.ult(WINDOW, Number.wrapping_sub(self.last, counter)) then
      return false
    end
    local at = block & BLOCK_MASK
    local bit = 1 << (counter & BIT_MASK)
    local old = ring[at] or 0
    if (old & bit) ~= 0 then return false end
    ring[at] = old | bit
    return true
  end
end

local record Replay
  type Filter = Filter
  --- How many counters behind the newest the window holds.
  WINDOW: integer
end

Replay.WINDOW = WINDOW

--- An empty window, which takes counter 0 first.
function Replay.new(): Filter
  return { last = 0, ring = {} }
end

return Replay
