--- Reads and writes a git repository in place, with no `git` program and no libgit2. Covers the object store (loose
--- objects and packs, with deltas resolved), loose and packed refs, and the index. On the write side, it stages and
--- commits files, makes, merges and rebases branches, and handles linked worktrees.
---
---     local Git = require("cosmic.git")
---     local repo = assert(Git.open("."))
---     assert(repo:add({"README.md"}))
---     local oid = assert(repo:commit({ message = "Say hello" }))
---
--- What it refuses rather than gets wrong: SHA-256 repositories, the
--- reftable ref store, a sparse index, a repository shared with a group
--- (`core.sharedRepository`, in the user's config too), and any repository
--- extension it does not know. Every object it reads is hashed and
--- checked against the name it was asked for. [`Repo.push`] and
--- [`Repo.fetch`] reach a remote over smart HTTP, or by a [`Git.Carrier`]
--- where a program cannot speak that. [`Git.init`] makes a repository and
--- [`Git.clone`] a copy of a remote's.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Diff = require("cosmic.diff")
local Rand = require("cosmic.rand")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local sums = require("internal.cosmic.compress")
local PackIndex = require("internal.cosmic.git_pack_index")
local GitTypes = require("internal.cosmic.git_types")
local Heap = require("internal.cosmic.heap")
local HeldTree = require("internal.cosmic.held_tree")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitLock = require("internal.cosmic.git_lock")
local GitConfig = require("internal.cosmic.git_config")
local GitRules = require("internal.cosmic.git_rules")
local GitIndex = require("internal.cosmic.git_index")
local GitRemote = require("internal.cosmic.git_remote")
local GitPlaces = require("internal.cosmic.git_places")
local GitFiles = require("internal.cosmic.git_files")
local GitPack = require("internal.cosmic.git_pack")

local record Git
  type Kind = GitTypes.Kind
  type Object = GitTypes.Object
  type Person = GitTypes.Person
  type Commit = GitTypes.Commit
  type TreeEntry = GitTypes.TreeEntry
  type ChangeKind = GitTypes.ChangeKind
  type Change = GitTypes.Change
  type Status = GitTypes.Status
  type OpenOptions = GitTypes.OpenOptions
  type RemoveOptions = GitTypes.RemoveOptions
  type AddOptions = GitTypes.AddOptions
  type CommitOptions = GitTypes.CommitOptions
  type LogOptions = GitTypes.LogOptions
  type Update = GitTypes.Update
  type RemoteRefs = GitTypes.RemoteRefs
  type Wanted = GitTypes.Wanted
  type Carried = GitTypes.Carried
  type Carrier = GitTypes.Carrier
  type PushOptions = GitTypes.PushOptions
  type FetchTags = GitTypes.FetchTags
  type FetchOptions = GitTypes.FetchOptions
  type CloneOptions = GitTypes.CloneOptions
  type PackLimits = GitTypes.PackLimits
  type Fetched = GitTypes.Fetched
  type Repo = GitTypes.Repo
  type Worktree = GitTypes.Worktree
end

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

--- The most bytes of resolved pack objects kept for delta bases.
local CACHE_BYTES <const> = 1 << 26
local NS <const> = Clock.seconds(1)
local U32 <const> = 0xFFFFFFFF

--- Repository extensions this module reads correctly, as their
--- lowercased names map to what they need. Any other is refused.
local KNOWN_EXTENSIONS: {string:boolean} = {
  noop = true, preciousobjects = true, partialclone = true,
  worktreeconfig = true, objectformat = true, refstorage = true,
}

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

--- The modes git uses for a writable file and for a directory or executable, before umask (so under 002 a group
--- shares them).
local FILE_MODE <const> = 0x1b6
local DIR_MODE <const> = 0x1ff

--- Returns the full ref name for branch `name`, or fails if `name` is not a valid branch name.
local function branch_ref(name: string): (string) | (nil, Failure)
  local ref = "refs/heads/" .. name
  if name == "" or name == "HEAD" or name:sub(1, 1) == "-" or not GitNames.valid_ref(ref) then
    return refuse("not a branch name: " .. name)
  end
  return ref
end

--- Refuses the file at `path`, which is larger than the largest object this module reads.
local function too_large(path: string): (nil, Failure)
  return refuse("file is larger than 256 MiB, the most this module reads", path)
end

--- The attributes files read so far for one `add` or `status`.
local record AttrCache
  --- Those under the worktree, by directory (`""`, `src/`).
  mut dirs: mut {string:GitRules.AttrFile}
  --- The global file and the repository's own (info/attributes), the
  --- lowest and the highest in rank; nil until read.
  mut global?: GitRules.AttrFile
  mut info?: GitRules.AttrFile
  --- Monotonic clock deadline when the work stops; nil for never.
  deadline?: integer
end

--- The most bytes of a pack `fetch` reads.
local MAX_FETCH <const> = 1 << 30

local function new_batch(): GitPack.Batch
  return { objects = {}, held = {}, bytes = 0 }
end

--- The fewest objects of a batch that go in a pack: fewer are loose, two syncs each.
local PACK_FROM <const> = 32
--- The most bytes a batch holds before it is written to the store. A `git repack -a -d` that runs before the index
--- lists those objects can remove them, as it can for a large `git add`.
local BATCH_BYTES <const> = 32 << 20
--- The most bytes of an object that waits in a batch: the write of a larger one costs more than its syncs.
local BATCH_OBJECT <const> = 512 << 10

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
  mut kind?: Git.Kind
  mut oid?: string
end

--- The most dropped/added path pairs a merge compares by line to find a rename, and the most bytes of a blob it reads
--- for that. Past either limit, only exact-blob renames are found.
local RENAME_PAIRS <const> = 10000
local RENAME_BYTES <const> = 1 << 20
--- Maximum total blob bytes one side's rename search reads.
local RENAME_BUDGET <const> = 64 << 20
--- The empty blob, which git's merge pairs with nothing.
local EMPTY_BLOB <const> = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"

--- A dropped path, an added one, and how alike their lines are.
local record RenamePair
  from: string
  to: string
  score: number
end

--- The sides of a merge with their renames carried: see `renamed`.
local record Renamed
  base: {string:Git.TreeEntry}
  ours: {string:Git.TreeEntry}
  theirs: {string:Git.TreeEntry}
  --- Paths both sides moved, each to its own new name.
  clashes: {string}
end

--- Returns `path` with symlinks and `..` resolved like [`Fs.absolute`], even when its trailing components do not
--- exist yet. Resolves the longest existing prefix and appends the remaining components, which must not contain `.`
--- or `..`.
local function absolute_new(path: string): (string) | (nil, Failure)
  local rest: mut {string} = {}
  local at = path:gsub("/+$", "")
  if at == "" then at = "/" end
  while true do
    local real, trouble = Fs.absolute(at)
    if real ~= nil then
      for i = #rest, 1, -1 do
        real = (if real == "/" then "" else real end) .. "/" .. rest[i]!
      end
      return real
    end
    if trouble.errno ~= sys.ENOENT then return nil, trouble end
    local leaf = at:match("[^/]+$")
    if leaf == nil or leaf == "." or leaf == ".." then
      return refuse(path .. " holds a . or .. part that does not exist")
    end
    rest[#rest + 1] = leaf
    at = at:sub(1, #at - #leaf):gsub("/+$", "")
    if at == "" then at = if path:sub(1, 1) == "/" then "/" else "." end end
  end
end

--- Returns the bytes of `path` if it is a regular file of 4 KiB or less, matching how git reads a gitdir file.
--- Follows no symlinks and opens no pipes or devices.
local function read_small(path: string): (string) | (nil, Failure)
  local st, _, errno = sys.lstat(path)
  if st == nil then return nil, Failure.system(errno, path) end
  if st.kind ~= "file" then return refuse(path .. " is not a regular file") end
  if st.size > 4096 then return refuse(path .. " is larger than 4 KiB") end
  return Fs.read(path)
end

--- Maximum lookups [`Repository.peek_object`] performs: enough for HEAD's commit, a tag on it, and its tree. Callers
--- that read more are better served by the parsed indexes.
local PEEKS <const> = 4

--- Functions called by methods but defined after them: `open` opens a repository from a path, as [`Git.open`] does.
local record Late end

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

--- What a fetch asks a remote for.
local record Asking
  remote: GitRemote.Remote
  ad: GitRemote.Advertisement
  --- Each requested ref and its remote object, and their order.
  found: {string:string}
  order: {string}
  --- Every ref the remote has, sorted.
  names: {string}
  --- The branch the remote's HEAD names.
  head?: string
  tags: Git.FetchTags
end

--- Callbacks [`Repository.keep_pack_bytes`] runs during a fetch. If `settle` or `land` fails, nothing is added to the
--- store.
local record KeepSteps
  --- Called once the pack is complete and before anything enters the store. Receives a lookup for object kinds in the
  --- pack, then two lists of objects referenced by the pack that are only in the store: commits and tag targets, then
  --- trees.
  settle: function((function(string): Git.Kind?), {string}, {string}): (true) | (nil, Failure)
  --- Called once the pack is written to a temporary file (before closing, which may still fail) or found already in
  --- the store.
  land: function(): (true) | (nil, Failure)
  --- Called before refusing a pack that references an object missing from both the pack and the store.
  lacks: function()
end

--- What the remote sent for an [`Asking`].
local record Brought
  objects: integer
  --- Looks up the kind of an object in the pack, or nil when no pack arrived.
  arrived?: function(string): Git.Kind?
end

--- Returns the objects for the refs in `order`, looked up in `found`.
local function wanted_tips(order: {string}, found: {string:string}): {string}
  local tips: mut {string} = {}
  for _, ref in ipairs(order) do
    tips[#tips + 1] = found[ref]!
  end
  return tips
end

--- A commit waiting to be walked, with its insertion order `turn`.
local record Queued
  commit: Git.Commit
  turn: integer
end

--- Returns true if `a` is walked before `b`. Walks the newer commit first; for commits in the same second, walks the
--- one queued first so a tip's parent waits for haves that may reach it.
local function walked_before(a: Queued, b: Queued): boolean
  local x, y = a.commit.committer.time, b.commit.committer.time
  if x ~= y then return x > y end
  return a.turn < b.turn
end

--- Commits that wait to be walked, newest first.
local class CommitQueue
  mut heap: mut {integer:Queued}
  mut size: integer
  mut turns: integer

  function put(self, commit: Git.Commit)
    self.size = self.size + 1
    self.turns = self.turns + 1
    Heap.push(self.heap, self.size, { commit = commit, turn = self.turns }, walked_before)
  end

  --- Removes and returns the next commit. Requires a non-empty queue.
  function take(self): Git.Commit
    local first = Heap.pop(self.heap, self.size, walked_before).commit
    self.size = self.size - 1
    return first
  end
end

--- The bits [`Repository.paint`] gives a commit: reached from its first side, from its second, and from a commit that
--- both reach.
local FIRST <const> = 1
local SECOND <const> = 2
local STALE <const> = 4

--- What [`Repository.paint`] found.
local record Painted
  --- The bits of each commit met.
  bits: {string:integer}
  --- Each of them that was read.
  commits: {string:Git.Commit}
end

--- Removes `top` if `made` is true, or removes only its contents otherwise.
local function clear_out(top: string, made: boolean)
  if made then
    local _, _ = Fs.remove_tree(top)
    return
  end
  local inside, _ = Fs.list(top)
  for _, name in ipairs(inside or {}) do
    local _, _ = Fs.remove_tree(top .. "/" .. name)
  end
end

local class Repository is Git.Repo
  gitdir: string
  commondir: string
  worktree: string
  --- The index file: `gitdir`/index, or GIT_INDEX_FILE.
  index_file: string
  config: GitConfig.Values
  --- Only the repository's own config files (no global or system files), for reads that must not depend on the user's
  --- host.
  local_config: GitConfig.Values
  --- Every object directory: the repository's, then its alternates.
  object_dirs: {string}
  --- The packs of each object directory, read when first needed.
  mut packs?: {GitPack.Pack}
  --- The paths of the indexes `packs` was listed from, joined.
  mut listed?: string
  --- What [`peek_object`] finds objects by while `packs` is nil, and how
  --- many times it has looked.
  mut names?: {PackIndex.Names}
  mut peeks: integer
  --- Commits whose parents a shallow clone left out.
  mut shallow_cache?: {string:boolean}
  --- Resolved pack objects by "<pack path>@<offset>", for delta bases.
  mut cache: mut {string:GitPack.Resolved}
  --- The bytes of data `cache` holds.
  mut cached: integer
  --- Failure from the first unreadable pack, reported when an object is not found.
  mut pack_trouble?: Failure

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
  --- [`Repo`] adds a pack). Returns whether it cleared the list.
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
  function peek_object(self, oid: string): Git.Object?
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

  function read_loose(self, oid: string): (Git.Object | false) | (nil, Failure)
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

  function read_object(self, oid: string, depth: integer, rescanned?: boolean): (Git.Object) | (nil, Failure)
    if not GitNames.is_oid(oid) then return refuse("not an object name: " .. oid) end
    local loose, ltrouble = self:read_loose(oid)
    if loose == nil then return nil, ltrouble end
    local object: Git.Object? = if loose ~= false then loose else nil end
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

  function read(self, oid: string): (Git.Object) | (nil, Failure)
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

  function read_kind(self, oid: string, kind: Git.Kind): (Git.Object) | (nil, Failure)
    local object, trouble = self:read(oid)
    if object == nil then return nil, trouble end
    if object.kind ~= kind then
      return refuse(oid .. " is a " .. object.kind .. ", not a " .. kind)
    end
    return object
  end

  function commit_info(self, oid: string): (Git.Commit) | (nil, Failure)
    local object, trouble = self:read_kind(oid, "commit")
    if object == nil then return nil, trouble end
    return GitObjects.parse_commit(oid, object.data)
  end

  function tree(self, oid: string): ({Git.TreeEntry}) | (nil, Failure)
    local object, trouble = self:read_kind(oid, "tree")
    if object == nil then return nil, trouble end
    return GitObjects.parse_tree(oid, object.data)
  end

  --- Writes an object to the store, unless it is there already, and
  --- returns its oid. With `batch` it may wait there: it is in the store
  --- once [`keep_batch`] returns true.
  function write_object(self, kind: Git.Kind, data: string, batch?: GitPack.Batch): (string) | (nil, Failure)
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
  function write_loose(self, oid: string, kind: Git.Kind, data: string): (true) | (nil, Failure)
    local dir = self.object_dirs[1]! .. "/" .. oid:sub(1, 2)
    local made, mtrouble = Fs.mkdirs(dir, DIR_MODE)
    if not made then return nil, mtrouble end
    local packed, ctrouble = Compress.encode("zlib", kind .. " " .. tostring(#data) .. "\0" .. data)
    if packed == nil then return nil, ctrouble end
    -- Synced so a power loss cannot leave a truncated file that looks like an existing object.
    return Fs.save(dir .. "/" .. oid:sub(3), packed, 0x124)
  end

  ----------------------------------------------------------------
  -- refs
  ----------------------------------------------------------------

  --- Returns the loose file path for `name`: HEAD and per-worktree refs live in the gitdir, and the rest in the
  --- commondir.
  function ref_path(self, name: string): string
    if name == "HEAD" or name:find("^refs/") == nil or name:find("^refs/bisect/") ~= nil or
        name:find("^refs/worktree/") ~= nil or name:find("^refs/rewritten/") ~= nil then
      return self.gitdir .. "/" .. name
    end
    return self.commondir .. "/" .. name
  end

  function ref_value(self, name: string): (string | false) | (nil, Failure)
    local text, trouble = Fs.read(self:ref_path(name))
    if text ~= nil then
      text = text:gsub("%s+$", "")
      if text:find("^ref: ") ~= nil or GitNames.is_oid(text) then return text end
      return refuse("ref " .. name .. " is malformed")
    end
    if trouble.errno ~= sys.ENOENT and trouble.errno ~= sys.ENOTDIR and trouble.errno ~= sys.EISDIR then
      return nil, trouble
    end
    local packed, ptrouble = self:packed_text()
    if packed == nil then return nil, ptrouble end
    local oid = GitPlaces.packed_oid(packed, name)
    if oid ~= nil then return oid end
    return false
  end

  --- Returns the contents of the packed-refs file, or "" if it does not exist.
  function packed_text(self): (string) | (nil, Failure)
    local packed, trouble = Fs.read(self.commondir .. "/packed-refs")
    if packed ~= nil then return packed end
    if trouble.errno == sys.ENOENT then return "" end
    return nil, trouble
  end

  --- Returns each ref and oid from the packed-refs file, regardless of whether a loose ref with the same name exists.
  function packed_refs(self): ({string:string}) | (nil, Failure)
    local packed, trouble = self:packed_text()
    if packed == nil then return nil, trouble end
    local out: mut {string:string} = {}
    for line in packed:gmatch("[^\n]+") do
      local oid, name = line:match("^(%x+) (.+)$")
      if oid ~= nil and name ~= nil then out[name] = oid end
    end
    return out
  end

  --- Follows symbolic refs from `name` to an oid; false when the last
  --- ref does not exist (an unborn branch). The second result is the
  --- last ref's name.
  function resolve_ref(self, name: string): (string | false, string) | (nil, Failure)
    for _ = 1, 10 do
      local value, trouble = self:ref_value(name)
      if value == nil then return nil, trouble end
      if value == false then return false, name end
      if not value:find("^ref: ") then return value, name end
      name = value:sub(6)
      if not GitNames.valid_ref(name) then
        return refuse("symbolic ref to a malformed name: " .. name)
      end
    end
    return refuse("symbolic refs loop at " .. name)
  end

  function head(self): (string | false) | (nil, Failure)
    local oid, trouble = self:resolve_ref("HEAD")
    if oid == nil then return nil, trouble end
    return oid
  end

  function head_ref(self): (string | false) | (nil, Failure)
    local value, trouble = self:ref_value("HEAD")
    if value == nil then return nil, trouble end
    if value == false then return refuse("HEAD is missing") end
    if value:find("^ref: ") then
      local name = value:sub(6)
      if not GitNames.valid_ref(name) then return refuse("HEAD names a malformed ref: " .. name) end
      return name
    end
    return false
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

  --- Resolves a revision `name` without suffixes, using git's lookup order.
  function rev_name(self, name: string): (string) | (nil, Failure)
    if GitNames.is_oid(name) then return name end
    local candidates = { name, "refs/" .. name, "refs/tags/" .. name, "refs/heads/" .. name,
      "refs/remotes/" .. name, "refs/remotes/" .. name .. "/HEAD" }
    if name == "HEAD" or name:find("^refs/") ~= nil then candidates = { name } end
    for _, ref in ipairs(candidates) do
      if ref == "HEAD" or ref:find("^refs/") ~= nil then
        local oid, trouble = self:resolve_ref(ref)
        if oid == nil then return nil, trouble end
        if oid ~= false then return oid end
      end
    end
    if name == "HEAD" then return refuse("HEAD has no commit yet") end
    if #name >= 4 and #name < 40 and name:find("^%x+$") ~= nil then
      return self:expand_prefix(name:lower())
    end
    return refuse("unknown revision " .. name)
  end

  --- Returns the commit that `oid` points to, peeling annotated tags.
  function peel(self, oid: string): (string) | (nil, Failure)
    for _ = 1, 10 do
      local object, trouble = self:read(oid)
      if object == nil then return nil, trouble end
      if object.kind == "commit" then return oid end
      if object.kind ~= "tag" then
        return refuse(oid .. " is a " .. object.kind .. ", not a commit")
      end
      local target = object.data:match("^object (%x+)\n")
      if target == nil then return refuse("tag " .. oid .. " is malformed") end
      oid = target
    end
    return refuse("tags nest too deep at " .. oid)
  end

  function rev(self, spec: string): (string) | (nil, Failure)
    local name = spec:match("^[^%^~]+")
    if name == nil then return refuse("unknown revision " .. spec) end
    local oid, trouble = self:rev_name(name)
    if oid == nil then return nil, trouble end
    local at = #name + 1
    while at <= #spec do
      local op = spec:sub(at, at)
      local digits = spec:match("^%d*", at + 1) or ""
      local n = if digits == "" then 1 else math.tointeger(tonumber(digits)) end
      if n == nil then return refuse("revision count out of range in " .. spec) end
      at = at + 1 + #digits
      if op ~= "^" and op ~= "~" then return refuse("unknown revision " .. spec) end
      local steps = if op == "~" then n else 1 end
      local parent_index = if op == "^" then n else 1 end
      for _ = 1, steps do
        local peeled, ptrouble = self:peel(oid)
        if peeled == nil then return nil, ptrouble end
        if op == "^" and n == 0 then
          oid = peeled
        else
          local c, ctrouble = self:commit_info(peeled)
          if c == nil then return nil, ctrouble end
          local parent = c.parents[parent_index]
          if parent == nil then
            return refuse(spec .. ": " .. peeled .. " has no parent " .. tostring(parent_index))
          end
          oid = parent
        end
      end
    end
    return oid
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

  --- Returns the commit resolved from `spec` via `rev`, with tags peeled.
  function commit_at(self, spec: string): (string) | (nil, Failure)
    local oid, trouble = self:rev(spec)
    if oid == nil then return nil, trouble end
    return self:peel(oid)
  end

  function log(self, opts?: Git.LogOptions): ({Git.Commit}) | (nil, Failure)
    local limit = (opts and opts.limit) or math.maxinteger
    local start, trouble = self:commit_at((opts and opts.from) or "HEAD")
    if start == nil then return nil, trouble end
    local only: {string:boolean}? = nil
    local without = if opts ~= nil then opts.without else nil end
    if without ~= nil then
      local haves: mut {string} = {}
      for _, each in ipairs(without) do
        local have, htrouble = self:commit_at(each)
        if have == nil then return nil, htrouble end
        haves[#haves + 1] = have
      end
      local fresh, ntrouble = self:new_commits({ start }, haves)
      if fresh == nil then return nil, ntrouble end
      local kept: mut {string:boolean} = {}
      for _, each in ipairs(fresh) do
        kept[each.oid] = true
      end
      if kept[start] == nil then return {} end
      only = kept
    end
    local shallow = self:shallow_set()
    local seen: mut {string:boolean} = { [start] = true }
    local first, ftrouble = self:commit_info(start)
    if first == nil then return nil, ftrouble end
    local queue: CommitQueue = { heap = {}, size = 0, turns = 0 }
    queue:put(first)
    local out: mut {Git.Commit} = {}
    while queue.size > 0 and #out < limit do
      local c = queue:take()
      out[#out + 1] = c
      if shallow[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          if seen[parent] == nil and (only == nil or only[parent] ~= nil) then
            seen[parent] = true
            local pc, pctrouble = self:commit_info(parent)
            if pc == nil then return nil, pctrouble end
            queue:put(pc)
          end
        end
      end
    end
    return out
  end

  --- Walks the history of `first` and `second` newest first by committer time, like git's paint_down_to_common. Marks
  --- each commit with the bits of the sides that reach it, and marks commits below any commit reached by both sides
  --- as stale. Stops when no queued commit has bits that `open` accepts. History ends at commits in `cuts`. When a
  --- commit cannot be read, passes its oid and bits to `absent`: true ends the history there, and false returns a
  --- Failure.
  function paint(self, first: {string}, second: {string}, cuts: {string:boolean}, open: function(bits: integer): boolean,
                 absent: function(oid: string, bits: integer): boolean): (Painted) | (nil, Failure)
    local bits: mut {string:integer} = {}
    local commits: mut {string:Git.Commit} = {}
    local queued: mut {string:boolean} = {}
    local queue: CommitQueue = { heap = {}, size = 0, turns = 0 }
    -- Count of waiting commits that `open` accepts.
    local waiting = 0
    local function reach(oid: string, from: integer): (true) | (nil, Failure)
      local had = bits[oid] or 0
      local now = had | from
      if now == had then return true end
      bits[oid] = now
      if queued[oid] == true then
        if open(had) then waiting = waiting - 1 end
      else
        local c = commits[oid]
        if c == nil then
          local read, trouble = self:commit_info(oid)
          if read == nil then
            if absent(oid, now) then return true end
            return nil, trouble
          end
          commits[oid] = read
          c = read
        end
        queue:put(c)
        queued[oid] = true
      end
      if open(now) then waiting = waiting + 1 end
      return true
    end
    for side, oids in ipairs({ first, second }) do
      for _, oid in ipairs(oids) do
        local ok, trouble = reach(oid, side)
        if not ok then return nil, trouble end
      end
    end
    while waiting > 0 do
      local c = queue:take()
      queued[c.oid] = nil
      local own = bits[c.oid]!
      if open(own) then waiting = waiting - 1 end
      if cuts[c.oid] == nil then
        local both = (own & (FIRST | SECOND)) == (FIRST | SECOND)
        for _, parent in ipairs(c.parents) do
          local ok, trouble = reach(parent, if both then own | STALE else own end)
          if not ok then return nil, trouble end
        end
      end
    end
    return { bits = bits, commits = commits }
  end

  function merge_base(self, a: string, b: string): (string | false) | (nil, Failure)
    local pa, ta = self:commit_at(a)
    if pa == nil then return nil, ta end
    local pb, tb = self:commit_at(b)
    if pb == nil then return nil, tb end
    if pa == pb then return pa end
    local shallow = self:shallow_set()
    local painted, trouble = self:paint({ pa }, { pb }, shallow,
      function(bits: integer): boolean return (bits & STALE) == 0 end,
      function(_: string, _: integer): boolean return false end)
    if painted == nil then return nil, trouble end
    local found: mut {Git.Commit} = {}
    for oid, bits in pairs(painted.bits) do
      if bits == (FIRST | SECOND) then found[#found + 1] = painted.commits[oid]! end
    end
    -- With clock skew, one commit may be an ancestor of another. Only commits that none of the others reach are best.
    local beneath: mut {string:boolean} = {}
    local pending: mut {Git.Commit} = if #found > 1 then table.move(found, 1, #found, 1, {}) else {} end
    while #pending > 0 do
      local c = table.remove(pending)!
      if shallow[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          if beneath[parent] == nil then
            beneath[parent] = true
            local pc, ptrouble = self:commit_info(parent)
            if pc == nil then return nil, ptrouble end
            pending[#pending + 1] = pc
          end
        end
      end
    end
    local best: Git.Commit? = nil
    for _, c in ipairs(found) do
      if beneath[c.oid] == nil and (best == nil or c.committer.time > best.committer.time or
          (c.committer.time == best.committer.time and c.oid < best.oid)) then best = c end
    end
    if best == nil then return false end
    return best.oid
  end

  function shallow(self): boolean
    local text, _ = Fs.read(self.commondir .. "/shallow")
    return text ~= nil
  end

  function files(self, spec: string): ({string:Git.TreeEntry}) | (nil, Failure)
    local oid, trouble = self:commit_at(spec)
    if oid == nil then return nil, trouble end
    local found, ftrouble = self:recorded_at(oid)
    if found == nil then return nil, ftrouble end
    local out: mut {string:Git.TreeEntry} = {}
    for path, recorded in pairs(found) do
      out[path] = { mode = GitObjects.mode_text(recorded.mode), name = path, oid = Codec.hex(recorded.oid) }
    end
    return out
  end

  ----------------------------------------------------------------
  -- trees, the index and the worktree
  ----------------------------------------------------------------

  --- Returns the entries in commit `oid`'s tree, keyed by path. Returns an empty table when `oid` is false (a HEAD
  --- with no commit yet).
  function recorded_at(self, oid: string | false): ({string:GitFiles.Recorded}) | (nil, Failure)
    local into: mut {string:GitFiles.Recorded} = {}
    if oid == false then return into end
    local commit, trouble = self:commit_info(oid)
    if commit == nil then return nil, trouble end
    local ok, ftrouble = self:flatten(commit.tree, "", into)
    if not ok then return nil, ftrouble end
    return into
  end

  --- Collects every blob, link and submodule under `tree_oid` into `into`, keyed by path. `depth` is the directory
  --- depth. Fails if the tree is deeper than git's default (core.maxTreeDepth), as git does.
  function flatten(self, tree_oid: string, prefix: string, into: mut {string:GitFiles.Recorded},
                   depth?: integer): (true) | (nil, Failure)
    local above = depth or 0
    if above > GitIndex.MAX_TREE_DEPTH then
      return refuse("a tree is more than " .. tostring(GitIndex.MAX_TREE_DEPTH) .. " directories deep")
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
        local ok, ftrouble = self:flatten(Codec.hex(oid), prefix .. name .. "/", into, above + 1)
        if not ok then return nil, ftrouble end
      else
        into[prefix .. name] = { mode = mode, oid = oid }
      end
    end
    return true
  end

  function index_path(self): string
    return self.index_file
  end

  --- Returns what is at `path` in the worktree and what `add` would record for it. `keep_mode` is the mode to keep
  --- when core.filemode is false. When core.symlinks is false and `keep_mode` is a link mode, a file containing the
  --- target path as text is treated as that link.
  function hash_worktree(self, path: string, keep_mode?: integer): (GitFiles.Seen) | (nil, Failure)
    local full = self.worktree .. "/" .. path
    local st, _, errno = sys.lstat(full)
    if st == nil then
      if errno == sys.ENOENT or errno == sys.ENOTDIR then return {} end
      return nil, Failure.system(errno, full)
    end
    if st.kind == "link" then
      local target, link = GitFiles.link_beneath(self.worktree, path)
      if target == nil then return nil, link end
      local oid, ntrouble = GitNames.oid_of("blob", target)
      if oid == nil then return nil, ntrouble end
      return { st = link, blob = target, recorded = { mode = 0xA000, oid = GitNames.raw_of(oid) } }
    end
    if st.kind ~= "file" then return { st = st } end
    -- Cap the read so a file that grows during the read cannot exhaust memory.
    if st.size > GitObjects.MAX_OBJECT then return too_large(path) end
    local data, trouble = GitFiles.read_beneath(self.worktree, path, GitObjects.MAX_OBJECT + 1)
    if data == nil then return nil, trouble end
    if #data > GitObjects.MAX_OBJECT then return too_large(path) end
    local mode = 0x81A4
    if GitConfig.bool(self.config, "core.filemode", true) then
      if (st.mode & 0x40) ~= 0 then mode = 0x81ED end
    elseif keep_mode ~= nil and (keep_mode & 0xF000) == 0x8000 then
      mode = keep_mode
    end
    if keep_mode == 0xA000 and not GitConfig.bool(self.config, "core.symlinks", true) then
      mode = 0xA000
    end
    local oid, ntrouble = GitNames.oid_of("blob", data)
    if oid == nil then return nil, ntrouble end
    return { st = st, blob = data, recorded = { mode = mode, oid = GitNames.raw_of(oid) } }
  end

  --- Compares a submodule's directory with the commit in its gitlink entry. Returns "modified" if its HEAD is another
  --- commit, "deleted" if the directory is missing, or "typechange" if a file or link is in its place. Returns false
  --- if HEAD matches, or if the directory is empty or not yet cloned, as git does. Ignores changes inside the
  --- submodule.
  function submodule_change(self, e: GitIndex.Entry): (Git.ChangeKind | false) | (nil, Failure)
    local full = self.worktree .. "/" .. e.path
    local st, _, errno = sys.lstat(full)
    if st == nil then
      if errno == sys.ENOENT or errno == sys.ENOTDIR then return "deleted" end
      return nil, Failure.system(errno, full)
    end
    if st.kind ~= "dir" then return "typechange" end
    if not GitPlaces.holds_repository(full) then return false end
    local head = GitPlaces.submodule_head(full)
    if head == nil then return false end
    if head ~= Codec.hex(e.oid) then return "modified" end
    return false
  end

  --- Loads the global attributes file and the repository's info/attributes into `cache` once.
  function attr_bases(self, cache: AttrCache): GitRules.AttrFile, GitRules.AttrFile
    local users, info = cache.global, cache.info
    if users == nil or info == nil then
      local file = GitConfig.get(self.config, "core.attributesfile") or GitConfig.user_file("attributes")
      local text: string? = nil
      if file ~= nil then
        local got, _ = Fs.read(GitConfig.expand_home(file), GitRules.MAX_RULES + 1)
        text = got
      end
      users = GitRules.parse_attributes(text, "")
      local info_text, _ = Fs.read(self.commondir .. "/info/attributes", GitRules.MAX_RULES + 1)
      info = GitRules.parse_attributes(info_text, "")
      cache.global = users
      cache.info = info
    end
    return users, info
  end

  --- Returns a reason string if `path`'s attributes would cause `add` to record different bytes than `content`, or
  --- false if git would record `content` unchanged. This module runs no filters, so a path that git would filter is
  --- refused instead of hashed unchanged. Returns nil and a Failure if the cache's deadline passes.
  function filter_trouble(self, cache: AttrCache, path: string, content: string): (string | false) | (nil, Failure)
    local fold = GitConfig.bool(self.config, "core.ignorecase", false)
    local autocrlf = (GitConfig.get(self.config, "core.autocrlf") or "false"):lower()
    local users, info = self:attr_bases(cache)
    local files: mut {GitRules.AttrFile} = { users }
    local dirs: mut {string} = { "" }
    local at = 0
    while true do
      local slash = path:find("/", at + 1, true)
      if slash == nil then break end
      dirs[#dirs + 1] = path:sub(1, slash)
      at = slash
    end
    for _, dir in ipairs(dirs) do
      local found = cache.dirs[dir]
      if found == nil then
        -- git does not read a .gitattributes symbolic link because its text could come from outside the tree.
        local text, _ = GitFiles.read_beneath(self.worktree, dir .. ".gitattributes", GitRules.MAX_RULES + 1)
        found = GitRules.parse_attributes(text, dir)
        cache.dirs[dir] = found
      end
      files[#files + 1] = found
    end
    files[#files + 1] = info
    for _, file in ipairs(files) do
      if file.large then return "an attributes file past 1 MiB, which this module does not read" end
    end
    local settings, trouble = GitRules.attr_values(files, path, fold, cache.deadline)
    if settings == nil then return nil, trouble end
    local function setting(name: string): GitRules.AttrSetting?
      local found = settings[name]
      if found ~= nil and found.how == "unspecified" then return nil end
      return found
    end
    local filter = setting("filter")
    if filter ~= nil and filter.how == "value" then
      local name = filter.value
      if name == "lfs" or GitConfig.get(self.config, "filter." .. name .. ".clean") ~= nil or
          GitConfig.get(self.config, "filter." .. name .. ".process") ~= nil then
        return "the " .. name .. " filter, which this module does not run"
      end
    end
    local ident = setting("ident")
    if ident ~= nil and ident.how == "set" then
      return "the ident attribute, which this module does not run"
    end
    local encoding = setting("working-tree-encoding")
    if encoding ~= nil and encoding.how == "value" then
      local named = encoding.value:lower():gsub("[^%w]", "")
      if named ~= "utf8" then
        return "working-tree-encoding " .. encoding.value .. ", which this module does not run"
      end
    end
    if content:find("\r", 1, true) == nil then return false end
    -- Only a file with a carriage return changes under line-ending conversion on check-in. Git's auto mode
    -- (text=auto, core.autocrlf) skips files it treats as binary (those with a NUL or a lone CR).
    local binaryish = content:find("\0", 1, true) ~= nil or content:find("\r[^\n]") ~= nil or
      content:sub(-1) == "\r"
    local text, eol, crlf = setting("text"), setting("eol"), setting("crlf")
    local converts = false
    -- git reads `text`, then the older `crlf`, then `eol` (lf or crlf alone), then core.autocrlf.
    local action = "unspecified"
    if text ~= nil and text.how == "set" then
      action = "text"
    elseif text ~= nil and text.how == "unset" then
      action = "binary"
    elseif text ~= nil and text.how == "value" and text.value == "auto" then
      action = "auto"
    elseif crlf ~= nil and crlf.how == "set" then
      action = "text"
    elseif crlf ~= nil and crlf.how == "unset" then
      action = "binary"
    elseif crlf ~= nil and crlf.how == "value" and crlf.value == "input" then
      action = "text"
    elseif eol ~= nil and eol.how == "value" and (eol.value == "lf" or eol.value == "crlf") then
      action = "text"
    end
    if action == "unspecified" then
      if autocrlf == "input" or GitConfig.bool(self.config, "core.autocrlf", false) then
        action = "auto"
      end
    end
    if action == "text" then
      converts = true
    elseif action == "auto" then
      converts = not binaryish
    end
    if converts then
      return "a line-ending conversion (text, eol or core.autocrlf), which this module does not run"
    end
    return false
  end

  --- Returns how the worktree's `path` differs from its index entry, or nil when it does not. Adds the entry to
  --- `fresh` with the file's stat data when the file matches the entry but its stat data did not.
  function worktree_change(self, e: GitIndex.Entry, index: GitIndex.Index, attrs: AttrCache, dirs: GitFiles.RealDirs,
                           filtered: mut {string}, fresh: mut {GitIndex.Entry}): (Git.ChangeKind | false) | (nil, Failure)
    if (e.xflags & GitIndex.XFLAG_SKIP_WORKTREE) ~= 0 then return false end
    -- A symbolic link replacing a parent directory does not count as the tracked path.
    if not GitFiles.in_real_dirs(dirs, e.path) then return "deleted" end
    if e.mode == 0xE000 then return self:submodule_change(e) end
    local full = self.worktree .. "/" .. e.path
    local st, _, errno = sys.lstat(full)
    if st == nil then
      if errno == sys.ENOENT or errno == sys.ENOTDIR then return "deleted" end
      return nil, Failure.system(errno, full)
    end
    local is_link = e.mode == 0xA000
    -- git treats a repository with a commit as a submodule in the file's place, and any other directory as holding
    -- paths of its own.
    local submodule = st.kind == "dir" and GitPlaces.holds_repository(full) and GitPlaces.submodule_head(full) ~= nil
    if st.kind == "dir" and not submodule then return "deleted" end
    -- `git add -N` records that a file is to be added, not what it holds.
    if (e.xflags & GitIndex.XFLAG_INTENT_TO_ADD) ~= 0 then return "added" end
    local as_text = is_link and st.kind == "file" and not GitConfig.bool(self.config, "core.symlinks", true)
    if submodule or ((st.kind == "link") ~= is_link and not as_text) then return "typechange" end
    if not is_link and GitConfig.bool(self.config, "core.filemode", true) and
        ((st.mode & 0x40) ~= 0) ~= (e.mode == 0x81ED) then
      return "modified"
    end
    local racy = GitIndex.racy_in(e, index)
    -- A size of 0 for a non-empty blob is a smudge ([`GitIndex.carried_racy`]). git ignores its stat data, since a file
    -- truncated to 0 bytes would otherwise match it.
    local smudged = e.size == 0 and Codec.hex(e.oid) ~= EMPTY_BLOB
    local same_stat = not smudged and e.mtime == (st.mtime & U32) and e.mtime_ns == (st.mtime_ns & U32) and
      e.size == (st.size & U32) and e.ino == (st.ino & U32) and e.ctime == (st.ctime & U32)
    if same_stat and not racy then return false end
    if st.kind == "file" and st.size > GitObjects.MAX_OBJECT then
      if e.size ~= 0 and e.size ~= (st.size & U32) then return "modified" end
      filtered[#filtered + 1] = e.path
      return false
    end
    local seen, trouble = self:hash_worktree(e.path, e.mode)
    if seen == nil then return nil, trouble end
    local now = seen.recorded
    if now == nil then return "deleted" end
    -- If the index already matches the file, git runs no conversion and the file is clean. The stat data is taken
    -- before the read. A write during the read in a later clock tick changes mtime, and one in the same tick is
    -- caught if the new index is written in that tick. A write in the same tick as lstat with the index written in a
    -- later tick is missed, as in git.
    if now.oid == e.oid then
      local entry: GitIndex.Entry = { ...GitIndex.entry_of(e.path, st, e.mode, e.oid), flags = e.flags, xflags = e.xflags }
      fresh[#fresh + 1] = entry
      return false
    end
    if seen.blob ~= nil and not is_link then
      local why, ftrouble = self:filter_trouble(attrs, e.path, seen.blob)
      if why == nil then return nil, ftrouble end
      if why ~= false then
        filtered[#filtered + 1] = e.path
        return false
      end
    end
    if e.size ~= 0 and e.size ~= (st.size & U32) then return "modified" end
    if now.oid ~= e.oid then return "modified" end
    return false
  end

  function status(self): (Git.Status) | (nil, Failure)
    local ref, rtrouble = self:head_ref()
    if ref == nil then return nil, rtrouble end
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    local recorded, ctrouble = self:recorded_at(head)
    if recorded == nil then return nil, ctrouble end
    local index, itrouble = GitIndex.read(self:index_path(), self.gitdir)
    if index == nil then return nil, itrouble end
    local staged: mut {Git.Change} = {}
    local unstaged: mut {Git.Change} = {}
    local unmerged: mut {string} = {}
    local filtered: mut {string} = {}
    local attrs: AttrCache = { dirs = {} }
    local fresh: mut {GitIndex.Entry} = {}
    local dirs: GitFiles.RealDirs = { top = self.worktree, known = {} }
    local in_index: mut {string:boolean} = {}
    for _, e in ipairs(index.entries) do
      if GitIndex.stage_of(e) ~= 0 then
        if in_index[e.path] == nil then unmerged[#unmerged + 1] = e.path end
        in_index[e.path] = true
      else
        -- A path only to be added is not in the index's tree.
        local intended = (e.xflags & GitIndex.XFLAG_INTENT_TO_ADD) ~= 0
        in_index[e.path] = not intended
        local was = recorded[e.path]
        if intended then
          -- Intent-to-add paths are reported only as unstaged below.
        elseif was == nil then
          staged[#staged + 1] = { path = e.path, kind = "added" }
        elseif (was.mode & 0xF000) ~= (e.mode & 0xF000) then
          staged[#staged + 1] = { path = e.path, kind = "typechange" }
        elseif was.oid ~= e.oid or was.mode ~= e.mode then
          staged[#staged + 1] = { path = e.path, kind = "modified" }
        end
        local change, wtrouble = self:worktree_change(e, index, attrs, dirs, filtered, fresh)
        if change == nil then return nil, wtrouble end
        if change ~= false then unstaged[#unstaged + 1] = { path = e.path, kind = change } end
      end
    end
    for path in pairs(recorded) do
      if in_index[path] ~= true then staged[#staged + 1] = { path = path, kind = "deleted" } end
    end
    table.sort(staged, function(a: Git.Change, b: Git.Change): boolean return a.path < b.path end)
    if #fresh > 0 then self:refresh_index(index, fresh) end
    local untracked, utrouble = self:untracked(index)
    if untracked == nil then return nil, utrouble end
    return {
      untracked = untracked,
      branch = if ref ~= false then ref:gsub("^refs/heads/", "") else nil end,
      head = if head ~= false then head else nil end,
      staged = staged, unstaged = unstaged, unmerged = unmerged, filtered = filtered,
    }
  end

  --- Updates `index` on disk with the stat data in `fresh`, so the next status skips reading those files, as
  --- `git status` does. This is a cache: if the lock is held, the index has changed, or a write fails, nothing is
  --- written and status continues.
  function refresh_index(self, index: GitIndex.Index, fresh: {GitIndex.Entry})
    local path = self:index_path()
    local taken, _ = GitLock.take(path, "")
    if taken == nil then return end
    local lock <close> = taken
    local current, _ = GitIndex.read(path, self.gitdir)
    if current == nil or current.bytes ~= index.bytes then return end
    local by_path: mut {string:GitIndex.Entry} = {}
    for _, e in ipairs(fresh) do
      by_path[e.path] = e
    end
    local carried: mut {GitIndex.Entry} = {}
    local entries: mut {GitIndex.Entry} = {}
    for _, e in ipairs(index.entries) do
      local now = if GitIndex.stage_of(e) == 0 then by_path[e.path] else nil end
      if now == nil then carried[#carried + 1] = e end
      entries[#entries + 1] = now or e
    end
    local smudged = GitIndex.carried_racy(carried, index)
    -- Only stat data changes, and none of the kept extensions store stat data.
    local kept = GitIndex.extension("TREE", index.cache_tree) .. GitIndex.extension("REUC", index.resolve_undo) ..
      GitIndex.extension("UNTR", index.untracked_cache)
    if (GitIndex.write(lock, entries, smudged, index.version, kept)) then
      local _, _ = lock:commit(true)
    end
  end

  --- Returns the worktree's untracked files, as `git status -uall` lists them.
  function untracked(self, index: GitIndex.Index): ({string}) | (nil, Failure)
    local base: GitRules.Ignores = { rules = {}, size = 0 }
    local excludes = GitConfig.get(self.config, "core.excludesfile") or GitConfig.user_file("ignore")
    for _, file in ipairs({ if excludes ~= nil then GitConfig.expand_home(excludes) else "" end, self.commondir .. "/info/exclude" }) do
      if file ~= "" then
        local text, _ = Fs.read(file, GitRules.MAX_RULES + 1)
        if text ~= nil then
          local more, mtrouble = GitRules.more_ignores(base, text, "", file)
          if more == nil then return nil, mtrouble end
          base = more
        end
      end
    end
    return self:others(index, base, GitConfig.bool(self.config, "core.ignorecase", false), false)
  end

  function ignored(self): ({string}) | (nil, Failure)
    local index, trouble = GitIndex.read(self:index_path(), self.gitdir)
    if index == nil then return nil, trouble end
    return self:others(index, { rules = {}, size = 0 }, GitConfig.bool(self.local_config, "core.ignorecase", false), true)
  end

  --- Returns sorted worktree paths that are not in `index`. When `ignored` is true, returns paths excluded by `base`
  --- and .gitignore files, with whole directories as `dir/`. Otherwise, returns non-ignored files, with nested
  --- repositories as `dir/`.
  function others(self, index: GitIndex.Index, base: GitRules.Ignores, fold: boolean, ignored: boolean): ({string}) | (nil, Failure)
    local tracked: mut {string:boolean} = {}
    local tracked_dirs: mut {string:boolean} = {}
    local gitlinks: mut {string:boolean} = {}
    -- Under ignorecase git finds a tracked path whatever its case: the sets are keyed by the folded name.
    local function key(path: string): string
      return if fold then path:lower() else path end
    end
    for _, e in ipairs(index.entries) do
      local epath = key(e.path)
      tracked[epath] = true
      if e.mode == 0xE000 then gitlinks[epath] = true end
      local at = 0
      while true do
        local slash = epath:find("/", at + 1, true)
        if slash == nil then break end
        tracked_dirs[epath:sub(1, slash - 1)] = true
        at = slash
      end
    end
    local found: mut {string} = {}
    local function walk(dir: string, above: GitRules.Ignores): (true) | (nil, Failure)
      local full = if dir == "" then self.worktree else self.worktree .. "/" .. dir:sub(1, -2) end
      local rules, rtrouble = GitRules.ignores_of(self.worktree, dir, above)
      if rules == nil then return nil, rtrouble end
      -- readdir names each entry's kind as lstat would (it asks lstat where the file system does not say), so
      -- the walk needs no lstat of its own.
      local kinds, _, lerrno = sys.readdir(full)
      -- git warns of a directory it cannot open below the top, and goes on.
      if kinds == nil then
        if dir == "" then return nil, Failure.system(lerrno, full) end
        return true
      end
      for name, kind in pairs(kinds) do
        local path = dir .. name
        local own = key(path)
        if name == ".git" or gitlinks[own] ~= nil then
          -- Skip the repository's own .git directory and submodules.
        elseif kind ~= "dir" then
          if tracked[own] == nil and GitRules.is_ignored(rules, path, false, fold) == ignored then
            found[#found + 1] = path
          end
        elseif (not ignored or tracked_dirs[own] == nil) and GitRules.is_ignored(rules, path, true, fold) then
          if ignored then found[#found + 1] = path .. "/" end
        elseif tracked_dirs[own] == nil and GitPlaces.holds_repository(full .. "/" .. name) then
          -- Do not descend into a nested repository. When it replaces a tracked file, it counts as a typechange on
          -- that file.
          if not ignored and (tracked[own] == nil or GitPlaces.submodule_head(full .. "/" .. name) == nil) then
            found[#found + 1] = path .. "/"
          end
        else
          local ok, wtrouble = walk(path .. "/", rules)
          if not ok then return nil, wtrouble end
        end
      end
      return true
    end
    local ok, trouble = walk("", base)
    if not ok then return nil, trouble end
    table.sort(found)
    return found
  end

  --- Returns the diff text for `r` or the worktree `blob`: a blob's bytes, or a submodule's commit line.
  function diff_side(self, r: GitFiles.Recorded?, blob: string?): (string) | (nil, Failure)
    if r == nil then return "" end
    if r.mode == 0xE000 then return "Subproject commit " .. Codec.hex(r.oid) .. "\n" end
    if blob ~= nil then return blob end
    local object, trouble = self:read(Codec.hex(r.oid))
    if object == nil then return nil, trouble end
    if object.kind ~= "blob" then return refuse("is not a blob", Codec.hex(r.oid)) end
    return object.data
  end

  function diff(self, paths?: {string}): (string) | (nil, Failure)
    local status, strouble = self:status()
    if status == nil then return nil, strouble end
    local changed: mut {string:boolean} = {}
    for _, c in ipairs(status.staged) do
      changed[c.path] = true
    end
    for _, c in ipairs(status.unstaged) do
      changed[c.path] = true
    end
    local wanted: mut {string:boolean} = {}
    if paths == nil or #paths == 0 then
      wanted = changed
    else
      for _, given in ipairs(paths) do
        local named = given:gsub("^%./", ""):gsub("/+$", "")
        if named == "." then named = "" end
        for path in pairs(changed) do
          if named == "" or path == named or path:sub(1, #named + 1) == named .. "/" then
            wanted[path] = true
          end
        end
      end
    end
    local ordered: mut {string} = {}
    for path in pairs(wanted) do
      ordered[#ordered + 1] = path
    end
    table.sort(ordered)
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    local recorded, ctrouble = self:recorded_at(head)
    if recorded == nil then return nil, ctrouble end
    local function abbrev(r: GitFiles.Recorded?): string
      if r == nil then return "0000000" end
      return Codec.hex(r.oid):sub(1, 7)
    end
    -- One side's file: its mode and bytes; a submodule's directory is its HEAD commit.
    local dirs: GitFiles.RealDirs = { top = self.worktree, known = {} }
    local function now(path: string): (GitFiles.Seen) | (nil, Failure)
      if not GitFiles.in_real_dirs(dirs, path) then return {} end
      local full = self.worktree .. "/" .. path
      local st, _ = sys.lstat(full)
      if st ~= nil and st.kind == "dir" and GitPlaces.holds_repository(full) then
        local sub = GitPlaces.submodule_head(full)
        if sub == nil then return {} end
        return { recorded = { mode = 0xE000, oid = GitNames.raw_of(sub) } }
      end
      local seen, trouble = self:hash_worktree(path, if recorded[path] ~= nil then recorded[path]!.mode else nil end)
      if seen == nil then return nil, trouble end
      return seen
    end
    local high = GitConfig.bool(self.config, "core.quotepath", true)
    local out: mut {string} = {}
    -- One diff of `path` from `old` to `new` (either may be nil: absent).
    local function one(path: string, old: GitFiles.Recorded?, old_text: string?, new: GitFiles.Recorded?, new_text: string?)
      local a_name, b_name = GitNames.quoted("a/" .. path, high), GitNames.quoted("b/" .. path, high)
      local head_lines: mut {string} = { "diff --git " .. a_name .. " " .. b_name }
      if old == nil and new ~= nil then
        head_lines[#head_lines + 1] = string.format("new file mode %o", new.mode)
      elseif new == nil and old ~= nil then
        head_lines[#head_lines + 1] = string.format("deleted file mode %o", old.mode)
      elseif old ~= nil and new ~= nil and old.mode ~= new.mode then
        head_lines[#head_lines + 1] = string.format("old mode %o", old.mode)
        head_lines[#head_lines + 1] = string.format("new mode %o", new.mode)
      end
      local same_oid = old ~= nil and new ~= nil and old.oid == new.oid
      if not same_oid then
        local line = "index " .. abbrev(old) .. ".." .. abbrev(new)
        if old ~= nil and new ~= nil and old.mode == new.mode then
          line = line .. string.format(" %o", new.mode)
        end
        head_lines[#head_lines + 1] = line
      end
      local before = old_text or ""
      local after = new_text or ""
      if not same_oid and (before:find("\0", 1, true) ~= nil or after:find("\0", 1, true) ~= nil) then
        head_lines[#head_lines + 1] = "Binary files " .. (if old == nil then "/dev/null" else a_name end) ..
          " and " .. (if new == nil then "/dev/null" else b_name end) .. " differ"
        local text = table.concat(head_lines, "\n") .. "\n"
        out[#out + 1] = text
        return
      end
      local hunks: {Diff.Hunk} = {}
      if not same_oid then hunks = Diff.lines(before, after) end
      -- git ends a name that holds a space with a tab, so that a reader sees where it stops.
      local tab = if path:find(" ", 1, true) ~= nil then "\t" else "" end
      local names: Diff.Names = {
        old_name = if old == nil then "/dev/null" else a_name .. tab end,
        new_name = if new == nil then "/dev/null" else b_name .. tab end,
      }
      local text = table.concat(head_lines, "\n") .. "\n" .. Diff.unified(hunks, names)
      out[#out + 1] = text
    end
    for _, path in ipairs(ordered) do
      local old = recorded[path]
      local seen, ntrouble = now(path)
      if seen == nil then return nil, ntrouble end
      local new, new_blob = seen.recorded, seen.blob
      local old_text, otrouble = self:diff_side(old, nil)
      if old_text == nil then return nil, otrouble end
      local new_text, wtrouble = self:diff_side(new, new_blob)
      if new_text == nil then return nil, wtrouble end
      if old ~= nil and new ~= nil and old.oid == new.oid and old.mode == new.mode then
        -- Staged, then put back as HEAD has it: git writes nothing.
      elseif old ~= nil and new ~= nil and (old.mode & 0xF000) ~= (new.mode & 0xF000) then
        -- A change of type is a deletion and an addition, as git writes it.
        one(path, old, old_text, nil, nil)
        one(path, nil, nil, new, new_text)
      elseif old ~= nil or new ~= nil then
        one(path, old, old_text, new, new_text)
      end
    end
    return table.concat(out)
  end

  --- Returns `path` normalized for the index: relative to the worktree root, with no `.`, `..` or `.git` component. A
  --- path in `indexed` whose parent directory is now a link or a file is treated as missing.
  function index_name(self, path: string, indexed: function(path: string): boolean): (string) | (nil, Failure)
    if path:sub(1, 1) == "/" then
      local inside, _ = Fs.relative(path, self.worktree)
      if inside == nil or not Fs.within(path, self.worktree) then
        return refuse("path is outside the worktree", path)
      end
      path = inside
    end
    path = path:gsub("^%./", ""):gsub("/+$", "")
    local bad = GitNames.path_trouble(path)
    if bad ~= nil then return refuse(bad, path) end
    -- Every directory on the way must be a real one: a link there would
    -- read, and record, a file from wherever it points.
    local walked = self.worktree
    local parts: mut {string} = {}
    for part in path:gmatch("[^/]+") do
      parts[#parts + 1] = part
    end
    for i = 1, #parts - 1 do
      walked = walked .. "/" .. parts[i]!
      local st, _, errno = sys.lstat(walked)
      if st == nil then
        if errno == sys.ENOENT or errno == sys.ENOTDIR then break end
        return nil, Failure.system(errno, walked)
      end
      if st.kind ~= "dir" then
        if indexed(path) then break end
        return refuse("path goes through a symbolic link or a file", path)
      end
    end
    return path
  end

  function add(self, paths: {string}, opts?: Git.AddOptions): (true) | (nil, Failure)
    local limit = if opts ~= nil then opts.timeout_ns else nil end
    local deadline = Clock.deadline(limit)
    local taken, ltrouble = GitLock.take(self:index_path(), "")
    if taken == nil then return nil, ltrouble end
    local lock <close> = taken
    local ok, trouble = self:add_held(lock, paths, nil, deadline)
    if not ok then return nil, trouble end
    -- The last file's own work can pass the limit.
    if deadline ~= nil and Clock.monotonic_ns() >= deadline then
      return nil, Failure.timeout("git: timed out", nil)
    end
    return lock:commit()
  end

  --- Performs `add` with the index lock held. Writes the new index to `lock`, which the caller commits or drops. For
  --- a checkout, `written` holds the new entry for each path in `paths` that the checkout wrote and nothing touched
  --- since. Those files are not read again. Fails with nothing written once `deadline` passes.
  function add_held(self, lock: GitLock.Lock, paths: {string}, written?: {string:GitIndex.Entry},
                    deadline?: integer): (true) | (nil, Failure)
    local index_file = self:index_path()
    local index, itrouble = GitIndex.read(index_file, self.gitdir)
    if index == nil then return nil, itrouble end
    local by_path: mut {string:GitIndex.Entry} = {}
    local unmerged: mut {string:boolean} = {}
    for _, e in ipairs(index.entries) do
      if GitIndex.stage_of(e) == 0 then by_path[e.path] = e else unmerged[e.path] = true end
    end
    if index.mtime == 0 and #index.entries == 0 then
      local wanted = GitConfig.get(self.config, "index.version")
      if wanted == "4" or (wanted == nil and GitConfig.bool(self.config, "feature.manyfiles", false)) then
        index.version = 4
      end
    end
    local attrs: AttrCache = { dirs = {}, deadline = deadline }
    local drop: mut {string:boolean} = {}
    local put: mut {string:GitIndex.Entry} = {}
    local known: {string:GitIndex.Entry} = written or {}
    local dirs: GitFiles.RealDirs = { top = self.worktree, known = {} }
    local batch = new_batch()
    local function indexed(path: string): boolean
      return by_path[path] ~= nil or unmerged[path] ~= nil
    end
    for _, given in ipairs(paths) do
      local ready = known[given]
      if ready ~= nil then
        drop[given] = true
        put[given] = ready
        continue
      end
      if deadline ~= nil and Clock.monotonic_ns() >= deadline then
        return nil, Failure.timeout("git: timed out", given)
      end
      local path, ntrouble = self:index_name(given, indexed)
      if path == nil then return nil, ntrouble end
      local old = by_path[path]
      local seen: GitFiles.Seen = {}
      if GitFiles.in_real_dirs(dirs, path) then
        local found, strouble = self:hash_worktree(path, if old ~= nil then old.mode else nil end)
        if found == nil then return nil, strouble end
        seen = found
      end
      drop[path] = true
      local now, st, blob = seen.recorded, seen.st, seen.blob
      if now ~= nil and now.mode == 0xA000 and GitNames.is_gitmodules(path) then
        return nil, Failure.new("git: .gitmodules may not be a symbolic link", path)
      end
      if now ~= nil and st ~= nil and blob ~= nil then
        local why: string | false = false
        if now.mode ~= 0xA000 then
          local found, ftrouble = self:filter_trouble(attrs, path, blob)
          if found == nil then return nil, ftrouble end
          why = found
        end
        if why ~= false then
          return nil, Failure.new("git: not added: " .. path .. " needs " .. why, path)
        end
        local oid, wtrouble = self:write_object("blob", blob, batch)
        if oid == nil then return nil, wtrouble end
        put[path] = GitIndex.entry_of(path, st, now.mode, now.oid)
      elseif st ~= nil and st.kind == "dir" and indexed(path) and (old == nil or old.mode ~= 0xE000) and
          not GitPlaces.holds_repository(self.worktree .. "/" .. path) then
        -- A directory where the index has a file: the file is gone, and the files beneath are paths of their own.
      elseif st ~= nil then
        return nil, Failure.new("git: not a file or a symbolic link; name each file in a directory", path)
      elseif old == nil and unmerged[path] == nil then
        return nil, Failure.new("git: no such file, and none in the index", path)
      end
    end
    -- Before the index names them.
    local settled, btrouble = self:keep_batch(batch)
    if not settled then return nil, btrouble end
    -- The directories a put file is in.
    local put_dirs: mut {string:boolean} = {}
    for path in pairs(put) do
      GitIndex.mark_dirs(put_dirs, path)
    end
    -- Maps each directory to whether it is, or lies under, a path in `put`.
    local covered: mut {string:boolean} = { ["."] = false }
    local function is_covered(dir: string): boolean
      local seen = covered[dir]
      if seen == nil then
        seen = put[dir] ~= nil or is_covered(Fs.dirname(dir))
        covered[dir] = seen
      end
      return seen
    end
    local entries: mut {GitIndex.Entry} = {}
    for _, e in ipairs(index.entries) do
      -- A file put where a directory was drops the directory's
      -- entries, and a file put under what was a file drops the file.
      if drop[e.path] == nil and put_dirs[e.path] == nil and not is_covered(Fs.dirname(e.path)) then
        entries[#entries + 1] = e
      end
    end
    local smudged = GitIndex.carried_racy(entries, index)
    for _, e in pairs(put) do
      entries[#entries + 1] = e
    end
    table.sort(entries, GitIndex.entry_before)
    -- Keep the untracked cache when the set of paths is unchanged; git validates its other fields. A checkout clears
    -- resolve-undo entries.
    local same_paths = #entries == #index.entries
    for path in pairs(drop) do
      if put[path] == nil or by_path[path] == nil then same_paths = false end
    end
    local tree = index.cache_tree
    local kept = GitIndex.extension("TREE", if tree ~= nil then GitIndex.cache_tree_without(tree, drop) else nil end) ..
      GitIndex.extension("REUC", if written == nil then index.resolve_undo else nil end) ..
      GitIndex.extension("UNTR", if same_paths then index.untracked_cache else nil end)
    return GitIndex.write(lock, entries, smudged, index.version, kept)
  end

  function write_tree(self): (string) | (nil, Failure)
    local index, trouble = GitIndex.read(self:index_path(), self.gitdir)
    if index == nil then return nil, trouble end
    return self:tree_of(index.entries)
  end

  --- Writes the trees the entries make and returns the top one's oid.
  function tree_of(self, entries: {GitIndex.Entry}): (string) | (nil, Failure)
    local record Node
      files: mut {string:GitFiles.Recorded}
      dirs: mut {string:Node}
    end
    local top: Node = { files = {}, dirs = {} }
    for _, e in ipairs(entries) do
      if GitIndex.stage_of(e) ~= 0 then
        return refuse("the index has unmerged paths: " .. e.path)
      end
      if (e.xflags & GitIndex.XFLAG_INTENT_TO_ADD) == 0 then
        local bad = GitNames.path_trouble(e.path)
        if bad ~= nil then return refuse("a tree may not hold this path: " .. bad, e.path) end
        local kind = e.mode & 0xF000
        local mode = if kind == 0x8000 then (if (e.mode & 0x49) ~= 0 then 0x81ED else 0x81A4 end)
          elseif kind == 0xA000 or kind == 0xE000 then kind else 0 end
        if mode == 0 then return refuse("the index holds an entry of unknown mode", e.path) end
        -- Refuse a symlinked .gitmodules here too, as add and checkout do: another tool or a merge may have put it in
        -- the index, and git clients reject it.
        if mode == 0xA000 and GitNames.is_gitmodules(e.path) then
          return refuse("a tree may not hold a .gitmodules that is a symbolic link", e.path)
        end
        local node = top
        local parts: mut {string} = {}
        for part in e.path:gmatch("[^/]+") do
          parts[#parts + 1] = part
        end
        for i = 1, #parts - 1 do
          local part = parts[i]!
          if node.files[part] ~= nil then
            return refuse("the index holds a file and a directory at once", e.path)
          end
          local next_node = node.dirs[part]
          if next_node == nil then
            next_node = { files = {}, dirs = {} }
            node.dirs[part] = next_node
          end
          node = next_node
        end
        local leaf = parts[#parts]!
        if node.files[leaf] ~= nil or node.dirs[leaf] ~= nil then
          return refuse("the index holds a path twice, or a file and a directory at once", e.path)
        end
        node.files[leaf] = { mode = mode, oid = e.oid }
      end
    end
    local batch = new_batch()
    local function write(node: Node): (string) | (nil, Failure)
      local keys: mut {string} = {}
      local bytes: mut {string:string} = {}
      for name, f in pairs(node.files) do
        local key = GitObjects.tree_key(name, f.mode)
        keys[#keys + 1] = key
        bytes[key] = GitObjects.mode_text(f.mode) .. " " .. name .. "\0" .. f.oid
      end
      for name, sub in pairs(node.dirs) do
        local oid, trouble = write(sub)
        if oid == nil then return nil, trouble end
        keys[#keys + 1] = name .. "/"
        bytes[name .. "/"] = "40000 " .. name .. "\0" .. GitNames.raw_of(oid)
      end
      table.sort(keys)
      local body: mut {string} = {}
      for _, key in ipairs(keys) do
        body[#body + 1] = bytes[key]!
      end
      return self:write_object("tree", table.concat(body), batch)
    end
    local tree, trouble = write(top)
    if tree == nil then return nil, trouble end
    local stored, ktrouble = self:keep_batch(batch)
    if not stored then return nil, ktrouble end
    return tree
  end

  --- Returns the person identity for `role` from the environment or config.
  function identity(self, role: string): (Git.Person) | (nil, Failure)
    return GitConfig.identity(self.config, role)
  end

  --- Moves `ref` from `old` (an oid, or nil if `ref` must not exist) to `new` under its lock, and logs the move. When
  --- `head_log` is false, HEAD's reflog is not updated (for creating a branch that HEAD does not name).
  function update_ref(self, ref: string, old: string?, new: string, reason: string,
                      who: Git.Person, head_log?: boolean): (true) | (nil, Failure)
    local lock, ltrouble = self:lock_ref(ref, old, new)
    if lock == nil then return nil, ltrouble end
    return self:finish_ref(lock, ref, old, new, reason, who, head_log)
  end

  --- Locks `ref` with `new` after verifying it is at `old` (or absent when `old` is nil). This is the first half of
  --- [`update_ref`], for callers that must reserve the ref move before making other changes.
  function lock_ref(self, ref: string, old: string?, new: string): (GitLock.Lock) | (nil, Failure)
    if not GitNames.valid_ref(ref) then return refuse("not a ref name: " .. ref) end
    local path = self:ref_path(ref)
    local made, mtrouble = Fs.mkdirs(Fs.dirname(path), DIR_MODE)
    if not made then return nil, mtrouble end
    local lock, ltrouble = GitLock.take(path, new .. "\n")
    if lock == nil then return nil, ltrouble end
    local current, ctrouble = self:ref_value(ref)
    if current == nil then
      lock:drop()
      return nil, ctrouble
    end
    if (if current == false then nil else current end) ~= old then
      lock:drop()
      return refuse(ref .. " moved while committing; nothing was changed")
    end
    return lock
  end

  --- Logs the move locked by [`lock_ref`] and commits it. Releases the lock on both success and failure.
  function finish_ref(self, taken: GitLock.Lock, ref: string, old: string?, new: string, reason: string,
                      who: Git.Person, head_log?: boolean): (true) | (nil, Failure)
    local lock <close> = taken
    -- The reflog is written under the lock, before the ref moves, as git
    -- does: a failure leaves the ref where it was.
    local line = (old or GitNames.ZERO_OID) .. " " .. new .. " " .. GitObjects.format_person(who) .. "\t" ..
      reason:gsub("\n.*", "") .. "\n"
    local logs: {string} = { ref }
    if ref ~= "HEAD" and head_log ~= false then logs = { ref, "HEAD" } end
    local log_all = GitConfig.bool(self.config, "core.logallrefupdates", true)
    for _, name in ipairs(logs) do
      local log_path = (if name == "HEAD" then self.gitdir else self.commondir end) .. "/logs/" .. name
      local present, _ = sys.lstat(log_path)
      if log_all or present ~= nil then
        local dir_ok, dtrouble = Fs.mkdirs(Fs.dirname(log_path), DIR_MODE)
        if not dir_ok then return nil, dtrouble end
        local logged, atrouble = Fs.append(log_path, line, FILE_MODE)
        if not logged then return nil, atrouble end
      end
    end
    return lock:commit()
  end

  function branch(self, name: string, given?: Git.Person): (true) | (nil, Failure)
    local ref, ntrouble = branch_ref(name)
    if ref == nil then return nil, ntrouble end
    local oid, otrouble = self:head()
    if oid == nil then return nil, otrouble end
    if oid == false then return refuse("HEAD has no commit yet to make a branch at") end
    local present, ptrouble = self:ref_value(ref)
    if present == nil then return nil, ptrouble end
    if present ~= false then return refuse("the branch " .. name .. " exists") end
    return self:enter_branch(ref, oid, oid, "HEAD", self:actor(given), function(): (true) | (nil, Failure)
      return true
    end)
  end

  --- Moves HEAD (at `head`) to branch `ref` (at `target`) after `change` updates the files. If `made_from` is set,
  --- creates the branch there first. Both locks are held before `change` runs, so a branch that cannot be created
  --- leaves the files untouched. The branch is created before HEAD's reflog and HEAD are updated, as in git: a
  --- failure there leaves the branch created and HEAD unchanged.
  function enter_branch(self, ref: string, head: string, target: string, made_from: string?, who: Git.Person,
                        change: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
    local from, ftrouble = self:head_ref()
    if from == nil then return nil, ftrouble end
    if made_from ~= nil then
      local room, rtrouble = self:room_for(ref)
      if not room then return nil, rtrouble end
    end
    local taken, ltrouble = GitLock.take(self:ref_path("HEAD"), "ref: " .. ref .. "\n")
    if taken == nil then return nil, ltrouble end
    local head_lock <close> = taken
    local made: GitLock.Lock? = nil
    if made_from ~= nil then
      local lock, rtrouble = self:lock_ref(ref, nil, target)
      if lock == nil then return nil, rtrouble end
      made = lock
    end
    local _ <close> = Defer.new(function()
      if made ~= nil then made:drop() end
    end)
    local changed, ctrouble = change()
    if not changed then return nil, ctrouble end
    if made ~= nil and made_from ~= nil then
      local set, strouble = self:finish_ref(made, ref, nil, target, "branch: Created from " .. made_from, who, false)
      if not set then return nil, strouble end
    end
    local was = if from ~= false then from:gsub("^refs/heads/", "") else head end
    local logs, log_trouble = Fs.mkdirs(self.gitdir .. "/logs", DIR_MODE)
    if not logs then return nil, log_trouble end
    local logged, atrouble = Fs.append(self.gitdir .. "/logs/HEAD", head .. " " .. target .. " " .. GitObjects.format_person(who) ..
        "\tcheckout: moving from " .. was .. " to " .. ref:gsub("^refs/heads/", "") .. "\n", FILE_MODE)
    if not logged then return nil, atrouble end
    return head_lock:commit()
  end

  --- Fails if another worktree has `ref` checked out, since a commit here would leave that worktree's files behind
  --- its HEAD.
  function elsewhere(self, ref: string): (true) | (nil, Failure)
    local listed, trouble = self:worktrees()
    if listed == nil then return nil, trouble end
    -- Maps each worktree's gitdir to its working directory path.
    local places: mut {string:string} = {}
    for _, w in ipairs(listed) do
      places[w.gitdir] = w.path or w.gitdir
    end
    -- A bare repository's HEAD has no files.
    if not GitConfig.bool(self.config, "core.bare", false) then
      places[self.commondir] = Fs.dirname(self.commondir)
    end
    local own, _ = Fs.absolute(self.gitdir)
    for dir, place in pairs(places) do
      local at, _ = Fs.absolute(dir)
      if at ~= own then
        local head, _ = read_small(dir .. "/HEAD")
        if head ~= nil and head:gsub("%s+$", "") == "ref: " .. ref then
          return refuse("the branch " .. ref:gsub("^refs/heads/", "") .. " is checked out in another worktree, " .. place)
        end
      end
    end
    return true
  end

  --- Fails if `ref` conflicts with an existing ref (git does not allow both `a` and `a/b`). Removes any empty
  --- directory left behind by a deleted `a/b`.
  function room_for(self, ref: string): (true) | (nil, Failure)
    local beneath, trouble = self:refs_under(ref .. "/")
    if beneath == nil then return nil, trouble end
    local other = beneath[1]
    local above = ref:match("^(refs/[^/]+/.+)/[^/]+$")
    while other == nil and above ~= nil do
      local value, vtrouble = self:ref_value(above)
      if value == nil then return nil, vtrouble end
      if value ~= false then other = above end
      above = above:match("^(refs/[^/]+/.+)/[^/]+$")
    end
    if other ~= nil then
      return refuse(ref:gsub("^refs/heads/", "") .. " cannot be a branch beside " .. other:gsub("^refs/heads/", ""))
    end
    for _, path in ipairs({ self:ref_path(ref), self.commondir .. "/logs/" .. ref }) do
      local there, _ = sys.lstat(path)
      if there ~= nil and there.kind == "dir" then
        local gone, gtrouble = GitFiles.remove_empty(path)
        if not gone then return nil, gtrouble end
      end
    end
    return true
  end

  function switch(self, name: string, given?: Git.Person): (true) | (nil, Failure)
    local ref, ntrouble = branch_ref(name)
    if ref == nil then return nil, ntrouble end
    local from, ftrouble = self:head_ref()
    if from == nil then return nil, ftrouble end
    if from == ref then return true end
    local free, mtrouble = self:midway()
    if not free then return nil, mtrouble end
    local alone, etrouble = self:elsewhere(ref)
    if not alone then return nil, etrouble end
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    if head == false then return refuse("HEAD has no commit yet to switch from") end
    local target, ttrouble = self:resolve_ref(ref)
    if target == nil then return nil, ttrouble end
    local made_from: string? = nil
    if target == false then
      local tracked, trtrouble = self:resolve_ref("refs/remotes/origin/" .. name)
      if tracked == nil then return nil, trtrouble end
      if tracked == false then
        return refuse("no branch " .. name .. ", here or fetched from origin")
      end
      target = tracked
      made_from = "origin/" .. name
    end
    local old, otrouble = self:files(head)
    if old == nil then return nil, otrouble end
    local new, fitrouble = self:files(target)
    if new == nil then return nil, fitrouble end
    local entered, entrouble = self:enter_branch(ref, head, target, made_from, self:actor(given),
      function(): (true) | (nil, Failure) return self:change_files(old, new, "switch") end)
    if not entered then return nil, entrouble end
    if made_from == nil or GitConfig.first(self.config, "branch." .. name .. ".merge") ~= nil then
      return true
    end
    local up, uptrouble = GitConfig.change(self.commondir .. "/config", function(text: string): string
      return text .. GitConfig.upstream(name)
    end)
    if not up then
      return nil, Failure.within(uptrouble, "git: on " .. name .. ", but its upstream was not written")
    end
    return true
  end

  --- Holds the index lock for the whole commit, as git does, so no `git add` can change the index between writing the
  --- tree and moving HEAD.
  function commit(self, opts: Git.CommitOptions): (string) | (nil, Failure)
    local taken, ltrouble = GitLock.take(self:index_path(), "")
    if taken == nil then return nil, ltrouble end
    local _ <close> = taken
    return self:commit_held(opts)
  end

  --- Fails during an in-progress git operation that ends with its own commit (with two parents or another author).
  function midway(self): (true) | (nil, Failure)
    for name, what in pairs({ MERGE_HEAD = "merge", CHERRY_PICK_HEAD = "cherry-pick", REVERT_HEAD = "revert" }) do
      local there, _ = sys.lstat(self.gitdir .. "/" .. name)
      if there ~= nil then
        return refuse("git is in the middle of a " .. what .. ": end it with git, or drop it with `git " .. what .. " --abort`")
      end
    end
    return true
  end

  function commit_held(self, opts: Git.CommitOptions): (string) | (nil, Failure)
    if opts.message:gsub("%s", "") == "" then return refuse("an empty commit message") end
    local free, mtrouble = self:midway()
    if not free then return nil, mtrouble end
    local ref, rtrouble = self:head_ref()
    if ref == nil then return nil, rtrouble end
    local target = if ref ~= false then ref else "HEAD" end
    local parent, ptrouble = self:resolve_ref(target)
    if parent == nil then return nil, ptrouble end
    local tree, ttrouble = self:write_tree()
    if tree == nil then return nil, ttrouble end
    local parent_oid: string? = if parent ~= false then parent else nil end
    if parent_oid ~= nil and opts.allow_empty ~= true then
      local pc, pctrouble = self:commit_info(parent_oid)
      if pc == nil then return nil, pctrouble end
      if pc.tree == tree then return refuse("nothing to commit: the index matches HEAD") end
    end
    local author = opts.author
    if author == nil then
      local a, atrouble = self:identity("author")
      if a == nil then return nil, atrouble end
      author = a
    end
    local committer = opts.committer
    if committer == nil then
      local c, ctrouble = self:identity("committer")
      if c == nil then return nil, ctrouble end
      committer = c
    end
    for _, who in ipairs({ author, committer }) do
      if (who.name .. who.email):find("[<>\n%z]") ~= nil or who.name == "" then
        return refuse("an identity may not hold <, >, a newline or a NUL: " .. who.name .. " <" .. who.email .. ">")
      end
      if who.tz:find("^[%+%-]%d%d%d%d$") == nil or who.time < 0 then
        return refuse("an identity's time must be seconds and a +hhmm zone: " .. who.tz)
      end
    end
    local message = opts.message
    if message:find("%z") ~= nil then return refuse("a commit message may not hold a NUL") end
    local oid, wtrouble = self:commit_object(tree, if parent_oid ~= nil then { parent_oid } else {} end, author, committer,
      message)
    if oid == nil then return nil, wtrouble end
    local reason = (if parent_oid == nil then "commit (initial): " else "commit: " end) .. message
    local ok, utrouble = self:update_ref(target, parent_oid, oid, reason, committer)
    if not ok then return nil, utrouble end
    return oid
  end

  ----------------------------------------------------------------
  -- push
  ----------------------------------------------------------------

  function remote_url(self, name: string): string?
    local push = GitConfig.get(self.config, "remote." .. name .. ".pushurl")
    if push ~= nil then return GitConfig.rewrite_url(self.config, push, "insteadof") end
    local url = GitConfig.first(self.config, "remote." .. name .. ".url")
    if url == nil then return nil end
    local pushed = GitConfig.rewrite_url(self.config, url, "pushinsteadof")
    if pushed ~= url then return pushed end
    return GitConfig.rewrite_url(self.config, url, "insteadof")
  end

  function fetch_url(self, name: string): string?
    local url = GitConfig.first(self.config, "remote." .. name .. ".url")
    if url == nil then return nil end
    return GitConfig.rewrite_url(self.config, url, "insteadof")
  end

  --- Returns the commit oids that all refs point to, peeling tags to their target commits.
  function ref_commits(self): ({string}) | (nil, Failure)
    local refs, trouble = self:ref_oids()
    if refs == nil then return nil, trouble end
    local out: mut {string} = {}
    for oid in pairs(refs) do
      local peeled, _ = self:peel(oid)
      if peeled ~= nil then out[#out + 1] = peeled end
    end
    return out
  end

  --- Returns the commits in `oids` (held by the store) whose history misses a commit before a root or `cuts`. History
  --- that a ref reaches is treated as complete. One walk checks all of `oids`.
  function ends_short(self, oids: {string}, cuts: {string:boolean}): ({string:boolean}) | (nil, Failure)
    local short: mut {string:boolean} = {}
    if #oids == 0 then return short end
    local haves, rtrouble = self:ref_commits()
    if haves == nil then return nil, rtrouble end
    local fresh, trouble = self:new_commits(oids, haves, cuts, short)
    if fresh == nil then return nil, trouble end
    -- Parent-to-child links to reach all descendants of each missing commit.
    local children: mut {string: mut {string}} = {}
    for _, c in ipairs(fresh) do
      if cuts[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          local list = children[parent] or {}
          list[#list + 1] = c.oid
          children[parent] = list
        end
      end
    end
    local pending: mut {string} = {}
    for oid in pairs(short) do
      pending[#pending + 1] = oid
    end
    while #pending > 0 do
      for _, child in ipairs(children[table.remove(pending)!] or {}) do
        if short[child] == nil then
          short[child] = true
          pending[#pending + 1] = child
        end
      end
    end
    return short
  end

  --- Returns the commits that `tips` reach and `haves` do not, where each entry is a commit oid. It walks newest
  --- first by committer time, as merge_base does, and stops once every remaining commit is reached from `haves`.
  --- Clock skew or commits in the same second can include a commit `haves` reach, but never drop one they do not. If
  --- `lost` is given, an unreadable commit in the tips' history is added to `lost` and its history is skipped.
  --- Without `lost`, an unreadable commit fails.
  function new_commits(self, tips: {string}, haves: {string}, cuts?: {string:boolean},
                       lost?: mut {string:boolean}): ({Git.Commit}) | (nil, Failure)
    local painted, trouble = self:paint(tips, haves, cuts or self:shallow_set(),
      function(bits: integer): boolean return bits == FIRST end,
      function(oid: string, bits: integer): boolean
        -- History the haves reach that cannot be read ends there, as in git.
        if (bits & SECOND) ~= 0 then return true end
        if lost ~= nil then lost[oid] = true end
        return lost ~= nil
      end)
    if painted == nil then return nil, trouble end
    local out: mut {Git.Commit} = {}
    for oid, c in pairs(painted.commits) do
      if painted.bits[oid] == FIRST then out[#out + 1] = c end
    end
    table.sort(out, function(a: Git.Commit, b: Git.Commit): boolean return a.oid < b.oid end)
    return out
  end

  --- Adds tree `oid` and its contents to `into`. Skips any oid already in `sent`, and any object held under the same
  --- name by a tree in `bases` (trees at the same path). Submodule commits are not in this store and are skipped.
  function tree_objects(self, oid: string, bases: {string}, sent: mut {string:boolean},
                        into: mut {string}): (true) | (nil, Failure)
    if sent[oid] == true then return true end
    for _, base in ipairs(bases) do
      if base == oid then return true end
    end
    sent[oid] = true
    into[#into + 1] = oid
    local entries, trouble = self:tree(oid)
    if entries == nil then return nil, trouble end
    local base_entries: mut {{string:Git.TreeEntry}} = {}
    for _, base in ipairs(bases) do
      local list, btrouble = self:tree(base)
      if list == nil then return nil, btrouble end
      local by_name: mut {string:Git.TreeEntry} = {}
      for _, e in ipairs(list) do
        by_name[e.name] = e
      end
      base_entries[#base_entries + 1] = by_name
    end
    for _, e in ipairs(entries) do
      if e.mode ~= "160000" and sent[e.oid] == nil then
        local same = false
        local subs: mut {string} = {}
        for _, by_name in ipairs(base_entries) do
          local be = by_name[e.name]
          if be ~= nil then
            if be.oid == e.oid then
              same = true
            elseif GitObjects.is_tree_mode(be.mode) then
              subs[#subs + 1] = be.oid
            end
          end
        end
        if same then
          -- the base holds it, and so does the remote
        elseif GitObjects.is_tree_mode(e.mode) then
          local ok, strouble = self:tree_objects(e.oid, subs, sent, into)
          if ok == nil then return nil, strouble end
        else
          sent[e.oid] = true
          into[#into + 1] = e.oid
        end
      end
    end
    return true
  end

  function pack(self, tips: {string}, haves: {string}): (string, integer) | (nil, Failure)
    local parts, count = self:pack_parts(tips, haves)
    if parts == nil then return nil, count end
    return table.concat(parts), count
  end

  --- Returns the object oids that [`pack`] writes, in pack order: each commit, then the trees and blobs it
  --- introduces.
  function pack_oids(self, tips: {string}, haves: {string}): ({string}) | (nil, Failure)
    local tip_commits: mut {string} = {}
    for _, spec in ipairs(tips) do
      local oid, trouble = self:rev(spec)
      if oid == nil then return nil, trouble end
      local peeled, ptrouble = self:peel(oid)
      if peeled == nil then return nil, ptrouble end
      if peeled ~= oid then return refuse("pack takes commits, and " .. spec .. " is a tag") end
      tip_commits[#tip_commits + 1] = peeled
    end
    local have_commits: mut {string} = {}
    for _, oid in ipairs(haves) do
      local peeled, trouble = self:peel(oid)
      if peeled == nil then return nil, trouble end
      have_commits[#have_commits + 1] = peeled
    end
    local commits, wtrouble = self:new_commits(tip_commits, have_commits)
    if commits == nil then return nil, wtrouble end
    local shallow = self:shallow_set()
    local sent: mut {string:boolean} = {}
    local oids: mut {string} = {}
    for _, c in ipairs(commits) do
      sent[c.oid] = true
      oids[#oids + 1] = c.oid
      local bases: mut {string} = {}
      if shallow[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          local pc, trouble = self:commit_info(parent)
          if pc == nil then return nil, trouble end
          bases[#bases + 1] = pc.tree
        end
      end
      local ok, trouble = self:tree_objects(c.tree, bases, sent, oids)
      if ok == nil then return nil, trouble end
    end
    return oids
  end

  --- Returns the output of [`pack`] as parts to join, so a push joins them once with what it sends first.
  function pack_parts(self, tips: {string}, haves: {string}): ({string}, integer) | (nil, Failure)
    local oids, otrouble = self:pack_oids(tips, haves)
    if oids == nil then return nil, otrouble end
    -- Maps each object to its pack location and each location to its object, so packed entries can be reused as
    -- stored.
    local places: mut {string:GitPack.Stored} = {}
    local at_place: mut {string:string} = {}
    for _, oid in ipairs(oids) do
      local stored = self:find_packed(oid)
      if stored ~= false then
        places[oid] = stored
        at_place[GitPack.place_key(stored.pack, stored.offset)] = oid
      end
    end
    local parts: mut {string} = { GitPack.pack_header(#oids) }
    -- Caches whether the entry at an oid's location is actually that object. A damaged pack or index can point to
    -- another object.
    local sound: mut {string:boolean} = {}
    local function is_sound(oid: string, stored: GitPack.Stored): boolean
      local known = sound[oid]
      if known ~= nil then return known end
      local found, _ = self:read_packed(stored.pack, stored.offset, 0)
      local named: string? = nil
      if found ~= nil then named = (GitNames.oid_of(found.kind, found.data)) end
      sound[oid] = named == oid
      return named == oid
    end
    --- Appends `oid` as stored in its pack, or returns false without adding anything. A delta is reused only if its
    --- base is also sent from an earlier position in the same pack. This prevents cycles even if a damaged pack has
    --- cyclic deltas.
    local function reused(oid: string): boolean
      local stored = places[oid]
      if stored == nil then return false end
      local entry, raw = self:pack_entry(stored.pack, stored.offset)
      if entry == nil then return false end
      local base: string? = nil
      local base_offset, base_oid = entry.base_offset, entry.base_oid
      if base_offset ~= nil then
        base = at_place[GitPack.place_key(stored.pack, base_offset)]
      elseif base_oid ~= nil then
        local there = places[base_oid]
        if there ~= nil and there.pack == stored.pack and there.offset < stored.offset then
          base = base_oid
        end
      end
      if base == nil and GitObjects.KINDS[entry.code] == nil then return false end
      -- Unsound entries are not reused. The object may be intact elsewhere.
      if not is_sound(oid, stored) then return false end
      if base ~= nil and not is_sound(base, places[base]!) then return false end
      local head = if base ~= nil then GitPack.pack_entry_header(7, entry.size) .. GitNames.raw_of(base)
        else GitPack.pack_entry_header(entry.code, entry.size) end
      parts[#parts + 1] = head
      parts[#parts + 1] = raw:sub(entry.length + 1)
      return true
    end
    for _, oid in ipairs(oids) do
      if not reused(oid) then
        local object, trouble = self:read(oid)
        if object == nil then return nil, trouble end
        local entry, ctrouble = GitPack.whole_entry(object.kind, object.data)
        if entry == nil then return nil, ctrouble end
        parts[#parts + 1] = entry
      end
    end
    local sum, strouble = GitPack.end_pack(parts)
    if sum == nil then return nil, strouble end
    return parts, #oids
  end

  function push(self, url: string, updates: {Git.Update}, opts: Git.PushOptions): (true) | (nil, Failure)
    local named: mut {Git.Update} = {}
    for _, u in ipairs(updates) do
      local new, ntrouble = self:rev(u.new)
      if new == nil then return nil, ntrouble end
      local peeled, ptrouble = self:peel(new)
      if peeled == nil then return nil, ptrouble end
      if peeled ~= new then return refuse("push sends commits, and " .. u.new .. " is a tag") end
      named[#named + 1] = { ref = u.ref, new = new, old = u.old }
    end
    local settled, why = GitRemote.settle_push(url, named, opts)
    if settled == nil then return nil, why end
    if #settled.commands == 0 then return true end
    local haves: mut {string} = {}
    local _ = self:forget_moved_packs()
    for _, oid in ipairs(settled.there) do
      if self:holds(oid) then
        local peeled, _ = self:peel(oid)
        if peeled ~= nil then haves[#haves + 1] = peeled end
      end
    end
    local carrier = settled.remote.carrier
    if carrier ~= nil then
      local oids, otrouble = self:pack_oids(settled.tips, haves)
      if oids == nil then return nil, otrouble end
      local update = settled.moved[1]!
      return carrier:send(self, oids, update)
    end
    local data, ptrouble = self:pack_parts(settled.tips, haves)
    if data == nil then return nil, ptrouble end
    return GitRemote.send_push(url, settled, data)
  end

  function index_pack(self, pack: string, limits?: Git.PackLimits): (integer) | (nil, Failure)
    return self:keep_pack(pack, 1, limits)
  end

  --- Indexes the pack from byte `first` to the end of `bytes`, like [`index_pack`], so `fetch` can keep a pack after
  --- leading lines without copying. Besides `bytes`, it holds at most KEEP_INFLATED of entries from the first pass
  --- and one chain's bases. Any entry past that limit is inflated again when resolved.
  function keep_pack(self, bytes: string, first: integer, limits?: Git.PackLimits): (integer) | (nil, Failure)
    return self:keep_pack_bytes(Fs.positional_string(bytes), first, limits)
  end

  --- Indexes the pack in `pack` starting at byte `first`, like [`keep_pack`]. When `pack` is a file, it reads one
  --- window at a time instead of holding the whole pack in memory. A pack placed in the store is never removed,
  --- because another process may have kept the same pack and moved its refs to it.
  function keep_pack_bytes(self, pack: Fs.Positional, first: integer, limits?: Git.PackLimits,
                           steps?: KeepSteps): (integer) | (nil, Failure)
    local kept, trouble = self:keep_pack_from(pack, first, limits, steps)
    local failed = pack.failed()
    if failed ~= nil then return nil, failed end
    if kept == nil then return nil, trouble end
    return kept
  end

  function keep_pack_from(self, pack: Fs.Positional, first: integer, limits?: Git.PackLimits,
                          steps?: KeepSteps): (integer) | (nil, Failure)
    local given: Git.PackLimits = limits or {}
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
    local shallow = self:shallow_set()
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
    local function resolve(i: integer, kind: Git.Kind, data: string, depth: integer): (true) | (nil, Failure)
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
      if by_oid[oid] == nil and not self:has(oid) then absent[#absent + 1] = oid end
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
      local settled, strouble = steps.settle(function(oid: string): Git.Kind?
        local i = by_oid[oid]
        return if i ~= nil then entries[i]!.kind else nil end
      end, stored(roots), stored(trees))
      if not settled then return nil, strouble end
    end
    local stored, ptrouble = self:store_pack(checksum, objects, function(file: Fs.Staged): (true) | (nil, Failure)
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

  --- Writes the pack produced by `fill` to the store, followed by its index for `objects`. Both files are synced to
  --- storage before this returns. Returns false without writing if the store already holds the pack with this
  --- checksum and the matching index. Rewrites the pack if the existing one has a different index, is truncated, or
  --- has only an index, because its objects are unreachable.
  function store_pack(self, checksum: string, objects: {PackIndex.Object},
                      fill: function(Fs.Staged): (true) | (nil, Failure)): (boolean) | (nil, Failure)
    local dir = self.object_dirs[1]! .. "/pack"
    local made, mtrouble = Fs.mkdirs(dir, DIR_MODE)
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

  --- Returns the sorted full names of all loose and packed refs beneath `prefix` (`refs/remotes/origin/`).
  function refs_under(self, prefix: string): ({string}) | (nil, Failure)
    local names: mut {string:boolean} = {}
    local top = self.commondir .. "/" .. prefix
    local loose, ltrouble = Fs.walk(top)
    if loose == nil then
      if ltrouble.errno ~= sys.ENOENT and ltrouble.errno ~= sys.ENOTDIR then
        return nil, ltrouble
      end
    end
    for _, path in ipairs(loose or {}) do
      if path:sub(-5) ~= ".lock" and GitNames.valid_ref(prefix .. path) then
        names[prefix .. path] = true
      end
    end
    local packed, ptrouble = self:packed_refs()
    if packed == nil then return nil, ptrouble end
    for name in pairs(packed) do
      if name:sub(1, #prefix) == prefix and GitNames.valid_ref(name) then names[name] = true end
    end
    local out: mut {string} = {}
    for name in pairs(names) do
      out[#out + 1] = name
    end
    table.sort(out)
    return out
  end

  --- Removes `ref` (loose and packed) and its reflog, as `git update-ref -d` does. Fails if `ref` is not at `old`.
  --- Holds both the ref lock and the packed-refs lock.
  function delete_ref(self, ref: string, old: string): (true) | (nil, Failure)
    local taken, ltrouble = self:lock_ref(ref, old, old)
    if taken == nil then return nil, ltrouble end
    local lock <close> = taken
    local packed_path = self.commondir .. "/packed-refs"
    local ptaken, pltrouble = GitLock.take(packed_path, "")
    if ptaken == nil then return nil, pltrouble end
    local plock <close> = ptaken
    local packed, ptrouble = self:packed_text()
    if packed == nil then return nil, ptrouble end
    local kept: mut {string} = {}
    local dropped = false
    local skip_peel = false
    for line in packed:gmatch("[^\n]*\n?") do
      local _, name = line:match("^(%x+) ([^\n]+)")
      if name == ref then
        dropped, skip_peel = true, true
      else
        if not (skip_peel and line:sub(1, 1) == "^") then kept[#kept + 1] = line end
        skip_peel = false
      end
    end
    if dropped then
      local wrote, wtrouble = plock:write(table.concat(kept))
      if not wrote then return nil, wtrouble end
      local ok, ctrouble = plock:commit()
      if not ok then return nil, ctrouble end
    end
    plock:drop()
    local removed, rtrouble = Fs.remove(self:ref_path(ref))
    if removed then removed, rtrouble = Fs.sync_dir(Fs.dirname(self:ref_path(ref))) end
    if not removed and rtrouble.errno ~= sys.ENOENT then return nil, rtrouble end
    local _, _ = Fs.remove(self.commondir .. "/logs/" .. ref)
    lock:drop()
    -- Directories the ref and its log leave empty go too, up to refs/
    -- and logs/refs/, so a ref of that name can be made later.
    for _, top in ipairs({ self.commondir .. "/", self.commondir .. "/logs/" }) do
      local dir = Fs.dirname(ref)
      while dir:find("/", 1, true) ~= nil do
        local gone, _ = sys.rmdir(top .. dir)
        if not gone then break end
        dir = Fs.dirname(dir)
      end
    end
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

  --- Returns the set of object oids that refs in the store point to, including HEAD.
  function ref_oids(self): ({string:boolean}) | (nil, Failure)
    local out: mut {string:boolean} = {}
    local at, _ = self:head()
    if at ~= nil and at ~= false then out[at] = true end
    local names, ntrouble = self:refs_under("refs/")
    if names == nil then return nil, ntrouble end
    local packed, ptrouble = self:packed_refs()
    if packed == nil then return nil, ptrouble end
    for _, name in ipairs(names) do
      -- A loose ref stands before a packed one. A symbolic one names a ref
      -- that is listed too.
      local text, trouble = Fs.read(self.commondir .. "/" .. name)
      if text == nil and trouble.errno ~= sys.ENOENT and trouble.errno ~= sys.ENOTDIR and trouble.errno ~= sys.EISDIR then
        return nil, trouble
      end
      local oid = if text ~= nil then (text:gsub("%s+$", "")) else packed[name] end
      if oid ~= nil and GitNames.is_oid(oid) then out[oid] = true end
    end
    return out
  end

  --- Returns true if the store holds everything reachable from `roots` and `trees`, like git's check_connected before
  --- a ref update. Otherwise returns a failure naming the first missing object. Anything reached by an existing ref
  --- is treated as complete even if part of it is missing, so the walk stops there. History also stops at `cuts`.
  --- `roots` can be any object kind, and `trees` are trees.
  ---
  --- The trees of commits where new history meets an existing ref are read first, stopping at any tree in `trees`.
  --- Because a pack omits trees shared with those commits, the walk mainly reads what changed.
  function reaches_whole(self, roots: {string}, trees: {string}, cuts: {string:boolean}): (true) | (nil, Failure)
    if #roots == 0 and #trees == 0 then return true end
    local refs, rtrouble = self:ref_oids()
    if refs == nil then return nil, rtrouble end
    -- Trees not known to be whole, and how many.
    local open: mut {string:boolean} = {}
    local left = 0
    local function unproven(tree: string)
      if open[tree] == nil then
        open[tree] = true
        left = left + 1
      end
    end
    for _, tree in ipairs(trees) do
      unproven(tree)
    end
    -- Commits no ref is at, and those a ref reaches.
    local commits: mut {string} = {}
    local edge: mut {string} = {}
    local pending: mut {string} = table.move(roots, 1, #roots, 1, {})
    local seen: mut {string:boolean} = {}
    while #pending > 0 do
      local oid = table.remove(pending)!
      if seen[oid] == nil then
        seen[oid] = true
        if refs[oid] == true then
          edge[#edge + 1] = oid
        else
          local object, trouble = self:read(oid)
          if object == nil then return nil, trouble end
          if object.kind == "commit" then
            commits[#commits + 1] = oid
          elseif object.kind == "tree" then
            unproven(oid)
          elseif object.kind == "tag" then
            local target = object.data:match("^object (%x+)\n")
            if target == nil then return refuse("tag " .. oid .. " is malformed") end
            pending[#pending + 1] = target
          end
        end
      end
    end
    if #commits > 0 then
      local haves, htrouble = self:ref_commits()
      if haves == nil then return nil, htrouble end
      local fresh, ftrouble = self:new_commits(commits, haves, cuts)
      if fresh == nil then return nil, ftrouble end
      local is_fresh: mut {string:boolean} = {}
      for _, c in ipairs(fresh) do
        is_fresh[c.oid] = true
      end
      for _, oid in ipairs(commits) do
        if is_fresh[oid] == nil then edge[#edge + 1] = oid end
      end
      for _, c in ipairs(fresh) do
        unproven(c.tree)
        if cuts[c.oid] == nil then
          for _, parent in ipairs(c.parents) do
            if is_fresh[parent] == nil then edge[#edge + 1] = parent end
          end
        end
      end
    end
    local known: mut {string:boolean} = {}
    for _, oid in ipairs(edge) do
      if left == 0 then return true end
      local peeled, _ = self:peel(oid)
      local c = if peeled ~= nil then (self:commit_info(peeled)) else nil end
      local stack: mut {string} = if c ~= nil then { c.tree } else {} end
      while left > 0 and #stack > 0 do
        local tree = table.remove(stack)!
        if known[tree] == nil then
          known[tree] = true
          if open[tree] == true then
            open[tree] = nil
            left = left - 1
          else
            local entries, _ = self:tree(tree)
            for _, e in ipairs(entries or {}) do
              if GitObjects.is_tree_mode(e.mode) then
                stack[#stack + 1] = e.oid
              elseif e.mode ~= "160000" then
                known[e.oid] = true
              end
            end
          end
        end
      end
    end
    local stack: mut {string} = {}
    for tree in pairs(open) do
      stack[#stack + 1] = tree
    end
    while #stack > 0 do
      local tree = table.remove(stack)!
      if known[tree] == nil then
        known[tree] = true
        local entries, trouble = self:tree(tree)
        if entries == nil then return nil, trouble end
        for _, e in ipairs(entries) do
          if GitObjects.is_tree_mode(e.mode) then
            stack[#stack + 1] = e.oid
          elseif e.mode ~= "160000" and known[e.oid] == nil then
            if not self:has(e.oid) then
              return refuse("object " .. e.oid .. " is not in the store")
            end
            known[e.oid] = true
          end
        end
      end
    end
    return true
  end

  --- Fetches the objects missing from the store for what `asking` found, and stores them once every tip's reachable
  --- objects are present. On the first pass, any commit already in the store is assumed to have its full history. If
  --- one does not, nothing is stored and the fetch retries with `again` set, treating only what refs reach as
  --- complete.
  function bring(self, asking: Asking, opts: Git.FetchOptions, again?: boolean): (Brought) | (nil, Failure)
    local url, r, ad, found, order = asking.remote.url, asking.remote, asking.ad, asking.found, asking.order
    local depth, remote = opts.depth, opts.remote
    local _ = self:forget_moved_packs()
    local reached: {string:boolean}? = nil
    if again == true then
      local refs, rtrouble = self:ref_oids()
      if refs == nil then return nil, rtrouble end
      reached = refs
    end
    local wants: mut {string} = {}
    local wanted: mut {string:boolean} = {}
    for _, name in ipairs(order) do
      local oid = found[name]!
      -- Deepening asks again for what the store has: its cut moves.
      local taken = self:holds(oid) and (reached == nil or reached[oid] == true)
      if wanted[oid] == nil and (depth ~= nil or not taken) then
        wanted[oid] = true
        wants[#wants + 1] = oid
      end
    end
    if #wants == 0 then
      self.shallow_cache = nil
      local whole, wtrouble = self:reaches_whole(wanted_tips(order, found), {}, self:shallow_set())
      if whole then return { objects = 0 } end
      if again ~= true then return self:bring(asking, opts, true) end
      return nil, wtrouble
    end
    -- What the store has that the remote may share: HEAD, the tracking
    -- and local branches of each ref asked for, and each ref the remote
    -- has that the store holds too.
    local haves: mut {string} = {}
    local had: mut {string:boolean} = {}
    local function have(oid: string?)
      if oid == nil then return end
      if had[oid] == true or not self:holds(oid) then return end
      local peeled, _ = self:peel(oid)
      if peeled == nil then return end
      if had[peeled] == true then return end
      had[oid] = true
      had[peeled] = true
      haves[#haves + 1] = peeled
    end
    local mine, _ = self:head()
    if mine ~= nil and mine ~= false then have(mine) end
    for _, ref in ipairs(order) do
      local branch = (if ref == "HEAD" then asking.head or "" else ref end):match("^refs/heads/(.+)$")
      if branch ~= nil then
        for _, local_ref in ipairs({ "refs/heads/" .. branch, "refs/remotes/" .. (remote or "origin") .. "/" .. branch }) do
          local oid, _ = self:resolve_ref(local_ref)
          if oid is string then have(oid) end
        end
      end
    end
    for _, name in ipairs(asking.names) do
      if #haves >= 256 then break end
      local oid = ad.refs[name]!
      if reached == nil or reached[oid] == true then have(oid) end
    end
    local caps = "ofs-delta agent=git/cosmic"
    -- Read again, as another process may have cut or deepened the history.
    self.shallow_cache = nil
    local shallow = self:shallow_set()
    local cuts: mut {string} = {}
    for oid in pairs(shallow) do
      cuts[#cuts + 1] = oid
    end
    table.sort(cuts)
    if #cuts > 0 or depth ~= nil then
      if ad.caps["shallow"] == nil then
        return refuse(url .. " cannot fetch " .. (if depth ~= nil then "a cut history" else "into a shallow repository" end))
      end
      caps = caps .. " shallow"
    end
    if asking.tags == "follow" and ad.caps["include-tag"] ~= nil then
      caps = caps .. " include-tag"
    end
    local request: mut {string} = { GitRemote.pkt("want " .. wants[1]! .. " " .. caps .. "\n") }
    for i = 2, #wants do
      request[#request + 1] = GitRemote.pkt("want " .. wants[i]! .. "\n")
    end
    for _, oid in ipairs(cuts) do
      request[#request + 1] = GitRemote.pkt("shallow " .. oid .. "\n")
    end
    if depth ~= nil then
      request[#request + 1] = GitRemote.pkt("deepen " .. tostring(depth) .. "\n")
    end
    request[#request + 1] = "0000"
    for _, oid in ipairs(haves) do
      request[#request + 1] = GitRemote.pkt("have " .. oid .. "\n")
    end
    do
      local v = GitRemote.pkt("done\n")
      request[#request + 1] = v
    end
    local packs = self.object_dirs[1]! .. "/pack"
    local made, mtrouble = Fs.mkdirs(packs, DIR_MODE)
    if not made then return nil, mtrouble end
    local asked = table.concat(request)
    local function answer(): (GitRemote.RemoteReply) | (nil, Failure)
      local carrier = r.carrier
      if carrier == nil then
        return GitRemote.exchange(r, "/git-upload-pack", MAX_FETCH, asked,
          "application/x-git-upload-pack-request", "application/x-git-upload-pack-result", packs)
      end
      local entries: mut {string} = {}
      local unpacked: Failure? = nil
      local carried, ctrouble = carrier:bring({ wants = wants, depth = depth, cuts = shallow,
        has_history = function(oid: string): boolean
          return self:holds(oid) and (reached == nil or reached[oid] == true)
        end,
        has = function(oid: string): boolean return again ~= true and self:holds(oid) end,
        take = function(kind: Git.Kind, data: string)
          -- The pack stays here, so the fastest level: it is 8% larger, in half the time.
          local entry, etrouble = GitPack.whole_entry(kind, data, 1)
          if entry == nil then
            unpacked = unpacked or etrouble
          else
            entries[#entries + 1] = entry
          end
        end })
      if carried == nil then return nil, ctrouble end
      local failed = unpacked
      if failed ~= nil then return nil, failed end
      local body, btrouble = GitPack.carried_reply(carried, entries)
      if body == nil then return nil, btrouble end
      return { status = 200, body = body, headers = {}, size = #body }
    end
    local sent, strouble = answer()
    if sent == nil then return nil, strouble end
    local reply_file = sent.file
    local _ <close> = Defer.new(function()
      local fd = reply_file
      reply_file = nil
      if fd ~= nil then local _, _ = sys.close(fd) end
    end)
    if sent.status ~= 200 then
      return refuse(url .. " answered the fetch with status " .. tostring(sent.status))
    end
    -- pkt-lines (shallow and unshallow lines, a flush, NAK, ACK), then
    -- the pack.
    local cut_now: mut {string:boolean} = {}
    for oid in pairs(shallow) do
      cut_now[oid] = true
    end
    local unshallowed: mut {string} = {}
    -- Reads the staged file one window at a time so the pack is indexed without copying it into memory.
    local body = Fs.positional_string(sent.body)
    local staged_fd = sent.file
    if staged_fd ~= nil then body = Fs.positional(staged_fd, sent.size, "a fetch's reply") end
    local at = 1
    while body.sub(at, at + 3) ~= "PACK" do
      local failed = body.failed()
      if failed ~= nil then return nil, failed end
      local digits = body.sub(at, at + 3)
      local n = if digits:find("^%x%x%x%x$") ~= nil then math.tointeger(tonumber(digits, 16)) else nil end
      if n == nil or (n ~= 0 and n <= 4) or at + math.max(n, 4) - 1 > body.size then
        return refuse(url .. " sent no pack")
      end
      if n == 0 then
        at = at + 4
      else
        local line = body.sub(at + 4, at + n - 1)
        if line:find("^ERR ") ~= nil then
          return refuse(url .. " refused the fetch: " .. (line:sub(5):gsub("\n$", "")))
        end
        local word, oid = line:match("^(%a+) (%x+)\n?$")
        if word == "shallow" or word == "unshallow" then
          -- A server cuts a history only where it was asked to.
          if depth == nil or oid == nil or not GitNames.is_oid(oid) then
            return refuse(url .. " sent a " .. word .. " line the fetch did not ask for")
          end
          if word == "shallow" then
            cut_now[oid] = true
          else
            cut_now[oid] = nil
            unshallowed[#unshallowed + 1] = oid
          end
        end
        at = at + n
      end
    end
    -- Another process may have kept a pack since the packs were listed.
    self:forget_packs()
    -- A shallow remote's cuts remain cuts here for fetched commits and commits with partial local history. A commit
    -- whose full history is already in the store keeps it, unless another process cut it since.
    self.shallow_cache = nil
    local cut_since = self:shallow_set()
    local held_there: mut {string} = {}
    for _, oid in ipairs(ad.shallow) do
      local c = if cut_since[oid] == nil and self:holds(oid) then (self:commit_info(oid)) else nil end
      local parented = c ~= nil
      if c ~= nil then
        for _, parent in ipairs(c.parents) do
          if not self:holds(parent) then parented = false end
        end
      end
      if parented then held_there[#held_there + 1] = oid else cut_now[oid] = true end
    end
    local short, shtrouble = self:ends_short(held_there, cut_since)
    if short == nil then return nil, shtrouble end
    for _, oid in ipairs(held_there) do
      if short[oid] == true then cut_now[oid] = true end
    end
    -- The pack is validated against the resulting cuts because a cut commit's parents may be missing. Every failure
    -- happens before the pack enters the store. When the cuts change, `shallow` is locked while the pack and its
    -- index are renamed into place, so `git gc` cannot drop a cut whose commit is arriving. A fetch that only brings
    -- back an existing cut without changing `shallow` takes no lock, as in git, and only checks that the cut is
    -- present. If the process dies between renaming the index and committing `shallow`, or if the second fails, the
    -- commit is left uncut without its parents, as in git. [`reaches_whole`] prevents any ref from moving to it.
    if body.size - at + 1 < 32 then return refuse(url .. " sent no pack") end
    local staged_cuts: GitLock.Lock? = nil
    local _ <close> = Defer.new(function()
      self.shallow_cache = nil
      local lock = staged_cuts
      if lock ~= nil then lock:drop() end
    end)
    local added: mut {string} = {}
    local removed: mut {string} = {}
    -- Existing cuts brought again by the pack. Each must still be present.
    local kept: mut {string} = {}
    local arrived: (function(string): Git.Kind?)? = nil
    local partial = false
    local function settle(arriving: function(string): Git.Kind?, roots: {string}, trees: {string}): (true) | (nil, Failure)
      arrived = arriving
      local function held(oid: string): boolean
        return arriving(oid) ~= nil or self:holds(oid)
      end
      for _, oid in ipairs(wants) do
        if not held(oid) then return refuse(url .. " sent a pack without " .. oid) end
      end
      -- An unshallowed commit must have its parents. One in the pack already has them, because a pack referencing an
      -- object absent from both the pack and the store is refused earlier.
      for _, oid in ipairs(unshallowed) do
        local whole = arriving(oid) == "commit" and cut_now[oid] == nil
        if arriving(oid) == nil then
          local c, _ = self:commit_info(oid)
          whole = c ~= nil
          if c ~= nil then
            for _, parent in ipairs(c.parents) do
              if not held(parent) then whole = false end
            end
          end
        end
        if not whole then
          partial = true
          return refuse(url .. " uncut " .. oid .. " but did not send its parents")
        end
      end
      -- Cuts that the store will not hold are not cuts of its history. A cut that is not a commit is refused.
      for oid in pairs(cut_now) do
        if shallow[oid] ~= nil then
          if arriving(oid) ~= nil then kept[#kept + 1] = oid end
        elseif held(oid) then
          local kind = arriving(oid)
          if kind == nil then
            local c, _ = self:read_kind(oid, "commit")
            if c ~= nil then kind = "commit" end
          end
          if kind ~= "commit" then
            return refuse(url .. " cut the history at " .. oid .. ", which is not a commit")
          end
          added[#added + 1] = oid
        end
      end
      for oid in pairs(shallow) do
        if cut_now[oid] == nil then removed[#removed + 1] = oid end
      end
      -- Objects in the pack reference only objects in the pack or the store. The remaining starting points are in the
      -- store: its existing tips, store objects referenced by the pack, and the parents of commits uncut there. The
      -- walk stops at the old cuts too, because refs reach past an old cut only through a commit that this fetch
      -- uncuts.
      local starts: mut {string} = table.move(roots, 1, #roots, 1, {})
      for _, oid in ipairs(wanted_tips(order, found)) do
        if arriving(oid) == nil then starts[#starts + 1] = oid end
      end
      for _, oid in ipairs(unshallowed) do
        if arriving(oid) == nil then
          local c, ctrouble = self:commit_info(oid)
          if c == nil then return nil, ctrouble end
          for _, parent in ipairs(c.parents) do
            if arriving(parent) == nil then starts[#starts + 1] = parent end
          end
        end
      end
      local cuts_seen: mut {string:boolean} = {}
      for _, set in ipairs({ shallow, cut_since, cut_now }) do
        for oid in pairs(set) do
          cuts_seen[oid] = true
        end
      end
      local whole, wtrouble = self:reaches_whole(starts, trees, cuts_seen)
      if not whole then
        partial = true
        return nil, wtrouble
      end
      return true
    end
    local function land(): (true) | (nil, Failure)
      if #added == 0 and #removed == 0 then
        self.shallow_cache = nil
        local gone = lost_cut(self:shallow_set(), kept)
        if gone ~= nil then return nil, gone end
        return true
      end
      local lock, ltrouble = self:stage_shallow(added, removed, kept)
      if lock == nil then return nil, ltrouble end
      staged_cuts = lock
      return true
    end
    self.shallow_cache = cut_now
    local indexed, itrouble = self:keep_pack_bytes(body, at, opts.limits, { settle = settle, land = land, lacks = function()
      partial = true
    end })
    if indexed == nil then
      if partial and again ~= true then return self:bring(asking, opts, true) end
      return nil, itrouble
    end
    local lock = staged_cuts
    if lock ~= nil then
      local cut, ctrouble = self:commit_shallow(lock)
      if not cut then return nil, ctrouble end
    end
    return { objects = indexed, arrived = arrived }
  end

  function fetch(self, url: string, refs: {string}, opts: Git.FetchOptions): (Git.Fetched) | (nil, Failure)
    local r, why_not = GitRemote.of(url, opts, "fetch from that URL")
    if r == nil then return nil, why_not end
    local remote = opts.remote
    if remote ~= nil and not GitNames.valid_ref("refs/remotes/" .. remote .. "/x") then
      return refuse("not a remote name: " .. remote)
    end
    local depth = opts.depth
    if depth ~= nil and (depth < 1 or depth > 0x7fffffff) then
      return refuse("a fetch's depth is from 1 to 2147483647, not " .. tostring(depth))
    end
    local tags: Git.FetchTags = opts.tags or (if remote ~= nil then "follow" else "none" end)
    if opts.prune == true and remote == nil then
      return refuse("opts.prune removes a remote's tracking refs, so it needs opts.remote")
    end
    local asked: {string} = if #refs == 0 then { "HEAD" } else refs end
    for _, ref in ipairs(asked) do
      if ref ~= "HEAD" and ref ~= "refs/heads/*" and not GitNames.is_oid(ref) and
          (ref:find("^refs/") == nil or not GitNames.valid_ref(ref)) then
        return refuse("not a full ref name, refs/heads/* or a commit's full hash: " .. ref)
      end
    end
    local ad, atrouble = GitRemote.advertisement(r, "git-upload-pack")
    if ad == nil then return nil, atrouble end
    -- The remote names its HEAD branch. A value that is not a valid branch name is ignored, because it becomes a path
    -- under refs/.
    local named_head = ad.symrefs["HEAD"]
    local head: string? = nil
    if named_head ~= nil and named_head:find("^refs/heads/.") ~= nil and GitNames.valid_ref(named_head) then
      head = named_head
    end
    -- Sorted list of refs the remote advertises, excluding peeled tags (`^{}`).
    local names: mut {string} = {}
    local advertised_oids: mut {string:boolean} = {}
    for name, oid in pairs(ad.refs) do
      if name == "HEAD" or GitNames.valid_ref(name) then
        advertised_oids[oid] = true
        names[#names + 1] = name
      end
    end
    table.sort(names)
    local found: mut {string:string} = {}
    local order: mut {string} = {}
    local function take(name: string, oid: string)
      if found[name] == nil then
        found[name] = oid
        order[#order + 1] = name
      end
    end
    local by_hash = ad.caps["allow-reachable-sha1-in-want"] == true or ad.caps["allow-any-sha1-in-want"] == true or
      ad.caps["allow-tip-sha1-in-want"] == true
    local branches_asked = false
    for _, ref in ipairs(asked) do
      if ref == "refs/heads/*" then
        branches_asked = true
        for _, name in ipairs(names) do
          -- A branch named HEAD would be stored where the remote's HEAD is.
          if name:find("^refs/heads/.") ~= nil and name ~= "refs/heads/HEAD" then
            take(name, ad.refs[name]!)
          end
        end
      elseif GitNames.is_oid(ref) then
        if advertised_oids[ref] == nil and not by_hash then
          return refuse(url .. " serves no commit by its hash alone, and advertises no ref at " .. ref)
        end
        take(ref, ref)
      else
        local oid = ad.refs[ref]
        if oid == nil then return refuse(ref .. " is not on " .. url) end
        take(ref, oid)
      end
    end
    if tags == "all" then
      for _, name in ipairs(names) do
        if name:find("^refs/tags/.") ~= nil then take(name, ad.refs[name]!) end
      end
    end
    local asking: Asking = { remote = r, ad = ad, found = found, order = order, names = names, head = head, tags = tags }
    local brought, btrouble = self:bring(asking, opts)
    if brought == nil then return nil, btrouble end
    local arrived = brought.arrived
    local who = self:actor()
    local pruned: mut {string} = {}
    if remote ~= nil then
      -- A branch must point to a commit. Refuse before moving any ref if the remote points one elsewhere.
      for _, ref in ipairs(order) do
        if (if ref == "HEAD" then head or "" else ref end):find("^refs/heads/") ~= nil then
          local c, ctrouble = self:read_kind(found[ref]!, "commit")
          if c == nil then
            return nil, Failure.within(ctrouble, "git: " .. url .. " names " .. ref .. " at no commit")
          end
        end
      end
      -- Prune removed branches first, as git does. A branch renamed to a name that held a directory (feature/x to
      -- feature) needs the old directory gone first.
      if opts.prune == true and branches_asked then
        local prefix = "refs/remotes/" .. remote .. "/"
        local tracked, ttrouble = self:refs_under(prefix)
        if tracked == nil then return nil, ttrouble end
        for _, tracking in ipairs(tracked) do
          local branch = tracking:sub(#prefix + 1)
          if branch ~= "HEAD" and ad.refs["refs/heads/" .. branch] == nil then
            local current, ctrouble = self:ref_value(tracking)
            if current == nil then return nil, ctrouble end
            if current is string and GitNames.is_oid(current) then
              local gone, gtrouble = self:delete_ref(tracking, current)
              if not gone then return nil, gtrouble end
              pruned[#pruned + 1] = tracking
            end
          end
        end
      end
      for _, ref in ipairs(order) do
        local branch = (if ref == "HEAD" then head or "" else ref end):match("^refs/heads/(.+)$")
        if branch ~= nil then
          local tracking = "refs/remotes/" .. remote .. "/" .. branch
          local current, ctrouble = self:ref_value(tracking)
          if current == nil then return nil, ctrouble end
          local old: string? = if current is string and GitNames.is_oid(current) then current else nil end
          if old ~= found[ref] then
            local moved, mtrouble = self:update_ref(tracking, old, found[ref]!,
              "fetch: " .. (if old == nil then "storing head" else "forced-update" end), who, false)
            if not moved then return nil, mtrouble end
          end
        end
      end
    end
    -- Store tags that were requested, or remote tags pointing to objects the store now holds. Never move an existing
    -- tag.
    local set_tags: mut {string:string} = {}
    local held: mut {string} = {}
    local new_tags: mut {string} = {}
    -- Tag targets already known to be complete, and those the store already had.
    local proven: mut {string:boolean} = {}
    local followed: mut {string} = {}
    if tags ~= "none" then
      for _, name in ipairs(names) do
        local oid = ad.refs[name]!
        if name:find("^refs/tags/.") ~= nil and (found[name] ~= nil or (tags == "follow" and self:holds(oid))) then
          local current, ctrouble = self:ref_value(name)
          if current == nil then return nil, ctrouble end
          if current == false then
            if self:holds(oid) then
              new_tags[#new_tags + 1] = name
              -- Objects requested in this fetch were already verified as complete before any ref moved.
              if found[name] ~= nil or (arrived ~= nil and arrived(oid) ~= nil) then
                proven[oid] = true
              else
                followed[#followed + 1] = oid
              end
            end
          elseif current ~= oid then
            held[#held + 1] = name
          end
        end
      end
    end
    -- Check all followed tags in one walk, because the remote controls how many there are.
    local follow = self:reaches_whole(followed, {}, self:shallow_set()) == true
    for _, name in ipairs(new_tags) do
      local oid = ad.refs[name]!
      if follow or proven[oid] == true then
        local moved, mtrouble = self:update_ref(name, nil, oid, "fetch: storing head", who, false)
        if not moved then return nil, mtrouble end
        set_tags[name] = oid
      end
    end
    return { refs = found, head = head, objects = brought.objects, tags = set_tags, held = held, pruned = pruned }
  end

  function fast_forward(self, rev: string, given?: Git.Person): (string) | (nil, Failure)
    local target, ttrouble = self:commit_at(rev)
    if target == nil then return nil, ttrouble end
    local commit, ctrouble = self:commit_info(target)
    if commit == nil then return nil, ctrouble end
    local ref, rtrouble = self:head_ref()
    if ref == nil then return nil, rtrouble end
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    if head == target then return target end
    if head ~= false then
      local common, mtrouble = self:merge_base(head, target)
      if common == nil then return nil, mtrouble end
      if common ~= head then return refuse(rev .. " is not ahead of HEAD: not a fast-forward") end
    end
    local old: {string:Git.TreeEntry} = {}
    if head ~= false then
      local files, ftrouble = self:files(head)
      if files == nil then return nil, ftrouble end
      old = files
    end
    local new, ntrouble = self:files(target)
    if new == nil then return nil, ntrouble end
    local moved, mtrouble = self:move_head(old, new, "fast_forward", if ref ~= false then ref else "HEAD" end,
      if head ~= false then head else nil end, target, "merge " .. rev .. ": Fast-forward", self:actor(given))
    if not moved then return nil, mtrouble end
    return target
  end

  --- Returns the first file, link or directory left under `dir` after removing the tracked files in `going`, or false
  --- if nothing remains. `going_dirs` holds their parent directories. Keys are case-folded when `fold` is true. Reads
  --- by path to check before any change.
  function left_in(self, dir: string, going: {string:boolean}, going_dirs: {string:boolean},
                   fold: boolean): (string | false) | (nil, Failure)
    local full = self.worktree .. "/" .. dir
    local kinds, _, errno = sys.readdir(full)
    if kinds == nil then
      -- mutation: race: each caller read `dir` as a directory just before; only one removed since is gone here
      if errno == sys.ENOENT then return false end
      return nil, Failure.system(errno, full)
    end
    local names: mut {string} = {}
    for name in pairs(kinds) do
      names[#names + 1] = name
    end
    table.sort(names)
    for _, name in ipairs(names) do
      local path = dir .. "/" .. name
      local key = if fold then path:lower() else path end
      if kinds[name] == "dir" then
        -- A directory no tracked file is in, empty or not, stays.
        if going_dirs[key] ~= true then return path end
        local left, trouble = self:left_in(path, going, going_dirs, fold)
        if left == nil then return nil, trouble end
        if left ~= false then return left end
      elseif going[key] ~= true then
        return path
      end
    end
    return false
  end

  --- Returns the worktree's status, or fails if any tracked file has changes.
  function unchanged(self): (Git.Status) | (nil, Failure)
    local st, trouble = self:status()
    if st == nil then return nil, trouble end
    if #st.staged > 0 or #st.unstaged > 0 or #st.unmerged > 0 or #st.filtered > 0 then
      return refuse("the worktree has changes to tracked files; commit them or set them aside first")
    end
    return st
  end

  --- Updates the index and worktree from `old` (HEAD's tree) to `new` (the tree HEAD is moving to). Fails with
  --- nothing written if a tracked file has changes, an untracked file or link is in the way, an untracked or ignored
  --- file would remain in a directory that becomes a file, a submodule changes, a blob is missing, or `add` would
  --- refuse a path under the new tree's attributes (`verb` names the caller in that error). Each path component is
  --- opened from its parent ([`internal.cosmic.held_tree`]), never through a link. The caller holds `index_lock`,
  --- which receives the new index. Returns true if the index was written, or false if it did not change. The caller
  --- commits or drops `index_lock` either way. Each write is staged beside its target path first, so a failure while
  --- staging (such as a full disk) changes nothing. A file that becomes a directory has the whole directory staged
  --- beside it under a temporary name. A failure while removing files or renaming staged files into place can leave
  --- the worktree partly written, though staged names are removed where possible.
  function checkout_tree(self, old: {string:Git.TreeEntry}, new: {string:Git.TreeEntry}, verb: string,
                         index_lock: GitLock.Lock, fresh?: boolean): (boolean) | (nil, Failure)
    -- A fresh worktree has nothing to preserve. Its HEAD already points to the target commit, so status would report
    -- every file as deleted.
    local st: Git.Status = { staged = {}, unstaged = {}, unmerged = {}, untracked = {}, filtered = {} }
    if fresh ~= true then
      local seen, strouble = self:unchanged()
      if seen == nil then return nil, strouble end
      st = seen
    end
    local writes: mut {string} = {}
    local removes: mut {string} = {}
    for path, e in pairs(new) do
      local trouble = GitNames.path_trouble(path)
      if trouble ~= nil then return refuse(path .. ": " .. trouble) end
      local was = old[path]
      if was == nil or was.oid ~= e.oid or was.mode ~= e.mode then
        if e.mode == "160000" or (was ~= nil and was.mode == "160000") then
          return refuse(path .. " is a submodule, which " .. verb .. " does not move")
        end
        -- Once written, no call taking this path could reach it.
        if #self.worktree + 1 + #path > 4095 then
          return refuse("a path would be longer than 4095 bytes in the worktree: " .. path:sub(1, 64) .. "...")
        end
        writes[#writes + 1] = path
      end
    end
    for path, e in pairs(old) do
      if new[path] == nil then
        -- HEAD's tree can also come from a remote, so remove a path only if git would have written it.
        local trouble = GitNames.path_trouble(path)
        if trouble ~= nil then return refuse(path .. ": " .. trouble) end
        if e.mode == "160000" then
          return refuse(path .. " is a submodule, which " .. verb .. " does not move")
        end
        removes[#removes + 1] = path
      end
    end
    table.sort(writes)
    table.sort(removes)
    local fold = GitConfig.bool(self.config, "core.ignorecase", false)
    local links = GitConfig.bool(self.config, "core.symlinks", true)
    -- Paths being removed (exact and case-folded) and their parent directories. A directory containing only tracked
    -- files is removed with them.
    local going: mut {string:boolean} = {}
    local going_folded: mut {string:boolean} = {}
    local tracked_dirs: mut {string:boolean} = {}
    -- Removed paths and their parent directories, keyed by the worktree's case sensitivity.
    local going_keys: mut {string:boolean} = {}
    local going_dirs: mut {string:boolean} = {}
    for _, path in ipairs(removes) do
      going[path] = true
      going_folded[path:lower()] = true
      local key = if fold then path:lower() else path end
      going_keys[key] = true
      GitIndex.mark_dirs(going_dirs, key)
    end
    -- Directories that still hold a tracked file.
    local staying_dirs: mut {string:boolean} = {}
    for path in pairs(old) do
      GitIndex.mark_dirs(tracked_dirs, path)
      if going[path] == nil then GitIndex.mark_dirs(staying_dirs, path) end
    end
    local untracked_dirs: mut {string:boolean} = {}
    for _, listed in ipairs(st.untracked) do
      local path = (listed:gsub("/+$", ""))
      GitIndex.mark_dirs(untracked_dirs, path)
      untracked_dirs[path] = true
    end
    -- Refuse paths the system cannot create before making any change. This covers names over 255 bytes, link targets
    -- that are empty, contain NUL, or exceed 4095 bytes, and paths differing only in case on a case-folding worktree.
    local folded: mut {string:string} = {}
    for path, e in pairs(new) do
      for part in path:gmatch("[^/]+") do
        if #part > 255 then return refuse(path .. " has a name longer than 255 bytes") end
      end
      if fold then
        local other = folded[path:lower()]
        if other ~= nil then
          return refuse(path .. " and " .. other .. " differ in case alone, which this worktree folds")
        end
        folded[path:lower()] = path
      end
      if e.mode == "120000" then
        local target, ttrouble = self:read_kind(e.oid, "blob")
        if target == nil then return nil, ttrouble end
        if target.data == "" or target.data:find("%z") ~= nil or #target.data > 4095 then
          return refuse(path .. " is a link whose target is empty, holds a NUL or is longer than 4095 bytes")
        end
      end
    end
    -- A file and a directory cannot share a path: a link written at `a` would block `a/b` partway through.
    local clash = GitIndex.clashing(new)[1]
    if clash ~= nil then
      return refuse(clash .. " is both a file and a directory in the tree " .. verb .. " moves to")
    end
    -- Check every refusal before the first change: read each blob and reject anything `add` would refuse.
    local blobs: mut {string:string} = {}
    -- Use the new tree's attributes, as `add` would read them once its .gitattributes files are written. Refuse any
    -- requested filter now, not in `add` after the worktree has moved.
    local attrs: AttrCache = { dirs = {} }
    local attr_dirs: mut {string} = {}
    local listed: mut {string:boolean} = {}
    for _, files in ipairs({ old, new }) do
      for path in pairs(files) do
        local dir, leaf = path:match("^(.-)([^/]*)$")
        if leaf == ".gitattributes" and dir ~= nil and listed[dir] == nil then
          listed[dir] = true
          attr_dirs[#attr_dirs + 1] = dir
        end
      end
    end
    for _, dir in ipairs(attr_dirs) do
      local own = GitRules.parse_attributes(nil, dir)
      local e = new[dir .. ".gitattributes"]
      if e ~= nil and (e.mode == "100644" or e.mode == "100755") then
        local text, ttrouble = self:read_kind(e.oid, "blob")
        if text == nil then return nil, ttrouble end
        own = GitRules.parse_attributes(text.data, dir)
      end
      attrs.dirs[dir] = own
    end
    for _, path in ipairs(writes) do
      local e = new[path]!
      local blob, btrouble = self:read_kind(e.oid, "blob")
      if blob == nil then return nil, btrouble end
      blobs[path] = blob.data
      if e.mode == "120000" then
        if GitNames.is_gitmodules(path) then
          return refuse(path .. ": .gitmodules may not be a symbolic link")
        end
      else
        local why, ftrouble = self:filter_trouble(attrs, path, blob.data)
        if why == nil then return nil, ftrouble end
        if why ~= false then
          return refuse(path .. " needs " .. why .. ", which " .. verb .. " does not apply")
        end
      end
    end
    -- No untracked entry may stand where a new file or its parent directory goes. Check each path component from its
    -- parent. A link where a directory goes is in the way.
    local opened, held_trouble = HeldTree.open(self.worktree)
    if opened == nil then return nil, held_trouble end
    local held <close> = opened
    -- Cache of checked parent directories: true if the directory exists and stays, false if nothing under it can be
    -- in the way.
    local passed: mut {string:boolean} = {}
    for _, path in ipairs(writes) do
      if old[path] == nil then
        local prefix = ""
        for part in path:gmatch("[^/]+") do
          prefix = if prefix == "" then part else prefix .. "/" .. part end
          local known = passed[prefix]
          if known == false then break end
          if known == true then continue end
          passed[prefix] = false
          local d, leaf = held:parent(prefix)
          if d == nil then
            if leaf.errno ~= sys.ENOENT then
              return refuse(prefix .. " is in the way of " .. path .. ": " .. leaf.message)
            end
            break
          end
          local seen, seen_trouble = d:status(leaf)
          if seen == nil then return nil, seen_trouble end
          if not seen.exists then break end
          -- A tracked file there is removed first, so nothing stands beneath it. The same holds for a case-folding
          -- match or a directory whose tracked files are all removed.
          if old[prefix] ~= nil or (fold and going_folded[prefix:lower()] == true) then break end
          if seen.is_dir and tracked_dirs[prefix] == true and untracked_dirs[prefix] == nil then
            -- An ignored file left in the directory would block its removal, and thus the write, after changes have
            -- started.
            if staying_dirs[prefix] == nil then
              local left, ltrouble = self:left_in(prefix, going_keys, going_dirs, fold)
              if left == nil then return nil, ltrouble end
              if left ~= false then
                return refuse(left .. " is untracked or ignored and stays in " .. prefix .. ", in the way of " .. path)
              end
              break
            end
          end
          if prefix == path or not seen.is_dir then
            return refuse(prefix .. " is untracked and in the way of " .. path)
          end
          passed[prefix] = true
        end
      end
    end
    -- Stage every write beside its target path under a temporary name. If staging fails (for example, a full disk or
    -- unwritable directory), remove the staged files and new directories so the worktree stays unchanged. When a
    -- target's parent is a file being removed, stage the write in a temporary directory beside that file. Rename the
    -- directory into place after removing the file.
    local staged: mut {GitFiles.StagedWrite} = {}
    local made_dirs: mut {string} = {}
    local made_dir: mut {string:boolean} = {}
    -- Existing directories that remain while writes are staged.
    local there_dir: mut {string:boolean} = {}
    -- Files that become directories and their staged directory names, in creation order.
    local dir_swaps: mut {GitFiles.StagedWrite} = {}
    local dir_swap_of: mut {string:string} = {}
    -- Count of staged writes already renamed into place. On failure, remove the rest.
    local swapped = 0
    --- Removes the empty directory `dir`.
    local function drop_dir(dir: string): (true) | (nil, Failure)
      local up, leaf = held:parent(dir)
      if up == nil then return nil, leaf end
      return up:rmdir(leaf)
    end
    local function drop_staged()
      for i = #staged, swapped + 1, -1 do
        local w = staged[i]!
        local d, _ = held:parent(w.path)
        if d ~= nil then
          local _, _ = d:remove(w.temporary)
        end
      end
    end
    -- Use a random prefix so staged names cannot collide with any tracked or user path.
    local nonce, ntrouble = Rand.entropy(8)
    if nonce == nil then return nil, ntrouble end
    local stage_prefix = ".cosmic-checkout-" .. Codec.hex(nonce) .. "-"
    local function unstage(_: nil, trouble: Failure): (nil, Failure)
      drop_staged()
      for i = #made_dirs, 1, -1 do
        local _, _ = drop_dir(made_dirs[i]!)
      end
      return nil, trouble
    end
    for n, path in ipairs(writes) do
      -- Stage beside the target path, or inside the staged directory of any ancestor file being removed.
      local target = path
      local done = false
      while not done do
        done = true
        -- Create missing parent directories unless a parent is currently a file to be removed.
        local missing: mut {string} = {}
        local prefix = ""
        local parts: mut {string} = {}
        for part in target:gmatch("[^/]+") do
          parts[#parts + 1] = part
        end
        for i = 1, #parts - 1 do
          prefix = if prefix == "" then parts[i]! else prefix .. "/" .. parts[i]! end
          if made_dir[prefix] == nil and there_dir[prefix] == nil then
            local d, leaf = held:parent(prefix)
            if d == nil then
              if leaf.errno ~= sys.ENOENT then return unstage(nil, leaf) end
              missing[#missing + 1] = prefix
            else
              local seen, seen_trouble = d:status(leaf)
              if seen == nil then return unstage(nil, seen_trouble) end
              if not seen.exists then
                missing[#missing + 1] = prefix
              elseif not seen.is_dir then
                -- This file is being removed (any other was refused above). Stage its replacement directory beside it
                -- and stage the write inside that directory. Share one staged directory for names that fold together
                -- on a case-folding worktree.
                local swap_key = if fold then prefix:lower() else prefix end
                local swap = dir_swap_of[swap_key]
                if swap == nil then
                  local up = Fs.dirname(prefix)
                  swap = (if up == "." or up == "" then "" else up .. "/" end) .. stage_prefix .. "d" .. tostring(#dir_swaps + 1)
                  dir_swap_of[swap_key] = swap
                  local made_swap: GitFiles.StagedWrite = { path = prefix, temporary = swap, leaf = parts[i]! }
                  dir_swaps[#dir_swaps + 1] = made_swap
                end
                target = swap .. target:sub(#prefix + 1)
                done = false
                break
              else
                there_dir[prefix] = true
              end
            end
          end
        end
        if done then
          for _, dir in ipairs(missing) do
            local up, leaf = held:parent(dir)
            if up == nil then return unstage(nil, leaf) end
            local made, mtrouble = up:mkdir(leaf, DIR_MODE)
            if not made then return unstage(nil, mtrouble) end
            made_dir[dir] = true
            made_dirs[#made_dirs + 1] = dir
          end
        end
      end
      local d, leaf = held:parent(target)
      if d == nil then return unstage(nil, leaf) end
      local there, ttrouble = d:status(leaf)
      if there == nil then
        return unstage(nil, ttrouble)
      end
      -- A directory there is allowed only if removals will clear it. Refuse one that stays before making any change.
      if there.exists and there.is_dir and going_dirs[if fold then path:lower() else path end] == nil then
        return unstage(refuse(path .. " is a directory in the worktree"))
      end
      local temporary = stage_prefix .. tostring(n)
      local taken, ktrouble = d:status(temporary)
      if taken == nil or taken.exists then
        if taken == nil then return unstage(nil, ktrouble) end
        return unstage(refuse(path .. ": its staged name " .. temporary .. " is taken"))
      end
      local e = new[path]!
      local mode = if e.mode == "120000" and not links then "100644" else e.mode end
      local wrote, wtrouble = GitFiles.write_entry(d, temporary, mode, blobs[path]!)
      local now, _ = d:status(temporary)
      if not wrote then return unstage(nil, wtrouble) end
      staged[#staged + 1] = {
        path = target, temporary = temporary, leaf = leaf, of = path, st = if now ~= nil then now.stat else nil end,
      }
    end
    -- How many staged directories are renamed into place.
    local dirs_swapped = 0
    local function late(_: nil, trouble: Failure): (nil, Failure)
      drop_staged()
      -- Remove every staged directory not yet renamed into place, along with any files already renamed into it, so no
      -- staged name remains in the worktree.
      for i = 1, swapped do
        local w = staged[i]!
        for j = dirs_swapped + 1, #dir_swaps do
          local swap = dir_swaps[j]!.temporary
          if w.path:sub(1, #swap + 1) == swap .. "/" then
            local d, _ = held:parent(w.path)
            if d ~= nil then
              local _, _ = d:remove(w.leaf)
            end
          end
        end
      end
      for i = #made_dirs, 1, -1 do
        local dir = made_dirs[i]!
        for j = dirs_swapped + 1, #dir_swaps do
          local swap = dir_swaps[j]!.temporary
          if dir == swap or dir:sub(1, #swap + 1) == swap .. "/" then
            local _, _ = drop_dir(dir)
          end
        end
      end
      return nil, trouble
    end
    for _, path in ipairs(removes) do
      local d, name = held:parent(path)
      if d == nil then
        if name.errno ~= sys.ENOENT then return late(nil, name) end
      else
        local gone, gtrouble = d:remove(name)
        if gone == nil and gtrouble.errno ~= sys.ENOENT then return late(nil, gtrouble) end
        -- Remove directories left empty, as git does.
        local dir = Fs.dirname(path)
        while dir ~= "." and dir ~= "" and dir ~= "/" do
          local emptied, _ = drop_dir(dir)
          if emptied == nil then break end
          dir = Fs.dirname(dir)
        end
      end
    end
    -- Rename each staged write into place in its directory.
    for _, w in ipairs(staged) do
      local d, dtrouble = held:parent(w.path)
      if d == nil then return late(nil, dtrouble) end
      local moved, _, errno = sys.renameat(d.fd, w.temporary, w.leaf)
      if not moved then return late(nil, Failure.system(errno, w.path)) end
      swapped = swapped + 1
    end
    -- Rename each staged directory to replace its removed file.
    for _, w in ipairs(dir_swaps) do
      local d, dtrouble = held:parent(w.path)
      if d == nil then return late(nil, dtrouble) end
      -- A rename would replace an empty directory, so refuse if anything was created there since the removal.
      local there, ttrouble = d:status(w.leaf)
      if there == nil or there.exists then
        if there == nil then return late(nil, ttrouble) end
        return late(refuse(w.path .. " was made again while " .. verb .. " replaced it"))
      end
      local moved, _, errno = sys.renameat(d.fd, w.temporary:match("[^/]*$")!, w.leaf)
      if not moved then return late(nil, Failure.system(errno, w.path)) end
      dirs_swapped = dirs_swapped + 1
    end
    -- On a case-folding worktree, a directory whose case alone changes (D/f to d/g) keeps its old spelling because
    -- the write went into it. Rename it to the new case to match git, which creates it fresh. Do this only when both
    -- names are the same directory and no new path keeps the old case.
    if fold then
      local new_dirs: mut {string:boolean} = {}
      for path in pairs(new) do
        GitIndex.mark_dirs(new_dirs, path)
      end
      local old_by_folded: mut {string:string} = {}
      for dir in pairs(tracked_dirs) do
        if new_dirs[dir] == nil then old_by_folded[dir:lower()] = dir end
      end
      local recased: mut {string} = {}
      for dir in pairs(new_dirs) do
        local was = old_by_folded[dir:lower()]
        if was ~= nil and was:match("[^/]*$") ~= dir:match("[^/]*$") then
          recased[#recased + 1] = dir
        end
      end
      table.sort(recased, function(a: string, b: string): boolean
        if #a ~= #b then return #a < #b end
        return a < b
      end)
      for i, dir in ipairs(recased) do
        local d, leaf = held:parent(dir)
        if d == nil then return nil, leaf end
        local was_leaf = old_by_folded[dir:lower()]!:match("[^/]*$")!
        local a, atrouble = d:status(was_leaf)
        if a == nil then
          return nil, atrouble
        end
        local b, btrouble = d:status(leaf)
        if b == nil then
          return nil, btrouble
        end
        local sa, sb = a.stat, b.stat
        if sa ~= nil and sb ~= nil and a.is_dir and sa.ino == sb.ino and sa.dev == sb.dev then
          -- Rename through a temporary name, because a case-folding file system may treat a direct case-only rename
          -- as a no-op.
          local between = stage_prefix .. "r" .. tostring(i)
          local moved, _, errno = sys.renameat(d.fd, was_leaf, between)
          if not moved then
            return nil, Failure.system(errno, dir)
          end
          local placed, _, place_errno = sys.renameat(d.fd, between, leaf)
          if not placed then
            local _, _ = sys.renameat(d.fd, between, was_leaf)
            return nil, Failure.system(place_errno, dir)
          end
        end
      end
    end
    -- A removed path at, under, or above a written path leaves the index during the write. `add` drops it then,
    -- because it cannot reach the old path through what now stands there. Keys use the worktree's case sensitivity.
    local function key_of(p: string): string
      return if fold then p:lower() else p end
    end
    local paths: mut {string} = {}
    local written: mut {string:boolean} = {}
    local new_keys: mut {string:boolean} = {}
    for p in pairs(new) do
      new_keys[key_of(p)] = true
    end
    for _, p in ipairs(writes) do
      paths[#paths + 1] = p
      GitIndex.mark_dirs(written, key_of(p))
      written[key_of(p)] = true
    end
    for _, p in ipairs(removes) do
      local covered = written[key_of(p)] == true
      local dir = Fs.dirname(p)
      while not covered and dir ~= "." and dir ~= "" and dir ~= "/" do
        if written[key_of(dir)] == true and new_keys[key_of(dir)] ~= nil then covered = true end
        dir = Fs.dirname(dir)
      end
      if not covered then paths[#paths + 1] = p end
    end
    if #paths == 0 then return false end
    -- Record each file's tree entry and stat data, as git checkout does. Use the lstat only when its inode, size and
    -- mtime match the staged file. Omit any file changed since staging so [`add_held`] reads it.
    local entries: mut {string:GitIndex.Entry} = {}
    for _, w in ipairs(staged) do
      local of, was = w.of, w.st
      if of ~= nil and was ~= nil then
        local now, _ = sys.lstat(self.worktree .. "/" .. of)
        if now ~= nil and now.kind == was.kind and now.ino == was.ino and now.dev == was.dev and
            now.size == was.size and now.mode == was.mode and now.mtime == was.mtime and
            now.mtime_ns == was.mtime_ns then
          local e = new[of]!
          local mode = if e.mode == "120000" then 0xA000 elseif e.mode == "100755" then 0x81ED else 0x81A4 end
          entries[of] = GitIndex.entry_of(of, now, mode, GitNames.raw_of(e.oid))
        end
      end
    end
    local added, atrouble = self:add_held(index_lock, paths, entries)
    if not added then return nil, atrouble end
    return true
  end

  --- Updates the worktree and index from `old` to `new` using [`checkout_tree`]. Holds the index lock from before
  --- calling `ready` (if given) until the end.
  function change_files(self, old: {string:Git.TreeEntry}, new: {string:Git.TreeEntry}, verb: string, fresh?: boolean,
                        ready?: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
    local taken, ltrouble = GitLock.take(self:index_path(), "")
    if taken == nil then return nil, ltrouble end
    local lock <close> = taken
    if ready ~= nil then
      local ok, trouble = ready()
      if not ok then return nil, trouble end
    end
    local wrote, trouble = self:checkout_tree(old, new, verb, lock, fresh)
    if wrote == nil then return nil, trouble end
    -- Commit only when the index was written. An untouched lock holds no index.
    if wrote then return lock:commit() end
    return true
  end

  --- Updates the worktree and index from `old` to `new` (like [`checkout_tree`]) and moves `ref` from `head` (nil if
  --- unset) to `target`. Holds both the index lock and the ref lock across the entire operation, as git does. A
  --- concurrent `git add` is refused instead of lost, and a ref held or moved by another program is refused before
  --- the worktree changes. Commits the index before the ref, as git does, so a failed ref update still leaves the
  --- worktree and index in agreement.
  function move_head(self, old: {string:Git.TreeEntry}, new: {string:Git.TreeEntry}, verb: string,
                     ref: string, head: string?, target: string, reason: string, who: Git.Person): (true) | (nil, Failure)
    local ref_lock: GitLock.Lock? = nil
    local _ <close> = Defer.new(function()
      local lock = ref_lock
      if lock ~= nil then lock:drop() end
    end)
    local changed, ctrouble = self:change_files(old, new, verb, false, function(): (true) | (nil, Failure)
      local lock, rtrouble = self:lock_ref(ref, head, target)
      if lock == nil then return nil, rtrouble end
      ref_lock = lock
      if head == nil then return true end
      -- Record the previous HEAD for `git reset ORIG_HEAD`. Write it first, as git does, so a failure here changes
      -- nothing.
      local orig, otrouble = GitLock.take(self.gitdir .. "/ORIG_HEAD", head .. "\n")
      if orig == nil then return nil, otrouble end
      return orig:commit()
    end)
    if not changed then return nil, ctrouble end
    return self:finish_ref(ref_lock!, ref, head, target, reason, who)
  end

  --- Returns the identity for a merge or rebase: `given`, else the configured committer, else a placeholder (like
  --- [`fast_forward`]).
  function actor(self, given?: Git.Person): Git.Person
    if given ~= nil then return given end
    local found, _ = self:identity("committer")
    return found or { name = "cosmic", email = "cosmic@localhost", time = Clock.now_ns() // NS, tz = "+0000" }
  end

  --- Writes a commit of `tree` over `parents` and returns its oid.
  function commit_object(self, tree: string, parents: {string}, author: Git.Person, committer: Git.Person,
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

  --- Writes a tree from `files` and returns its oid.
  function tree_of_files(self, files: {string:Git.TreeEntry}): (string) | (nil, Failure)
    local entries: mut {GitIndex.Entry} = {}
    for path, e in pairs(files) do
      entries[#entries + 1] = { ctime = 0, ctime_ns = 0, mtime = 0, mtime_ns = 0, dev = 0, ino = 0,
        mode = GitObjects.mode_number(e.mode), uid = 0, gid = 0, size = 0, oid = GitNames.raw_of(e.oid), flags = 0, xflags = 0,
        path = path }
    end
    table.sort(entries, GitIndex.entry_before)
    return self:tree_of(entries)
  end

  --- Returns the three sides of a merge with each side's renames applied to the other two. The entries at the old
  --- path in the base and the other side move to the new path. A path that both sides moved to different paths is a
  --- clash.
  function renamed(self, base: {string:Git.TreeEntry}, ours: {string:Git.TreeEntry},
                   theirs: {string:Git.TreeEntry}): (Renamed) | (nil, Failure)
    local function moves(side: {string:Git.TreeEntry}): ({string:string}) | (nil, Failure)
      local gone: mut {string} = {}
      local added: mut {string} = {}
      for path, e in pairs(base) do
        if side[path] == nil and (e.mode == "100644" or e.mode == "100755" or e.mode == "120000") then
          gone[#gone + 1] = path
        end
      end
      for path, e in pairs(side) do
        if base[path] == nil and (e.mode == "100644" or e.mode == "100755" or e.mode == "120000") then
          added[#added + 1] = path
        end
      end
      table.sort(gone)
      table.sort(added)
      local out: mut {string:string} = {}
      if #gone == 0 or #added == 0 then return out end
      local taken: mut {string:boolean} = {}
      -- Match identical blobs first.
      local by_oid: mut {string:string} = {}
      -- Keyed by kind too, so a link pairs only with a link. An empty blob pairs with nothing, as in git merge.
      local function key_of(e: Git.TreeEntry): string
        return (if e.mode == "120000" then "l" else "f" end) .. e.oid
      end
      for _, path in ipairs(added) do
        local e = side[path]!
        if by_oid[key_of(e)] == nil and e.oid ~= EMPTY_BLOB then by_oid[key_of(e)] = path end
      end
      local left: mut {string} = {}
      for _, path in ipairs(gone) do
        local to = by_oid[key_of(base[path]!)]
        if to ~= nil and taken[to] == nil then
          out[path] = to
          taken[to] = true
        else
          left[#left + 1] = path
        end
      end
      -- Then match similar text, within the pair limit.
      local fresh: mut {string} = {}
      for _, path in ipairs(added) do
        if taken[path] == nil and side[path]!.mode ~= "120000" and side[path]!.oid ~= EMPTY_BLOB then
          fresh[#fresh + 1] = path
        end
      end
      if #left == 0 or #fresh == 0 or #left * #fresh > RENAME_PAIRS then return out end
      -- Each blob's lines, read while their bytes stay under the budget.
      local budget = RENAME_BUDGET
      local function lines_of(oid: string): ({string:integer}, integer) | (nil, Failure)
        local counts: mut {string:integer} = {}
        if budget <= 0 then return counts, 0 end
        local blob, btrouble = self:read_kind(oid, "blob")
        if blob == nil then return nil, btrouble end
        local n = 0
        budget = budget - #blob.data
        if #blob.data > RENAME_BYTES or budget < 0 or blob.data:find("%z") ~= nil then
          return counts, 0
        end
        for line in blob.data:gmatch("[^\n]*\n?") do
          if line ~= "" then
            counts[line] = (counts[line] or 0) + 1
            n = n + 1
          end
        end
        return counts, n
      end
      -- Maps each line to pairs of (index in `fresh`, count). Scoring a pair then costs only the lines both files
      -- share.
      local holders: mut {string:mut {integer}} = {}
      local fresh_counts: mut {integer} = {}
      for i, path in ipairs(fresh) do
        local counts, n = lines_of(side[path]!.oid)
        if counts == nil then return nil, n end
        for line, k in pairs(counts) do
          local held: mut {integer} = holders[line] or {}
          held[#held + 1] = i
          held[#held + 1] = k
          holders[line] = held
        end
        fresh_counts[i] = n
      end
      -- Finds every pair that is at least half alike (shared lines over the larger file's lines, as git scores them),
      -- best first.
      local pairs_found: mut {RenamePair} = {}
      for _, path in ipairs(left) do
        if base[path]!.mode ~= "120000" and base[path]!.oid ~= EMPTY_BLOB then
          local counts, n = lines_of(base[path]!.oid)
          if counts == nil then return nil, n end
          local shared: mut {integer:integer} = {}
          for line, k in pairs(counts) do
            local held = holders[line]
            if held ~= nil then
              for at = 1, #held, 2 do
                local i = held[at]!
                shared[i] = (shared[i] or 0) + math.min(k, held[at + 1]!)
              end
            end
          end
          for i, both in pairs(shared) do
            local score = both / math.max(n, fresh_counts[i]!)
            if score >= 0.5 then
              pairs_found[#pairs_found + 1] = { from = path, to = fresh[i]!, score = score }
            end
          end
        end
      end
      table.sort(pairs_found, function(x: RenamePair, y: RenamePair): boolean
        if x.score ~= y.score then return x.score > y.score end
        if x.from ~= y.from then return x.from < y.from end
        return x.to < y.to
      end)
      for _, pair in ipairs(pairs_found) do
        if out[pair.from] == nil and taken[pair.to] == nil then
          out[pair.from] = pair.to
          taken[pair.to] = true
        end
      end
      return out
    end
    local ours_moves, otrouble = moves(ours)
    if ours_moves == nil then return nil, otrouble end
    local theirs_moves, ttrouble = moves(theirs)
    if theirs_moves == nil then return nil, ttrouble end
    local nb: mut {string:Git.TreeEntry} = {}
    local no: mut {string:Git.TreeEntry} = {}
    local nt: mut {string:Git.TreeEntry} = {}
    for k, v in pairs(base) do
      nb[k] = v
    end
    for k, v in pairs(ours) do
      no[k] = v
    end
    for k, v in pairs(theirs) do
      nt[k] = v
    end
    local clashes: mut {string} = {}
    local function carry(from: string, to: string, other: mut {string:Git.TreeEntry}, mover: string, deleter: string)
      -- The other side deleted what this one moved: git's rename/delete.
      if other[from] == nil then
        clashes[#clashes + 1] = from .. " (renamed to " .. to .. " in " .. mover .. ", deleted in " .. deleter .. ")"
        return
      end
      local e = nb[from]!
      nb[from] = nil
      nb[to] = { mode = e.mode, name = to:match("[^/]*$")!, oid = e.oid }
      local o = other[from]
      other[from] = nil
      if o ~= nil then other[to] = { mode = o.mode, name = to:match("[^/]*$")!, oid = o.oid } end
    end
    local olds: mut {string} = {}
    for from in pairs(ours_moves) do
      olds[#olds + 1] = from
    end
    for from in pairs(theirs_moves) do
      if ours_moves[from] == nil then olds[#olds + 1] = from end
    end
    table.sort(olds)
    for _, from in ipairs(olds) do
      local o_to, t_to = ours_moves[from], theirs_moves[from]
      if o_to ~= nil and t_to ~= nil then
        -- Both sides moved the path. If both moved it to the same path, keep the move; if they moved it to different
        -- paths, record a clash.
        if o_to == t_to then
          local e = nb[from]!
          nb[from] = nil
          nb[o_to] = { mode = e.mode, name = o_to:match("[^/]*$")!, oid = e.oid }
        else
          clashes[#clashes + 1] = from .. " (renamed to " .. o_to .. " in ours and to " .. t_to .. " in theirs)"
        end
      elseif o_to ~= nil then
        -- Do not carry the rename if the other side also added a file at the new path.
        if nt[o_to] == nil then carry(from, o_to, nt, "ours", "theirs") end
      elseif t_to ~= nil then
        if no[t_to] == nil then carry(from, t_to, no, "theirs", "ours") end
      end
    end
    return { base = nb, ours = no, theirs = nt, clashes = clashes }
  end

  --- Merges `ours` and `theirs` against `base` path by path, as `git merge` does. Takes a change made on one side.
  --- When both sides change a file, merges its text with [`Diff.merge`] and takes the mode from the side that changed
  --- it. Fails and lists the conflicting paths when changes cannot merge: binary files, symbolic links, submodules, a
  --- deletion against a change, conflicting text, or a file against a directory. Writes only the merged blobs.
  function merge_files(self, base: {string:Git.TreeEntry}, ours: {string:Git.TreeEntry},
                       theirs: {string:Git.TreeEntry}, what: string): ({string:Git.TreeEntry}) | (nil, Failure)
    local function same(a: Git.TreeEntry?, b: Git.TreeEntry?): boolean
      if a == nil or b == nil then return a == nil and b == nil end
      return a.oid == b.oid and a.mode == b.mode
    end
    local function plain(e: Git.TreeEntry?): boolean
      return e ~= nil and (e.mode == "100644" or e.mode == "100755")
    end
    -- Detect renames as git does. If one side drops a path and adds another with the same blob or at least half the
    -- same lines, treat it as a move so the other side's changes follow it.
    local renames, rtrouble = self:renamed(base, ours, theirs)
    if renames == nil then return nil, rtrouble end
    base, ours, theirs = renames.base, renames.ours, renames.theirs
    local paths: mut {string:boolean} = {}
    for _, side in ipairs({ base, ours, theirs }) do
      for path in pairs(side) do
        paths[path] = true
      end
    end
    local names: mut {string} = {}
    for path in pairs(paths) do
      names[#names + 1] = path
    end
    table.sort(names)
    local merged: mut {string:Git.TreeEntry} = {}
    local conflicts: mut {string} = {}
    for _, path in ipairs(renames.clashes) do
      conflicts[#conflicts + 1] = path
    end
    for _, path in ipairs(names) do
      local b, o, t = base[path], ours[path], theirs[path]
      local took: Git.TreeEntry? = nil
      local clash = false
      if same(o, t) or same(b, t) then
        took = o
      elseif same(b, o) then
        took = t
      elseif o ~= nil and t ~= nil and plain(o) and plain(t) and (b == nil or plain(b)) then
        local om, tm = o.mode, t.mode
        local mode: string? = nil
        if om == tm then
          mode = om
        elseif b ~= nil and om == b.mode then
          mode = tm
        elseif b ~= nil and tm == b.mode then
          mode = om
        end
        local function text_of(e: Git.TreeEntry?): (string) | (nil, Failure)
          if e == nil then return "" end
          local blob, btrouble = self:read_kind(e.oid, "blob")
          if blob == nil then return nil, btrouble end
          return blob.data
        end
        local bt, bw = text_of(b)
        if bt == nil then return nil, bw end
        local ot, ow = text_of(o)
        if ot == nil then return nil, ow end
        local tt, tw = text_of(t)
        if tt == nil then return nil, tw end
        if mode == nil or bt:find("%z") ~= nil or ot:find("%z") ~= nil or tt:find("%z") ~= nil then
          clash = true
        else
          local result = Diff.merge(bt, ot, tt)
          if result.conflicts > 0 then
            clash = true
          else
            local oid, wtrouble = self:write_object("blob", result.text)
            if oid == nil then return nil, wtrouble end
            took = { mode = mode, name = path, oid = oid }
          end
        end
      else
        clash = true
      end
      if clash then conflicts[#conflicts + 1] = path end
      if took ~= nil then merged[path] = took end
    end
    -- A file and a directory cannot share a path.
    for _, path in ipairs(GitIndex.clashing(merged)) do
      conflicts[#conflicts + 1] = path
    end
    if #conflicts > 0 then
      table.sort(conflicts)
      return refuse(what .. " conflicts in " .. table.concat(conflicts, ", ") .. "; nothing was changed")
    end
    return merged
  end

  --- Brings the commit named by `rev` into HEAD's branch. Does nothing if HEAD already contains `rev`, and
  --- fast-forwards if `rev` contains HEAD. Otherwise, once no tracked file has changes, calls `apart` with HEAD's
  --- ref, HEAD's commit, `rev`'s commit, and their merge base.
  function bring_in(self, rev: string, given: Git.Person?,
                    apart: function(ref: string, head: string, target: string, common: string): (string, string) | (nil, Failure)):
      (string, string) | (nil, Failure)
    local target, ttrouble = self:commit_at(rev)
    if target == nil then return nil, ttrouble end
    local ref, rtrouble = self:head_ref()
    if ref == nil then return nil, rtrouble end
    local head, htrouble = self:head()
    if head == nil then return nil, htrouble end
    local common = head
    if head ~= false then
      local base, mtrouble = self:merge_base(head, target)
      if base == nil then return nil, mtrouble end
      if base == target then return head, "up to date" end
      common = base
    end
    if head == false or common == head then
      local oid, ftrouble = self:fast_forward(rev, given)
      if oid == nil then return nil, ftrouble end
      return oid, "fast-forward"
    end
    if common == false then return refuse(rev .. " shares no history with HEAD") end
    local clean, cltrouble = self:unchanged()
    if clean == nil then return nil, cltrouble end
    return apart(if ref ~= false then ref else "HEAD" end, head, target, common)
  end

  function merge(self, rev: string, given?: Git.Person): (string, string) | (nil, Failure)
    return self:bring_in(rev, given, function(ref: string, head: string, target: string, common: string): (string, string) | (nil, Failure)
      local base_files, bf = self:files(common)
      if base_files == nil then return nil, bf end
      local ours_files, ouf = self:files(head)
      if ours_files == nil then return nil, ouf end
      local theirs_files, tf = self:files(target)
      if theirs_files == nil then return nil, tf end
      local merged, mgtrouble = self:merge_files(base_files, ours_files, theirs_files, "merging " .. rev)
      if merged == nil then return nil, mgtrouble end
      local tree, wtrouble = self:tree_of_files(merged)
      if tree == nil then return nil, wtrouble end
      local who = self:actor(given)
      local oid, ctrouble = self:commit_object(tree, { head, target }, who, who, "Merge " .. rev)
      if oid == nil then return nil, ctrouble end
      local moved, utrouble = self:move_head(ours_files, merged, "merge", ref, head, oid,
        "merge " .. rev .. ": Merge made by the three-way strategy", who)
      if not moved then return nil, utrouble end
      return oid, "merge"
    end)
  end

  function rebase(self, onto: string, given?: Git.Person): (string, string) | (nil, Failure)
    return self:bring_in(onto, given, function(ref: string, head: string, target: string, common: string): (string, string) | (nil, Failure)
      -- HEAD's commits since the common ancestor, newest first.
      local replay: mut {Git.Commit} = {}
      local at = head
      while at ~= common do
        local c, ctrouble = self:commit_info(at)
        if c == nil then return nil, ctrouble end
        if #c.parents ~= 1 then
          return refuse("rebase replays a line of commits, and " .. at:sub(1, 7) .. " is a merge or a root")
        end
        replay[#replay + 1] = c
        at = c.parents[1]!
      end
      local old_files, ouf = self:files(head)
      if old_files == nil then return nil, ouf end
      local tip = target
      local tip_files, tf = self:files(target)
      if tip_files == nil then return nil, tf end
      local who = self:actor(given)
      for i = #replay, 1, -1 do
        local c = replay[i]!
        -- Each commit is made when it is replayed, as git makes it.
        who = self:actor(given)
        local parent_files, pf = self:files(c.parents[1]!)
        if parent_files == nil then return nil, pf end
        local c_files, cf = self:files(c.oid)
        if c_files == nil then return nil, cf end
        local subject = c.message:match("^[^\n]*") or ""
        local merged, mgtrouble = self:merge_files(parent_files, tip_files, c_files,
          "replaying " .. c.oid:sub(1, 7) .. " " .. subject)
        if merged == nil then return nil, mgtrouble end
        local tree, wtrouble = self:tree_of_files(merged)
        if tree == nil then return nil, wtrouble end
        local tip_commit, tcrouble = self:commit_info(tip)
        if tip_commit == nil then return nil, tcrouble end
        -- Drops a commit whose change is already present, as git does. Keeps a commit that was originally empty.
        local parent_commit, pctrouble = self:commit_info(c.parents[1]!)
        if parent_commit == nil then return nil, pctrouble end
        if tree ~= tip_commit.tree or c.tree == parent_commit.tree then
          local oid, ctrouble = self:commit_object(tree, { tip }, c.author, who, c.message)
          if oid == nil then return nil, ctrouble end
          tip = oid
          tip_files = merged
        end
      end
      local moved, utrouble = self:move_head(old_files, tip_files, "rebase", ref, head, tip,
        "rebase (finish): " .. ref .. " onto " .. target, who)
      if not moved then return nil, utrouble end
      return tip, "rebase"
    end)
  end

  --- Returns the resolved common directory (with no symlinks or `..`) and, when known, the main worktree's top
  --- directory. The main worktree comes from `core.worktree` in the repository's config (as in a submodule), or from
  --- the parent of a common directory named `.git`. Used to keep removals out of both directories.
  function common_and_main(self): (string, string?) | (nil, Failure)
    local common, trouble = Fs.absolute(self.commondir)
    if common == nil then return nil, trouble end
    local main: string? = nil
    if common:match("/%.git$") ~= nil then main = Fs.dirname(common) end
    -- Read here, not taken from `local_config`: a linked worktree does not
    -- read the main one's config.worktree.
    local config: GitConfig.Values = {}
    for _, name in ipairs({ "config", "config.worktree" }) do
      local file = common .. "/" .. name
      local text, _ = Fs.read(file)
      if text ~= nil and (name == "config" or GitConfig.bool(config, "extensions.worktreeconfig", false)) then
        local ok, ptrouble = GitConfig.parse(text, config, { file = file, gitdir = common, depth = 0, included = { files = 0 } })
        if not ok then return nil, ptrouble end
      end
    end
    local named = GitConfig.get(config, "core.worktree")
    if named ~= nil then
      local real, _ = sys.realpath(GitPlaces.from_dir(common, named))
      main = real or main
    end
    return common, main
  end

  --- Checks whether a worktree can be created at or removed from `top`. Fails if `top` is, contains, or lies inside
  --- the repository's own files, or if `top` contains the main worktree, this worktree, or any linked worktree other
  --- than `own`.
  function worktree_trouble(self, top: string, listed: {Git.Worktree}, own?: string): (true) | (nil, Failure)
    local common, main = self:common_and_main()
    if common == nil then return nil, main end
    for _, kept in ipairs({ common, main or common, self.worktree }) do
      if Fs.within(kept, top) or (kept == common and Fs.within(top, common)) then
        return refuse(top .. " is, holds or lies in this repository's own files or main worktree")
      end
    end
    for _, w in ipairs(listed) do
      local other = w.path
      if w.name ~= own and other ~= nil then
        local real, _ = absolute_new(other)
        if real ~= nil and Fs.within(real, top) then
          return refuse(top .. " holds the worktree " .. w.name)
        end
      end
    end
    return true
  end

  function worktrees(self): ({Git.Worktree}) | (nil, Failure)
    local common, ctrouble = Fs.absolute(self.commondir)
    if common == nil then return nil, ctrouble end
    local dir = common .. "/worktrees"
    local names, ltrouble = Fs.list(dir)
    if names == nil then
      if ltrouble.errno == sys.ENOENT then return {} end
      return nil, ltrouble
    end
    local out: mut {Git.Worktree} = {}
    for _, name in ipairs(names) do
      local admin = dir .. "/" .. name
      local st, _ = sys.lstat(admin)
      -- A file or symlink here is not a worktree, so skip it.
      if st ~= nil and st.kind == "dir" then
        -- As git reads it: trailing white space dropped, and a relative
        -- path taken from the worktree's own files.
        local named, _ = read_small(admin .. "/gitdir")
        local dotgit = if named ~= nil then (named:gsub("%s+$", "")) else "" end
        local path: string? = nil
        if dotgit ~= "" then
          if dotgit:sub(1, 1) ~= "/" then dotgit = admin .. "/" .. dotgit end
          path = Fs.dirname(dotgit)
        end
        local locked: string? = nil
        local lock_st, _ = sys.lstat(admin .. "/locked")
        if lock_st ~= nil then
          local why, _ = read_small(admin .. "/locked")
          locked = why or ""
        end
        out[#out + 1] = { name = name, gitdir = admin, path = path, locked = locked }
      end
    end
    return out
  end

  function worktree_add(self, path: string, rev: string): (Git.Repo) | (nil, Failure)
    local oid, rtrouble = self:commit_at(rev)
    if oid == nil then return nil, rtrouble end
    local commit, ctrouble = self:commit_info(oid)
    if commit == nil then return nil, ctrouble end
    local files, ftrouble = self:files(oid)
    if files == nil then return nil, ftrouble end
    local top, atrouble = absolute_new(path)
    if top == nil then return nil, atrouble end
    local common, mtrouble = self:common_and_main()
    if common == nil then return nil, mtrouble end
    local listed, wtrouble = self:worktrees()
    if listed == nil then return nil, wtrouble end
    for _, w in ipairs(listed) do
      local real: string? = nil
      if w.path ~= nil then real = absolute_new(w.path!) end
      if real == top then
        return refuse(top .. " is already the worktree " .. w.name .. "; remove or prune it first")
      end
    end
    local fit, fit_trouble = self:worktree_trouble(top, listed)
    if not fit then return nil, fit_trouble end
    if Fs.within(top, common) then return refuse(top .. " lies in this repository's own files") end
    -- Create the directory here; if another process creates it concurrently, fail instead of sharing it.
    local there, _ = sys.lstat(top)
    local made_top = false
    if there == nil then
      local parents, ptrouble2 = Fs.mkdirs(Fs.dirname(top), DIR_MODE)
      if not parents then return nil, ptrouble2 end
      local made, _, errno = sys.mkdir(top, DIR_MODE)
      if not made then return nil, Failure.system(errno, top) end
      made_top = true
    else
      if there.kind ~= "dir" then return refuse(top .. " exists and is not a directory") end
      local inside, itrouble = Fs.list(top)
      if inside == nil then return nil, itrouble end
      if #inside > 0 then return refuse(top .. " exists and is not empty") end
    end
    -- Name the worktree after its directory, as git does: use a valid ref name, and append a number if that name is
    -- taken.
    local base = (top:match("[^/]*$") or ""):gsub("[^%w%._%-]", "-"):gsub("%.%.+", "."):gsub("^[%.%-]+", "")
      :gsub("%.lock$", ""):gsub("%.+$", "")
    if base == "" then base = "worktree" end
    local admins = common .. "/worktrees"
    local made_admins, matrouble = Fs.mkdirs(admins, DIR_MODE)
    if not made_admins then
      if made_top then local _, _ = sys.rmdir(top) end
      return nil, matrouble
    end
    local name = base
    local admin = admins .. "/" .. name
    local n = 1
    while true do
      local made, _, errno = sys.mkdir(admin, DIR_MODE)
      if made then break end
      if errno ~= sys.EEXIST then
        if made_top then local _, _ = sys.rmdir(top) end
        return nil, Failure.system(errno, admin)
      end
      name = base .. tostring(n)
      admin = admins .. "/" .. name
      n = n + 1
    end
    -- On any failure from here on, remove what was created: the worktree's admin files and either the new directory
    -- itself or only the files added to an existing empty directory.
    local function undo(_: nil, trouble: Failure): (nil, Failure)
      local _, _ = Fs.remove_tree(admin)
      clear_out(top, made_top)
      return nil, trouble
    end
    -- Lock the worktree while creating it, as git does, so a concurrent prune does not remove it.
    local locked, ltrouble = Fs.write(admin .. "/locked", "initializing\n", FILE_MODE)
    if not locked then return undo(nil, ltrouble) end
    for _, f in ipairs({ { top .. "/.git", "gitdir: " .. admin .. "\n" }, { admin .. "/gitdir", top .. "/.git\n" },
        { admin .. "/commondir", "../..\n" }, { admin .. "/HEAD", oid .. "\n" } }) do
      local wrote, trouble = Fs.write(f[1]!, f[2]!, FILE_MODE)
      if not wrote then return undo(nil, trouble) end
    end
    local wt, otrouble = Late.open(top, { plain = true })
    if wt == nil then return undo(nil, otrouble) end
    local wrote, writrouble = wt:change_files({}, files, "worktree add", true)
    if not wrote then return undo(nil, writrouble) end
    local unlocked, utrouble = Fs.remove(admin .. "/locked")
    if not unlocked then return undo(nil, utrouble) end
    return wt
  end

  function worktree_remove(self, path: string, opts?: Git.RemoveOptions): (true) | (nil, Failure)
    local top, atrouble = absolute_new(path)
    if top == nil then return nil, atrouble end
    local listed, wtrouble = self:worktrees()
    if listed == nil then return nil, wtrouble end
    local found: Git.Worktree? = nil
    for _, w in ipairs(listed) do
      local real: string? = nil
      if w.path ~= nil then real = absolute_new(w.path!) end
      if real == top then found = w end
    end
    if found == nil then return refuse(top .. " is not a linked worktree of this repository") end
    if found.locked ~= nil then
      local why = (found.locked:gsub("%s+$", ""))
      return refuse("the worktree " .. found.name .. " is locked" .. (if why ~= "" then ": " .. why else "" end) ..
          "; unlock it first")
    end
    local fit, fit_trouble = self:worktree_trouble(top, listed, found.name)
    if not fit then return nil, fit_trouble end
    -- If the worktree directory is already gone, remove only its admin files, as git does.
    local there, _ = sys.lstat(top)
    if there == nil then return Fs.remove_tree(found.gitdir) end
    if there.kind ~= "dir" then return refuse(top .. " is not a directory") end
    -- Remove the directory only if its .git is a small regular file pointing to this worktree's admin directory.
    local dotgit, dtrouble = read_small(top .. "/.git")
    if dotgit == nil then return nil, dtrouble end
    local names = dotgit:match("^gitdir: *([^\n]-)%s*$")
    local names_real: string? = nil
    if names ~= nil then
      if names:sub(1, 1) ~= "/" then names = top .. "/" .. names end
      local real, _ = sys.realpath(names)
      names_real = real
    end
    local own_real, _ = sys.realpath(found.gitdir)
    if names_real == nil or names_real ~= own_real then
      return refuse(top .. "/.git names " .. tostring(names) .. ", not the worktree's files " .. found.gitdir)
    end
    if opts == nil or opts.force ~= true then
      local wt, otrouble = Late.open(top, { plain = true })
      if wt == nil then return nil, otrouble end
      local st, strouble = wt:status()
      if st == nil then return nil, strouble end
      if #st.staged > 0 or #st.unstaged > 0 or #st.unmerged > 0 or #st.untracked > 0 or #st.filtered > 0 then
        return refuse(top .. " has changes or untracked files; pass { force = true } to remove them too")
      end
    end
    local removed, rtrouble = Fs.remove_tree(top)
    if not removed then return nil, rtrouble end
    return Fs.remove_tree(found.gitdir)
  end

  function worktree_prune(self): ({string}) | (nil, Failure)
    local listed, wtrouble = self:worktrees()
    if listed == nil then return nil, wtrouble end
    local pruned: mut {string} = {}
    for _, w in ipairs(listed) do
      if w.locked == nil then
        -- A worktree is gone, as git checks it, when it has no gitdir file or the target path (following symlinks)
        -- does not exist.
        local gone = w.path == nil
        if not gone then
          local st, _ = sys.stat(w.path! .. "/.git")
          gone = st == nil
        end
        if gone then
          local removed, rtrouble = Fs.remove_tree(w.gitdir)
          if not removed then return nil, rtrouble end
          pruned[#pruned + 1] = w.name
        end
      end
    end
    -- Remove the worktrees directory if it is empty, as git does.
    local common, _ = Fs.absolute(self.commondir)
    if common ~= nil then local _, _ = sys.rmdir(common .. "/worktrees") end
    return pruned
  end
end

--- Implements [`Git.open`], returning this module's internal repository.
function Late.open(path?: string, opts?: Git.OpenOptions): (Repository) | (nil, Failure)
  local plain = opts ~= nil and opts.plain == true
  local start, atrouble = Fs.absolute(path or ".")
  if start == nil then return nil, atrouble end
  local top = start:gsub("/+$", "")
  local gitdir: string
  local given_dir = if plain then nil else Env.get("GIT_DIR") end
  if given_dir ~= nil and given_dir ~= "" then
    local named, ntrouble = Fs.absolute(given_dir)
    if named == nil then return nil, ntrouble end
    local found, trouble = GitPlaces.gitdir_of(named)
    if found == nil then return nil, trouble end
    if found == false then return refuse("GIT_DIR names no repository", given_dir) end
    gitdir = found
  else
    while true do
      local found, trouble = GitPlaces.gitdir_of((if top == "" then "" else top end) .. "/.git")
      if found == nil then return nil, trouble end
      if found ~= false then
        gitdir = found
        break
      end
      -- ENOENT distinguishes a missing repository from one this module refuses.
      if top == "" then
        return nil, Failure.system(sys.ENOENT, start, "git: not inside a git worktree")
      end
      top = top:match("^(.*)/[^/]*$") or ""
    end
  end
  local given_tree = if plain then "" else Env.get("GIT_WORK_TREE") or "" end
  local env_tree = given_tree ~= ""
  if env_tree then
    local named, ntrouble = Fs.absolute(given_tree)
    if named == nil then return nil, ntrouble end
    top = named:gsub("/+$", "")
  end
  if top == "" then top = "/" end
  -- Resolve symlinks now so a symlink swapped later on the path cannot redirect to another repository.
  local real_gitdir, _ = Fs.absolute(gitdir)
  if real_gitdir ~= nil then gitdir = real_gitdir end
  local index_file = gitdir .. "/index"
  local given_index = if plain then nil else Env.get("GIT_INDEX_FILE") end
  if given_index ~= nil and given_index ~= "" then
    local named, ntrouble = Fs.absolute(given_index)
    if named == nil then return nil, ntrouble end
    index_file = named
  end
  local shared = GitPlaces.shared_dir(gitdir)
  local commondir = shared or gitdir
  local head_text, _ = GitConfig.opening_text(gitdir .. "/HEAD")
  local branch: string? = if head_text ~= nil then head_text:match("^ref: refs/heads/(%S+)") else nil end
  local included: GitConfig.IncludeCount = { files = 0 }
  local function source(file: string): GitConfig.ConfigSource
    return { file = file, gitdir = gitdir, branch = branch, depth = 0, included = included }
  end
  local config, utrouble = GitConfig.user_config(included, gitdir, branch)
  if config == nil then return nil, utrouble end
  local repo_config: GitConfig.Values = {}
  local text, ctrouble = GitConfig.opening_text(commondir .. "/config")
  if text == nil then
    -- Not passed on as it is: ENOENT says that there is no repository.
    if ctrouble.errno == sys.ENOENT then
      return refuse("the repository has no config file", commondir)
    end
    return nil, ctrouble
  end
  local parsed, ptrouble = GitConfig.parse(text, repo_config, source(commondir .. "/config"))
  if not parsed then return nil, ptrouble end
  if GitConfig.bool(repo_config, "extensions.worktreeconfig", false) then
    local wt, _ = GitConfig.opening_text(gitdir .. "/config.worktree")
    if wt ~= nil then
      local ok, trouble = GitConfig.parse(wt, repo_config, source(gitdir .. "/config.worktree"))
      if not ok then return nil, trouble end
    end
  end
  local version = GitConfig.get(repo_config, "core.repositoryformatversion") or "0"
  if version ~= "0" and version ~= "1" then
    return refuse("repository format version " .. version .. " is not supported", commondir)
  end
  for name, values in pairs(repo_config) do
    local ext = name:match("^extensions%.(.+)$")
    if ext ~= nil and version == "1" then
      if KNOWN_EXTENSIONS[ext] == nil then
        return refuse("repository extension " .. ext .. " is not supported", commondir)
      end
      local value = (values[#values] or ""):lower()
      if ext == "objectformat" and value ~= "sha1" then
        return refuse("object format " .. value .. " is not supported", commondir)
      end
      if ext == "refstorage" and value ~= "files" then
        return refuse("ref storage " .. value .. " is not supported", commondir)
      end
    end
  end
  if GitConfig.bool(repo_config, "core.bare", false) and shared == nil and not env_tree then
    return refuse("a bare repository has no worktree", commondir)
  end
  -- git writes core.worktree in each submodule and can honor any directory there. Here the worktree is always the
  -- directory where `.git` was found, so config cannot redirect a checkout elsewhere. In a linked worktree, git
  -- ignores the main worktree's core.worktree unless extensions.worktreeConfig is set.
  local config_tree = GitConfig.get(repo_config, "core.worktree")
  if config_tree ~= nil and not env_tree and
      (shared == nil or GitConfig.bool(repo_config, "extensions.worktreeconfig", false)) then
    local named, _ = sys.realpath(GitPlaces.from_dir(gitdir, config_tree))
    local real_top, _ = sys.realpath(top)
    if named == nil or named ~= real_top then
      return refuse("core.worktree is " .. config_tree .. ", not " .. top, commondir)
    end
  end
  for name, values in pairs(repo_config) do
    local list = config[name]
    if list == nil then
      config[name] = values
    else
      for _, v in ipairs(values) do
        list[#list + 1] = v
      end
    end
  end
  -- A file written with the umask's modes would shut out other group members.
  local group = GitConfig.get(config, "core.sharedrepository")
  if group ~= nil and group ~= "umask" and GitConfig.bool(config, "core.sharedrepository", true) then
    return refuse("core.sharedRepository is " .. group .. ", and this module shares no repository with a group; " ..
        "`git config core.sharedRepository umask` turns it off", commondir)
  end
  local object_dirs: mut {string} = { commondir .. "/objects" }
  local alternates, _ = GitConfig.opening_text(commondir .. "/objects/info/alternates")
  if alternates ~= nil then
    for line in alternates:gmatch("[^\n]+") do
      if line:sub(1, 1) ~= "#" then
        object_dirs[#object_dirs + 1] = if line:sub(1, 1) == "/" then line else commondir .. "/objects/" .. line end
      end
    end
  end
  local repo: Repository = {
    gitdir = gitdir, commondir = commondir, worktree = top, index_file = index_file, config = config, local_config = repo_config,
    object_dirs = object_dirs, packs = nil, listed = nil, names = nil, peeks = 0, shallow_cache = nil, cache = {}, cached = 0, pack_trouble = nil,
  }
  return repo
end

--- Whether `name` is a ref name git accepts (check-ref-format). A valid ref is HEAD, or under refs/ with no `..`,
--- `@{`, empty or dot-led part, part ending in `.lock`, control byte, or any of ` ~^:?*[\`. A branch ref is
--- `refs/heads/<branch>`.
---
---     print(Git.valid_ref("refs/heads/topic"), Git.valid_ref("refs/heads/a..b"))
function Git.valid_ref(name: string): boolean
  return GitNames.valid_ref(name)
end

--- Opens the repository whose worktree contains `path` (default: the current directory), searching upward for `.git`
--- as git does. Fails on a bare repository, because this module requires a worktree. Also fails if `core.worktree`
--- points to a different directory than the worktree found; a submodule's `core.worktree`, as git writes it, points
--- to that worktree. `core.worktree` is ignored when GIT_WORK_TREE is set, and in a linked worktree unless
--- `extensions.worktreeConfig` is enabled, as in git. If neither `path` nor any parent directory has a repository,
--- the failure's errno is `ENOENT`.
---
--- Environment variables work as they do in git. GIT_DIR sets the repository directory, with the worktree set to
--- `path` (in git, the current directory) unless GIT_WORK_TREE is also set. GIT_WORK_TREE alone sets the worktree for
--- the repository found by searching upward from `path`. GIT_INDEX_FILE sets the index file. When `opts.plain` is
--- true, none of these variables is read, and the repository is found by searching upward from `path`.
function Git.open(path?: string, opts?: Git.OpenOptions): (Git.Repo) | (nil, Failure)
  return Late.open(path, opts)
end

--- Creates an empty repository at `path`, as `git init` does, with HEAD pointing to `branch` (default `main`), which
--- has no commits yet. Creates `path` and any missing parent directories. Fails if `path` already contains `.git`.
--- Leaves existing files in `path` untouched and untracked.
function Git.init(path: string, branch?: string): (Git.Repo) | (nil, Failure)
  local ref = "refs/heads/" .. (branch or "main")
  if ref:find("^refs/heads/%-") ~= nil or not GitNames.valid_ref(ref) then
    return refuse("not a branch name: " .. tostring(branch))
  end
  local top, trouble = absolute_new(path)
  if top == nil then return nil, trouble end
  local dirs, dtrouble = Fs.mkdirs(top)
  if not dirs then return nil, dtrouble end
  local gitdir = (if top == "/" then "" else top end) .. "/.git"
  -- Create the directory here; if another program creates it concurrently, fail.
  local made, _, errno = sys.mkdir(gitdir, DIR_MODE)
  if not made then
    if errno == sys.EEXIST then return refuse(top .. " holds a repository already") end
    return nil, Failure.system(errno, gitdir)
  end
  local function undo(_: nil, why: Failure): (nil, Failure)
    local _, _ = Fs.remove_tree(gitdir)
    return nil, why
  end
  for _, dir in ipairs({ "/objects/info", "/objects/pack", "/refs/heads", "/refs/tags" }) do
    local ok, why = Fs.mkdirs(gitdir .. dir)
    if not ok then return undo(nil, why) end
  end
  -- Probe whether the file system preserves file modes, as git does; a browser's file system does not.
  local file = gitdir .. "/config"
  local wrote, wtrouble = Fs.write(file, "", FILE_MODE)
  if not wrote then return undo(nil, wtrouble) end
  local before, _ = sys.lstat(file)
  local mode = if before ~= nil then before.mode & 0x1FF else FILE_MODE end
  local set, _ = sys.chmod(file, mode ~ 0x40)
  local after, _ = sys.lstat(file)
  local modes = set == true and after ~= nil and (after.mode & 0x1FF) == (mode ~ 0x40)
  if modes then
    local put_back, _, mode_errno = sys.chmod(file, mode)
    if not put_back then return undo(nil, Failure.system(mode_errno, file)) end
  end
  local config = "[core]\n\trepositoryformatversion = 0\n\tfilemode = " .. tostring(modes) ..
    "\n\tbare = false\n\tlogallrefupdates = true\n"
  local linked, _ = sys.symlink("config", gitdir .. "/link")
  if linked then
    local gone, gtrouble = Fs.remove(gitdir .. "/link")
    if not gone then return undo(nil, gtrouble) end
  end
  if not linked then config = config .. "\tsymlinks = false\n" end
  -- A file system that folds case finds the file by another spelling.
  local folded, _ = sys.lstat(gitdir .. "/CoNfIg")
  if folded ~= nil then config = config .. "\tignorecase = true\n" end
  wrote, wtrouble = Fs.write(file, config, FILE_MODE)
  if not wrote then return undo(nil, wtrouble!) end
  -- HEAD last: a directory without one is no repository yet.
  wrote, wtrouble = Fs.write(gitdir .. "/HEAD", "ref: " .. ref .. "\n", FILE_MODE)
  if not wrote then return undo(nil, wtrouble!) end
  local repo, otrouble = Late.open(top, { plain = true })
  if repo == nil then return undo(nil, otrouble) end
  return repo
end

--- Clones the repository at `url` (`https://host/owner/repo.git`) into `path`, as `git clone` does. Sets up `origin`
--- in config, fetches branches to `refs/remotes/origin/*`, and checks out `opts.branch` or the remote's HEAD branch.
--- `path` must not exist or must be an empty directory. On failure, removes what was created in `path`, but not
--- parent directories. Cloning an empty repository creates an empty local repository with `origin` configured. Runs
--- no hooks or filters from the repository. Fails when writing files if the repository has a submodule or attributes
--- that request a filter, as [`Repo.fast_forward`] does.
---
---     local repo = assert(Git.clone("https://github.com/owner/name.git", "name",
---       { depth = 1, timeout_ns = Clock.seconds(60) }))
---     print(repo.worktree)
-- TODO: a submodule is an empty directory once checkout_tree takes a gitlink of a new worktree, as git leaves it.
function Git.clone(url: string, path: string, opts: Git.CloneOptions): (Git.Repo) | (nil, Failure)
  local quoted = GitConfig.quoted(url)
  if quoted == nil then return refuse("a remote's URL holds a control character") end
  local branch = opts.branch
  if branch ~= nil and (branch == "" or not GitNames.valid_ref("refs/heads/" .. branch)) then
    return refuse("not a branch name: " .. branch)
  end
  local top, trouble = absolute_new(path)
  if top == nil then return nil, trouble end
  local there, _ = sys.lstat(top)
  if there ~= nil then
    if there.kind ~= "dir" then return refuse(top .. " exists and is not a directory") end
    local inside, itrouble = Fs.list(top)
    if inside == nil then return nil, itrouble end
    if #inside > 0 then
      return refuse(top .. " exists and is not empty; remove it first if an unfinished clone left it")
    end
  end
  local empty, etrouble = Git.init(top, branch)
  if empty == nil then return nil, etrouble end
  local function undo(_: nil, why: Failure): (nil, Failure)
    clear_out(top, there == nil)
    return nil, why
  end
  local one = if branch ~= nil then "refs/heads/" .. branch else "HEAD" end
  local function fetched(refs: {string}): (Git.Fetched) | (nil, Failure)
    return empty:fetch(url, refs, {
      headers = opts.headers, timeout_ns = opts.timeout_ns, classical = opts.classical, carrier = opts.carrier,
      limits = opts.limits, remote = "origin", depth = opts.depth, script = opts.script, sent = opts.sent,
    })
  end
  local file = empty.gitdir .. "/config"
  --- Writes `origin` to the config, fetching `which` branches and setting `short` to track it.
  local function configured(which: string, short: string): (true) | (nil, Failure)
    return GitConfig.change(file, function(text: string): string
      return text .. '[remote "origin"]\n\turl = ' .. quoted .. "\n\tfetch = " ..
        GitConfig.quoted("+refs/heads/" .. which .. ":refs/remotes/origin/" .. which)! .. "\n" .. GitConfig.upstream(short)
    end)
  end
  local got, ftrouble = fetched(if opts.depth ~= nil then { one } else { one, "refs/heads/*" } end)
  if got == nil then
    -- A repository with no commits has no HEAD or branch to fetch.
    if one ~= "HEAD" or ftrouble.errno ~= 0 or ftrouble.code ~= nil then
      return undo(nil, ftrouble)
    end
    local all, _ = fetched({ "refs/heads/*" })
    if all == nil or next(all.refs) ~= nil then return undo(nil, ftrouble) end
    local set, strouble = configured("*", "main")
    if not set then return undo(nil, strouble) end
    local repo, otrouble = Late.open(top, { plain = true })
    if repo == nil then return undo(nil, otrouble) end
    return repo
  end
  local ref = if branch ~= nil then "refs/heads/" .. branch else got.head end
  if ref == nil then
    return undo(refuse(url .. " has no branch for HEAD: name the branch to check out"))
  end
  local short = ref:gsub("^refs/heads/", "")
  local brought = if opts.depth ~= nil then short else "*" end
  local set, strouble = configured(brought, short)
  if not set then return undo(nil, strouble) end
  -- Write origin/HEAD only when that branch was fetched; a shallow clone of another branch does not fetch it.
  if got.head ~= nil and (opts.depth == nil or got.head == ref) then
    local marked, mtrouble = Fs.write(empty.gitdir .. "/refs/remotes/origin/HEAD",
      "ref: refs/remotes/origin/" .. got.head:sub(#"refs/heads/" + 1) .. "\n", FILE_MODE)
    if not marked then return undo(nil, mtrouble) end
  end
  local wrote, wtrouble = Fs.write(empty.gitdir .. "/HEAD", "ref: " .. ref .. "\n", FILE_MODE)
  if not wrote then return undo(nil, wtrouble) end
  local repo, otrouble = Late.open(top, { plain = true })
  if repo == nil then return undo(nil, otrouble) end
  local moved, mvtrouble = repo:fast_forward(got.refs[one]!)
  if moved == nil then return undo(nil, mvtrouble) end
  return repo
end

--- Sets `name` (such as `user.email`) to `value` in the config file at `path`, creating the file if missing, as
--- `git config` does. A file referenced by an `[include]` below the setting can still override it. An open
--- [`Git.Repo`] keeps the config it was opened with.
function Git.set_config(path: string, name: string, value: string): (true) | (nil, Failure)
  local section, key = name:match("^(%a[%w-]*)%.(%a[%w-]*)$")
  local quoted = GitConfig.quoted(value)
  if section == nil or key == nil then
    return refuse("not a name with a section and a key: " .. name)
  end
  if quoted == nil then
    return refuse("a value with a control character does not fit in a config file")
  end
  return GitConfig.change(path, function(text: string): string
    return GitConfig.with_setting(text, section!, key!, quoted!)
  end)
end

--- Returns the refs of the repository at `url` as a push sees them (the same first request that [`Repo.push`] makes),
--- mapping full ref names to oids. Lets a caller check before pushing whether a branch exists and where it points.
--- Fails on the same cases as a push: a URL with credentials, a status of 401, 403 or 404 ("refused the credentials,
--- or there is no such repository (status N)"), a redirect, or a server that does not speak smart-HTTP receive-pack.
--- `opts.script` and `opts.sent` apply to this single request.
function Git.remote_refs(url: string, opts: Git.PushOptions): ({string:string}) | (nil, Failure)
  local r, why_not = GitRemote.of(url, opts, "use that URL")
  if r == nil then return nil, why_not end
  local ad, atrouble = GitRemote.advertisement(r, "git-receive-pack")
  if ad == nil then return nil, atrouble end
  return ad.refs
end

--- Pushes one update like [`Repo.push`] using a pack built elsewhere, such as by a process that alone may read the
--- repository. Calls `pack` with the objects the remote holds; `pack` returns a version 2 pack of the objects
--- reachable from `update.new` (an oid) that the remote does not have. Does not call `pack` if the remote already has
--- the update.
function Git.push_pack(url: string, update: Git.Update, pack: function(haves: {string}): (string) | (nil, Failure),
                       opts: Git.PushOptions): (true) | (nil, Failure)
  if not GitNames.is_oid(update.new) then return refuse("not an object name: " .. update.new) end
  if opts.carrier ~= nil then return refuse("a carrier takes no pack") end
  local settled, why = GitRemote.settle_push(url, { update }, opts)
  if settled == nil then return nil, why end
  if #settled.commands == 0 then return true end
  local made, pack_why = pack(settled.there)
  if made == nil then return nil, pack_why end
  return GitRemote.send_push(url, settled, { made })
end

--- Returns the real paths of the git directories outside `top` for a worktree checked out there: its own git
--- directory and the common directory it shares with other worktrees. Returns an empty list if `.git` is a directory
--- inside `top`, or if those directories do not point back to `top` as git writes it (a linked worktree via its
--- `gitdir` file, or any other, such as a submodule, via `core.worktree`). Ignores the repository format, so
--- [`Git.open`] may still refuse it.
---
---     for _, dir in ipairs(Git.outside(".")) do
---       print(dir)
---     end
function Git.outside(top: string): {string}
  local real_top, _ = Fs.absolute(top)
  if real_top == nil then return {} end
  local named, _ = GitPlaces.gitdir_of(real_top .. "/.git")
  if named == nil or named == false then return {} end
  local gitdir, _ = Fs.absolute(named)
  if gitdir == nil or Fs.within(gitdir, real_top) then return {} end
  local shared = GitPlaces.shared_dir(gitdir)
  if shared ~= nil then
    if Fs.dirname(gitdir) ~= shared .. "/worktrees" then return {} end
    local text, _ = GitConfig.opening_text(gitdir .. "/gitdir")
    if text == nil then return {} end
    local back, _ = Fs.absolute(GitPlaces.from_dir(gitdir, (text:gsub("%s+$", ""))))
    return if back == real_top .. "/.git" then { gitdir, shared } else {} end
  end
  local config: GitConfig.Values = {}
  local included: GitConfig.IncludeCount = { files = 0 }
  -- git moves core.worktree to the second file where it turns on extensions.worktreeConfig (git sparse-checkout).
  for _, name in ipairs({ "/config", "/config.worktree" }) do
    if name == "/config" or GitConfig.bool(config, "extensions.worktreeconfig", false) then
      local text, _ = GitConfig.opening_text(gitdir .. name)
      local parsed, _ = GitConfig.parse(text or "", config, { file = gitdir .. name, gitdir = gitdir, depth = 0, included = included })
      if parsed == nil then return {} end
    end
  end
  local tree = GitConfig.get(config, "core.worktree")
  if tree == nil then return {} end
  local back, _ = Fs.absolute(GitPlaces.from_dir(gitdir, tree))
  return if back == real_top then { gitdir } else {} end
end

--- Returns the author for a commit made in `dir`, from GIT_AUTHOR_NAME and GIT_AUTHOR_EMAIL, the enclosing
--- repository's config, or the user's config if `dir` is not in a repository. Returns nil and a failure if none sets
--- an author.
---
---     local who = assert(Git.author("."))
---     print(who.name .. " <" .. who.email .. ">")
function Git.author(dir: string): (Git.Person) | (nil, Failure)
  local repo, _ = Late.open(dir, { plain = true })
  if repo ~= nil then return repo:identity("author") end
  local config, trouble = GitConfig.user_config({ files = 0 })
  if config == nil then return nil, trouble end
  return GitConfig.identity(config, "author")
end

return Git
