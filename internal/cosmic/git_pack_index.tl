--- The pack index format (version 2) of [`cosmic.git`]: a reader that
--- finds an object's offset in a pack, and the writer `index_pack` uses.
--- Kept apart from [`cosmic.git`] so a test reaches offsets of 2 GiB and
--- more, which only a pack of that size has.

local Hash = require("cosmic.hash")

local record PackIndex
  --- One pack and what finds an object in its index.
  interface Names
    --- The `.pack` file's path.
    path: string
    --- The `.idx` file's bytes.
    idx: string
    count: integer
    --- Where the oids, offsets and large offsets start in `idx`, 1-based.
    oids_at: integer
    offsets_at: integer
    large_at: integer
  end

  --- [`Names`] and no more.
  record Bare is Names
  end

  --- One pack and its index, parsed whole.
  record Pack is Names
    --- Every entry's offset, sorted, for where each entry ends.
    sorted: {integer}
    --- The `.pack` file's size.
    mut size?: integer
  end

  --- One object for [`write`] to index.
  record Object
    --- Its raw (20-byte) oid.
    raw: string
    --- Where it starts, from the pack's first byte (0).
    offset: integer
    --- The CRC-32 of its entry's bytes.
    crc: integer
  end
end

--- What finds an object in the index `idx` (the bytes of the file at
--- `idx_path`) of the pack beside it, or nil and why it is malformed. The
--- offsets are not looked at, which takes a read of every entry:
--- [`parse`] does that.
function PackIndex.names(idx: string, idx_path: string): (PackIndex.Bare) | (nil, string)
  if #idx < 8 + 1024 + 40 or idx:sub(1, 4) ~= "\255tOc" then
    return nil, "not a version 2 pack index"
  end
  if string.unpack(">I4", idx, 5) ~= 2 then
    return nil, "not a version 2 pack index"
  end
  local count = string.unpack(">I4", idx, 9 + 255 * 4)
  local oids_at = 9 + 1024
  local offsets_at = oids_at + 24 * count
  local large_at = offsets_at + 4 * count
  if #idx < large_at - 1 + 40 then return nil, "pack index is truncated" end
  local previous = 0
  for byte = 0, 255 do
    local through = string.unpack(">I4", idx, 9 + 4 * byte)
    if through < previous or through > count then
      return nil, "pack index fanout is malformed"
    end
    previous = through
  end
  return {
    path = idx_path:sub(1, -5) .. ".pack", idx = idx, count = count,
    oids_at = oids_at, offsets_at = offsets_at, large_at = large_at,
  }
end

