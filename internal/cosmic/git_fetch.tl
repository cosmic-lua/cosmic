--- The fetch of [`cosmic.git`]: asks a remote for commits, checks that they are whole, and moves the refs.

local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local GitTypes = require("internal.cosmic.git_types")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitLock = require("internal.cosmic.git_lock")
local GitRemote = require("internal.cosmic.git_remote")
local GitPack = require("internal.cosmic.git_pack")
local GitHistory = require("internal.cosmic.git_history")
local GitReceive = require("internal.cosmic.git_receive")
local GitFiles = require("internal.cosmic.git_files")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")
--- The most bytes of a pack `fetch` reads.
local MAX_FETCH <const> = 1 << 30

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
  tags: GitTypes.FetchTags
end

--- What the remote sent for an [`Asking`].
local record Brought
  objects: integer
  --- Looks up the kind of an object in the pack, or nil when no pack arrived.
  arrived?: function(string): GitTypes.Kind?
end

--- Returns the objects for the refs in `order`, looked up in `found`.
local function wanted_tips(order: {string}, found: {string:string}): {string}
  local tips: mut {string} = {}
  for _, ref in ipairs(order) do
    tips[#tips + 1] = found[ref]!
  end
  return tips
end

local record GitFetch
end

--- Returns true if the store holds everything reachable from `roots` and `trees`, like git's check_connected before
--- a ref update. Otherwise returns a failure naming the first missing object. Anything reached by an existing ref
--- is treated as complete even if part of it is missing, so the walk stops there. History also stops at `cuts`.
--- `roots` can be any object kind, and `trees` are trees.
---
--- The trees of commits where new history meets an existing ref are read first, stopping at any tree in `trees`.
--- Because a pack omits trees shared with those commits, the walk mainly reads what changed.
local function reaches_whole(history: GitHistory.History, roots: {string}, trees: {string}, cuts: {string:boolean}): (true) | (nil, Failure)
  if #roots == 0 and #trees == 0 then return true end
  local refs, rtrouble = history.refs:ref_oids()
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
        local object, trouble = history.store:read(oid)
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
    local haves, htrouble = history:ref_commits()
    if haves == nil then return nil, htrouble end
    local fresh, ftrouble = history:new_commits(commits, haves, cuts)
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
    local peeled, _ = history:peel(oid)
    local c = if peeled ~= nil then (history.store:commit_info(peeled)) else nil end
    local stack: mut {string} = if c ~= nil then { c.tree } else {} end
    while left > 0 and #stack > 0 do
      local tree = table.remove(stack)!
      if known[tree] == nil then
        known[tree] = true
        if open[tree] == true then
          open[tree] = nil
          left = left - 1
        else
          local entries, _ = history.store:tree(tree)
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
      local entries, trouble = history.store:tree(tree)
      if entries == nil then return nil, trouble end
      for _, e in ipairs(entries) do
        if GitObjects.is_tree_mode(e.mode) then
          stack[#stack + 1] = e.oid
        elseif e.mode ~= "160000" and known[e.oid] == nil then
          if not history.store:has(e.oid) then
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
local function bring(history: GitHistory.History, asking: Asking, opts: GitTypes.FetchOptions, again?: boolean): (Brought) | (nil, Failure)
  local url, r, ad, found, order = asking.remote.url, asking.remote, asking.ad, asking.found, asking.order
  local depth, remote = opts.depth, opts.remote
  local _ = history.store:forget_moved_packs()
  local reached: {string:boolean}? = nil
  if again == true then
    local refs, rtrouble = history.refs:ref_oids()
    if refs == nil then return nil, rtrouble end
    reached = refs
  end
  local wants: mut {string} = {}
  local wanted: mut {string:boolean} = {}
  for _, name in ipairs(order) do
    local oid = found[name]!
    -- Deepening asks again for what the store has: its cut moves.
    local taken = history.store:holds(oid) and (reached == nil or reached[oid] == true)
    if wanted[oid] == nil and (depth ~= nil or not taken) then
      wanted[oid] = true
      wants[#wants + 1] = oid
    end
  end
  if #wants == 0 then
    history.store.shallow_cache = nil
    local whole, wtrouble = reaches_whole(history, wanted_tips(order, found), {}, history.store:shallow_set())
    if whole then return { objects = 0 } end
    if again ~= true then return bring(history, asking, opts, true) end
    return nil, wtrouble
  end
  -- What the store has that the remote may share, the likeliest first: the tracking and local branches of each ref
  -- asked for, HEAD, and each ref the remote has that the store holds too.
  local haves: mut {string} = {}
  local had: mut {string:boolean} = {}
  local function have(oid: string?)
    if oid == nil then return end
    if had[oid] == true or not history.store:holds(oid) then return end
    local peeled, _ = history:peel(oid)
    if peeled == nil then return end
    if had[peeled] == true then return end
    had[oid] = true
    had[peeled] = true
    haves[#haves + 1] = peeled
  end
  for _, ref in ipairs(order) do
    local branch = (if ref == "HEAD" then asking.head or "" else ref end):match("^refs/heads/(.+)$")
    if branch ~= nil then
      for _, local_ref in ipairs({ "refs/remotes/" .. (remote or "origin") .. "/" .. branch, "refs/heads/" .. branch }) do
        local oid, _ = history.refs:resolve_ref(local_ref)
        if oid is string then have(oid) end
      end
    end
  end
  local mine, _ = history.refs:head()
  if mine ~= nil and mine ~= false then have(mine) end
  for _, name in ipairs(asking.names) do
    if #haves >= 256 then break end
    local oid = ad.refs[name]!
    if reached == nil or reached[oid] == true then have(oid) end
  end
  local caps = "ofs-delta agent=git/cosmic"
  -- Read again, as another process may have cut or deepened the history.
  history.store.shallow_cache = nil
  local shallow = history.store:shallow_set()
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
  local packs = history.store.object_dirs[1]! .. "/pack"
  local made, mtrouble = Fs.mkdirs(packs, GitFiles.DIR_MODE)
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
    local carried, ctrouble = carrier:bring({ wants = wants, depth = depth, cuts = shallow, haves = haves,
      has_history = function(oid: string): boolean
        return history.store:holds(oid) and (reached == nil or reached[oid] == true)
      end,
      has = function(oid: string): boolean return again ~= true and history.store:holds(oid) end,
      take = function(kind: GitTypes.Kind, data: string)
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
        -- A server cuts a history only where it was asked to. A carrier also cuts beside a cut that the store has.
        if (depth == nil and r.carrier == nil) or oid == nil or not GitNames.is_oid(oid) then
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
  history.store:forget_packs()
  -- A shallow remote's cuts remain cuts here for fetched commits and commits with partial local history. A commit
  -- whose full history is already in the store keeps it, unless another process cut it since.
  history.store.shallow_cache = nil
  local cut_since = history.store:shallow_set()
  local held_there: mut {string} = {}
  for _, oid in ipairs(ad.shallow) do
    local c = if cut_since[oid] == nil and history.store:holds(oid) then (history.store:commit_info(oid)) else nil end
    local parented = c ~= nil
    if c ~= nil then
      for _, parent in ipairs(c.parents) do
        if not history.store:holds(parent) then parented = false end
      end
    end
    if parented then held_there[#held_there + 1] = oid else cut_now[oid] = true end
  end
  local short, shtrouble = history:ends_short(held_there, cut_since)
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
    history.store.shallow_cache = nil
    local lock = staged_cuts
    if lock ~= nil then lock:drop() end
  end)
  local added: mut {string} = {}
  local removed: mut {string} = {}
  -- Existing cuts brought again by the pack. Each must still be present.
  local kept: mut {string} = {}
  local arrived: (function(string): GitTypes.Kind?)? = nil
  local partial = false
  local function settle(arriving: function(string): GitTypes.Kind?, roots: {string}, trees: {string}): (true) | (nil, Failure)
    arrived = arriving
    local function held(oid: string): boolean
      return arriving(oid) ~= nil or history.store:holds(oid)
    end
    for _, oid in ipairs(wants) do
      if not held(oid) then return refuse(url .. " sent a pack without " .. oid) end
    end
    -- An unshallowed commit must have its parents. One in the pack already has them, because a pack referencing an
    -- object absent from both the pack and the store is refused earlier.
    for _, oid in ipairs(unshallowed) do
      local whole = arriving(oid) == "commit" and cut_now[oid] == nil
      if arriving(oid) == nil then
        local c, _ = history.store:commit_info(oid)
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
          local c, _ = history.store:read_kind(oid, "commit")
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
        local c, ctrouble = history.store:commit_info(oid)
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
    local whole, wtrouble = reaches_whole(history, starts, trees, cuts_seen)
    if not whole then
      partial = true
      return nil, wtrouble
    end
    return true
  end
  local function land(): (true) | (nil, Failure)
    if #added == 0 and #removed == 0 then
      return history.store:check_cuts(kept)
    end
    local lock, ltrouble = history.store:stage_shallow(added, removed, kept)
    if lock == nil then return nil, ltrouble end
    staged_cuts = lock
    return true
  end
  history.store.shallow_cache = cut_now
  local indexed, itrouble = GitReceive.keep_pack_bytes(history.store, body, at, opts.limits, { settle = settle, land = land, lacks = function()
    partial = true
  end })
  if indexed == nil then
    if partial and again ~= true then return bring(history, asking, opts, true) end
    return nil, itrouble
  end
  local lock = staged_cuts
  if lock ~= nil then
    local cut, ctrouble = history.store:commit_shallow(lock)
    if not cut then return nil, ctrouble end
  end
  return { objects = indexed, arrived = arrived }
end

function GitFetch.fetch(history: GitHistory.History, url: string, refs: {string}, opts: GitTypes.FetchOptions): (GitTypes.Fetched) | (nil, Failure)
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
  local tags: GitTypes.FetchTags = opts.tags or (if remote ~= nil then "follow" else "none" end)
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
  local brought, btrouble = bring(history, asking, opts)
  if brought == nil then return nil, btrouble end
  local arrived = brought.arrived
  local who = history.refs:actor()
  local pruned: mut {string} = {}
  if remote ~= nil then
    -- A branch must point to a commit. Refuse before moving any ref if the remote points one elsewhere.
    for _, ref in ipairs(order) do
      if (if ref == "HEAD" then head or "" else ref end):find("^refs/heads/") ~= nil then
        local c, ctrouble = history.store:read_kind(found[ref]!, "commit")
        if c == nil then
          return nil, Failure.within(ctrouble, "git: " .. url .. " names " .. ref .. " at no commit")
        end
      end
    end
    -- Prune removed branches first, as git does. A branch renamed to a name that held a directory (feature/x to
    -- feature) needs the old directory gone first.
    if opts.prune == true and branches_asked then
      local prefix = "refs/remotes/" .. remote .. "/"
      local tracked, ttrouble = history.refs:refs_under(prefix)
      if tracked == nil then return nil, ttrouble end
      for _, tracking in ipairs(tracked) do
        local branch = tracking:sub(#prefix + 1)
        if branch ~= "HEAD" and ad.refs["refs/heads/" .. branch] == nil then
          local current, ctrouble = history.refs:ref_value(tracking)
          if current == nil then return nil, ctrouble end
          if current is string and GitNames.is_oid(current) then
            local gone, gtrouble = history.refs:delete_ref(tracking, current)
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
        local current, ctrouble = history.refs:ref_value(tracking)
        if current == nil then return nil, ctrouble end
        local old: string? = if current is string and GitNames.is_oid(current) then current else nil end
        if old ~= found[ref] then
          local moved, mtrouble = history.refs:update_ref(tracking, old, found[ref]!,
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
      if name:find("^refs/tags/.") ~= nil and (found[name] ~= nil or (tags == "follow" and history.store:holds(oid))) then
        local current, ctrouble = history.refs:ref_value(name)
        if current == nil then return nil, ctrouble end
        if current == false then
          if history.store:holds(oid) then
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
  local follow = reaches_whole(history, followed, {}, history.store:shallow_set()) == true
  for _, name in ipairs(new_tags) do
    local oid = ad.refs[name]!
    if follow or proven[oid] == true then
      local moved, mtrouble = history.refs:update_ref(name, nil, oid, "fetch: storing head", who, false)
      if not moved then return nil, mtrouble end
      set_tags[name] = oid
    end
  end
  return { refs = found, head = head, objects = brought.objects, tags = set_tags, held = held, pruned = pruned }
end

return GitFetch
