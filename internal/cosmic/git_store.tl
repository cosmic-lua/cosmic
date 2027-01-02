--- The object store of [`cosmic.git`]: loose objects, packs, and where a shallow clone cut its history.

local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local sums = require("internal.cosmic.compress")
local PackIndex = require("internal.cosmic.git_pack_index")
local GitTypes = require("internal.cosmic.git_types")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitLock = require("internal.cosmic.git_lock")
local GitFiles = require("internal.cosmic.git_files")
local GitPack = require("internal.cosmic.git_pack")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")
--- The most bytes of resolved pack objects kept for delta bases.
local CACHE_BYTES <const> = 1 << 26

--- Whether the file at `path` is there and ends with `bytes`.
local function ends_with(path: string, bytes: string): boolean
  local opened, _ = Fs.open_read(path)
  if opened == nil then return false end
  local file <close> = opened
  local st, _ = sys.fstat(file.fd)
  if st == nil or st.size < #bytes then return false end
  return (Fs.take_at(file.fd, #bytes, st.size - #bytes, path)) == bytes
end

local pack_oid <const> = PackIndex.oid

local pack_find <const> = PackIndex.find

--- The fewest objects of a batch that go in a pack: fewer are loose, two syncs each.
local PACK_FROM <const> = 32
--- The most bytes a batch holds before it is written to the store. A `git repack -a -d` that runs before the index
--- lists those objects can remove them, as it can for a large `git add`.
local BATCH_BYTES <const> = 32 << 20
--- The most bytes of an object that waits in a batch: the write of a larger one costs more than its syncs.
local BATCH_OBJECT <const> = 512 << 10
--- Maximum lookups [`Store.peek_object`] performs: enough for HEAD's commit, a tag on it, and its tree. Callers
--- that read more are better served by the parsed indexes.
local PEEKS <const> = 4

--- Returns a Failure if any commit in `kept` is missing from `cuts`, or nil if all of them are present.
local function lost_cut(cuts: {string:boolean}, kept: {string}): Failure?
  for _, oid in ipairs(kept) do
    if cuts[oid] == nil then
      return Failure.new("git: the cut at " .. oid ..
          " was removed while the fetch ran (the history was deepened or pruned); fetch again")
    end
  end
  return nil
end

--- The objects of one repository.
local class Store
  --- Every object directory: the repository's, then its alternates.
  object_dirs: {string}
  commondir: string
  --- The packs of each object directory, read when first needed.
  mut packs?: {GitPack.Pack}
  --- The paths of the indexes `packs` was listed from, joined.
  mut listed?: string
  --- What [`peek_object`] finds objects by while `packs` is nil, and how
  --- many times it has looked.
  mut names?: {PackIndex.Names}
  mut peeks: integer
  --- Resolved pack objects by "<pack path>@<offset>", for delta bases.
  mut cache: mut {string:GitPack.Resolved}
  --- The bytes of data `cache` holds.
  mut cached: integer
  --- Failure from the first unreadable pack, reported when an object is not found.
  mut pack_trouble?: Failure
  --- Commits whose parents a shallow clone left out.
  mut shallow_cache?: {string:boolean}

  function list_packs(self): {GitPack.Pack}
    local packs = self.packs
    if packs ~= nil then return packs end
    self.names = nil
    local found: mut {GitPack.Pack} = {}
    local paths = self:pack_indexes()
    for _, path in ipairs(paths) do
      -- A pack whose index cannot be read is skipped, as git skips
      -- it: the other packs and the loose objects still read.
      local p, trouble = GitPack.load_pack(path)
      if p ~= nil then
        found[#found + 1] = p
      elseif self.pack_trouble == nil then
        self.pack_trouble = trouble
      end
    end
    self.packs = found
    self.listed = table.concat(paths, "\0")
    return found
  end

  --- Returns the index paths of all packs currently in the store.
  function pack_indexes(self): {string}
    local paths: mut {string} = {}
    for _, dir in ipairs(self.object_dirs) do
      local names, _ = sys.readdir(dir .. "/pack")
      local sorted: mut {string} = {}
      for name in pairs(names or {}) do
        if name:find("%.idx$") then sorted[#sorted + 1] = name end
      end
      table.sort(sorted)
      for _, name in ipairs(sorted) do
        paths[#paths + 1] = dir .. "/pack/" .. name
      end
    end
    return paths
  end

  --- Clears the cached pack list if the store's pack indexes have changed (for example, when another program or
  --- [`cosmic.git.Repo`] adds a pack). Returns whether it cleared the list.
  function forget_moved_packs(self): boolean
    if self.packs == nil then return false end
    -- An index that failed to load may now be a new file with the same name.
    if self.pack_trouble == nil and table.concat(self:pack_indexes(), "\0") == self.listed then
      return false
    end
    self:forget_packs()
    return true
  end

  --- Clears the cached packs so the next lookup lists them again.
  function forget_packs(self)
    self.packs = nil
    self.pack_trouble = nil
    self.cache = {}
    self.cached = 0
  end

  --- Returns object `oid` from the first pack that lists it without parsing full indexes, since parsing scans every
  --- entry and a caller may want only one commit. Returns nil if peeking is not enough, leaving [`find_packed`] to
  --- locate the object or report the error.
  function peek_object(self, oid: string): GitTypes.Object?
    if self.packs ~= nil or self.peeks >= PEEKS then return nil end
    self.peeks = self.peeks + 1
    local names = self.names
    if names == nil then
      local found: mut {PackIndex.Names} = {}
      for _, path in ipairs(self:pack_indexes()) do
        local idx, _ = Fs.read(path)
        local pack = if idx ~= nil then (PackIndex.names(idx, path)) else nil end
        if pack ~= nil then found[#found + 1] = pack end
      end
      self.names = found
      names = found
    end
    local raw = GitNames.raw_of(oid)
    for _, pack in ipairs(names) do
      local offset = PackIndex.find(pack, raw)
      if offset ~= nil then
        local found = GitPack.peek(pack.path, offset)
        if found == nil or (GitNames.oid_of(found.kind, found.data)) ~= oid then return nil end
        return { oid = oid, kind = found.kind, data = found.data }
      end
    end
    return nil
  end

  --- Returns the first pack location that holds `oid`, or false if none does.
  function find_packed(self, oid: string): GitPack.Stored | false
    local packs = self:list_packs()
    local raw = GitNames.raw_of(oid)
    for _, p in ipairs(packs) do
      local offset = pack_find(p, raw)
      if offset ~= nil then return { pack = p, offset = offset } end
    end
    return false
  end

  --- Returns the header and raw stored bytes of the pack entry at `offset`, without resolving its base.
  function pack_entry(self, p: GitPack.Pack, offset: integer): (GitPack.EntryHead, string) | (nil, Failure)
    local stop, strouble = GitPack.pack_entry_end(p, offset)
    if stop == nil then return nil, strouble end
    if stop <= offset then return refuse("pack entry has no end", p.path) end
    local opened, otrouble = Fs.open_read(p.path)
    if opened == nil then return nil, otrouble end
    local raw, rtrouble: string?, Failure?
    do
      local file <close> = opened
      raw, rtrouble = Fs.take_at(file.fd, stop - offset, offset, p.path)
    end
    if raw == nil then return nil, rtrouble! end
    local head, htrouble = GitPack.entry_head(raw, offset, p.path)
    if head == nil then return nil, htrouble end
    return head, raw
  end

  --- Returns the pack entry at `offset` with its deltas applied. Does not check its hash: the caller hashes it once,
  --- and a wrong base makes that hash wrong.
  function read_packed(self, p: GitPack.Pack, offset: integer, depth: integer): (GitPack.Resolved) | (nil, Failure)
    if depth > GitPack.MAX_DELTA_DEPTH then return refuse("delta chain too deep", p.path) end
    local key = GitPack.place_key(p, offset)
    local hit = self.cache[key]
    if hit ~= nil then return hit end
    local entry, raw = self:pack_entry(p, offset)
    if entry == nil then return nil, raw end
    local base: GitPack.Resolved? = nil
    local base_offset, base_oid = entry.base_offset, entry.base_oid
    if base_offset ~= nil then
      local b, btrouble = self:read_packed(p, base_offset, depth + 1)
      if b == nil then return nil, btrouble end
      base = b
    elseif base_oid ~= nil then
      local b, btrouble = self:read_object(base_oid, depth + 1)
      if b == nil then return nil, btrouble end
      base = { kind = b.kind, data = b.data }
    end
    local data, dtrouble = Compress.decode("zlib", raw:sub(entry.length + 1), { max_bytes = entry.size })
    if data == nil then return nil, dtrouble end
    if #data ~= entry.size then return refuse("pack entry size mismatch", p.path) end
    local object: GitPack.Resolved
    if base ~= nil then
      local result, atrouble = GitPack.apply_delta(base.data, data)
      if result == nil then return nil, atrouble end
      object = { kind = base.kind, data = result }
    else
      object = { kind = GitObjects.KINDS[entry.code]!, data = data }
    end
    if self.cached + #object.data > CACHE_BYTES then
      self.cache = {}
      self.cached = 0
    end
    self.cache[key] = object
    self.cached = self.cached + #object.data
    return object
  end

  function read_loose(self, oid: string): (GitTypes.Object | false) | (nil, Failure)
    for _, dir in ipairs(self.object_dirs) do
      local path = dir .. "/" .. oid:sub(1, 2) .. "/" .. oid:sub(3)
      local packed, trouble = Fs.read(path)
      if packed ~= nil then
        local raw, dtrouble = Compress.decode("zlib", packed, { max_bytes = GitObjects.MAX_OBJECT })
        if raw == nil then return nil, dtrouble end
        local kind_name, size, nul = raw:match("^(%a+) (%d+)()\0")
        local kind = GitObjects.KIND_NAMES[kind_name or ""]
        if kind == nil or nul == nil then
          return refuse("loose object is malformed", path)
        end
        local data = raw:sub(nul + 1)
        if tonumber(size) ~= #data then return refuse("loose object size mismatch", path) end
        return { oid = oid, kind = kind, data = data }
      elseif trouble.errno ~= sys.ENOENT and trouble.errno ~= sys.ENOTDIR then
        return nil, trouble
      end
    end
    return false
  end

  function read_object(self, oid: string, depth: integer, rescanned?: boolean): (GitTypes.Object) | (nil, Failure)
    if not GitNames.is_oid(oid) then return refuse("not an object name: " .. oid) end
    local loose, ltrouble = self:read_loose(oid)
    if loose == nil then return nil, ltrouble end
    local object: GitTypes.Object? = if loose ~= false then loose else nil end
    if object == nil then
      local peeked = if rescanned ~= true then self:peek_object(oid) else nil end
      if peeked ~= nil then return peeked end
      local stored = self:find_packed(oid)
      if stored ~= false then
        local found, trouble = self:read_packed(stored.pack, stored.offset, depth)
        if found == nil then return nil, trouble end
        object = { oid = oid, kind = found.kind, data = found.data }
      end
    end
    if object == nil and self.packs ~= nil and rescanned ~= true then
      -- Another program may have repacked since the packs were listed:
      -- list them again, once.
      self:forget_packs()
      return self:read_object(oid, depth, true)
    end
    if object == nil then
      local skipped = self.pack_trouble
      if skipped ~= nil then
        return refuse("object " .. oid .. " is not in the store, and a pack was skipped: " .. tostring(skipped))
      end
      return refuse("object " .. oid .. " is not in the store")
    end
    local named, ntrouble = GitNames.oid_of(object.kind, object.data)
    if named == nil then return nil, ntrouble end
    if named ~= oid then
      return refuse("object " .. oid .. " is corrupt: its content hashes to another name")
    end
    return object
  end

  function read(self, oid: string): (GitTypes.Object) | (nil, Failure)
    return self:read_object(oid, 0)
  end

  function has(self, oid: string): boolean
    return self:holds(oid) or (self:forget_moved_packs() and self:holds(oid))
  end

  --- Like [`has`], but checks only the already-listed packs. Used by writers (at worst duplicating an object from a
  --- newer pack) and by loops after one [`forget_moved_packs`], because rescanning the store on every miss is slow.
  function holds(self, oid: string): boolean
    if not GitNames.is_oid(oid) then return false end
    for _, dir in ipairs(self.object_dirs) do
      local st, _ = sys.lstat(dir .. "/" .. oid:sub(1, 2) .. "/" .. oid:sub(3))
      if st ~= nil then return true end
    end
    return self:find_packed(oid) ~= false
  end

  function read_kind(self, oid: string, kind: GitTypes.Kind): (GitTypes.Object) | (nil, Failure)
    local object, trouble = self:read(oid)
    if object == nil then return nil, trouble end
    if object.kind ~= kind then
      return refuse(oid .. " is a " .. object.kind .. ", not a " .. kind)
    end
    return object
  end

  function commit_info(self, oid: string): (GitTypes.Commit) | (nil, Failure)
    local object, trouble = self:read_kind(oid, "commit")
    if object == nil then return nil, trouble end
    return GitObjects.parse_commit(oid, object.data)
  end

  function tree(self, oid: string): ({GitTypes.TreeEntry}) | (nil, Failure)
    local object, trouble = self:read_kind(oid, "tree")
    if object == nil then return nil, trouble end
    return GitObjects.parse_tree(oid, object.data)
  end

  --- Writes an object to the store, unless it is there already, and
  --- returns its oid. With `batch` it may wait there: it is in the store
  --- once [`keep_batch`] returns true.
  function write_object(self, kind: GitTypes.Kind, data: string, batch?: GitPack.Batch): (string) | (nil, Failure)
    local oid, ntrouble = GitNames.oid_of(kind, data)
    if oid == nil then return nil, ntrouble end
    if (batch ~= nil and batch.held[oid] ~= nil) or self:holds(oid) then return oid end
    if batch == nil or #data > BATCH_OBJECT then
      local ok, trouble = self:write_loose(oid, kind, data)
      if not ok then return nil, trouble end
      return oid
    end
    batch.objects[#batch.objects + 1] = { oid = oid, kind = kind, data = data }
    batch.held[oid] = true
    batch.bytes = batch.bytes + #data
    if batch.bytes >= BATCH_BYTES then
      local ok, trouble = self:keep_batch(batch)
      if not ok then return nil, trouble end
    end
    return oid
  end

  --- Writes all queued objects in `batch` to the store and empties `batch`. Writes many objects as one pack (costing
  --- only two file syncs) and a few as loose objects so small commits do not fill the store with packs.
  function keep_batch(self, batch: GitPack.Batch): (true) | (nil, Failure)
    local objects = batch.objects
    batch.objects, batch.held, batch.bytes = {}, {}, 0
    if #objects < PACK_FROM then
      for _, object in ipairs(objects) do
        local ok, trouble = self:write_loose(object.oid, object.kind, object.data)
        if not ok then return nil, trouble end
      end
      return true
    end
    local parts: mut {string} = { GitPack.pack_header(#objects) }
    local offset = #parts[1]!
    local indexed: mut {PackIndex.Object} = {}
    for _, object in ipairs(objects) do
      local entry, ctrouble = GitPack.whole_entry(object.kind, object.data)
      if entry == nil then return nil, ctrouble end
      parts[#parts + 1] = entry
      indexed[#indexed + 1] = { raw = GitNames.raw_of(object.oid), offset = offset, crc = sums.crc32(entry) }
      offset = offset + #entry
    end
    local checksum, strouble = GitPack.end_pack(parts)
    if checksum == nil then return nil, strouble end
    local stored, trouble = self:store_pack(checksum, indexed, function(file: Fs.Staged): (true) | (nil, Failure)
      for _, part in ipairs(parts) do
        local wrote, wtrouble = file:write(part)
        if not wrote then return nil, wtrouble end
      end
      return true
    end)
    if stored == nil then return nil, trouble end
    return true
  end

  --- Writes an object that is not yet in the store as a loose file.
  function write_loose(self, oid: string, kind: GitTypes.Kind, data: string): (true) | (nil, Failure)
    local dir = self.object_dirs[1]! .. "/" .. oid:sub(1, 2)
    local made, mtrouble = Fs.mkdirs(dir, GitFiles.DIR_MODE)
    if not made then return nil, mtrouble end
    local packed, ctrouble = Compress.encode("zlib", kind .. " " .. tostring(#data) .. "\0" .. data)
    if packed == nil then return nil, ctrouble end
    -- Synced so a power loss cannot leave a truncated file that looks like an existing object.
    return Fs.save(dir .. "/" .. oid:sub(3), packed, 0x124)
  end

  --- Returns the unique oid starting with `prefix` (4 to 39 hex digits).
  function expand_prefix(self, prefix: string): (string) | (nil, Failure)
    local found: mut {string:boolean} = {}
    for _, dir in ipairs(self.object_dirs) do
      local names, _ = sys.readdir(dir .. "/" .. prefix:sub(1, 2))
      if names ~= nil then
        for name in pairs(names) do
          local oid = prefix:sub(1, 2) .. name
          if GitNames.is_oid(oid) and oid:sub(1, #prefix) == prefix then found[oid] = true end
        end
      end
    end
    local _ = self:forget_moved_packs()
    local packs = self:list_packs()
    local even = prefix:sub(1, (#prefix // 2) * 2)
    local raw_low = GitNames.raw_of(even .. string.rep("0", 40 - #even))
    for _, p in ipairs(packs) do
      local range = PackIndex.range(p, raw_low)
      local i, stop = range.first, range.stop
      while i < stop do
        local oid = Codec.hex(pack_oid(p, i))
        if oid:sub(1, #prefix) ~= prefix then
          if oid:sub(1, #even) ~= even then break end
        else
          found[oid] = true
        end
        i = i + 1
      end
    end
    local only: string?
    for oid in pairs(found) do
      if only ~= nil then return refuse("short name " .. prefix .. " is ambiguous") end
      only = oid
    end
    if only == nil then return refuse("no object starts with " .. prefix) end
    return only
  end

  function cut(self, oid: string): boolean
    return self:shallow_set()[oid] ~= nil
  end

  function shallow_set(self): {string:boolean}
    local set = self.shallow_cache
    if set ~= nil then return set end
    local made: mut {string:boolean} = {}
    local text, _ = Fs.read(self.commondir .. "/shallow")
    if text ~= nil then
      for line in text:gmatch("%x+") do
        made[line] = true
      end
    end
    self.shallow_cache = made
    return made
  end

  --- Reads the store's cuts again. Returns nil and a Failure if the history is not cut at each commit of `kept`.
  function check_cuts(self, kept: {string}): (true) | (nil, Failure)
    self.shallow_cache = nil
    local gone = lost_cut(self:shallow_set(), kept)
    if gone ~= nil then return nil, gone end
    return true
  end

  function shallow(self): boolean
    local text, _ = Fs.read(self.commondir .. "/shallow")
    return text ~= nil
  end

  --- Returns the entries in commit `oid`'s tree, keyed by path. Returns an empty table when `oid` is false (a HEAD
  --- with no commit yet). Does not read a directory for which `skip` returns true, given its path (`""`, `src/`) and the
  --- raw oid of its tree.
  function recorded_at(self, oid: string | false,
                       skip?: function(dir: string, oid: string): boolean): ({string:GitFiles.Recorded}) | (nil, Failure)
    local into: mut {string:GitFiles.Recorded} = {}
    if oid == false then return into end
    local commit, trouble = self:commit_info(oid)
    if commit == nil then return nil, trouble end
    if skip ~= nil and skip("", GitNames.raw_of(commit.tree)) then return into end
    local ok, ftrouble = self:flatten(commit.tree, "", into, 0, skip)
    if not ok then return nil, ftrouble end
    return into
  end

  --- Collects every blob, link and submodule under `tree_oid` into `into`, keyed by path. `depth` is the directory
  --- depth. Fails if the tree is deeper than git's default (core.maxTreeDepth), as git does. `skip` is as for
  --- [`recorded_at`].
  function flatten(self, tree_oid: string, prefix: string, into: mut {string:GitFiles.Recorded},
                   depth?: integer, skip?: function(dir: string, oid: string): boolean): (true) | (nil, Failure)
    local above = depth or 0
    if above > GitObjects.MAX_TREE_DEPTH then
      return refuse("a tree is more than " .. tostring(GitObjects.MAX_TREE_DEPTH) .. " directories deep")
    end
    -- Reads the tree bytes directly instead of through parse_tree. Oids stay raw and only subtrees are encoded in
    -- hex, avoiding a hex round trip per file in large trees.
    local object, trouble = self:read_kind(tree_oid, "tree")
    if object == nil then return nil, trouble end
    local data = object.data
    local at = 1
    while at <= #data do
      local space = data:find(" ", at, true)
      local nul = space and data:find("\0", space, true)
      if space == nil or nul == nil or nul + 20 > #data then
        return refuse("tree " .. tree_oid .. " is malformed")
      end
      local mode = GitObjects.mode_number(data:sub(at, space - 1))
      local name = data:sub(space + 1, nul - 1)
      local oid = data:sub(nul + 1, nul + 20)
      at = nul + 21
      if mode == 0x4000 then
        local dir = prefix .. name .. "/"
        if skip == nil or not skip(dir, oid) then
          local ok, ftrouble = self:flatten(Codec.hex(oid), dir, into, above + 1, skip)
          if not ok then return nil, ftrouble end
        end
      else
        into[prefix .. name] = { mode = mode, oid = oid }
      end
    end
    return true
  end

  --- Writes the pack produced by `fill` to the store, followed by its index for `objects`. Both files are synced to
  --- storage before this returns. Returns false without writing if the store already holds the pack with this
  --- checksum and the matching index. Rewrites the pack if the existing one has a different index, is truncated, or
  --- has only an index, because its objects are unreachable.
  function store_pack(self, checksum: string, objects: {PackIndex.Object},
                      fill: function(Fs.Staged): (true) | (nil, Failure)): (boolean) | (nil, Failure)
    local dir = self.object_dirs[1]! .. "/pack"
    local made, mtrouble = Fs.mkdirs(dir, GitFiles.DIR_MODE)
    if not made then return nil, mtrouble end
    -- Invalidates the pack list because another process may have added a pack since the last scan.
    self:forget_packs()
    local name = dir .. "/pack-" .. Codec.hex(checksum)
    local index = PackIndex.write(objects, checksum)
    if (Fs.read(name .. ".idx")) == index and ends_with(name .. ".pack", checksum) then
      return false
    end
    local file, ftrouble = Fs.create(name .. ".pack", 0x124)
    if file == nil then return nil, ftrouble end
    local ok, trouble = fill(file)
    if ok ~= nil then ok, trouble = file:sync() end
    if ok == nil then
      local _, _ = file:abort()
      return nil, trouble!
    end
    local packed, ptrouble = file:close()
    if not packed then return nil, ptrouble end
    local indexed, itrouble = Fs.save(name .. ".idx", index, 0x124)
    -- The pack stays without an index, unread until one is written: another process may be about to index the same one.
    if not indexed then return nil, itrouble end
    return true
  end

  --- Stages updates to the store's `shallow` file (where git lists shallow history cuts) under a lock, adding `added`
  --- and removing `removed`. The lock file holds the new contents, or "" to remove the file. Call [`commit_shallow`]
  --- to apply the change or [`GitLock.Lock.drop`] to cancel it. Fails if any cut in `kept` is missing.
  function stage_shallow(self, added: {string}, removed: {string}, kept: {string}): (GitLock.Lock) | (nil, Failure)
    local path = self.commondir .. "/shallow"
    local lock, ltrouble = GitLock.take(path, "")
    if lock == nil then return nil, ltrouble end
    local text, rtrouble = Fs.read(path)
    if text == nil and rtrouble.errno ~= sys.ENOENT then
      lock:drop()
      return nil, rtrouble
    end
    local set: mut {string:boolean} = {}
    for oid in (text or ""):gmatch("%x+") do
      set[oid] = true
    end
    local gone = lost_cut(set, kept)
    if gone ~= nil then
      lock:drop()
      return nil, gone
    end
    for _, oid in ipairs(added) do
      set[oid] = true
    end
    for _, oid in ipairs(removed) do
      set[oid] = nil
    end
    local cuts: mut {string} = {}
    for oid in pairs(set) do
      cuts[#cuts + 1] = oid
    end
    table.sort(cuts)
    if #cuts == 0 then return lock end
    local wrote, wtrouble = lock:write(table.concat(cuts, "\n") .. "\n")
    if not wrote then
      lock:drop()
      return nil, wtrouble
    end
    return lock
  end

  --- Applies the `shallow` file staged in `taken` by [`stage_shallow`] and releases the lock.
  function commit_shallow(self, taken: GitLock.Lock): (true) | (nil, Failure)
    local lock <close> = taken
    self.shallow_cache = nil
    local st, _, errno = sys.lstat(lock.file)
    if st == nil then return nil, Failure.system(errno, lock.file) end
    if st.size > 0 then return lock:commit() end
    local gone, gtrouble = Fs.remove(lock.path)
    if not gone and gtrouble.errno ~= sys.ENOENT then return nil, gtrouble end
    return true
  end

  --- Writes a commit of `tree` over `parents` and returns its oid.
  function commit_object(self, tree: string, parents: {string}, author: GitTypes.Person, committer: GitTypes.Person,
                         message: string): (string) | (nil, Failure)
    local lines: mut {string} = { "tree " .. tree }
    for _, p in ipairs(parents) do
      lines[#lines + 1] = "parent " .. p
    end
    lines[#lines + 1] = "author " .. GitObjects.format_person(author)
    lines[#lines + 1] = "committer " .. GitObjects.format_person(committer)
    if message:sub(-1) ~= "\n" then message = message .. "\n" end
    return self:write_object("commit", table.concat(lines, "\n") .. "\n\n" .. message)
  end
end

local record GitStore
  type Store = Store
end

--- Returns the store of `object_dirs`, the repository's own directory first, whose common directory is `commondir`.
function GitStore.at(object_dirs: {string}, commondir: string): Store
  local store: Store = {
    object_dirs = object_dirs, commondir = commondir, packs = nil, listed = nil, names = nil, peeks = 0, cache = {},
    cached = 0, pack_trouble = nil, shallow_cache = nil,
  }
  return store
end

return GitStore
