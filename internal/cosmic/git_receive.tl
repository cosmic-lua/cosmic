--- A pack that arrives, for [`cosmic.git`]: checks and hashes each object, then keeps the pack with an index.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local String = require("cosmic.string")
local sums = require("internal.cosmic.compress")
local PackIndex = require("internal.cosmic.git_pack_index")
local GitTypes = require("internal.cosmic.git_types")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitRemote = require("internal.cosmic.git_remote")
local GitPack = require("internal.cosmic.git_pack")
local GitStore = require("internal.cosmic.git_store")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

--- The most bytes the entries of a pack [`index_pack`] keeps expand to.
local MAX_INFLATED <const> = 1 << 31
--- The most objects a pack [`index_pack`] keeps may hold.
local MAX_PACK_OBJECTS <const> = 1 << 21
--- The most bytes of objects [`index_pack`] makes from a pack, whole or
--- from deltas: what bounds its work.
local MAX_RESOLVED <const> = 1 << 33
--- The most bytes of bases [`index_pack`] holds at once along one delta chain.
local MAX_LIVE <const> = 1 << 30
--- The most bytes of entries [`index_pack`] keeps inflated from its first
--- pass, first come; past them each is inflated again when resolved, so a
--- large pack costs time and not memory.
local KEEP_INFLATED <const> = 1 << 26

--- One entry of a pack being indexed.
local record PackEntry
  --- Where it starts, from the pack's first byte (0).
  offset: integer
  --- Where it ends: the offset of the byte after it.
  stop: integer
  --- Its type code: 1 to 4, or 6 (OFS_DELTA) or 7 (REF_DELTA).
  code: integer
  --- Where its zlib stream starts, an index of the bytes read, and what
  --- it expands to: the object's size, or the delta's.
  at: integer
  size: integer
  --- What it expands to, kept from the first pass while the pack's kept
  --- bytes stay under KEEP_INFLATED; nil once used, or never kept.
  mut data?: string
  --- An OFS_DELTA's base, by offset.
  base_offset?: integer
  --- A REF_DELTA's base, by oid.
  base_oid?: string
  --- Once resolved: what it is and its name.
  mut kind?: GitTypes.Kind
  mut oid?: string
end

--- Callbacks [`GitReceive.keep_pack_bytes`] runs during a fetch. If `settle` or `land` fails, nothing is added to the
--- store.
local record KeepSteps
  --- Called once the pack is complete and before anything enters the store. Receives a lookup for object kinds in the
  --- pack, then two lists of objects referenced by the pack that are only in the store: commits and tag targets, then
  --- trees.
  settle: function((function(string): GitTypes.Kind?), {string}, {string}): (true) | (nil, Failure)
  --- Called once the pack is written to a temporary file (before closing, which may still fail) or found already in
  --- the store.
  land: function(): (true) | (nil, Failure)
  --- Called before refusing a pack that references an object missing from both the pack and the store.
  lacks: function()
end

local record GitReceive
end

