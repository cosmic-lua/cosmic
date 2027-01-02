--- The refs of [`cosmic.git`]: branches, tags and HEAD, loose or packed, and their logs.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local GitTypes = require("internal.cosmic.git_types")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitLock = require("internal.cosmic.git_lock")
local GitConfig = require("internal.cosmic.git_config")
local GitPlaces = require("internal.cosmic.git_places")
local GitFiles = require("internal.cosmic.git_files")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")
local NS <const> = Clock.seconds(1)
--- The modes git uses for a writable file and for a directory or executable, before umask (so under 002 a group
--- shares them).
local FILE_MODE <const> = 0x1b6
local DIR_MODE <const> = 0x1ff

--- The refs of one worktree: its own HEAD, and those that all worktrees share.
local class Refs
  gitdir: string
  commondir: string
  config: GitConfig.Values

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

  --- Returns the person identity for `role` from the environment or config.
  function identity(self, role: string): (GitTypes.Person) | (nil, Failure)
    return GitConfig.identity(self.config, role)
  end

  --- Moves `ref` from `old` (an oid, or nil if `ref` must not exist) to `new` under its lock, and logs the move. When
  --- `head_log` is false, HEAD's reflog is not updated (for creating a branch that HEAD does not name).
  function update_ref(self, ref: string, old: string?, new: string, reason: string,
                      who: GitTypes.Person, head_log?: boolean): (true) | (nil, Failure)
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
                      who: GitTypes.Person, head_log?: boolean): (true) | (nil, Failure)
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

  --- Returns the identity for a merge or rebase: `given`, else the configured committer, else a placeholder (like
  --- `fast_forward`).
  function actor(self, given?: GitTypes.Person): GitTypes.Person
    if given ~= nil then return given end
    local found, _ = self:identity("committer")
    return found or { name = "cosmic", email = "cosmic@localhost", time = Clock.now_ns() // NS, tz = "+0000" }
  end
end

local record GitRefs
  type Refs = Refs
end

--- Returns the refs of the worktree whose directory is `gitdir`.
function GitRefs.at(gitdir: string, commondir: string, config: GitConfig.Values): Refs
  local refs: Refs = { gitdir = gitdir, commondir = commondir, config = config }
  return refs
end

return GitRefs
