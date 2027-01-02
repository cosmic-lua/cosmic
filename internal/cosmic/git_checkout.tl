--- The change of a worktree from one tree to another, for [`cosmic.git`], with HEAD and the index.

local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Rand = require("cosmic.rand")
local sys = require("cosmic.sys")
local GitTypes = require("internal.cosmic.git_types")
local HeldTree = require("internal.cosmic.held_tree")
local GitNames = require("internal.cosmic.git_names")
local GitLock = require("internal.cosmic.git_lock")
local GitConfig = require("internal.cosmic.git_config")
local GitRules = require("internal.cosmic.git_rules")
local GitIndex = require("internal.cosmic.git_index")
local GitFiles = require("internal.cosmic.git_files")
local GitWorktree = require("internal.cosmic.git_worktree")
local GitStaging = require("internal.cosmic.git_staging")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")
local DIR_MODE <const> = 0x1ff

local record GitCheckout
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
local function checkout_tree(staging: GitStaging.Staging, old: {string:GitTypes.TreeEntry}, new: {string:GitTypes.TreeEntry}, verb: string,
                             index_lock: GitLock.Lock, fresh?: boolean): (boolean) | (nil, Failure)
  -- A fresh worktree has nothing to preserve. Its HEAD already points to the target commit, so status would report
  -- every file as deleted.
  local st: GitTypes.Status = { staged = {}, unstaged = {}, unmerged = {}, untracked = {}, filtered = {} }
  if fresh ~= true then
    local seen, strouble = staging:unchanged()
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
      if #staging.work.worktree + 1 + #path > 4095 then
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
  local fold = GitConfig.bool(staging.refs.config, "core.ignorecase", false)
  local links = GitConfig.bool(staging.refs.config, "core.symlinks", true)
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
      local target, ttrouble = staging.store:read_kind(e.oid, "blob")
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
  local attrs: GitWorktree.AttrCache = { dirs = {} }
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
      local text, ttrouble = staging.store:read_kind(e.oid, "blob")
      if text == nil then return nil, ttrouble end
      own = GitRules.parse_attributes(text.data, dir)
    end
    attrs.dirs[dir] = own
  end
  for _, path in ipairs(writes) do
    local e = new[path]!
    local blob, btrouble = staging.store:read_kind(e.oid, "blob")
    if blob == nil then return nil, btrouble end
    blobs[path] = blob.data
    if e.mode == "120000" then
      if GitNames.is_gitmodules(path) then
        return refuse(path .. ": .gitmodules may not be a symbolic link")
      end
    else
      local why, ftrouble = staging.work:filter_trouble(attrs, path, blob.data)
      if why == nil then return nil, ftrouble end
      if why ~= false then
        return refuse(path .. " needs " .. why .. ", which " .. verb .. " does not apply")
      end
    end
  end
  -- No untracked entry may stand where a new file or its parent directory goes. Check each path component from its
  -- parent. A link where a directory goes is in the way.
  local opened, held_trouble = HeldTree.open(staging.work.worktree)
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
            local left, ltrouble = staging.work:left_in(prefix, going_keys, going_dirs, fold)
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
  -- mtime match the staged file. Omit any file changed since staging so [`GitStaging.Staging.add_held`] reads it.
  local entries: mut {string:GitIndex.Entry} = {}
  for _, w in ipairs(staged) do
    local of, was = w.of, w.st
    if of ~= nil and was ~= nil then
      local now, _ = sys.lstat(staging.work.worktree .. "/" .. of)
      if now ~= nil and now.kind == was.kind and now.ino == was.ino and now.dev == was.dev and
          now.size == was.size and now.mode == was.mode and now.mtime == was.mtime and
          now.mtime_ns == was.mtime_ns then
        local e = new[of]!
        local mode = if e.mode == "120000" then 0xA000 elseif e.mode == "100755" then 0x81ED else 0x81A4 end
        entries[of] = GitIndex.entry_of(of, now, mode, GitNames.raw_of(e.oid))
      end
    end
  end
  local added, atrouble = staging:add_held(index_lock, paths, entries)
  if not added then return nil, atrouble end
  return true
end

--- Updates the worktree and index from `old` to `new` using [`checkout_tree`]. Holds the index lock from before
--- calling `ready` (if given) until the end.
function GitCheckout.change_files(staging: GitStaging.Staging, old: {string:GitTypes.TreeEntry}, new: {string:GitTypes.TreeEntry}, verb: string, fresh?: boolean,
                                  ready?: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
  local taken, ltrouble = GitLock.take(staging:index_path(), "")
  if taken == nil then return nil, ltrouble end
  local lock <close> = taken
  if ready ~= nil then
    local ok, trouble = ready()
    if not ok then return nil, trouble end
  end
  local wrote, trouble = checkout_tree(staging, old, new, verb, lock, fresh)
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
function GitCheckout.move_head(staging: GitStaging.Staging, old: {string:GitTypes.TreeEntry}, new: {string:GitTypes.TreeEntry}, verb: string,
                               ref: string, head: string?, target: string, reason: string, who: GitTypes.Person): (true) | (nil, Failure)
  local ref_lock: GitLock.Lock? = nil
  local _ <close> = Defer.new(function()
    local lock = ref_lock
    if lock ~= nil then lock:drop() end
  end)
  local changed, ctrouble = GitCheckout.change_files(staging, old, new, verb, false, function(): (true) | (nil, Failure)
    local lock, rtrouble = staging.refs:lock_ref(ref, head, target)
    if lock == nil then return nil, rtrouble end
    ref_lock = lock
    if head == nil then return true end
    -- Record the previous HEAD for `git reset ORIG_HEAD`. Write it first, as git does, so a failure here changes
    -- nothing.
    local orig, otrouble = GitLock.take(staging.gitdir .. "/ORIG_HEAD", head .. "\n")
    if orig == nil then return nil, otrouble end
    return orig:commit()
  end)
  if not changed then return nil, ctrouble end
  return staging.refs:finish_ref(ref_lock!, ref, head, target, reason, who)
end

return GitCheckout
