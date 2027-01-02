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

local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local GitTypes = require("internal.cosmic.git_types")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitLock = require("internal.cosmic.git_lock")
local GitConfig = require("internal.cosmic.git_config")
local GitRemote = require("internal.cosmic.git_remote")
local GitPlaces = require("internal.cosmic.git_places")
local GitStore = require("internal.cosmic.git_store")
local GitRefs = require("internal.cosmic.git_refs")
local GitHistory = require("internal.cosmic.git_history")
local GitWorktree = require("internal.cosmic.git_worktree")
local GitStaging = require("internal.cosmic.git_staging")
local GitReceive = require("internal.cosmic.git_receive")
local GitSend = require("internal.cosmic.git_send")
local GitFetch = require("internal.cosmic.git_fetch")
local GitMerge = require("internal.cosmic.git_merge")
local GitCheckout = require("internal.cosmic.git_checkout")
local GitFiles = require("internal.cosmic.git_files")

local record Git
  --- What an object is.
  type Kind = GitTypes.Kind
  --- One object of the store, as its bytes: what `git cat-file -p` shows for a blob.
  type Object = GitTypes.Object
  --- Who wrote or committed a change, and when.
  type Person = GitTypes.Person
  --- A commit, parsed.
  type Commit = GitTypes.Commit
  --- One entry of a tree.
  type TreeEntry = GitTypes.TreeEntry
  --- How a path differs between two sides.
  type ChangeKind = GitTypes.ChangeKind
  --- One path that differs.
  type Change = GitTypes.Change
  --- What `git status -uall` reports.
  type Status = GitTypes.Status
  --- What [`Git.open`] takes beside the path.
  type OpenOptions = GitTypes.OpenOptions
  --- What [`Repo.worktree_remove`] takes beside the path.
  type RemoveOptions = GitTypes.RemoveOptions
  --- What [`Repo.add`] takes beside the paths.
  type AddOptions = GitTypes.AddOptions
  --- What [`Repo.commit`] records.
  type CommitOptions = GitTypes.CommitOptions
  --- Which commits [`Repo.log`] lists.
  type LogOptions = GitTypes.LogOptions
  --- One ref [`Repo.push`] sets on the remote.
  type Update = GitTypes.Update
  --- What a remote holds, as a [`Carrier`] tells it.
  type RemoteRefs = GitTypes.RemoteRefs
  --- What [`Repo.fetch`] asks a [`Carrier`] for.
  type Wanted = GitTypes.Wanted
  --- What a [`Carrier`] brought beside the objects it handed to [`Wanted.take`].
  type Carried = GitTypes.Carried
  --- Carries objects and refs to and from a remote in place of smart HTTP. Cosmic checks the objects it brings the
  --- same way it checks a pack from a git server.
  type Carrier = GitTypes.Carrier
  --- How [`Repo.push`] reaches a remote.
  type PushOptions = GitTypes.PushOptions
  --- Which tags [`Repo.fetch`] brings: see [`FetchOptions.tags`].
  type FetchTags = GitTypes.FetchTags
  --- How [`Repo.fetch`] reaches a remote, and how much it brings.
  type FetchOptions = GitTypes.FetchOptions
  --- What [`Git.clone`] takes beyond where from and where to.
  type CloneOptions = GitTypes.CloneOptions
  --- Lower pack bounds for [`Repo.index_pack`] when a caller expects less. A nil field keeps the default, and a value
  --- above the default is capped at the default.
  type PackLimits = GitTypes.PackLimits
  --- What [`Repo.fetch`] brought.
  type Fetched = GitTypes.Fetched
  --- An open repository, whose methods `cosmic docs Git.Repo` lists. Each method reads the files it needs when it runs,
  --- so it sees what other programs wrote meanwhile.
  type Repo = GitTypes.Repo
  --- A linked worktree, as [`Repo.worktrees`] lists it.
  type Worktree = GitTypes.Worktree
end

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

