--- The index of [`cosmic.git`] against HEAD and the worktree: status, diff, add, and the tree a commit takes.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Diff = require("cosmic.diff")
local sys = require("cosmic.sys")
local GitTypes = require("internal.cosmic.git_types")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitLock = require("internal.cosmic.git_lock")
local GitConfig = require("internal.cosmic.git_config")
local GitRules = require("internal.cosmic.git_rules")
local GitIndex = require("internal.cosmic.git_index")
local GitPlaces = require("internal.cosmic.git_places")
local GitFiles = require("internal.cosmic.git_files")
local GitPack = require("internal.cosmic.git_pack")
local GitStore = require("internal.cosmic.git_store")
local GitRefs = require("internal.cosmic.git_refs")
local GitWorktree = require("internal.cosmic.git_worktree")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

local function new_batch(): GitPack.Batch
  return { objects = {}, held = {}, bytes = 0 }
end

--- The index of one worktree.
local class Staging
  gitdir: string
  --- The index file: `gitdir`/index, or GIT_INDEX_FILE.
  index_file: string
  --- Only the repository's own config files (no global or system files), for reads that must not depend on the user's
  --- host.
  local_config: GitConfig.Values
  store: GitStore.Store
  refs: GitRefs.Refs
  work: GitWorktree.Worktree

  function index_path(self): string
    return self.index_file
  end

  function status(self): (GitTypes.Status) | (nil, Failure)
    local ref, rtrouble = self.refs:head_ref()
    if ref == nil then return nil, rtrouble end
    local head, htrouble = self.refs:head()
    if head == nil then return nil, htrouble end
    local index, itrouble = GitIndex.read(self:index_path(), self.gitdir)
    if index == nil then return nil, itrouble end
    -- Where the index knows a directory's tree and HEAD has the same, nothing below is staged and the tree is not read.
    local known = GitIndex.known_trees(index)
    local same: mut {string:boolean} = {}
    local recorded, ctrouble = self.store:recorded_at(head, function(dir: string, oid: string): boolean
      if known[dir] ~= oid then return false end
      same[dir] = true
      return true
    end)
    if recorded == nil then return nil, ctrouble end
    -- Whether `dir` (`""`, `src/`) is in such a directory.
    local function as_head(dir: string): boolean
      local is = same[dir]
      if is == nil then
        is = dir ~= "" and as_head(dir:match("^(.*/)[^/]*/$") or "")
        same[dir] = is
      end
      return is
    end
    local staged: mut {GitTypes.Change} = {}
    local unstaged: mut {GitTypes.Change} = {}
    local unmerged: mut {string} = {}
    local filtered: mut {string} = {}
    local attrs: GitWorktree.AttrCache = { dirs = {} }
    local fresh: mut {GitIndex.Entry} = {}
    local dirs: GitFiles.RealDirs = { top = self.work.worktree, known = {} }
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
        if was == nil and (same[""] == true or as_head(e.path:match("^(.*/)") or "")) then
          -- Nothing is staged.
        elseif intended then
          -- Intent-to-add paths are reported only as unstaged below.
        elseif was == nil then
          staged[#staged + 1] = { path = e.path, kind = "added" }
        elseif (was.mode & 0xF000) ~= (e.mode & 0xF000) then
          staged[#staged + 1] = { path = e.path, kind = "typechange" }
        elseif was.oid ~= e.oid or was.mode ~= e.mode then
          staged[#staged + 1] = { path = e.path, kind = "modified" }
        end
        local change, wtrouble = self.work:worktree_change(e, index, attrs, dirs, filtered, fresh)
        if change == nil then return nil, wtrouble end
        if change ~= false then unstaged[#unstaged + 1] = { path = e.path, kind = change } end
      end
    end
    for path in pairs(recorded) do
      if in_index[path] ~= true then staged[#staged + 1] = { path = path, kind = "deleted" } end
    end
    table.sort(staged, function(a: GitTypes.Change, b: GitTypes.Change): boolean
      return a.path < b.path
    end)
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
    local excludes = GitConfig.get(self.refs.config, "core.excludesfile") or GitConfig.user_file("ignore")
    for _, file in ipairs({ if excludes ~= nil then GitConfig.expand_home(excludes) else "" end, self.store.commondir .. "/info/exclude" }) do
      if file ~= "" then
        local text, _ = Fs.read(file, GitRules.MAX_RULES + 1)
        if text ~= nil then
          local more, mtrouble = GitRules.more_ignores(base, text, "", file)
          if more == nil then return nil, mtrouble end
          base = more
        end
      end
    end
    return self.work:others(index, base, GitConfig.bool(self.refs.config, "core.ignorecase", false), false)
  end

  function ignored(self): ({string}) | (nil, Failure)
    local index, trouble = GitIndex.read(self:index_path(), self.gitdir)
    if index == nil then return nil, trouble end
    return self.work:others(index, { rules = {}, size = 0 }, GitConfig.bool(self.local_config, "core.ignorecase", false), true)
  end

  --- Returns the diff text for `r` or the worktree `blob`: a blob's bytes, or a submodule's commit line.
  function diff_side(self, r: GitFiles.Recorded?, blob: string?): (string) | (nil, Failure)
    if r == nil then return "" end
    if r.mode == 0xE000 then return "Subproject commit " .. Codec.hex(r.oid) .. "\n" end
    if blob ~= nil then return blob end
    local object, trouble = self.store:read(Codec.hex(r.oid))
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
    local head, htrouble = self.refs:head()
    if head == nil then return nil, htrouble end
    local recorded, ctrouble = self.store:recorded_at(head)
    if recorded == nil then return nil, ctrouble end
    local function abbrev(r: GitFiles.Recorded?): string
      if r == nil then return "0000000" end
      return Codec.hex(r.oid):sub(1, 7)
    end
    -- One side's file: its mode and bytes; a submodule's directory is its HEAD commit.
    local dirs: GitFiles.RealDirs = { top = self.work.worktree, known = {} }
    local function now(path: string): (GitFiles.Seen) | (nil, Failure)
      if not GitFiles.in_real_dirs(dirs, path) then return {} end
      local full = self.work.worktree .. "/" .. path
      local st, _ = sys.lstat(full)
      if st ~= nil and st.kind == "dir" and GitPlaces.holds_repository(full) then
        local sub = GitPlaces.submodule_head(full)
        if sub == nil then return {} end
        return { recorded = { mode = 0xE000, oid = GitNames.raw_of(sub) } }
      end
      local seen, trouble = self.work:hash_worktree(path, if recorded[path] ~= nil then recorded[path]!.mode else nil end)
      if seen == nil then return nil, trouble end
      return seen
    end
    local high = GitConfig.bool(self.refs.config, "core.quotepath", true)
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

  function add(self, paths: {string}, opts?: GitTypes.AddOptions): (true) | (nil, Failure)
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
      local wanted = GitConfig.get(self.refs.config, "index.version")
      if wanted == "4" or (wanted == nil and GitConfig.bool(self.refs.config, "feature.manyfiles", false)) then
        index.version = 4
      end
    end
    local attrs: GitWorktree.AttrCache = { dirs = {}, deadline = deadline }
    local drop: mut {string:boolean} = {}
    local put: mut {string:GitIndex.Entry} = {}
    local known: {string:GitIndex.Entry} = written or {}
    local dirs: GitFiles.RealDirs = { top = self.work.worktree, known = {} }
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
      local path, ntrouble = self.work:index_name(given, indexed)
      if path == nil then return nil, ntrouble end
      local old = by_path[path]
      local seen: GitFiles.Seen = {}
      if GitFiles.in_real_dirs(dirs, path) then
        local found, strouble = self.work:hash_worktree(path, if old ~= nil then old.mode else nil end)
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
          local found, ftrouble = self.work:filter_trouble(attrs, path, blob)
          if found == nil then return nil, ftrouble end
          why = found
        end
        if why ~= false then
          return nil, Failure.new("git: not added: " .. path .. " needs " .. why, path)
        end
        local oid, wtrouble = self.store:write_object("blob", blob, batch)
        if oid == nil then return nil, wtrouble end
        put[path] = GitIndex.entry_of(path, st, now.mode, now.oid)
      elseif st ~= nil and st.kind == "dir" and indexed(path) and (old == nil or old.mode ~= 0xE000) and
          not GitPlaces.holds_repository(self.work.worktree .. "/" .. path) then
        -- A directory where the index has a file: the file is gone, and the files beneath are paths of their own.
      elseif st ~= nil then
        return nil, Failure.new("git: not a file or a symbolic link; name each file in a directory", path)
      elseif old == nil and unmerged[path] == nil then
        return nil, Failure.new("git: no such file, and none in the index", path)
      end
    end
    -- Before the index names them.
    local settled, btrouble = self.store:keep_batch(batch)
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
      return self.store:write_object("tree", table.concat(body), batch)
    end
    local tree, trouble = write(top)
    if tree == nil then return nil, trouble end
    local stored, ktrouble = self.store:keep_batch(batch)
    if not stored then return nil, ktrouble end
    return tree
  end

  --- Returns the worktree's status, or fails if any tracked file has changes.
  function unchanged(self): (GitTypes.Status) | (nil, Failure)
    local st, trouble = self:status()
    if st == nil then return nil, trouble end
    if #st.staged > 0 or #st.unstaged > 0 or #st.unmerged > 0 or #st.filtered > 0 then
      return refuse("the worktree has changes to tracked files; commit them or set them aside first")
    end
    return st
  end

  --- Writes a tree from `files` and returns its oid.
  function tree_of_files(self, files: {string:GitTypes.TreeEntry}): (string) | (nil, Failure)
    local entries: mut {GitIndex.Entry} = {}
    for path, e in pairs(files) do
      entries[#entries + 1] = { ctime = 0, ctime_ns = 0, mtime = 0, mtime_ns = 0, dev = 0, ino = 0,
        mode = GitObjects.mode_number(e.mode), uid = 0, gid = 0, size = 0, oid = GitNames.raw_of(e.oid), flags = 0, xflags = 0,
        path = path }
    end
    table.sort(entries, GitIndex.entry_before)
    return self:tree_of(entries)
  end
end

local record GitStaging
  type Staging = Staging
end

--- Returns the index at `index_file`, for the worktree `work`. `local_config` is the repository's own config.
function GitStaging.of(store: GitStore.Store, refs: GitRefs.Refs, work: GitWorktree.Worktree, index_file: string,
                       local_config: GitConfig.Values): Staging
  local staging: Staging = {
    store = store, refs = refs, work = work, gitdir = refs.gitdir, index_file = index_file, local_config = local_config,
  }
  return staging
end

return GitStaging
