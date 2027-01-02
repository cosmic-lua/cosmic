--- The worktree of [`cosmic.git`]: what each of its files holds, and whether git would convert it.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local GitTypes = require("internal.cosmic.git_types")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitConfig = require("internal.cosmic.git_config")
local GitRules = require("internal.cosmic.git_rules")
local GitIndex = require("internal.cosmic.git_index")
local GitPlaces = require("internal.cosmic.git_places")
local GitFiles = require("internal.cosmic.git_files")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")
local U32 <const> = 0xFFFFFFFF
--- The empty blob, which git's merge pairs with nothing.
local EMPTY_BLOB <const> = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"

--- Refuses the file at `path`, which is larger than the largest object this module reads.
local function too_large(path: string): (nil, Failure)
  return refuse("file is larger than 256 MiB, the most this module reads", path)
end

--- The files of one worktree.
local class Worktree
  worktree: string
  commondir: string
  config: GitConfig.Values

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
  function submodule_change(self, e: GitIndex.Entry): (GitTypes.ChangeKind | false) | (nil, Failure)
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
  function attr_bases(self, cache: GitWorktree.AttrCache): GitRules.AttrFile, GitRules.AttrFile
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
  function filter_trouble(self, cache: GitWorktree.AttrCache, path: string, content: string): (string | false) | (nil, Failure)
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
  function worktree_change(self, e: GitIndex.Entry, index: GitIndex.Index, attrs: GitWorktree.AttrCache, dirs: GitFiles.RealDirs,
                           filtered: mut {string}, fresh: mut {GitIndex.Entry}): (GitTypes.ChangeKind | false) | (nil, Failure)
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
end

local record GitWorktree
  --- The attributes files read so far for one `add` or `status`.
  record AttrCache
    --- Those under the worktree, by directory (`""`, `src/`).
    mut dirs: mut {string:GitRules.AttrFile}
    --- The global file and the repository's own (info/attributes), the
    --- lowest and the highest in rank; nil until read.
    mut global?: GitRules.AttrFile
    mut info?: GitRules.AttrFile
    --- Monotonic clock deadline when the work stops; nil for never.
    deadline?: integer
  end

  type Worktree = Worktree
end

--- Returns the worktree with its top at `worktree`.
function GitWorktree.at(worktree: string, commondir: string, config: GitConfig.Values): Worktree
  local work: Worktree = { worktree = worktree, commondir = commondir, config = config }
  return work
end

return GitWorktree