local function keep_pack_from(store: GitStore.Store, pack: Fs.Positional, first: integer, limits?: GitTypes.PackLimits,
                              steps?: KeepSteps): (integer) | (nil, Failure)
  local given: GitTypes.PackLimits = limits or {}
  local max_objects = math.min(MAX_PACK_OBJECTS, given.objects or MAX_PACK_OBJECTS)
  local max_inflated = math.min(MAX_INFLATED, given.inflated or MAX_INFLATED)
  local max_resolved = math.min(MAX_RESOLVED, given.resolved or MAX_RESOLVED)
  local max_live = math.min(MAX_LIVE, given.live or MAX_LIVE)
  local max_kept = math.min(KEEP_INFLATED, given.kept or KEEP_INFLATED)
  if pack.size - first + 1 < 32 or pack.sub(first, first + 3) ~= "PACK" then
    return refuse("not a pack")
  end
  local head = pack.sub(first + 4, first + 11)
  if #head ~= 8 then return refuse("not a pack") end
  local version, count = string.unpack(">I4I4", head)
  if version ~= 2 and version ~= 3 then return refuse("pack version " .. tostring(version)) end
  -- `limit` is the index of the last byte before the checksum; an
  -- entry's offset counts from `first`, the pack's byte 0.
  local limit = pack.size - 20
  local checksum = pack.sub(pack.size - 19, pack.size)
  -- Hashed and written a MiB at a time: a copy of the pack would
  -- double what it holds.
  local function pieces(each: function(string): (true) | (nil, Failure), through: integer): (true) | (nil, Failure)
    local from = first
    while from <= through do
      local stop = math.min(from + (1 << 20) - 1, through)
      local piece = pack.sub(from, stop)
      local failed = pack.failed()
      if failed ~= nil then return nil, failed end
      local ok, trouble = each(piece)
      if not ok then return nil, trouble end
      from = stop + 1
    end
    return true
  end
  do
    local hasher, htrouble = Hash.hasher("unsafe-sha1")
    if hasher == nil then return nil, htrouble end
    local h <close> = hasher
    local hashed, read_trouble = pieces(function(piece: string): (true) | (nil, Failure)
      h:update(piece)
      return true
    end, limit)
    if not hashed then return nil, read_trouble end
    local sum, strouble = h:digest()
    if sum == nil then return nil, Failure.within(strouble, "git") end
    if sum ~= checksum then
      return refuse("the pack's checksum does not match its bytes")
    end
  end
  -- The smallest entry is 9 bytes: a header byte and an empty zlib stream.
  local room = (limit - first + 1 - 12) // 9
  if count > max_objects or count > room then
    return refuse("the pack says it holds " .. String.counted(count, "object") .. ", more than the " ..
        tostring(math.min(max_objects, room)) .. " it can")
  end
  local entries: mut {PackEntry} = {}
  local by_offset: mut {integer:integer} = {}
  local inflated = 0
  local at = first + 12
  local kept = 0
  for _ = 1, count do
    if at > limit then return refuse("the pack holds fewer entries than its header says") end
    local start = at
    local head_of, htrouble = GitPack.entry_head(pack.sub(at, math.min(at + GitPack.HEAD_BYTES - 1, limit)), start - first)
    if head_of == nil then return nil, htrouble end
    local size, base_offset = head_of.size, head_of.base_offset
    if base_offset ~= nil and by_offset[base_offset] == nil then
      return refuse("delta base is not an entry of the pack")
    end
    at = at + head_of.length
    inflated = inflated + size
    if inflated > max_inflated then
      return refuse("the pack expands to more than " .. GitRemote.size_text(max_inflated))
    end
    -- Inflated to check it and find its end; kept while there is room.
    local out: mut {string}? = nil
    if kept + size <= max_kept then out = {} end
    local stop, strouble = GitPack.inflate_at(pack, at, size, limit, first, out)
    if stop == nil then return nil, strouble end
    local entry: PackEntry = { offset = start - first, stop = stop - first, code = head_of.code, at = at, size = size,
      base_offset = base_offset, base_oid = head_of.base_oid }
    if out ~= nil then
      entry.data = table.concat(out)
      kept = kept + size
    end
    at = stop
    entries[#entries + 1] = entry
    by_offset[entry.offset] = #entries
  end
  if at ~= limit + 1 then return refuse("the pack holds bytes after its last entry") end
  -- Each delta is resolved from its base's bytes in hand, base before
  -- delta, so each object is made once. Children are found by the
  -- base's offset or name.
  local by_oid: mut {string:integer} = {}
  local by_base_offset: mut {integer:mut {integer}} = {}
  local by_base_oid: mut {string:mut {integer}} = {}
  for i, e in ipairs(entries) do
    if e.base_offset ~= nil then
      local key = e.base_offset!
      local list = by_base_offset[key] or {}
      by_base_offset[key] = list
      list[#list + 1] = i
    elseif e.base_oid ~= nil then
      local key = e.base_oid!
      local list = by_base_oid[key] or {}
      by_base_oid[key] = list
      list[#list + 1] = i
    end
  end
  -- Objects referenced by new commits, trees, or tags. Each must be in the pack or store so any ref moved to a
  -- fetched commit reaches only present objects.
  local names: mut {string:boolean} = {}
  -- Referenced objects that reference others: commits and tag targets, and trees.
  local roots: mut {string:boolean} = {}
  local trees: mut {string:boolean} = {}
  local shallow = store:shallow_set()
  local resolved = 0
  -- The bytes of the bases being resolved, along one chain.
  local live = 0
  -- Returns an entry's object or delta bytes, taking any cached copy or inflating again. Each entry is used once,
  -- so cached bytes are released.
  local function inflate(e: PackEntry): (string) | (nil, Failure)
    local held = e.data
    if held ~= nil then
      e.data = nil
      return held
    end
    local out: mut {string} = {}
    local stop, trouble = GitPack.inflate_at(pack, e.at, e.size, limit, first, out)
    if stop == nil then return nil, trouble end
    return table.concat(out)
  end
  local function resolve(i: integer, kind: GitTypes.Kind, data: string, depth: integer): (true) | (nil, Failure)
    local e = entries[i]!
    resolved = resolved + #data
    if resolved > max_resolved then
      return refuse("the pack's objects come to more than " .. GitRemote.size_text(max_resolved))
    end
    local oid, ntrouble = GitNames.oid_of(kind, data)
    if oid == nil then return nil, ntrouble end
    e.kind = kind
    e.oid = oid
    if kind == "commit" then
      local c, ctrouble = GitObjects.parse_commit(oid, data)
      if c == nil then return nil, ctrouble end
      names[c.tree] = true
      trees[c.tree] = true
      if shallow[oid] ~= true then
        for _, p in ipairs(c.parents) do
          names[p] = true
          roots[p] = true
        end
      end
    elseif kind == "tree" then
      local listed, ttrouble = GitObjects.parse_tree(oid, data)
      if listed == nil then return nil, ttrouble end
      for _, t in ipairs(listed) do
        if t.mode ~= "160000" then names[t.oid] = true end
        if GitObjects.is_tree_mode(t.mode) then trees[t.oid] = true end
      end
    elseif kind == "tag" then
      local target = data:match("^object (%x+)\n")
      if target == nil or not GitNames.is_oid(target) then
        return refuse("tag " .. oid .. " names no object")
      end
      names[target] = true
      roots[target] = true
    end
    -- Every entry is indexed so a reader can find where each ends. Duplicate objects are refused, as git does not
    -- send them.
    if by_oid[oid] ~= nil then return refuse("the pack holds " .. oid .. " twice") end
    by_oid[oid] = i
    local children: {integer} = by_base_offset[e.offset] or {}
    local more = by_base_oid[oid]
    if more ~= nil then
      local all: mut {integer} = {}
      for _, c in ipairs(children) do
        all[#all + 1] = c
      end
      for _, c in ipairs(more) do
        all[#all + 1] = c
      end
      children = all
    end
    if #children == 0 then return true end
    if depth >= GitPack.MAX_DELTA_DEPTH then return refuse("delta chain too deep") end
    live = live + #data
    if live > max_live then
      return refuse("a delta chain of the pack holds more than " .. GitRemote.size_text(max_live))
    end
    for _, c in ipairs(children) do
      local child = entries[c]!
      if child.oid == nil then
        local delta, dtrouble = inflate(child)
        if delta == nil then return nil, dtrouble end
        local result, atrouble = GitPack.apply_delta(data, delta)
        if result == nil then return nil, atrouble end
        local ok, rtrouble = resolve(c, kind, result, depth + 1)
        if not ok then return nil, rtrouble end
      end
    end
    live = live - #data
    return true
  end
  for i, e in ipairs(entries) do
    if e.code < 6 then
      local whole, wtrouble = inflate(e)
      if whole == nil then return nil, wtrouble end
      local ok, trouble = resolve(i, GitObjects.KINDS[e.code]!, whole, 0)
      if not ok then return nil, trouble end
    end
  end
  -- Any remaining entry depends on a base outside the pack. That is a thin pack, which fetches do not request and
  -- git refuses on disk.
  for _, e in ipairs(entries) do
    if e.oid == nil then return refuse("a delta's base is not in the pack") end
  end
  local absent: mut {string} = {}
  for oid in pairs(names) do
    if by_oid[oid] == nil and not store:has(oid) then absent[#absent + 1] = oid end
  end
  if #absent > 0 then
    if steps ~= nil then steps.lacks() end
    table.sort(absent)
    return refuse("the pack names " .. String.counted(#absent, "object") .. " neither it nor the store holds, " ..
        absent[1]! .. " first")
  end
  -- Each entry's CRC-32, a MiB at a time: a long entry is not held whole.
  local objects: mut {PackIndex.Object} = {}
  for _, e in ipairs(entries) do
    local crc = 0
    local from = first + e.offset
    local through = first + e.stop - 1
    while from <= through do
      local stop = math.min(from + (1 << 20) - 1, through)
      crc = sums.crc32(pack.sub(from, stop), crc)
      from = stop + 1
    end
    objects[#objects + 1] = { raw = GitNames.raw_of(e.oid!), offset = e.offset, crc = crc }
  end
  -- A read that failed reads as no bytes: nothing is kept of it.
  local read_failed = pack.failed()
  if read_failed ~= nil then return nil, read_failed end
  if steps ~= nil then
    local function stored(named: {string:boolean}): {string}
      local out: mut {string} = {}
      for oid in pairs(named) do
        if by_oid[oid] == nil then out[#out + 1] = oid end
      end
      return out
    end
    local settled, strouble = steps.settle(function(oid: string): GitTypes.Kind?
      local i = by_oid[oid]
      return if i ~= nil then entries[i]!.kind else nil end
    end, stored(roots), stored(trees))
    if not settled then return nil, strouble end
  end
  local stored, ptrouble = store:store_pack(checksum, objects, function(file: Fs.Staged): (true) | (nil, Failure)
    local wrote, wtrouble = pieces(function(piece: string): (true) | (nil, Failure)
      return file:write(piece)
    end, pack.size)
    if not wrote then return nil, wtrouble end
    if steps == nil then return true end
    return steps.land()
  end)
  if stored == nil then return nil, ptrouble end
  if stored == false and steps ~= nil then
    local landing, ltrouble = steps.land()
    if not landing then return nil, ltrouble end
  end
  return #entries
end

--- Indexes the pack in `pack` starting at byte `first`, like [`keep_pack`]. When `pack` is a file, it reads one
--- window at a time instead of holding the whole pack in memory. A pack placed in the store is never removed,
--- because another process may have kept the same pack and moved its refs to it.
function GitReceive.keep_pack_bytes(store: GitStore.Store, pack: Fs.Positional, first: integer, limits?: GitTypes.PackLimits,
                                    steps?: KeepSteps): (integer) | (nil, Failure)
  local kept, trouble = keep_pack_from(store, pack, first, limits, steps)
  local failed = pack.failed()
  if failed ~= nil then return nil, failed end
  if kept == nil then return nil, trouble end
  return kept
end

--- Indexes the pack from byte `first` to the end of `bytes`, like [`index_pack`], so `fetch` can keep a pack after
--- leading lines without copying. Besides `bytes`, it holds at most KEEP_INFLATED of entries from the first pass
--- and one chain's bases. Any entry past that limit is inflated again when resolved.
local function keep_pack(store: GitStore.Store, bytes: string, first: integer, limits?: GitTypes.PackLimits): (integer) | (nil, Failure)
  return GitReceive.keep_pack_bytes(store, Fs.positional_string(bytes), first, limits)
end

function GitReceive.index_pack(store: GitStore.Store, pack: string, limits?: GitTypes.PackLimits): (integer) | (nil, Failure)
  return keep_pack(store, pack, 1, limits)
end

return GitReceive
