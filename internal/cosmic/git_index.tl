--- Git's index file, for [`cosmic.git`]: reads versions 2 to 4, a split index too, and writes one whole.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local sys = require("cosmic.sys")
local GitNames = require("internal.cosmic.git_names")
local GitLock = require("internal.cosmic.git_lock")
local type GitTypes = require("internal.cosmic.git_types")
local GitObjects = require("internal.cosmic.git_objects")

local U32 <const> = 0xFFFFFFFF
--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

local record GitIndex
  record Entry
    ctime: integer
    ctime_ns: integer
    mtime: integer
    mtime_ns: integer
    dev: integer
    ino: integer
    --- The mode as an integer: 0o100644, 0o100755, 0o120000, 0o160000.
    mode: integer
    uid: integer
    gid: integer
    size: integer
    --- The raw (20-byte) oid.
    oid: string
    --- The flags less the name length: assume-valid, extended, stage.
    flags: integer
    --- The extended flags (skip-worktree, intent-to-add); 0 if none.
    xflags: integer
    path: string
  end

  XFLAG_SKIP_WORKTREE: integer
  XFLAG_INTENT_TO_ADD: integer

  record Index
    entries: {Entry}
    --- The version it was read as (2 where there was no file): `add` writes it back as it was.
    mut version: integer
    --- The index file's mtime, for telling racily clean entries.
    mtime: integer
    mtime_ns: integer
    --- The index file's raw bytes, or "" if there was no file. A writer that read the index before taking the lock
    --- compares these bytes to verify the file did not change. The checksum alone is not enough because git writes
    --- zeros under index.skipHash.
    bytes: string
    --- The extensions a writer may keep, each its bytes; nil where the index had none: the cache
    --- tree (TREE), the resolve-undo list (REUC) and the untracked cache (UNTR).
    cache_tree?: string
    resolve_undo?: string
    untracked_cache?: string
  end
end

local FLAG_EXTENDED <const> = 0x4000

GitIndex.XFLAG_SKIP_WORKTREE = 0x4000
GitIndex.XFLAG_INTENT_TO_ADD = 0x2000

function GitIndex.stage_of(e: GitIndex.Entry): integer
  return (e.flags >> 12) & 3
end

--- Whether `a` sorts before `b` in the index: by path, then stage.
function GitIndex.entry_before(a: GitIndex.Entry, b: GitIndex.Entry): boolean
  if a.path ~= b.path then return a.path < b.path end
  return GitIndex.stage_of(a) < GitIndex.stage_of(b)
end

--- Returns whether `e`'s stat data cannot vouch for its content ("racily clean"). Its file changed at or after
--- `index` was written, so a change within the same clock tick leaves the stat data unchanged.
function GitIndex.racy_in(e: GitIndex.Entry, index: GitIndex.Index): boolean
  return e.mtime > index.mtime or (e.mtime == index.mtime and e.mtime_ns >= index.mtime_ns)
end

--- The entry of `path` for a file whose stat data is `st`, of no stage and with no flag set.
function GitIndex.entry_of(path: string, st: sys.Stat, mode: integer, oid: string): GitIndex.Entry
  return {
    ctime = st.ctime, ctime_ns = st.ctime_ns, mtime = st.mtime, mtime_ns = st.mtime_ns,
    dev = st.dev, ino = st.ino, mode = mode, uid = st.uid, gid = st.gid, size = st.size,
    oid = oid, flags = 0, xflags = 0, path = path,
  }
end

--- What one index file holds, as it stands in the file.
local record IndexFile
  version: integer
  entries: {GitIndex.Entry}
  --- How many entries have no path, as only a split index's replacements do.
  nameless: integer
  --- Each extension's bytes, by its signature.
  extensions: {string:string}
  --- The file's trailing 20 bytes: its checksum, or zeros where git left it out.
  sum: string
end

