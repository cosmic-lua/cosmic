--- The entries of a pack, for [`cosmic.git`]: reads one with its header, and writes the parts of a new pack.
--- [`internal.cosmic.git_pack_index`] has the index beside it.

local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local sys = require("cosmic.sys")
local deltas = require("internal.cosmic.delta")
local PackIndex = require("internal.cosmic.git_pack_index")
local GitObjects = require("internal.cosmic.git_objects")
local GitIndex = require("internal.cosmic.git_index")
local GitRemote = require("internal.cosmic.git_remote")
local type GitTypes = require("internal.cosmic.git_types")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

local record GitPack
  --- The most deltas one object may stand on: git's own default depth is
  --- 50, and pack-objects writes at most 4095.
  MAX_DELTA_DEPTH: integer

  type Pack = PackIndex.Pack

  --- Where a pack holds an object.
  record Stored
    pack: Pack
    offset: integer
  end

  --- The new objects of one `add` or one tree that wait to be put in the store together.
  record Batch
    mut objects: mut {GitTypes.Object}
    --- The names of `objects`.
    mut held: mut {string:boolean}
    --- The bytes of data in `objects`.
    mut bytes: integer
  end

  --- What a pack entry holds, its deltas applied, its name not checked.
  record Resolved
    kind: GitTypes.Kind
    data: string
  end

  --- How a pack entry starts.
  record EntryHead
    --- Its type code: 1 to 4 for a whole object ([`GitObjects.KINDS`]), 6 or 7 for a delta.
    code: integer
    --- What its stream expands to: the object's size, or the delta's.
    size: integer
    --- A delta's base: where it is in the same pack (6), or its name (7).
    base_offset?: integer
    base_oid?: string
    --- How many bytes come before its zlib stream.
    length: integer
  end

  --- Maximum bytes read for an [`EntryHead`]: 10 for type and size, then 20 for a name.
  HEAD_BYTES: integer
end

GitPack.MAX_DELTA_DEPTH = 4095

--- `base` with the delta `delta` applied.
function GitPack.apply_delta(base: string, delta: string): (string) | (nil, Failure)
  local result, why = deltas.apply(base, delta, GitObjects.MAX_OBJECT)
  if result == nil then return refuse(why) end
  return result
end

--- Returns the table key for the entry at `offset` in `p`.
function GitPack.place_key(p: GitPack.Pack, offset: integer): string
  return p.path .. "@" .. tostring(offset)
end

function GitPack.load_pack(idx_path: string): (GitPack.Pack) | (nil, Failure)
  local idx, trouble = Fs.read(idx_path)
  if idx == nil then return nil, trouble end
  local p, why = PackIndex.parse(idx, idx_path)
  if p == nil then return refuse(why, idx_path) end
  local st, _, errno = sys.stat(p.path)
  if st == nil then return nil, Failure.system(errno, p.path) end
  return p
end

--- Where the entry at `offset` ends: the next entry's offset, or the
--- pack's trailing checksum.
function GitPack.pack_entry_end(p: GitPack.Pack, offset: integer): (integer) | (nil, Failure)
  local sorted = p.sorted
  local size = p.size
  if size == nil then
    local st, trouble = Fs.stat(p.path)
    if st == nil then return nil, trouble end
    size = st.size
    p.size = size
  end
  local lo, hi = 1, #sorted + 1
  while lo < hi do
    local mid = (lo + hi) // 2
    if sorted[mid]! <= offset then lo = mid + 1 else hi = mid end
  end
  return if lo <= #sorted then sorted[lo]! else size - 20 end
end

local KIND_CODES: {GitTypes.Kind:integer} = { commit = 1, tree = 2, blob = 3, tag = 4 }

