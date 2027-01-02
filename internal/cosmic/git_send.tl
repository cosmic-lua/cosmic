--- The packs that [`cosmic.git`] sends: which objects a remote lacks, and their entries.

local Failure = require("cosmic.failure")
local GitTypes = require("internal.cosmic.git_types")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitPack = require("internal.cosmic.git_pack")
local GitHistory = require("internal.cosmic.git_history")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

local record GitSend
end

--- Adds tree `oid` and its contents to `into`. Skips any oid already in `sent`, and any object held under the same
--- name by a tree in `bases` (trees at the same path). Submodule commits are not in this store and are skipped.
local function tree_objects(history: GitHistory.History, oid: string, bases: {string}, sent: mut {string:boolean},
                            into: mut {string}): (true) | (nil, Failure)
  if sent[oid] == true then return true end
  for _, base in ipairs(bases) do
    if base == oid then return true end
  end
  sent[oid] = true
  into[#into + 1] = oid
  local entries, trouble = history.store:tree(oid)
  if entries == nil then return nil, trouble end
  local base_entries: mut {{string:GitTypes.TreeEntry}} = {}
  for _, base in ipairs(bases) do
    local list, btrouble = history.store:tree(base)
    if list == nil then return nil, btrouble end
    local by_name: mut {string:GitTypes.TreeEntry} = {}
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
        local ok, strouble = tree_objects(history, e.oid, subs, sent, into)
        if ok == nil then return nil, strouble end
      else
        sent[e.oid] = true
        into[#into + 1] = e.oid
      end
    end
  end
  return true
end

--- Returns the object oids that [`pack`] writes, in pack order: each commit, then the trees and blobs it
--- introduces.
function GitSend.pack_oids(history: GitHistory.History, tips: {string}, haves: {string}): ({string}) | (nil, Failure)
  local tip_commits: mut {string} = {}
  for _, spec in ipairs(tips) do
    local oid, trouble = history:rev(spec)
    if oid == nil then return nil, trouble end
    local peeled, ptrouble = history:peel(oid)
    if peeled == nil then return nil, ptrouble end
    if peeled ~= oid then return refuse("pack takes commits, and " .. spec .. " is a tag") end
    tip_commits[#tip_commits + 1] = peeled
  end
  local have_commits: mut {string} = {}
  for _, oid in ipairs(haves) do
    local peeled, trouble = history:peel(oid)
    if peeled == nil then return nil, trouble end
    have_commits[#have_commits + 1] = peeled
  end
  local commits, wtrouble = history:new_commits(tip_commits, have_commits)
  if commits == nil then return nil, wtrouble end
  local shallow = history.store:shallow_set()
  local sent: mut {string:boolean} = {}
  local oids: mut {string} = {}
  for _, c in ipairs(commits) do
    sent[c.oid] = true
    oids[#oids + 1] = c.oid
    local bases: mut {string} = {}
    if shallow[c.oid] == nil then
      for _, parent in ipairs(c.parents) do
        local pc, trouble = history.store:commit_info(parent)
        if pc == nil then return nil, trouble end
        bases[#bases + 1] = pc.tree
      end
    end
    local ok, trouble = tree_objects(history, c.tree, bases, sent, oids)
    if ok == nil then return nil, trouble end
  end
  return oids
end

--- Returns the output of [`pack`] as parts to join, so a push joins them once with what it sends first.
function GitSend.pack_parts(history: GitHistory.History, tips: {string}, haves: {string}): ({string}, integer) | (nil, Failure)
  local oids, otrouble = GitSend.pack_oids(history, tips, haves)
  if oids == nil then return nil, otrouble end
  -- Maps each object to its pack location and each location to its object, so packed entries can be reused as
  -- stored.
  local places: mut {string:GitPack.Stored} = {}
  local at_place: mut {string:string} = {}
  for _, oid in ipairs(oids) do
    local stored = history.store:find_packed(oid)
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
    local found, _ = history.store:read_packed(stored.pack, stored.offset, 0)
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
    local entry, raw = history.store:pack_entry(stored.pack, stored.offset)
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
      local object, trouble = history.store:read(oid)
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

function GitSend.pack(history: GitHistory.History, tips: {string}, haves: {string}): (string, integer) | (nil, Failure)
  local parts, count = GitSend.pack_parts(history, tips, haves)
  if parts == nil then return nil, count end
  return table.concat(parts), count
end

--- Returns `haves` and each commit at which `carrier`'s remote already holds the history of `tips`. Its refs alone do
--- not tell this: when the remote's branch has moved on to commits that this repository lacks, no ref names the commit
--- that the work here began at.
function GitSend.held_by(history: GitHistory.History, carrier: GitTypes.Carrier, tips: {string}, haves: {string}): ({string}) | (nil, Failure)
  local commits, why = history:new_commits(tips, haves)
  if commits == nil then return nil, why end
  local new: mut {string: GitTypes.Commit} = {}
  for _, c in ipairs(commits) do
    new[c.oid] = c
  end
  local held: mut {string} = { table.unpack(haves) }
  local queue: mut {string} = { table.unpack(tips) }
  local at = 1
  while at <= #queue do
    local oid = queue[at]!
    at = at + 1
    local c = new[oid]
    if c ~= nil then
      new[oid] = nil
      local there, trouble = carrier:holds(oid)
      if there == nil then return nil, trouble end
      if there then
        held[#held + 1] = oid
      else
        for _, parent in ipairs(c.parents) do
          queue[#queue + 1] = parent
        end
      end
    end
  end
  return held
end

return GitSend