--- Repository extensions this module reads correctly, as their
--- lowercased names map to what they need. Any other is refused.
local KNOWN_EXTENSIONS: {string:boolean} = {
  noop = true, preciousobjects = true, partialclone = true,
  worktreeconfig = true, objectformat = true, refstorage = true,
}

--- Returns the full ref name for branch `name`, or fails if `name` is not a valid branch name.
local function branch_ref(name: string): (string) | (nil, Failure)
  local ref = "refs/heads/" .. name
  if name == "" or name == "HEAD" or name:sub(1, 1) == "-" or not GitNames.valid_ref(ref) then
    return refuse("not a branch name: " .. name)
  end
  return ref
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

--- Functions called by methods but defined after them: `open` opens a repository from a path, as [`Git.open`] does.
local record Late end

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
  config: GitConfig.Values
  store: GitStore.Store
  refs: GitRefs.Refs
  history: GitHistory.History
  work: GitWorktree.Worktree
  staging: GitStaging.Staging

  function read(self, oid: string): (Git.Object) | (nil, Failure)
    return self.store:read(oid)
  end

  function has(self, oid: string): boolean
    return self.store:has(oid)
  end

  function commit_info(self, oid: string): (Git.Commit) | (nil, Failure)
    return self.store:commit_info(oid)
  end

  function tree(self, oid: string): ({Git.TreeEntry}) | (nil, Failure)
    return self.store:tree(oid)
  end

  function ref_value(self, name: string): (string | false) | (nil, Failure)
    return self.refs:ref_value(name)
  end

  function head(self): (string | false) | (nil, Failure)
    return self.refs:head()
  end

  function head_ref(self): (string | false) | (nil, Failure)
    return self.refs:head_ref()
  end

  function rev(self, spec: string): (string) | (nil, Failure)
    return self.history:rev(spec)
  end

  function cut(self, oid: string): boolean
    return self.store:cut(oid)
  end

  function log(self, opts?: Git.LogOptions): ({Git.Commit}) | (nil, Failure)
    return self.history:log(opts)
  end

  function merge_base(self, a: string, b: string): (string | false) | (nil, Failure)
    return self.history:merge_base(a, b)
  end

  function shallow(self): boolean
    return self.store:shallow()
  end

  function files(self, spec: string): ({string:Git.TreeEntry}) | (nil, Failure)
    return self.history:files(spec)
  end

  function status(self): (Git.Status) | (nil, Failure)
    return self.staging:status()
  end

  function ignored(self): ({string}) | (nil, Failure)
    return self.staging:ignored()
  end

  function diff(self, paths?: {string}): (string) | (nil, Failure)
    return self.staging:diff(paths)
  end

  function add(self, paths: {string}, opts?: Git.AddOptions): (true) | (nil, Failure)
    return self.staging:add(paths, opts)
  end

  function write_tree(self): (string) | (nil, Failure)
    return self.staging:write_tree()
  end

  function branch(self, name: string, given?: Git.Person): (true) | (nil, Failure)
    local ref, ntrouble = branch_ref(name)
    if ref == nil then return nil, ntrouble end
    local oid, otrouble = self.refs:head()
    if oid == nil then return nil, otrouble end
    if oid == false then return refuse("HEAD has no commit yet to make a branch at") end
    local present, ptrouble = self.refs:ref_value(ref)
    if present == nil then return nil, ptrouble end
    if present ~= false then return refuse("the branch " .. name .. " exists") end
    return self:enter_branch(ref, oid, oid, "HEAD", self.refs:actor(given), function(): (true) | (nil, Failure)
      return true
    end)
  end

  --- Moves HEAD (at `head`) to branch `ref` (at `target`) after `change` updates the files. If `made_from` is set,
  --- creates the branch there first. Both locks are held before `change` runs, so a branch that cannot be created
  --- leaves the files untouched. The branch is created before HEAD's reflog and HEAD are updated, as in git: a
  --- failure there leaves the branch created and HEAD unchanged.
  function enter_branch(self, ref: string, head: string, target: string, made_from: string?, who: Git.Person,
                        change: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
    local from, ftrouble = self.refs:head_ref()
    if from == nil then return nil, ftrouble end
    if made_from ~= nil then
      local room, rtrouble = self.refs:room_for(ref)
      if not room then return nil, rtrouble end
    end
    local taken, ltrouble = GitLock.take(self.refs:ref_path("HEAD"), "ref: " .. ref .. "\n")
    if taken == nil then return nil, ltrouble end
    local head_lock <close> = taken
    local made: GitLock.Lock? = nil
    if made_from ~= nil then
      local lock, rtrouble = self.refs:lock_ref(ref, nil, target)
      if lock == nil then return nil, rtrouble end
      made = lock
    end
    local _ <close> = Defer.new(function()
      if made ~= nil then made:drop() end
    end)
    local changed, ctrouble = change()
    if not changed then return nil, ctrouble end
    if made ~= nil and made_from ~= nil then
      local set, strouble = self.refs:finish_ref(made, ref, nil, target, "branch: Created from " .. made_from, who, false)
      if not set then return nil, strouble end
    end
    local was = if from ~= false then from:gsub("^refs/heads/", "") else head end
    local logs, log_trouble = Fs.mkdirs(self.gitdir .. "/logs", GitFiles.DIR_MODE)
    if not logs then return nil, log_trouble end
    local logged, atrouble = Fs.append(self.gitdir .. "/logs/HEAD", head .. " " .. target .. " " .. GitObjects.format_person(who) ..
        "\tcheckout: moving from " .. was .. " to " .. ref:gsub("^refs/heads/", "") .. "\n", GitFiles.FILE_MODE)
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

  function switch(self, name: string, given?: Git.Person): (true) | (nil, Failure)
    local ref, ntrouble = branch_ref(name)
    if ref == nil then return nil, ntrouble end
    local from, ftrouble = self.refs:head_ref()
    if from == nil then return nil, ftrouble end
    if from == ref then return true end
    local free, mtrouble = self:midway()
    if not free then return nil, mtrouble end
    local alone, etrouble = self:elsewhere(ref)
    if not alone then return nil, etrouble end
    local head, htrouble = self.refs:head()
    if head == nil then return nil, htrouble end
    if head == false then return refuse("HEAD has no commit yet to switch from") end
    local target, ttrouble = self.refs:resolve_ref(ref)
    if target == nil then return nil, ttrouble end
    local made_from: string? = nil
    if target == false then
      local tracked, trtrouble = self.refs:resolve_ref("refs/remotes/origin/" .. name)
      if tracked == nil then return nil, trtrouble end
      if tracked == false then
        return refuse("no branch " .. name .. ", here or fetched from origin")
      end
      target = tracked
      made_from = "origin/" .. name
    end
    local old, otrouble = self.history:files(head)
    if old == nil then return nil, otrouble end
    local new, fitrouble = self.history:files(target)
    if new == nil then return nil, fitrouble end
    local entered, entrouble = self:enter_branch(ref, head, target, made_from, self.refs:actor(given),
      function(): (true) | (nil, Failure)
        return GitCheckout.change_files(self.staging, old, new, "switch")
      end)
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
    local taken, ltrouble = GitLock.take(self.staging:index_path(), "")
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
    local ref, rtrouble = self.refs:head_ref()
    if ref == nil then return nil, rtrouble end
    local target = if ref ~= false then ref else "HEAD" end
    local parent, ptrouble = self.refs:resolve_ref(target)
    if parent == nil then return nil, ptrouble end
    local tree, ttrouble = self.staging:write_tree()
    if tree == nil then return nil, ttrouble end
    local parent_oid: string? = if parent ~= false then parent else nil end
    if parent_oid ~= nil and opts.allow_empty ~= true then
      local pc, pctrouble = self.store:commit_info(parent_oid)
      if pc == nil then return nil, pctrouble end
      if pc.tree == tree then return refuse("nothing to commit: the index matches HEAD") end
    end
    local author = opts.author
    if author == nil then
      local a, atrouble = self.refs:identity("author")
      if a == nil then return nil, atrouble end
      author = a
    end
    local committer = opts.committer
    if committer == nil then
      local c, ctrouble = self.refs:identity("committer")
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
    local oid, wtrouble = self.store:commit_object(tree, if parent_oid ~= nil then { parent_oid } else {} end, author, committer,
      message)
    if oid == nil then return nil, wtrouble end
    local reason = (if parent_oid == nil then "commit (initial): " else "commit: " end) .. message
    local ok, utrouble = self.refs:update_ref(target, parent_oid, oid, reason, committer)
    if not ok then return nil, utrouble end
    return oid
  end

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

  function pack(self, tips: {string}, haves: {string}): (string, integer) | (nil, Failure)
    return GitSend.pack(self.history, tips, haves)
  end

  function push(self, url: string, updates: {Git.Update}, opts: Git.PushOptions): (true) | (nil, Failure)
    local named: mut {Git.Update} = {}
    for _, u in ipairs(updates) do
      local new, ntrouble = self.history:rev(u.new)
      if new == nil then return nil, ntrouble end
      local peeled, ptrouble = self.history:peel(new)
      if peeled == nil then return nil, ptrouble end
      if peeled ~= new then return refuse("push sends commits, and " .. u.new .. " is a tag") end
      named[#named + 1] = { ref = u.ref, new = new, old = u.old }
    end
    local settled, why = GitRemote.settle_push(url, named, opts)
    if settled == nil then return nil, why end
    if #settled.commands == 0 then return true end
    local haves: mut {string} = {}
    local _ = self.store:forget_moved_packs()
    for _, oid in ipairs(settled.there) do
      if self.store:holds(oid) then
        local peeled, _ = self.history:peel(oid)
        if peeled ~= nil then haves[#haves + 1] = peeled end
      end
    end
    local carrier = settled.remote.carrier
    if carrier ~= nil then
      local held, htrouble = GitSend.held_by(self.history, carrier, settled.tips, haves)
      if held == nil then return nil, htrouble end
      local oids, otrouble = GitSend.pack_oids(self.history, settled.tips, held)
      if oids == nil then return nil, otrouble end
      local update = settled.moved[1]!
      return carrier:send(self, oids, update)
    end
    local data, ptrouble = GitSend.pack_parts(self.history, settled.tips, haves)
    if data == nil then return nil, ptrouble end
    return GitRemote.send_push(url, settled, data)
  end

  function index_pack(self, pack: string, limits?: Git.PackLimits): (integer) | (nil, Failure)
    return GitReceive.index_pack(self.store, pack, limits)
  end

  function fetch(self, url: string, refs: {string}, opts: Git.FetchOptions): (Git.Fetched) | (nil, Failure)
    return GitFetch.fetch(self.history, url, refs, opts)
  end

  function fast_forward(self, rev: string, given?: Git.Person): (string) | (nil, Failure)
    local target, ttrouble = self.history:commit_at(rev)
    if target == nil then return nil, ttrouble end
    local commit, ctrouble = self.store:commit_info(target)
    if commit == nil then return nil, ctrouble end
    local ref, rtrouble = self.refs:head_ref()
    if ref == nil then return nil, rtrouble end
    local head, htrouble = self.refs:head()
    if head == nil then return nil, htrouble end
    if head == target then return target end
    if head ~= false then
      local common, mtrouble = self.history:merge_base(head, target)
      if common == nil then return nil, mtrouble end
      if common ~= head then return refuse(rev .. " is not ahead of HEAD: not a fast-forward") end
    end
    local old: {string:Git.TreeEntry} = {}
    if head ~= false then
      local files, ftrouble = self.history:files(head)
      if files == nil then return nil, ftrouble end
      old = files
    end
    local new, ntrouble = self.history:files(target)
    if new == nil then return nil, ntrouble end
    local moved, mtrouble = GitCheckout.move_head(self.staging, old, new, "fast_forward", if ref ~= false then ref else "HEAD" end,
      if head ~= false then head else nil end, target, "merge " .. rev .. ": Fast-forward", self.refs:actor(given))
    if not moved then return nil, mtrouble end
    return target
  end

  --- Brings the commit named by `rev` into HEAD's branch. Does nothing if HEAD already contains `rev`, and
  --- fast-forwards if `rev` contains HEAD. Otherwise, once no tracked file has changes, calls `apart` with HEAD's
  --- ref, HEAD's commit, `rev`'s commit, and their merge base.
  function bring_in(self, rev: string, given: Git.Person?,
                    apart: function(ref: string, head: string, target: string, common: string): (string, string) | (nil, Failure)):
      (string, string) | (nil, Failure)
    local target, ttrouble = self.history:commit_at(rev)
    if target == nil then return nil, ttrouble end
    local ref, rtrouble = self.refs:head_ref()
    if ref == nil then return nil, rtrouble end
    local head, htrouble = self.refs:head()
    if head == nil then return nil, htrouble end
    local common = head
    if head ~= false then
      local base, mtrouble = self.history:merge_base(head, target)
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
    local clean, cltrouble = self.staging:unchanged()
    if clean == nil then return nil, cltrouble end
    return apart(if ref ~= false then ref else "HEAD" end, head, target, common)
  end

  function merge(self, rev: string, given?: Git.Person): (string, string) | (nil, Failure)
    return self:bring_in(rev, given, function(ref: string, head: string, target: string, common: string): (string, string) | (nil, Failure)
      local base_files, bf = self.history:files(common)
      if base_files == nil then return nil, bf end
      local ours_files, ouf = self.history:files(head)
      if ours_files == nil then return nil, ouf end
      local theirs_files, tf = self.history:files(target)
      if theirs_files == nil then return nil, tf end
      local merged, mgtrouble = GitMerge.merge_files(self.store, base_files, ours_files, theirs_files, "merging " .. rev)
      if merged == nil then return nil, mgtrouble end
      local tree, wtrouble = self.staging:tree_of_files(merged)
      if tree == nil then return nil, wtrouble end
      local who = self.refs:actor(given)
      local oid, ctrouble = self.store:commit_object(tree, { head, target }, who, who, "Merge " .. rev)
      if oid == nil then return nil, ctrouble end
      local moved, utrouble = GitCheckout.move_head(self.staging, ours_files, merged, "merge", ref, head, oid,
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
        local c, ctrouble = self.store:commit_info(at)
        if c == nil then return nil, ctrouble end
        if #c.parents ~= 1 then
          return refuse("rebase replays a line of commits, and " .. at:sub(1, 7) .. " is a merge or a root")
        end
        replay[#replay + 1] = c
        at = c.parents[1]!
      end
      local old_files, ouf = self.history:files(head)
      if old_files == nil then return nil, ouf end
      local tip = target
      local tip_files, tf = self.history:files(target)
      if tip_files == nil then return nil, tf end
      local who = self.refs:actor(given)
      for i = #replay, 1, -1 do
        local c = replay[i]!
        -- Each commit is made when it is replayed, as git makes it.
        who = self.refs:actor(given)
        local parent_files, pf = self.history:files(c.parents[1]!)
        if parent_files == nil then return nil, pf end
        local c_files, cf = self.history:files(c.oid)
        if c_files == nil then return nil, cf end
        local subject = c.message:match("^[^\n]*") or ""
        local merged, mgtrouble = GitMerge.merge_files(self.store, parent_files, tip_files, c_files,
          "replaying " .. c.oid:sub(1, 7) .. " " .. subject)
        if merged == nil then return nil, mgtrouble end
        local tree, wtrouble = self.staging:tree_of_files(merged)
        if tree == nil then return nil, wtrouble end
        local tip_commit, tcrouble = self.store:commit_info(tip)
        if tip_commit == nil then return nil, tcrouble end
        -- Drops a commit whose change is already present, as git does. Keeps a commit that was originally empty.
        local parent_commit, pctrouble = self.store:commit_info(c.parents[1]!)
        if parent_commit == nil then return nil, pctrouble end
        if tree ~= tip_commit.tree or c.tree == parent_commit.tree then
          local oid, ctrouble = self.store:commit_object(tree, { tip }, c.author, who, c.message)
          if oid == nil then return nil, ctrouble end
          tip = oid
          tip_files = merged
        end
      end
      local moved, utrouble = GitCheckout.move_head(self.staging, old_files, tip_files, "rebase", ref, head, tip,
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
    -- Read here, not taken from `self.staging.local_config`: a linked
    -- worktree does not read the main one's config.worktree.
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
    local oid, rtrouble = self.history:commit_at(rev)
    if oid == nil then return nil, rtrouble end
    local commit, ctrouble = self.store:commit_info(oid)
    if commit == nil then return nil, ctrouble end
    local files, ftrouble = self.history:files(oid)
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
      local parents, ptrouble2 = Fs.mkdirs(Fs.dirname(top), GitFiles.DIR_MODE)
      if not parents then return nil, ptrouble2 end
      local made, _, errno = sys.mkdir(top, GitFiles.DIR_MODE)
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
    local made_admins, matrouble = Fs.mkdirs(admins, GitFiles.DIR_MODE)
    if not made_admins then
      if made_top then local _, _ = sys.rmdir(top) end
      return nil, matrouble
    end
    local name = base
    local admin = admins .. "/" .. name
    local n = 1
    while true do
      local made, _, errno = sys.mkdir(admin, GitFiles.DIR_MODE)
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
    local locked, ltrouble = Fs.write(admin .. "/locked", "initializing\n", GitFiles.FILE_MODE)
    if not locked then return undo(nil, ltrouble) end
    for _, f in ipairs({ { top .. "/.git", "gitdir: " .. admin .. "\n" }, { admin .. "/gitdir", top .. "/.git\n" },
        { admin .. "/commondir", "../..\n" }, { admin .. "/HEAD", oid .. "\n" } }) do
      local wrote, trouble = Fs.write(f[1]!, f[2]!, GitFiles.FILE_MODE)
      if not wrote then return undo(nil, trouble) end
    end
    local wt, otrouble = Late.open(top, { plain = true })
    if wt == nil then return undo(nil, otrouble) end
    local wrote, writrouble = GitCheckout.change_files(wt.staging, {}, files, "worktree add", true)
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
  local store = GitStore.at(object_dirs, commondir)
  local refs = GitRefs.at(gitdir, commondir, config)
  local work = GitWorktree.at(top, commondir, config)
  local repo: Repository = {
    gitdir = gitdir, commondir = commondir, worktree = top, config = config, store = store, refs = refs,
    history = GitHistory.of(store, refs), work = work,
    staging = GitStaging.of(store, refs, work, index_file, repo_config),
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
  local made, _, errno = sys.mkdir(gitdir, GitFiles.DIR_MODE)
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
  local wrote, wtrouble = Fs.write(file, "", GitFiles.FILE_MODE)
  if not wrote then return undo(nil, wtrouble) end
  local before, _ = sys.lstat(file)
  local mode = if before ~= nil then before.mode & 0x1FF else GitFiles.FILE_MODE end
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
  wrote, wtrouble = Fs.write(file, config, GitFiles.FILE_MODE)
  if not wrote then return undo(nil, wtrouble!) end
  -- HEAD last: a directory without one is no repository yet.
  wrote, wtrouble = Fs.write(gitdir .. "/HEAD", "ref: " .. ref .. "\n", GitFiles.FILE_MODE)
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
      "ref: refs/remotes/origin/" .. got.head:sub(#"refs/heads/" + 1) .. "\n", GitFiles.FILE_MODE)
    if not marked then return undo(nil, mtrouble) end
  end
  local wrote, wtrouble = Fs.write(empty.gitdir .. "/HEAD", "ref: " .. ref .. "\n", GitFiles.FILE_MODE)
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
  if repo ~= nil then return repo.refs:identity("author") end
  local config, trouble = GitConfig.user_config({ files = 0 })
  if config == nil then return nil, trouble end
  return GitConfig.identity(config, "author")
end

return Git
