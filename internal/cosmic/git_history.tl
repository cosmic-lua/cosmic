--- The history of [`cosmic.git`]: which commit a name means, and walks from a commit to its parents.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local GitTypes = require("internal.cosmic.git_types")
local Heap = require("internal.cosmic.heap")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitStore = require("internal.cosmic.git_store")
local GitRefs = require("internal.cosmic.git_refs")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

--- A commit waiting to be walked, with its insertion order `turn`.
local record Queued
  commit: GitTypes.Commit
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

  function put(self, commit: GitTypes.Commit)
    self.size = self.size + 1
    self.turns = self.turns + 1
    Heap.push(self.heap, self.size, { commit = commit, turn = self.turns }, walked_before)
  end

  --- Removes and returns the next commit. Requires a non-empty queue.
  function take(self): GitTypes.Commit
    local first = Heap.pop(self.heap, self.size, walked_before).commit
    self.size = self.size - 1
    return first
  end
end

--- The bits [`History.paint`] gives a commit: reached from its first side, from its second, and from a commit that
--- both reach.
local FIRST <const> = 1
local SECOND <const> = 2
local STALE <const> = 4

--- What [`History.paint`] found.
local record Painted
  --- The bits of each commit met.
  bits: {string:integer}
  --- Each of them that was read.
  commits: {string:GitTypes.Commit}
end

--- The commits that refs reach.
local class History
  store: GitStore.Store
  refs: GitRefs.Refs

  --- Resolves a revision `name` without suffixes, using git's lookup order.
  function rev_name(self, name: string): (string) | (nil, Failure)
    if GitNames.is_oid(name) then return name end
    local candidates = { name, "refs/" .. name, "refs/tags/" .. name, "refs/heads/" .. name,
      "refs/remotes/" .. name, "refs/remotes/" .. name .. "/HEAD" }
    if name == "HEAD" or name:find("^refs/") ~= nil then candidates = { name } end
    for _, ref in ipairs(candidates) do
      if ref == "HEAD" or ref:find("^refs/") ~= nil then
        local oid, trouble = self.refs:resolve_ref(ref)
        if oid == nil then return nil, trouble end
        if oid ~= false then return oid end
      end
    end
    if name == "HEAD" then return refuse("HEAD has no commit yet") end
    if #name >= 4 and #name < 40 and name:find("^%x+$") ~= nil then
      return self.store:expand_prefix(name:lower())
    end
    return refuse("unknown revision " .. name)
  end

  --- Returns the commit that `oid` points to, peeling annotated tags.
  function peel(self, oid: string): (string) | (nil, Failure)
    for _ = 1, 10 do
      local object, trouble = self.store:read(oid)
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
          local c, ctrouble = self.store:commit_info(peeled)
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

  --- Returns the commit resolved from `spec` via `rev`, with tags peeled.
  function commit_at(self, spec: string): (string) | (nil, Failure)
    local oid, trouble = self:rev(spec)
    if oid == nil then return nil, trouble end
    return self:peel(oid)
  end

  function log(self, opts?: GitTypes.LogOptions): ({GitTypes.Commit}) | (nil, Failure)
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
    local shallow = self.store:shallow_set()
    local seen: mut {string:boolean} = { [start] = true }
    local first, ftrouble = self.store:commit_info(start)
    if first == nil then return nil, ftrouble end
    local queue: CommitQueue = { heap = {}, size = 0, turns = 0 }
    queue:put(first)
    local out: mut {GitTypes.Commit} = {}
    while queue.size > 0 and #out < limit do
      local c = queue:take()
      out[#out + 1] = c
      if shallow[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          if seen[parent] == nil and (only == nil or only[parent] ~= nil) then
            seen[parent] = true
            local pc, pctrouble = self.store:commit_info(parent)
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
    local commits: mut {string:GitTypes.Commit} = {}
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
          local read, trouble = self.store:commit_info(oid)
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
    local shallow = self.store:shallow_set()
    local painted, trouble = self:paint({ pa }, { pb }, shallow,
      function(bits: integer): boolean return (bits & STALE) == 0 end,
      function(_: string, _: integer): boolean return false end)
    if painted == nil then return nil, trouble end
    local found: mut {GitTypes.Commit} = {}
    for oid, bits in pairs(painted.bits) do
      if bits == (FIRST | SECOND) then found[#found + 1] = painted.commits[oid]! end
    end
    -- With clock skew, one commit may be an ancestor of another. Only commits that none of the others reach are best.
    local beneath: mut {string:boolean} = {}
    local pending: mut {GitTypes.Commit} = if #found > 1 then table.move(found, 1, #found, 1, {}) else {} end
    while #pending > 0 do
      local c = table.remove(pending)!
      if shallow[c.oid] == nil then
        for _, parent in ipairs(c.parents) do
          if beneath[parent] == nil then
            beneath[parent] = true
            local pc, ptrouble = self.store:commit_info(parent)
            if pc == nil then return nil, ptrouble end
            pending[#pending + 1] = pc
          end
        end
      end
    end
    local best: GitTypes.Commit? = nil
    for _, c in ipairs(found) do
      if beneath[c.oid] == nil and (best == nil or c.committer.time > best.committer.time or
          (c.committer.time == best.committer.time and c.oid < best.oid)) then best = c end
    end
    if best == nil then return false end
    return best.oid
  end

  function files(self, spec: string): ({string:GitTypes.TreeEntry}) | (nil, Failure)
    local oid, trouble = self:commit_at(spec)
    if oid == nil then return nil, trouble end
    local found, ftrouble = self.store:recorded_at(oid)
    if found == nil then return nil, ftrouble end
    local out: mut {string:GitTypes.TreeEntry} = {}
    for path, recorded in pairs(found) do
      out[path] = { mode = GitObjects.mode_text(recorded.mode), name = path, oid = Codec.hex(recorded.oid) }
    end
    return out
  end

  --- Returns the commit oids that all refs point to, peeling tags to their target commits.
  function ref_commits(self): ({string}) | (nil, Failure)
    local refs, trouble = self.refs:ref_oids()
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
                       lost?: mut {string:boolean}): ({GitTypes.Commit}) | (nil, Failure)
    local painted, trouble = self:paint(tips, haves, cuts or self.store:shallow_set(),
      function(bits: integer): boolean return bits == FIRST end,
      function(oid: string, bits: integer): boolean
        -- History the haves reach that cannot be read ends there, as in git.
        if (bits & SECOND) ~= 0 then return true end
        if lost ~= nil then lost[oid] = true end
        return lost ~= nil
      end)
    if painted == nil then return nil, trouble end
    local out: mut {GitTypes.Commit} = {}
    for oid, c in pairs(painted.commits) do
      if painted.bits[oid] == FIRST then out[#out + 1] = c end
    end
    table.sort(out, function(a: GitTypes.Commit, b: GitTypes.Commit): boolean
      return a.oid < b.oid
    end)
    return out
  end
end

local record GitHistory
  type History = History
end

--- Returns the history of the objects in `store` that `refs` name.
function GitHistory.of(store: GitStore.Store, refs: GitRefs.Refs): History
  local history: History = { store = store, refs = refs }
  return history
end

return GitHistory