--- The index file `data`, read from `path`.
local function parse_index(data: string, path: string): (IndexFile) | (nil, Failure)
  if #data < 32 or data:sub(1, 4) ~= "DIRC" then return refuse("not an index file", path) end
  local body = data:sub(1, -21)
  local sum = data:sub(-20)
  if sum ~= string.rep("\0", 20) and Hash.digest("unsafe-sha1", body) ~= sum then
    return refuse("index checksum mismatch", path)
  end
  local version, count = string.unpack(">I4I4", data, 5)
  if version < 2 or version > 4 then
    return refuse("index version " .. tostring(version) .. " is not supported", path)
  end
  local entries: mut {GitIndex.Entry} = {}
  local nameless = 0
  local at = 13
  local previous = ""
  for _ = 1, count do
    if at + 62 > #body then return refuse("index is truncated", path) end
    local ctime, ctime_ns, mtime, mtime_ns, dev, ino, mode, uid, gid, size, oid, flags, next_at =
      string.unpack(">I4I4I4I4I4I4I4I4I4I4c20I2", body, at)
    at = next_at
    local xflags = 0
    if (flags & FLAG_EXTENDED) ~= 0 then
      if version < 3 then return refuse("extended flags in a version 2 index", path) end
      if at + 1 > #body then return refuse("index is truncated", path) end
      xflags, at = string.unpack(">I2", body, at)
    end
    local entry_path: string
    if version == 4 then
      local strip: integer
      local read = GitObjects.offset_varint(body, at)
      strip, at = read.value, read.after
      local nul = body:find("\0", at, true)
      if nul == nil or strip > #previous then return refuse("index entry is malformed", path) end
      entry_path = previous:sub(1, #previous - strip) .. body:sub(at, nul - 1)
      at = nul + 1
    else
      local nul = body:find("\0", at, true)
      if nul == nil then return refuse("index entry is malformed", path) end
      local start = at
      entry_path = body:sub(at, nul - 1)
      local fixed = if (flags & FLAG_EXTENDED) ~= 0 then 64 else 62 end
      local len = fixed + #entry_path
      at = start + ((len + 8) // 8) * 8 - fixed
    end
    previous = entry_path
    -- Another tool may have written the index: a path git refuses
    -- would have status and diff read beside or outside the worktree.
    if entry_path == "" then nameless = nameless + 1 end
    local bad = if entry_path ~= "" then GitNames.path_trouble(entry_path) else nil end
    if bad ~= nil then return refuse("the index holds a path git refuses: " .. bad, entry_path) end
    entries[#entries + 1] = {
      ctime = ctime, ctime_ns = ctime_ns, mtime = mtime, mtime_ns = mtime_ns,
      dev = dev, ino = ino, mode = mode, uid = uid, gid = gid, size = size,
      oid = oid, flags = flags & 0xF000, xflags = xflags, path = entry_path,
    }
  end
  local extensions: mut {string:string} = {}
  while at + 7 <= #body do
    local sig, len = string.unpack(">c4I4", body, at)
    local first = sig:byte(1)!
    if (first < 65 or first > 90) and sig ~= "link" and sig ~= "sdir" then
      return refuse("index extension \"" .. sig .. "\" is not supported", path)
    end
    if sig == "sdir" then return refuse("a sparse index is not supported", path) end
    if at + 8 + len > #body + 1 then return refuse("index is truncated", path) end
    extensions[sig] = body:sub(at + 8, at + 7 + len)
    at = at + 8 + len
  end
  return { version = version, entries = entries, nameless = nameless, extensions = extensions, sum = sum }
end

--- What [`bitmap_at`] reads.
local record Bitmap
  --- The positions (0-based) it sets, in order.
  set: {integer}
  --- Where the byte after it is.
  stop: integer
end

--- Reads the EWAH bitmap starting at `at` in `data` and returns its set positions. As git writes one, the bitmap
--- holds its length in bits, its count of 64-bit words, the words, and the position of the last marker word. Each
--- marker gives how many words of its lowest bit follow (32 bits) and how many literal words follow (31 bits).
--- Returns nil if the bitmap is malformed or sets a position of `count` or more.
local function bitmap_at(data: string, at: integer, count: integer): Bitmap?
  if at + 7 > #data then return nil end
  local _, words, from = string.unpack(">I4I4", data, at)
  local stop = from + 8 * words
  if stop + 3 > #data then return nil end
  local set: mut {integer} = {}
  local bit = 0
  while from < stop do
    local marker, literals_at = string.unpack(">I8", data, from)
    from = literals_at
    local run = 64 * ((marker >> 1) & U32)
    if (marker & 1) ~= 0 then
      if bit + run > count then return nil end
      for i = bit, bit + run - 1 do
        set[#set + 1] = i
      end
    end
    bit = bit + run
    local literals = marker >> 33
    if from + 8 * literals > stop then return nil end
    for _ = 1, literals do
      local word, next_at = string.unpack(">I8", data, from)
      from = next_at
      for i = 0, 63 do
        if ((word >> i) & 1) ~= 0 then
          if bit + i >= count then return nil end
          set[#set + 1] = bit + i
        end
      end
      bit = bit + 64
    end
  end
  return { set = set, stop = stop + 4 }
end

--- Resolves the entries of a split index (core.splitIndex). `file`, read from `path`, holds changes to the shared
--- index named by its `link` extension (`sharedindex.<oid>` in `gitdir`). The changes specify which shared entries
--- are deleted, which are replaced (by `file`'s first entries, which omit their paths), and which entries are added.
local function split_entries(file: IndexFile, link: string, path: string, gitdir: string): ({GitIndex.Entry}) | (nil, Failure)
  local function malformed(): (nil, Failure)
    return refuse("the index's link extension is malformed", path)
  end
  if #link < 20 then return malformed() end
  local oid = link:sub(1, 20)
  -- No shared index: the file holds every entry.
  if oid == string.rep("\0", 20) then
    if file.nameless > 0 then return malformed() end
    return file.entries
  end
  local shared_path = gitdir .. "/sharedindex." .. Codec.hex(oid)
  local data, trouble = Fs.read(shared_path)
  if data == nil then return nil, trouble end
  local shared, strouble = parse_index(data, shared_path)
  if shared == nil then return nil, strouble end
  if shared.sum ~= oid then
    return refuse("the shared index is not the one its name says", shared_path)
  end
  if shared.nameless > 0 or shared.extensions["link"] ~= nil then
    return refuse("the shared index is malformed", shared_path)
  end
  local deletes, replaces: {integer}, {integer} = {}, {}
  if #link > 20 then
    local d = bitmap_at(link, 21, #shared.entries)
    if d == nil then return malformed() end
    local r = bitmap_at(link, d.stop, #shared.entries)
    if r == nil or r.stop ~= #link + 1 then return malformed() end
    deletes, replaces = d.set, r.set
  end
  local gone: mut {integer:boolean} = {}
  for _, i in ipairs(deletes) do
    gone[i + 1] = true
  end
  local replaced: mut {integer:GitIndex.Entry} = {}
  for n, i in ipairs(replaces) do
    local e = file.entries[n]
    if e == nil or e.path ~= "" then return malformed() end
    replaced[i + 1] = { ...e, path = shared.entries[i + 1]!.path }
  end
  if file.nameless ~= #replaces then return malformed() end
  -- An added entry replaces a shared entry with the same path and stage. An added entry at stage 0 replaces every
  -- stage for that path, as git's add_index_entry does.
  local added: mut {string:mut {integer:boolean}} = {}
  local entries: mut {GitIndex.Entry} = {}
  for n = #replaces + 1, #file.entries do
    local e = file.entries[n]!
    local stages = added[e.path] or {}
    stages[GitIndex.stage_of(e)] = true
    added[e.path] = stages
    entries[#entries + 1] = e
  end
  for i, e in ipairs(shared.entries) do
    local now = replaced[i] or e
    local over = added[now.path]
    if gone[i] == nil and (over == nil or (over[0] == nil and over[GitIndex.stage_of(now)] == nil)) then
      entries[#entries + 1] = now
    end
  end
  table.sort(entries, GitIndex.entry_before)
  return entries
end

--- Reads the index at `path` for the worktree whose git directory is `gitdir` (where a split index's shared index
--- lives).
function GitIndex.read(path: string, gitdir: string): (GitIndex.Index) | (nil, Failure)
  local data, trouble = Fs.read(path)
  if data == nil then
    if trouble.errno == sys.ENOENT then
      return { entries = {}, version = 2, mtime = 0, mtime_ns = 0, bytes = "" }
    end
    return nil, trouble
  end
  local st, strouble = Fs.stat(path)
  if st == nil then return nil, strouble end
  local file, ftrouble = parse_index(data, path)
  if file == nil then return nil, ftrouble end
  local entries = file.entries
  local link = file.extensions["link"]
  if link ~= nil then
    local joined, jtrouble = split_entries(file, link, path, gitdir)
    if joined == nil then return nil, jtrouble end
    entries = joined
  elseif file.nameless > 0 then
    return refuse("the index holds a path git refuses: " .. GitNames.path_trouble("")!, path)
  end
  return {
    entries = entries, version = file.version, mtime = st.mtime, mtime_ns = st.mtime_ns, bytes = data,
    cache_tree = file.extensions["TREE"], resolve_undo = file.extensions["REUC"],
    untracked_cache = file.extensions["UNTR"],
  }
end

--- Marks each ancestor directory of `path` in `dirs`, stopping at a directory already marked (whose own ancestors are
--- marked too).
function GitIndex.mark_dirs(dirs: mut {string:boolean}, path: string)
  local dir = Fs.dirname(path)
  while dir ~= "." and dirs[dir] == nil do
    dirs[dir] = true
    dir = Fs.dirname(dir)
  end
end

--- The paths of `files` that are both a file and a directory, sorted.
function GitIndex.clashing(files: {string:GitTypes.TreeEntry}): {string}
  local dirs: mut {string:boolean} = {}
  for path in pairs(files) do
    GitIndex.mark_dirs(dirs, path)
  end
  local out: mut {string} = {}
  for path in pairs(files) do
    if dirs[path] == true then out[#out + 1] = path end
  end
  table.sort(out)
  return out
end

--- Updates a cache tree's bytes (`tree`) for an index whose entries at `changed` paths changed. Each directory on the
--- way to a changed path is marked unknown so git recomputes it, and any directory now occupied by a file is removed.
--- Returns nil if `tree` is malformed. Each node holds its name, a NUL, its entry count (-1 if unknown), a space, its
--- subtree count, a newline, its raw tree oid (when known), and its subtrees.
function GitIndex.cache_tree_without(tree: string, changed: {string:boolean}): string?
  local stale: mut {string:boolean} = { [""] = true }
  for path in pairs(changed) do
    GitIndex.mark_dirs(stale, path)
  end
  local at = 1
  -- Returns the updated bytes for the node at `at` under `above`, or "" if the node is removed.
  local function node(above: string, depth: integer): string?
    local nul = tree:find("\0", at, true)
    if nul == nil or depth > GitObjects.MAX_TREE_DEPTH then return nil end
    local name = tree:sub(at, nul - 1)
    local dir = if above == "" then name else above .. "/" .. name end
    local count, subtrees, after = tree:match("^(%-?%d+) (%d+)\n()", nul + 1)
    if count == nil or subtrees == nil or after == nil then return nil end
    local known = count:sub(1, 1) ~= "-"
    at = if known then after + 20 else after end
    if at > #tree + 1 then return nil end
    local oid = if known then tree:sub(after, at - 1) else "" end
    local below: mut {string} = {}
    for _ = 1, math.tointeger(tonumber(subtrees)) or 0 do
      local sub = node(dir, depth + 1)
      if sub == nil then return nil end
      if sub ~= "" then below[#below + 1] = sub end
    end
    if dir ~= "" and changed[dir] == true then return "" end
    if stale[dir] == true then count, oid = "-1", "" end
    return name .. "\0" .. count .. " " .. tostring(#below) .. "\n" .. oid .. table.concat(below)
  end
  local top = node("", 0)
  if top == nil or at ~= #tree + 1 then return nil end
  return top
end

--- Returns the raw oid of each directory's tree that `index` knows, by path (`""`, `src/`). git keeps them in the cache
--- tree, and forgets those above an entry that changes, so the entries below a known directory are what its tree holds.
--- Returns an empty table if the cache tree is absent or malformed. [`GitIndex.cache_tree_without`] gives its format.
function GitIndex.known_trees(index: GitIndex.Index): {string:string}
  local tree = index.cache_tree
  if tree == nil then return {} end
  local known: mut {string:string} = {}
  local at = 1
  -- Reads the node at `at` under `above`, and returns whether it is well formed.
  local function node(above: string, depth: integer): boolean
    local nul = tree:find("\0", at, true)
    if nul == nil or depth > GitObjects.MAX_TREE_DEPTH then return false end
    local dir = if depth == 0 then "" else above .. tree:sub(at, nul - 1) .. "/" end
    local count, subtrees, after = tree:match("^(%-?%d+) (%d+)\n()", nul + 1)
    if count == nil or subtrees == nil or after == nil then return false end
    at = after
    if count:sub(1, 1) ~= "-" then
      at = after + 20
      if at > #tree + 1 then return false end
      known[dir] = tree:sub(after, at - 1)
    end
    for _ = 1, math.tointeger(tonumber(subtrees)) or 0 do
      if not node(dir, depth + 1) then return false end
    end
    return true
  end
  if not node("", 0) or at ~= #tree + 1 then return {} end
  return known
end

--- The offset varint of `n`: what [`GitObjects.offset_varint`] reads.
local function offset_varint_bytes(n: integer): string
  local out: mut {string} = { string.char(n & 0x7F) }
  n = n >> 7
  while n > 0 do
    n = n - 1
    table.insert(out, 1, string.char(0x80 | (n & 0x7F)))
    n = n >> 7
  end
  return table.concat(out)
end

--- Encodes `entries` as index bytes in `version` (4 for path-compressed entries, as a repository with index.version 4
--- keeps them; otherwise 2, or 3 when an entry has extended flags). `extensions` is written after the entries
--- ([`GitIndex.extension`]). Other extensions are omitted: the file system monitor token (FSMN) and entry offset tables (EOIE,
--- IEOT) are caches git rebuilds, and a split index (link) is written whole for git to split again. Entries whose
--- paths are in `smudged` are written with size 0 so their content is checked next time.
local function index_bytes(entries: {GitIndex.Entry}, smudged: {string:boolean}, version: integer, extensions: string): string
  local compressed = version == 4
  version = 2
  if compressed then version = 4 end
  for _, e in ipairs(entries) do
    if e.xflags ~= 0 and version == 2 then version = 3 end
  end
  local parts: mut {string} = { string.pack(">c4I4I4", "DIRC", version, #entries) }
  local previous = ""
  for _, e in ipairs(entries) do
    local size = if smudged[e.path] == true then 0 else e.size end
    local flags = (e.flags & 0x3000) | (if #e.path < 0xFFF then #e.path else 0xFFF end)
    if e.xflags ~= 0 then flags = flags | FLAG_EXTENDED end
    local fixed = 62
    parts[#parts + 1] = string.pack(">I4I4I4I4I4I4I4I4I4I4c20I2",
      e.ctime & U32, e.ctime_ns & U32, e.mtime & U32, e.mtime_ns & U32, e.dev & U32, e.ino & U32,
      e.mode, e.uid & U32, e.gid & U32, size & U32, e.oid, flags)
    if e.xflags ~= 0 then
      parts[#parts + 1] = string.pack(">I2", e.xflags)
      fixed = 64
    end
    if compressed then
      local common = 0
      local limit = math.min(#previous, #e.path)
      while common < limit and previous:byte(common + 1) == e.path:byte(common + 1) do
        common = common + 1
      end
      parts[#parts + 1] = offset_varint_bytes(#previous - common) .. e.path:sub(common + 1) .. "\0"
      previous = e.path
    else
      local len = fixed + #e.path
      parts[#parts + 1] = e.path .. string.rep("\0", ((len + 8) // 8) * 8 - len)
    end
  end
  parts[#parts + 1] = extensions
  local body = table.concat(parts)
  return body .. Hash.digest("unsafe-sha1", body)
end

--- The index extension `signature` of the bytes `data`, as a file holds it; "" where `data` is nil.
function GitIndex.extension(signature: string, data: string?): string
  if data == nil then return "" end
  return string.pack(">c4s4", signature, data)
end

--- Returns the paths in `entries` (carried from `index` into a new index) whose stat data `index` could not vouch for
--- (see [`GitIndex.racy_in`]). Because the new index is written later, its mtime would make those entries look clean; writing
--- them with size 0 (as git smudges them) forces their content to be read next time. An entry whose file was just
--- read has stat data taken before the read, and the new index's own mtime covers a change in the tick it is written
--- in. A change in the tick of the lstat when the index is written in a later tick is missed, as git misses it.
function GitIndex.carried_racy(entries: {GitIndex.Entry}, index: GitIndex.Index): {string:boolean}
  local smudged: mut {string:boolean} = {}
  for _, e in ipairs(entries) do
    if GitIndex.racy_in(e, index) then smudged[e.path] = true end
  end
  return smudged
end

--- Writes the index of `entries` to its held lock `lock`; see [`index_bytes`].
function GitIndex.write(lock: GitLock.Lock, entries: {GitIndex.Entry}, smudged: {string:boolean}, version: integer,
                        extensions: string): (true) | (nil, Failure)
  local fd, _, errno = sys.open(lock.file, sys.O_WRONLY | sys.O_TRUNC)
  if fd == nil then return nil, Failure.system(errno, lock.file) end
  local file = Fs.from_fd(fd)
  local ok, trouble = file:write(index_bytes(entries, smudged, version, extensions))
  local closed, ctrouble = file:close()
  if not ok then return nil, trouble end
  if not closed then return nil, ctrouble end
  return true
end

return GitIndex
