--- The merge of two trees from a base, for [`cosmic.git`], with renames followed.

local Failure = require("cosmic.failure")
local Diff = require("cosmic.diff")
local GitTypes = require("internal.cosmic.git_types")
local GitIndex = require("internal.cosmic.git_index")
local GitStore = require("internal.cosmic.git_store")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")
--- The empty blob, which git's merge pairs with nothing.
local EMPTY_BLOB <const> = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"
--- The most dropped/added path pairs a merge compares by line to find a rename, and the most bytes of a blob it reads
--- for that. Past either limit, only exact-blob renames are found.
local RENAME_PAIRS <const> = 10000
local RENAME_BYTES <const> = 1 << 20
--- Maximum total blob bytes one side's rename search reads.
local RENAME_BUDGET <const> = 64 << 20

--- A dropped path, an added one, and how alike their lines are.
local record RenamePair
  from: string
  to: string
  score: number
end

--- The sides of a merge with their renames carried: see `renamed`.
local record Renamed
  base: {string:GitTypes.TreeEntry}
  ours: {string:GitTypes.TreeEntry}
  theirs: {string:GitTypes.TreeEntry}
  --- Paths both sides moved, each to its own new name.
  clashes: {string}
end

local record GitMerge
end

--- Returns the three sides of a merge with each side's renames applied to the other two. The entries at the old
--- path in the base and the other side move to the new path. A path that both sides moved to different paths is a
--- clash.
local function renamed(store: GitStore.Store, base: {string:GitTypes.TreeEntry}, ours: {string:GitTypes.TreeEntry},
                       theirs: {string:GitTypes.TreeEntry}): (Renamed) | (nil, Failure)
  local function moves(side: {string:GitTypes.TreeEntry}): ({string:string}) | (nil, Failure)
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
    local function key_of(e: GitTypes.TreeEntry): string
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
      local blob, btrouble = store:read_kind(oid, "blob")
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
  local nb: mut {string:GitTypes.TreeEntry} = {}
  local no: mut {string:GitTypes.TreeEntry} = {}
  local nt: mut {string:GitTypes.TreeEntry} = {}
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
  local function carry(from: string, to: string, other: mut {string:GitTypes.TreeEntry}, mover: string, deleter: string)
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
function GitMerge.merge_files(store: GitStore.Store, base: {string:GitTypes.TreeEntry}, ours: {string:GitTypes.TreeEntry},
                              theirs: {string:GitTypes.TreeEntry}, what: string): ({string:GitTypes.TreeEntry}) | (nil, Failure)
  local function same(a: GitTypes.TreeEntry?, b: GitTypes.TreeEntry?): boolean
    if a == nil or b == nil then return a == nil and b == nil end
    return a.oid == b.oid and a.mode == b.mode
  end
  local function plain(e: GitTypes.TreeEntry?): boolean
    return e ~= nil and (e.mode == "100644" or e.mode == "100755")
  end
  -- Detect renames as git does. If one side drops a path and adds another with the same blob or at least half the
  -- same lines, treat it as a move so the other side's changes follow it.
  local renames, rtrouble = renamed(store, base, ours, theirs)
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
  local merged: mut {string:GitTypes.TreeEntry} = {}
  local conflicts: mut {string} = {}
  for _, path in ipairs(renames.clashes) do
    conflicts[#conflicts + 1] = path
  end
  for _, path in ipairs(names) do
    local b, o, t = base[path], ours[path], theirs[path]
    local took: GitTypes.TreeEntry? = nil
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
      local function text_of(e: GitTypes.TreeEntry?): (string) | (nil, Failure)
        if e == nil then return "" end
        local blob, btrouble = store:read_kind(e.oid, "blob")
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
          local oid, wtrouble = store:write_object("blob", result.text)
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

return GitMerge