--- The index `idx` (the bytes of the file at `idx_path`) of the pack
--- beside it, or nil and why it is malformed.
function PackIndex.parse(idx: string, idx_path: string): (PackIndex.Pack) | (nil, string)
  local names, why = PackIndex.names(idx, idx_path)
  if names == nil then return nil, why end
  local count, offsets_at, large_at = names.count, names.offsets_at, names.large_at
  local larges = (#idx - 40 - (large_at - 1)) // 8
  local sorted: mut {integer} = {}
  for i = 0, count - 1 do
    local off = string.unpack(">I4", idx, offsets_at + 4 * i)
    if off & 0x80000000 ~= 0 then
      local which = off & 0x7FFFFFFF
      if which >= larges then
        return nil, "pack index names a large offset it lacks"
      end
      off = string.unpack(">I8", idx, large_at + 8 * which)
    end
    if off < 12 then
      return nil, "pack index names an offset inside the pack header"
    end
    sorted[#sorted + 1] = off
  end
  table.sort(sorted)
  return {
    path = names.path, idx = idx, count = count,
    oids_at = names.oids_at, offsets_at = offsets_at, large_at = large_at, sorted = sorted,
  }
end

--- The raw oid of entry `i` (0-based).
function PackIndex.oid(p: PackIndex.Names, i: integer): string
  local at = p.oids_at + 20 * i
  return p.idx:sub(at, at + 19)
end

--- The offset of entry `i` (0-based); 0 where it is a large offset the
--- index lacks, which [`parse`] refuses.
function PackIndex.offset(p: PackIndex.Names, i: integer): integer
  local off = string.unpack(">I4", p.idx, p.offsets_at + 4 * i)
  if off & 0x80000000 ~= 0 then
    local at = p.large_at + 8 * (off & 0x7FFFFFFF)
    if at + 7 > #p.idx - 40 then return 0 end
    off = string.unpack(">I8", p.idx, at)
  end
  return off
end

--- The first entry whose raw oid is not below `raw`, from the fanout
--- table and a binary search, and the end of `raw`'s first byte's range.
local function lower(p: PackIndex.Names, raw: string): integer, integer
  local first = raw:byte(1)!
  local lo = if first == 0 then 0 else string.unpack(">I4", p.idx, 9 + 4 * (first - 1)) end
  local hi = string.unpack(">I4", p.idx, 9 + 4 * first)
  local stop = hi
  while lo < hi do
    local mid = (lo + hi) // 2
    if PackIndex.oid(p, mid) < raw then lo = mid + 1 else hi = mid end
  end
  return lo, stop
end

--- The entries [`range`] finds: `first` and those after it, before `stop` (0-based).
local record Range
  first: integer
  stop: integer
end

--- The entries from the first whose raw oid is not below `raw` to the end
--- of `raw`'s first byte's range: where a prefix's matches start.
function PackIndex.range(p: PackIndex.Names, raw: string): Range
  local first, stop = lower(p, raw)
  return { first = first, stop = stop }
end

--- The offset of the object whose raw oid is `raw`; nil where the pack lacks it.
function PackIndex.find(p: PackIndex.Names, raw: string): integer?
  local r = PackIndex.range(p, raw)
  if r.first < r.stop and PackIndex.oid(p, r.first) == raw then
    return PackIndex.offset(p, r.first)
  end
  return nil
end

--- An index (version 2) of the pack whose 20-byte checksum is `checksum`
--- and whose entries are `objects`, each oid once: each one's oid, CRC-32
--- and offset, an offset of 2^31 or more in the large-offset table.
function PackIndex.write(objects: {PackIndex.Object}, checksum: string): string
  local order: mut {integer} = {}
  for i = 1, #objects do
    order[#order + 1] = i
  end
  table.sort(order, function(a: integer, b: integer): boolean
    return objects[a]!.raw < objects[b]!.raw
  end)
  local below: mut {integer:integer} = {}
  for _, i in ipairs(order) do
    local first = objects[i]!.raw:byte(1)!
    below[first] = (below[first] or 0) + 1
  end
  local parts: mut {string} = { "\255tOc", string.pack(">I4", 2) }
  local running = 0
  for b = 0, 255 do
    running = running + (below[b] or 0)
    do
      local v = string.pack(">I4", running)
      parts[#parts + 1] = v
    end
  end
  for _, i in ipairs(order) do
    parts[#parts + 1] = objects[i]!.raw
  end
  for _, i in ipairs(order) do
    parts[#parts + 1] = string.pack(">I4", objects[i]!.crc)
  end
  local large: mut {string} = {}
  for _, i in ipairs(order) do
    local off = objects[i]!.offset
    if off >= 0x80000000 then
      do
        local v = string.pack(">I4", 0x80000000 | #large)
        parts[#parts + 1] = v
      end
      do
        local v = string.pack(">I8", off)
        large[#large + 1] = v
      end
    else
      do
        local v = string.pack(">I4", off)
        parts[#parts + 1] = v
      end
    end
  end
  for _, l in ipairs(large) do
    parts[#parts + 1] = l
  end
  parts[#parts + 1] = checksum
  local idx = table.concat(parts)
  return idx .. Hash.digest("unsafe-sha1", idx)
end

return PackIndex