--- Encodes a pack entry header from `code` and `size`, with 4 size bits in the first byte and 7 in each following
--- byte.
function GitPack.pack_entry_header(code: integer, size: integer): string
  local out: mut {string} = {}
  local b = (code << 4) | (size & 15)
  size = size >> 4
  while size > 0 do
    out[#out + 1] = string.char(b | 0x80)
    b = size & 0x7f
    size = size >> 7
  end
  out[#out + 1] = string.char(b)
  return table.concat(out)
end

--- Encodes a whole object as a pack entry, compressed at zlib `level`.
function GitPack.whole_entry(kind: GitTypes.Kind, data: string, level?: integer): (string) | (nil, Failure)
  local packed, trouble = Compress.encode("zlib", data, { level = level })
  if packed == nil then return nil, trouble end
  return GitPack.pack_entry_header(KIND_CODES[kind]!, #data) .. packed
end

--- Returns the header bytes for a pack of `count` objects.
function GitPack.pack_header(count: integer): string
  return "PACK" .. string.pack(">I4I4", 2, count)
end

--- Appends the pack checksum to `parts` and returns the checksum.
function GitPack.end_pack(parts: mut {string}): (string) | (nil, Failure)
  local hasher, trouble = Hash.hasher("unsafe-sha1")
  if hasher == nil then return nil, trouble end
  local h <close> = hasher
  for _, part in ipairs(parts) do
    h:update(part)
  end
  local sum = h:digest()!
  parts[#parts + 1] = sum
  return sum
end

--- Formats `carried` and its pack `entries` as a git server's fetch reply, so carried and fetched packs are read,
--- checked and stored the same way.
function GitPack.carried_reply(carried: GitTypes.Carried, entries: {string}): (string) | (nil, Failure)
  local parts: mut {string} = {}
  for _, oid in ipairs(carried.cut) do
    local line = GitRemote.pkt("shallow " .. oid)
    parts[#parts + 1] = line
  end
  for _, oid in ipairs(carried.uncut) do
    local line = GitRemote.pkt("unshallow " .. oid)
    parts[#parts + 1] = line
  end
  if #parts > 0 then parts[#parts + 1] = "0000" end
  local nak = GitRemote.pkt("NAK\n")
  parts[#parts + 1] = nak
  local pack: mut {string} = { GitPack.pack_header(#entries) }
  table.move(entries, 1, #entries, #pack + 1, pack)
  local sum, strouble = GitPack.end_pack(pack)
  if sum == nil then return nil, strouble end
  return table.concat(table.move(pack, 1, #pack, #parts + 1, parts))
end

--- Inflates the zlib stream starting at `at` in `data` (expected to expand to `size` bytes) and returns the position
--- after the stream. Appends the inflated bytes to `out`, or drops them if `out` is nil so a caller that only needs
--- the end position holds nothing in memory. Positions in error messages count from `first`, the pack's byte 0.
function GitPack.inflate_at(data: Fs.Positional, at: integer, size: integer, limit: integer, first: integer,
                            out: mut {string}?): (integer) | (nil, Failure)
  local decoder, dtrouble = Compress.decoder("zlib")
  if decoder == nil then return nil, dtrouble end
  local d <close> = decoder
  local where = "at byte " .. tostring(at - first)
  local got = 0
  local fed = at
  -- A stream is about as long as what it expands to, and a few bytes
  -- more: feed that, then more while it has not ended.
  local chunk = math.min(size + 64, 1 << 16)
  while not d:done() do
    if fed > limit then return refuse("a pack entry is truncated, " .. where) end
    local stop = math.min(fed + chunk - 1, limit)
    local piece, trouble = d:update(data.sub(fed, stop))
    if piece == nil then
      return nil, Failure.within(trouble, "git: the pack entry " .. where)
    end
    fed = stop + 1
    while true do
      got = got + #piece
      if got > size then
        return refuse("a pack entry expands past its size, " .. where)
      end
      if out ~= nil then out[#out + 1] = piece end
      if not d:pending() then break end
      local more, mtrouble = d:update("")
      if more == nil then
        return nil, Failure.within(mtrouble, "git: the pack entry " .. where)
      end
      piece = more
    end
    chunk = 1 << 16
  end
  if got ~= size then
    return refuse("a pack entry has the wrong size, " .. where)
  end
  return fed - #d:rest()
end

GitPack.HEAD_BYTES = 32

--- Returns the header of the pack entry at `offset`, parsed from its first bytes `raw`. Uses `path` to name the pack
--- in failures.
function GitPack.entry_head(raw: string, offset: integer, path?: string): (GitPack.EntryHead) | (nil, Failure)
  local c = raw:byte(1) or 0
  local code = (c >> 4) & 7
  local size = c & 0x0F
  local shift = 4
  local at = 2
  while (c & 0x80) ~= 0 do
    c = raw:byte(at) or 0
    at = at + 1
    size = size | ((c & 0x7F) << shift)
    shift = shift + 7
    if shift > 60 then return refuse("pack entry too large", path) end
  end
  if size > GitObjects.MAX_OBJECT then return refuse("pack entry too large", path) end
  local base_offset: integer? = nil
  local base_oid: string? = nil
  if code == 6 then
    local back: integer
    local read = GitIndex.offset_varint(raw, at)
    back, at = read.value, read.after
    if back <= 0 or back > offset then return refuse("delta base outside the pack", path) end
    base_offset = offset - back
  elseif code == 7 then
    if #raw < at + 19 then
      return refuse("a pack entry is truncated, at byte " .. tostring(offset), path)
    end
    base_oid = Codec.hex(raw:sub(at, at + 19))
    at = at + 20
  elseif GitObjects.KINDS[code] == nil then
    return refuse("pack entry of unknown type " .. tostring(code), path)
  end
  return { code = code, size = size, base_offset = base_offset, base_oid = base_oid, length = at - 1 }
end

--- Maximum bytes [`GitPack.peek`] reads from an entry, and the maximum size it expands to.
local PEEK_BYTES <const> = 1 << 16

--- Returns the object at `offset` in the pack at `path`, or nil if it is a delta, does not fit in one read, or
--- anything fails. The entry's end is unknown, so the caller must check the object's name.
function GitPack.peek(path: string, offset: integer): GitPack.Resolved?
  if offset < 12 then return nil end
  local opened, _ = Fs.open_read(path)
  if opened == nil then return nil end
  local raw: string? = nil
  do
    local file <close> = opened
    local got, _ = sys.pread(file.fd, PEEK_BYTES, offset)
    raw = got
  end
  if raw == nil or raw == "" then return nil end
  local entry, _ = GitPack.entry_head(raw, offset, path)
  local kind = if entry ~= nil then GitObjects.KINDS[entry.code] else nil end
  if entry == nil or kind == nil or entry.size > PEEK_BYTES then return nil end
  local decoder, _ = Compress.decoder("zlib")
  if decoder == nil then return nil end
  local d <close> = decoder
  local data, _ = d:update(raw:sub(entry.length + 1), entry.size + 1)
  if data == nil or #data ~= entry.size then return nil end
  return { kind = kind, data = data }
end

return GitPack
